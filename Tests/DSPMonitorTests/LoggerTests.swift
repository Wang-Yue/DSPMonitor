// Tests for the log handler. The handler and level are process-wide and
// other suites log concurrently, so each test only looks at records with
// its own label, and the suite is serialized.

import Synchronization
import Testing

@testable import DSPConfig
@testable import DSPLogging

private final class Captured: Sendable {
  private let records = Mutex<[LogRecord]>([])
  func append(_ record: LogRecord) { records.withLock { $0.append(record) } }
  func messages(label: String) -> [String] {
    records.withLock { $0.filter { $0.label == label }.map(\.message) }
  }
  func all(label: String) -> [LogRecord] {
    records.withLock { $0.filter { $0.label == label } }
  }
}

@Suite(.serialized) struct LoggerTests {

  /// Run `body` with a capturing handler and `level`, restoring both after.
  private func capturing(level: LogLevel, _ body: (Captured) -> Void) {
    let captured = Captured()
    let previous = Logger.level
    Logger.level = level
    Logger.setHandler { captured.append($0) }
    defer {
      Logger.setHandler(nil)
      Logger.level = previous
    }
    body(captured)
  }

  @Test func HandlerReceivesRecordsInOrder() {
    capturing(level: .debug) { captured in
      let log = Logger(label: "test.order")
      log.error("one")
      log.warning("two")
      log.info("three")
      log.debug("four")
      let records = captured.all(label: "test.order")
      #expect(records.map(\.message) == ["one", "two", "three", "four"])
      #expect(records.map(\.level) == [.error, .warn, .info, .debug])
      #expect(records[0].formatted == "[ERROR] test.order: one")
    }
  }

  @Test func LevelFiltersAndSkipsBuildingMessages() {
    capturing(level: .warn) { captured in
      let log = Logger(label: "test.level")
      let built = Atomic<Int>(0)
      func message(_ text: String) -> String {
        built.add(1, ordering: .relaxed)
        return text
      }
      log.error(message("kept error"))
      log.warning(message("kept warning"))
      log.info(message("dropped info"))
      log.debug(message("dropped debug"))
      #expect(captured.messages(label: "test.level") == ["kept error", "kept warning"])
      // Filtered messages are never built.
      #expect(built.load(ordering: .relaxed) == 2)
    }
  }

  @Test func OffDropsEverything() {
    capturing(level: .off) { captured in
      Logger(label: "test.off").error("dropped")
      #expect(captured.messages(label: "test.off").isEmpty)
    }
  }

  @Test func ClearingHandlerStopsDelivery() {
    let captured = Captured()
    Logger.setHandler { captured.append($0) }
    Logger(label: "test.clear").error("delivered")
    Logger.setHandler(nil)
    Logger(label: "test.clear").error("printed to stdout instead")
    #expect(captured.messages(label: "test.clear") == ["delivered"])
  }
}
