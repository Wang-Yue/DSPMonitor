// Everything the daemon reacts to, as one stream: changes to the config file
// (inotify), SIGHUP (reload), and SIGINT/SIGTERM (stop).
//
// The config file is watched through its directory, not the file itself,
// because editors usually save by writing a new file and renaming it over
// the old one, which ends a watch on the old file. If the path is a symlink
// (a dotfiles checkout, say), the target's directory is watched too. inotify
// events are not parsed: any change in a watched directory just means "read
// the file again", and the daemon skips text it has already seen.

import Dispatch
import DSPLogging
import Foundation
import Glibc

enum DaemonEvent: Sendable {
  /// Something in a watched directory changed.
  case fileChanged
  /// SIGHUP: apply the file again even if it did not change.
  case reloadRequested
  case stop
}

/// Owns the inotify descriptor and the dispatch sources; events end when it
/// is released.
final class DaemonEvents {
  let stream: AsyncStream<DaemonEvent>
  private let sources: [any DispatchSourceProtocol]

  private static let logger = Logger(label: "dsp.daemon")
  private static let queue = DispatchQueue(label: "dspmonitor.events")
  private static let watchMask = UInt32(
    IN_CLOSE_WRITE | IN_MOVED_TO | IN_MOVED_FROM | IN_CREATE | IN_DELETE)

  init(watching configURL: URL) {
    // Bursts of inotify events (one save is several) collapse into one.
    let (stream, continuation) = AsyncStream.makeStream(
      of: DaemonEvent.self, bufferingPolicy: .bufferingNewest(4))
    self.stream = stream
    var sources: [any DispatchSourceProtocol] = []

    for (signo, event) in [
      (SIGHUP, DaemonEvent.reloadRequested), (SIGINT, .stop), (SIGTERM, .stop),
    ] {
      // Dispatch takes the signal only once the default action is off.
      signal(signo, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: signo, queue: Self.queue)
      source.setEventHandler { continuation.yield(event) }
      source.resume()
      sources.append(source)
    }

    let inotify = inotify_init1(Int32(IN_NONBLOCK | IN_CLOEXEC))
    if inotify < 0 {
      Self.logger.error(
        "Cannot watch the config file (inotify: \(Self.errorText())); "
          + "send SIGHUP to reload")
    } else {
      for dir in Self.directories(of: configURL) {
        if unsafe inotify_add_watch(inotify, dir, Self.watchMask) < 0 {
          Self.logger.warning(
            "Cannot watch \(dir): \(Self.errorText())")
        }
      }
      let fd = inotify
      let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: Self.queue)
      source.setEventHandler {
        Self.drain(fd)
        continuation.yield(.fileChanged)
      }
      // Closed only once dispatch is done with it.
      source.setCancelHandler { close(fd) }
      source.resume()
      sources.append(source)
    }
    self.sources = sources
  }

  deinit {
    for source in sources { source.cancel() }
  }

  /// The directory of the path as given and, if it is a symlink, of the file
  /// it resolves to.
  private static func directories(of url: URL) -> [String] {
    let given = url.deletingLastPathComponent().standardizedFileURL.path
    let resolved = url.resolvingSymlinksInPath().deletingLastPathComponent().path
    return given == resolved ? [given] : [given, resolved]
  }

  /// Reads and discards every pending event.
  private static func drain(_ fd: Int32) {
    var buffer = [UInt8](repeating: 0, count: 4096)
    let size = buffer.count
    while buffer.withUnsafeMutableBytes({ unsafe read(fd, $0.baseAddress, size) }) > 0 {}
  }

  private static func errorText() -> String { unsafe String(cString: strerror(errno)) }
}
