// Applies each device's configuration file (see `ConfigFile`) to its
// locked APO instances when it changes. One thread per process waits on a
// change notification for the directory and its `devices` folder; editors
// save in several steps, so changes are gathered for `settle` before the
// files are read. The log lives in the same directory, so most wakeups are
// our own log writes: a device's file is only applied when what it reads as
// differs from last time. The same thread keeps the shared block (see
// `SharedBlock`) up to date between changes.

#if canImport(FoundationEssentials)
  // Not Foundation: it would pull ICU into the Windows APO.
  import FoundationEssentials
  #if canImport(ucrt)
    import ucrt
  #elseif canImport(Glibc)
    import Glibc
  #endif
#else
  import Foundation
#endif
import Synchronization
import WinSDK

final class ConfigWatcher: Sendable {
  static let shared = ConfigWatcher()

  private let started = Atomic<Bool>(false)
  private let settle: DWORD = 100  // ms
  private let retry: DWORD = 5000  // ms, while the directory is missing
  /// How often the shared block's status and heartbeat are refreshed.
  private let tick: DWORD = 250  // ms

  /// Start watching, once per process. The thread runs until the process
  /// exits, which is why the DLL never unloads.
  func start() {
    guard
      started.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing)
        .exchanged
    else { return }
    // A plain Win32 thread: Foundation's Thread would pull ICU into the DLL.
    let thread = unsafe CreateThread(nil, 0, { _ in ConfigWatcher.shared.run(); return 0 }, nil, 0, nil)
    if let thread = unsafe thread { unsafe CloseHandle(thread) }
  }

  private func run() {
    _ = "DSPMonitor config watcher".withCString(encodedAs: UTF16.self) {
      unsafe SetThreadDescription(GetCurrentThread(), $0)
    }
    let filter = DWORD(FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_SIZE)
    var seen: [String: ConfigFile.Loaded] = [:]
    while true {
      let change = ConfigFile.directory.withCString(encodedAs: UTF16.self) {
        unsafe FindFirstChangeNotificationW($0, true, filter)
      }
      guard let change = unsafe change, unsafe change != INVALID_HANDLE_VALUE else {
        APOLog.write("Cannot watch \(ConfigFile.directory) (error \(GetLastError())); retrying")
        Sleep(retry)
        continue
      }
      APOLog.write("Watching \(ConfigFile.directory)")
      // Catch edits made while nothing was watching.
      applyIfChanged(&seen)
      while true {
        let woke = unsafe WaitForSingleObject(change, tick)
        SharedBlock.housekeep()
        if woke == WAIT_TIMEOUT { continue }
        guard woke == WAIT_OBJECT_0 else { break }
        // Let the writer finish, then swallow the notifications it caused.
        repeat {
          guard unsafe FindNextChangeNotification(change) else { break }
        } while unsafe WaitForSingleObject(change, settle) == WAIT_OBJECT_0
        applyIfChanged(&seen)
      }
      // The directory went away (or the handle failed): start over.
      unsafe FindCloseChangeNotification(change)
      APOLog.write("Stopped watching \(ConfigFile.directory) (error \(GetLastError()))")
      Sleep(retry)
    }
  }

  /// Reload each device whose file reads differently from last time (by
  /// endpoint ID, "" for instances that do not know their device).
  private func applyIfChanged(_ seen: inout [String: ConfigFile.Loaded]) {
    var devices: [String: (endpoint: Endpoint?, instances: [APOInstance])] = [:]
    for instance in APOInstance.locked {
      let endpoint = instance.endpoint
      devices[endpoint?.id ?? "", default: (endpoint, [])].instances.append(instance)
    }
    for (key, device) in devices {
      let loaded = ConfigFile.read(for: device.endpoint)
      guard seen[key] != loaded else { continue }
      seen[key] = loaded
      for instance in device.instances { instance.reload(loaded) }
    }
  }
}
