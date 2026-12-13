import AppKit
import DSPLogging
import SwiftUI

private let log = Logger(label: "AppDelegate")

@main
struct DSPMonitorApp: App {
  @State private var appState = AppState()
  @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

  var body: some Scene {
    Window("DSPMonitor", id: "main") {
      ContentView()
        .environment(appState)
        .environment(appState.dsp)
        .environment(appState.settings)
        .environment(appState.devices)
        .environment(appState.pipeline)
        .environment(appState.monitoring)
        .environment(appState.levels)
        .environment(appState.spectrum)
        .environment(appState.spectroscope)
        .environment(appState.vectorscope)
        .environment(appState.vuSettings)
        .frame(minWidth: 960, minHeight: 680)
        .onAppear {
          appDelegate.appState = appState
          setupWindowIntercept()
        }
    }
    .windowStyle(.titleBar)
    .defaultSize(width: 1100, height: 780)

    Settings {
      GeneralSettingsView()
        .environment(appState.settings)
        .environment(appState.monitoring)
        .frame(width: 450, height: 420)
    }
  }

  /// Routes the main window's minimize button to the mini player.
  private func setupWindowIntercept() {
    // Give the window and its title bar buttons a moment to exist.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
      guard
        let window = NSApplication.shared.windows.first(where: {
          $0.identifier?.rawValue == "main"
        }),
        let minimizeButton = window.standardWindowButton(.miniaturizeButton)
      else { return }
      minimizeButton.target = appDelegate
      minimizeButton.action = #selector(AppDelegate.customMinimizeAction(_:))
    }
  }

}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  var appState: AppState?

  func applicationWillFinishLaunching(_ notification: Notification) {
    NSApplication.shared.setActivationPolicy(.regular)
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApplication.shared.activate(ignoringOtherApps: true)
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    if MiniPlayerWindowController.shared.isMiniPlayerVisible {
      MiniPlayerWindowController.shared.closeMiniPlayer()
      return false
    }
    return true
  }

  func applicationWillTerminate(_ notification: Notification) {
    log.info("applicationWillTerminate")
    appState?.savePipelineStages()
    appState?.saveEQPresets()
  }

  @objc func customMinimizeAction(_: Any?) {
    if let appState {
      MiniPlayerWindowController.shared.showMiniPlayer(appState: appState)
    }
  }
}
