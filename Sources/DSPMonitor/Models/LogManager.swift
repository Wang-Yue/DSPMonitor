import DSPConfig
import DSPLogging
import Foundation
import Observation
import Synchronization

struct LogEntry: Identifiable, Sendable {
  let id = UUID()
  let timestamp: Date
  let level: LogLevel
  /// `[LEVEL] label: message`.
  let message: String

  init(_ record: LogRecord) {
    timestamp = record.timestamp
    level = record.level
    message = record.formatted
  }
}

/// Records collected from any thread, waiting for the next UI update.
/// Appending under a lock keeps them in the order they were logged.
private final class PendingLogs: Sendable {
  private let entries = Mutex<[LogEntry]>([])
  private let limit: Int

  init(limit: Int) {
    self.limit = limit
  }

  func append(_ entry: LogEntry) {
    entries.withLock {
      $0.append(entry)
      if $0.count > limit { $0.removeFirst($0.count - limit) }
    }
  }

  func take() -> [LogEntry] {
    entries.withLock { pending in
      defer { pending.removeAll(keepingCapacity: true) }
      return pending
    }
  }
}

/// Collects log records from the engine and the app for the console view.
@MainActor
@Observable
class LogManager {
  var entries: [LogEntry] = []
  private let maxEntries = 2000

  var selectedLogLevel: LogLevel = .info {
    didSet {
      UserDefaults.standard.set(selectedLogLevel.rawValue, forKey: "selectedLogLevel")
      Logger.level = selectedLogLevel
    }
  }

  private let pending: PendingLogs

  init() {
    pending = PendingLogs(limit: maxEntries)
    if let saved = UserDefaults.standard.string(forKey: "selectedLogLevel"),
      let level = LogLevel(rawValue: saved)
    {
      selectedLogLevel = level
    }
    Logger.level = selectedLogLevel

    let pending = self.pending
    Logger.setHandler { record in
      pending.append(LogEntry(record))
      #if DEBUG
        print(record.formatted)  // keep logs visible in the Xcode console
      #endif
    }

    // Publish in batches at 10 Hz so bursts of logs don't re-render the
    // console view once per line.
    // Ends on its own once the owner is released (weak capture).
    Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(100))
        guard let self else { return }
        let new = self.pending.take()
        guard !new.isEmpty else { continue }
        self.entries.append(contentsOf: new)
        if self.entries.count > self.maxEntries {
          self.entries.removeFirst(self.entries.count - self.maxEntries)
        }
      }
    }
  }

  deinit {
    Logger.setHandler(nil)
  }
}
