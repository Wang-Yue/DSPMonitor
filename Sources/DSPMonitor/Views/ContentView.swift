// ContentView - Main app layout with sidebar navigation and detail panel

import Observation
import SwiftUI

struct ContentView: View {
  @Environment(AppState.self) var appState
  @State private var selection: SidebarItem? = .devices
  @State private var showAutoEqSearch = false
  @State private var showOratorySearch = false
  @State private var showImportConv = false
  @State private var showRoomCorrection = false

  var body: some View {
    if appState.isMiniPlayerActive {
      Color.clear
    } else {
      NavigationSplitView {
        SidebarView(
          selection: $selection, showAutoEqSearch: $showAutoEqSearch,
          showOratorySearch: $showOratorySearch, showImportConv: $showImportConv,
          showRoomCorrection: $showRoomCorrection)
      } detail: {
        DetailPanel(selection: selection)
      }
      .toolbar {
        ToolbarView()
      }
      .navigationTitle("DSP Monitor")
      .sheet(isPresented: $showAutoEqSearch) {
        AutoEqPickerView()
          .environment(appState.pipeline)
      }
      .sheet(isPresented: $showOratorySearch) {
        OratoryPresetPickerView()
          .environment(appState.pipeline)
      }
      .sheet(isPresented: $showImportConv) {
        ConvolutionImportView()
          .environment(appState.pipeline)
      }
      .sheet(isPresented: $showRoomCorrection) {
        MeasurementView()
          .environment(MeasurementSession())
          .environment(appState.pipeline)
          .frame(
            minWidth: 960, idealWidth: 1100, maxWidth: .infinity, minHeight: 680, idealHeight: 780,
            maxHeight: .infinity)
      }
    }
  }
}

// MARK: - Sidebar Item

enum SidebarItem: Hashable {
  case devices
  case levels
  case spectrum
  case spectroscope
  case vectorscope
  case analogVU
  case logs
  case dashboard
  case stage(UUID)
  /// Stages and presets are identified by UUID rather than array index
  /// so deleting one doesn't leave stale indices in `ForEach` closures
  /// (SwiftUI keeps the closures around briefly during the
  /// transition; an Int index that was valid before deletion
  /// becomes out-of-range after).
  case eqPreset(UUID)
  case convPreset(UUID)
}

// MARK: - Toolbar

struct ToolbarView: ToolbarContent {
  @Environment(DSPEngineController.self) var dsp
  @Environment(AudioDeviceManager.self) var devices

  var body: some ToolbarContent {
    ToolbarItemGroup(placement: .primaryAction) {
      Group {
        switch dsp.status {
        case .starting:
          ProgressView()
            .controlSize(.small)
            .padding(.trailing, 4)
        case .running, .paused, .stalled:
          Button {
            dsp.stopEngine()
          } label: {
            Label("Stop", systemImage: "stop.circle.fill")
              .foregroundStyle(.red)
          }
          .help("Stop Engine")
        case .inactive:
          Button {
            dsp.startEngine()
          } label: {
            Label("Start", systemImage: "play.circle.fill")
              .foregroundStyle(.green)
          }
          .help("Start Engine")
        }
      }

      Text("\(devices.playbackConfig.sampleRate) Hz")
        .font(.system(.body, design: .monospaced))
        .foregroundStyle(.secondary)
        .padding(.trailing, 8)

      VolumeControlView()
    }
  }
}

// MARK: - Sidebar

struct SidebarView: View {
  @Environment(PipelineStore.self) var pipeline
  @Environment(AppState.self) var appState
  @Binding var selection: SidebarItem?
  @Binding var showAutoEqSearch: Bool
  @Binding var showOratorySearch: Bool
  @Binding var showImportConv: Bool
  @Binding var showRoomCorrection: Bool

  var body: some View {
    @Bindable var appState = appState
    List(selection: $selection) {
      Section("Audio") {
        Label("Devices", systemImage: "hifispeaker.2")
          .tag(SidebarItem.devices)

        Label("Dashboard", systemImage: "gauge.open.with.lines.needle.33percent")
          .tag(SidebarItem.dashboard)
      }

      Section("Monitoring") {
        MonitoringSidebarRow(
          icon: "chart.bar", title: "Level Meters", isEnabled: $appState.showLevelMetersInDashboard
        )
        .tag(SidebarItem.levels)
        MonitoringSidebarRow(
          icon: "waveform.path.ecg.rectangle", title: "Spectrum",
          isEnabled: $appState.showSpectrumInDashboard
        )
        .tag(SidebarItem.spectrum)
        MonitoringSidebarRow(
          icon: "circle.grid.3x3.fill", title: "Spectroscope",
          isEnabled: $appState.showSpectrogramInDashboard
        )
        .tag(SidebarItem.spectroscope)
        MonitoringSidebarRow(
          icon: "waveform.path", title: "Vector Scope",
          isEnabled: $appState.showVectorScopeInDashboard
        )
        .tag(SidebarItem.vectorscope)
        MonitoringSidebarRow(
          icon: "gauge.with.needle", title: "Analog VU",
          isEnabled: $appState.showAnalogVUInDashboard
        )
        .tag(SidebarItem.analogVU)
        Label("Console Logs", systemImage: "terminal")
          .tag(SidebarItem.logs)
      }

      Section("Pipeline") {
        ForEach(pipeline.stages) { stage in
          PipelineSidebarRow(stage: stage)
            .tag(SidebarItem.stage(stage.id))
            .contextMenu {
              Button(role: .destructive) {
                deleteStage(stage.id)
              } label: {
                Label("Remove Stage", systemImage: "trash")
              }
            }
        }
        .onMove { pipeline.moveStages(fromOffsets: $0, toOffset: $1) }
        .onDelete { offsets in
          for id in offsets.map({ pipeline.stages[$0].id }) { deleteStage(id) }
        }

        Menu {
          ForEach(StageCategory.allCases) { category in
            Section(category.rawValue) {
              ForEach(StageType.allCases.filter { $0.category == category }) { type in
                Button {
                  selection = .stage(pipeline.addStage(type).id)
                } label: {
                  Label(type.rawValue, systemImage: type.icon)
                }
              }
            }
          }
        } label: {
          Label("Add Stage", systemImage: "plus")
        }
        .menuStyle(.borderlessButton)
        .foregroundStyle(.secondary)
        .font(.caption)
      }

      Section("Convolution") {
        ForEach(pipeline.convPresets) { preset in
          ConvolutionPresetSidebarRow(preset: preset)
            .tag(SidebarItem.convPreset(preset.id))
            .contextMenu {
              Button(role: .destructive) {
                if let idx = pipeline.convPresets.firstIndex(where: { $0.id == preset.id }) {
                  pipeline.deleteConvPreset(at: idx)
                }
              } label: {
                Label("Delete", systemImage: "trash")
              }
            }
        }

        HStack(spacing: 12) {
          Button {
            showImportConv = true
          } label: {
            Label("Import IR File(s)…", systemImage: "square.and.arrow.down")
          }

          Button {
            showRoomCorrection = true
          } label: {
            Label("Room Correction", systemImage: "mic")
          }
        }
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
        .font(.caption)
        .padding(.top, 4)
      }

      Section("EQ Presets") {
        ForEach(pipeline.eqPresets) { preset in
          EQPresetSidebarRow(preset: preset)
            .tag(SidebarItem.eqPreset(preset.id))
            .contextMenu {
              Button(role: .destructive) {
                if let idx = pipeline.eqPresets.firstIndex(where: { $0.id == preset.id }) {
                  pipeline.deleteEQPreset(at: idx)
                }
              } label: {
                Label("Delete", systemImage: "trash")
              }
            }
        }

        HStack(spacing: 12) {
          Button {
            pipeline.addEQPreset()
          } label: {
            Label("Add", systemImage: "plus")
          }

          Button {
            showOratorySearch = true
          } label: {
            Label("Oratory", systemImage: "headphones")
          }

          Button {
            showAutoEqSearch = true
          } label: {
            Label("AutoEQ", systemImage: "magnifyingglass")
          }
        }
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
        .font(.caption)
      }
    }
    .listStyle(.sidebar)
    .navigationSplitViewColumnWidth(min: 220, ideal: 260)
  }

  private func deleteStage(_ id: UUID) {
    if selection == .stage(id) { selection = .dashboard }
    pipeline.deleteStage(id: id)
  }
}

// MARK: - Detail Panel (routes based on sidebar selection)

struct DetailPanel: View {
  let selection: SidebarItem?
  @Environment(AppState.self) var appState
  @Environment(PipelineStore.self) var pipeline

  var body: some View {
    VStack(spacing: 0) {
      CompactLevelMeterBar()
        .padding(.horizontal)
        .padding(.vertical, 8)

      Divider()

      switch selection {
      case .devices:
        DevicePickerView()
      case .dashboard, .none:
        DashboardView()
      case .levels:
        LevelMetersCard()
          .padding()
          .frame(maxHeight: .infinity, alignment: .top)
          .background(Color(nsColor: .controlBackgroundColor))
      case .spectrum:
        SpectrumDetailView()
      case .spectroscope:
        SpectroscopeDetailView()
      case .vectorscope:
        VectorScopeDetailView()
      case .analogVU:
        AnalogVUDetailView()
      case .logs:
        ConsoleLogsView()
          .environment(appState.logManager)
      case .eqPreset(let id):
        if let preset = pipeline.eqPresets.first(where: { $0.id == id }) {
          EQPresetDetailView(preset: preset)
        } else {
          ContentUnavailableView(
            "EQ Preset Deleted", systemImage: "slider.horizontal.3",
            description: Text("Select another preset or create a new one.")
          )
          .frame(maxHeight: .infinity)
        }
      case .convPreset(let id):
        if let preset = pipeline.convPresets.first(where: { $0.id == id }) {
          ConvolutionPresetDetailView(preset: preset)
        } else {
          ContentUnavailableView(
            "Convolution Preset Deleted", systemImage: "waveform.badge.magnifyingglass",
            description: Text("Select another preset or import a new one.")
          )
          .frame(maxHeight: .infinity)
        }

      case .stage(let id):
        StageDetailView(stageID: id)
      }
    }
  }
}

// MARK: - Pipeline Sidebar Rows

struct MonitoringSidebarRow: View {
  let icon: String
  let title: String
  @Binding var isEnabled: Bool

  var body: some View {
    HStack {
      Image(systemName: icon)
        .frame(width: 20)
        .foregroundStyle(isEnabled ? Color.accentColor : Color.secondary)
      Text(title)
        .foregroundStyle(isEnabled ? .primary : .secondary)
      Spacer()
      Toggle("", isOn: $isEnabled)
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.mini)
    }
  }
}

struct EQPresetSidebarRow: View {
  let preset: EQPreset

  var body: some View {
    Label(preset.name, systemImage: "slider.horizontal.3")
  }
}

struct ConvolutionPresetSidebarRow: View {
  let preset: ConvolutionPreset

  var body: some View {
    Label(preset.name, systemImage: "waveform.badge.magnifyingglass")
  }
}

struct PipelineSidebarRow: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp

  var body: some View {
    HStack {
      Image(systemName: stage.type.icon)
        .frame(width: 20)
        .foregroundStyle(stage.isEnabled ? Color.accentColor : Color.secondary)
      Text(stage.name)
        .foregroundStyle(stage.isEnabled ? .primary : .secondary)
      Spacer()
      Toggle("", isOn: $stage.isEnabled)
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.mini)
        .onChange(of: stage.isEnabled) { _, _ in
          dsp.applyConfig()
        }
    }
  }
}
