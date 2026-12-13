// DashboardView - Main dashboard showing pipeline overview and monitoring

import AppKit
import DSPConfig
import Observation
import SwiftUI

/// Horizontal ScrollView that also scrolls with vertical mouse wheel.
struct HorizontalScrollWithVerticalWheel<Content: View>: NSViewRepresentable {
  let content: Content

  init(@ViewBuilder content: () -> Content) {
    self.content = content()
  }

  func makeNSView(context: Context) -> NSScrollView {
    let scrollView = VerticalToHorizontalScrollView()
    let hostingView = NSHostingView(rootView: content)
    hostingView.translatesAutoresizingMaskIntoConstraints = false

    scrollView.documentView = hostingView
    scrollView.hasHorizontalScroller = false
    scrollView.hasVerticalScroller = false
    scrollView.drawsBackground = false

    // Disable all bouncing to prevent tiny up/down "wiggles"
    scrollView.horizontalScrollElasticity = .none
    scrollView.verticalScrollElasticity = .none

    NSLayoutConstraint.activate([
      hostingView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
      hostingView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
      hostingView.heightAnchor.constraint(equalTo: scrollView.contentView.heightAnchor),
    ])

    return scrollView
  }

  func updateNSView(_ nsView: NSScrollView, context: Context) {
    if let hostingView = nsView.documentView as? NSHostingView<Content> {
      hostingView.rootView = content
    }
  }
}

private class VerticalToHorizontalScrollView: NSScrollView {
  override func scrollWheel(with event: NSEvent) {
    if abs(event.deltaX) >= abs(event.deltaY) {
      super.scrollWheel(with: event)
    } else {
      guard let cg = event.cgEvent else {
        super.scrollWheel(with: event)
        return
      }
      cg.setDoubleValueField(
        .scrollWheelEventDeltaAxis2,
        value: cg.getDoubleValueField(.scrollWheelEventDeltaAxis1)
      )
      cg.setDoubleValueField(.scrollWheelEventDeltaAxis1, value: 0)
      if let converted = NSEvent(cgEvent: cg) {
        super.scrollWheel(with: converted)
      } else {
        super.scrollWheel(with: event)
      }
    }
  }
}

struct DashboardView: View {
  @Environment(AppState.self) var appState

  var body: some View {
    ScrollView {
      LazyVStack(spacing: 20) {
        PipelineOverviewCard()
        DSPDetailedSignalGraphCard()
        ChannelRoutingCard()
        if appState.showLevelMetersInDashboard {
          LevelMetersCard()
        }
        if appState.showAnalogVUInDashboard {
          AnalogVUCard()
        }
        if appState.showSpectrumInDashboard {
          SpectrumCard()
        }
        if appState.showSpectrogramInDashboard {
          SpectrogramCard()
        }
        if appState.showVectorScopeInDashboard {
          VectorScopeView()
            .frame(height: 700)
        }
      }
      .padding()
    }
    .background(Color(nsColor: .controlBackgroundColor))
  }
}

struct LevelMetersCard: View {
  @Environment(LevelState.self) var levels
  var body: some View {
    let captureCount = levels.captureChannelCount
    let playbackCount = levels.playbackChannelCount

    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .firstTextBaseline) {
        Text("Levels").font(.headline)
        Spacer()
        Text("RMS / Peak").font(.caption).foregroundStyle(.tertiary)
      }
      HStack(spacing: 24) {
        VStack(alignment: .leading, spacing: 8) {
          Text("Capture").font(.subheadline).foregroundStyle(.secondary)
          ForEach(0..<captureCount, id: \.self) { ch in
            DualLevelMeterView(
              isPlayback: false,
              channelIndex: ch,
              label: channelLabel(for: ch, totalCount: captureCount)
            )
          }
        }
        VStack(alignment: .leading, spacing: 8) {
          Text("Playback").font(.subheadline).foregroundStyle(.secondary)
          ForEach(0..<playbackCount, id: \.self) { ch in
            DualLevelMeterView(
              isPlayback: true,
              channelIndex: ch,
              label: channelLabel(for: ch, totalCount: playbackCount)
            )
          }
        }
      }
    }
    .padding()
    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    .onAppear { levels.visibilityCount += 1 }
    .onDisappear { levels.visibilityCount -= 1 }
  }

  private func channelLabel(for index: Int, totalCount: Int) -> String {
    "\(index + 1)"
  }
}

struct SpectrumCard: View {
  @Environment(SpectrumEngine.self) var spectrum

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Spectrum").font(.headline)
      SpectrumView(bands: spectrum.bands, frequencies: spectrum.frequencies).frame(height: 160)
    }
    .padding()
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    .onAppear { spectrum.visibilityCount += 1 }
    .onDisappear { spectrum.visibilityCount -= 1 }
  }
}

struct SpectrogramCard: View {
  @Environment(SpectrogramEngine.self) var spectroscope

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Spectroscope").font(.headline)
      SpectrogramView()
        .frame(height: 480)
        .cornerRadius(8)
    }
    .padding()
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    .onAppear { spectroscope.visibilityCount += 1 }
    .onDisappear { spectroscope.visibilityCount -= 1 }
  }
}

/// Per-channel view of the signal chain, collapsed by default.
struct ChannelRoutingCard: View {
  @AppStorage("show_channel_routing") private var isExpanded = false

  var body: some View {
    DisclosureGroup(isExpanded: $isExpanded) {
      PipelineChannelRoutingCanvas()
        .padding(.top, 8)
    } label: {
      Label("Channel Routing", systemImage: "point.3.connected.trianglepath.dotted")
        .font(.headline)
    }
    .padding()
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
  }
}
