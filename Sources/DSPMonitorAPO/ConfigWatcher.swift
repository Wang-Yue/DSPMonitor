// Applies config.json to every locked APO instance when it changes. One
// thread per process waits on a directory change notification; editors
// save in several steps, so changes are gathered for `settle` before the
// file is read. The log lives in the same directory, so most wakeups are
// our own log writes: the file is only applied when what it reads as differs
// from last time. The same thread keeps the shared block (see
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
    var seen = Seen(ConfigFile.read())
    while true {
      let change = ConfigFile.directory.withCString(encodedAs: UTF16.self) {
        unsafe FindFirstChangeNotificationW($0, false, filter)
      }
      guard let change = unsafe change, unsafe change != INVALID_HANDLE_VALUE else {
        APOLog.write("Cannot watch \(ConfigFile.directory) (error \(GetLastError())); retrying")
        Sleep(retry)
        continue
      }
      APOLog.write("Watching \(ConfigFile.path)")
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

  private func applyIfChanged(_ seen: inout Seen) {
    let text = ConfigFile.read()
    let now = Seen(text)
    guard now != seen else { return }
    seen = now
    for instance in APOInstance.locked { instance.reload(text) }
  }

  /// What config.json read as, to tell real edits from unrelated wakeups.
  private enum Seen: Equatable {
    case text(String)
    case failure(String)

    init(_ result: Result<String, ConfigFile.ReadError>) {
      switch result {
      case .success(let text): self = .text(text)
      case .failure(let error): self = .failure(error.reason)
      }
    }
  }
}
