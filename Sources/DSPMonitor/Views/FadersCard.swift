// FadersCard - The main and aux volume faders

import DSPLib
import SwiftUI

extension Fader {
  var displayName: String {
    switch self {
    case .main: "Main"
    case .aux1: "Aux 1"
    case .aux2: "Aux 2"
    case .aux3: "Aux 3"
    case .aux4: "Aux 4"
    }
  }

  /// Faders a Volume stage can follow.
  static let auxFaders: [Fader] = [.aux1, .aux2, .aux3, .aux4]
}

/// Every fader, on the dashboard.
struct FadersCard: View {
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Volume Faders").font(.headline)
      VStack(spacing: 12) {
        ForEach(Fader.allCases, id: \.self) { fader in
          FaderControlView(fader: fader)
        }
      }
      Text("Main is the master volume. Aux faders act wherever a Volume stage uses them.")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .padding()
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
  }
}

/// Mute button, slider and readout for one fader.
struct FaderControlView: View {
  let fader: Fader
  @Environment(DSPEngineController.self) var dsp
  @Environment(AudioSettings.self) var settings

  /// The main fader while it shows the system volume.
  private var followsSystem: Bool { fader == .main && settings.mainFollowsSystem }

  var body: some View {
    @Bindable var bindableSettings = settings
    HStack(spacing: 12) {
      Text(fader.displayName)
        .frame(width: 80, alignment: .leading)
        .font(.subheadline)

      Button {
        dsp.toggleFaderMute(fader: fader)
      } label: {
        Image(
          systemName: settings.isMuted(for: fader) ? "speaker.slash.fill" : "speaker.wave.2.fill"
        )
        .foregroundStyle(settings.isMuted(for: fader) ? .red : .primary)
        .frame(width: 20)
      }
      .buttonStyle(.plain)
      .disabled(followsSystem)

      Slider(value: $bindableSettings[faderVolume: fader], in: -60...20)
        .onChange(of: settings.volume(for: fader)) { _, newVol in
          guard !followsSystem else { return }
          let rounded = (newVol * 2.0).rounded() / 2.0
          dsp.setFaderVolume(fader: fader, db: rounded)
        }
        .disabled(followsSystem)
        .help(followsSystem ? "Follows the system volume" : "")

      Text("\(settings.volume(for: fader).fixed(1, sign: true)) dB")
        .font(.system(.body, design: .monospaced))
        .foregroundStyle(settings.volume(for: fader) > 0 ? .red : .primary)
        .frame(width: 70, alignment: .trailing)
    }
  }
}

/// Picks one of `faders`.
struct FaderPicker: View {
  @Binding var selection: Fader
  let faders: [Fader]

  var body: some View {
    Picker("", selection: $selection) {
      ForEach(faders, id: \.self) { Text($0.displayName).tag($0) }
    }
    .frame(width: 150)
    .labelsHidden()
  }
}
