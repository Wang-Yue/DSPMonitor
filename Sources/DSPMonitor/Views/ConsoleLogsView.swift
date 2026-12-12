import AppKit
import DSPConfig
import Observation
import SwiftUI

struct ConsoleLogsView: View {
  @Environment(LogManager.self) var logManager
  @State private var autoScroll = true

  var body: some View {
    @Bindable var bindableLogManager = logManager
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text("Console Logs")
          .font(.headline)

        Spacer()

        Picker("Log Level", selection: $bindableLogManager.selectedLogLevel) {
          ForEach(LogLevel.allCases) { level in
            Text(level.rawValue).tag(level)
          }
        }
        .pickerStyle(.menu)
        .frame(width: 150)

        Button {
          let allLogs = logManager.entries.map { entry in
            "[\(entry.timestamp.description)] \(entry.message)"
          }.joined(separator: "\n")
          let pasteboard = NSPasteboard.general
          pasteboard.clearContents()
          pasteboard.setString(allLogs, forType: .string)
        } label: {
          Label("Copy", systemImage: "doc.on.doc")
        }
        .buttonStyle(.borderless)

        Button {
          logManager.entries.removeAll()
        } label: {
          Label("Clear", systemImage: "trash")
        }
        .buttonStyle(.borderless)

        Toggle("Auto-scroll", isOn: $autoScroll)
          .toggleStyle(.checkbox)
      }
      .padding()
      .background(Color(nsColor: .windowBackgroundColor))

      Divider()

      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(logManager.entries) { entry in
              HStack(alignment: .top, spacing: 8) {
                Text(entry.timestamp, style: .time)
                  .font(.system(.caption, design: .monospaced))
                  .foregroundStyle(.secondary)
                  .frame(width: 70, alignment: .leading)
                  .fixedSize()

                Text(entry.message)
                  .font(.system(.body, design: .monospaced))
                  .textSelection(.enabled)
                  .fixedSize(horizontal: false, vertical: true)
              }
              .id(entry.id)
            }
          }
          .padding()
        }
        // Keyed on the newest id, not the count: the count stops changing
        // once the log is full and old entries are trimmed.
        .onChange(of: logManager.entries.last?.id) { _, lastID in
          guard autoScroll, let lastID else { return }
          // Scroll after this update has been laid out.
          Task { proxy.scrollTo(lastID, anchor: .bottom) }
        }
      }
    }
    .background(Color(nsColor: .controlBackgroundColor))
  }
}
