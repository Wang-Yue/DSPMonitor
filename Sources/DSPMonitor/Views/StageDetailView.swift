// StageDetailView - Configuration UI for each pipeline stage

import DSPConfig
import Observation
import SwiftUI

struct StageDetailView: View {
  let stageID: UUID
  @Environment(PipelineStore.self) var pipeline

  var body: some View {
    if let stage = pipeline.stage(id: stageID) {
      StageDetailContent(stage: stage)
    } else {
      Text("Stage not found")
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
    }
  }
}

private struct StageDetailContent: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp
  @Environment(PipelineStore.self) var pipeline

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        HStack {
          Image(systemName: stage.type.icon)
            .font(.title2)
            .foregroundStyle(stage.isEnabled ? Color.accentColor : .secondary)
          TextField("Stage Name", text: $stage.name)
            .font(.title2.bold())
            .textFieldStyle(.plain)
            .frame(maxWidth: 300)
            .onSubmit { pipeline.savePipelineStages() }
          Spacer()
          Toggle("Enabled", isOn: $stage.isEnabled)
            .onChange(of: stage.isEnabled) { _, _ in dsp.applyConfig() }
        }

        Divider()

        ChannelCountWarning()

        if stage.type != .mixer {
          StageChannelSelector(stage: stage)
        }

        Group {
          switch stage.type {
          case .balance: BalanceOptions(stage: stage)
          case .width: WidthOptions(stage: stage)
          case .msProc: MSProcDescription()
          case .phaseInvert: PhaseInvertDescription()
          case .crossfeed: CrossfeedOptions(stage: stage)
          case .splitWidth: SplitWidthOptions(stage: stage)
          case .eq: EQOptions(stage: stage)
          case .loudness: LoudnessOptions(stage: stage)
          case .emphasis: EmphasisOptions(stage: stage)
          case .dcProtection: DCProtectionDescription()
          case .gain: GainOptions(stage: stage)
          case .volume: VolumeOptions(stage: stage)
          case .delay: DelayOptions(stage: stage)
          case .biquadCombo: BiquadComboOptions(stage: stage)
          case .graphicEQ: GraphicEQOptions(stage: stage)
          case .convolution: ConvolutionOptions(stage: stage)
          case .mixer: MatrixMixerOptions(stage: stage)
          }
        }
        .disabled(!stage.isEnabled)
        .opacity(stage.isEnabled ? 1.0 : 0.5)

        Spacer()
      }
      .padding()
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .background(Color(nsColor: .controlBackgroundColor))
  }
}

// MARK: - Channel count warning

/// Shown when the stages leave a channel count other than the device's.
struct ChannelCountWarning: View {
  @Environment(AudioDeviceManager.self) var devices
  @Environment(PipelineStore.self) var pipeline

  var body: some View {
    let deviceChannels = devices.playbackConfig.channels
    let outChannels = pipeline.outputChannelCount(captureChannels: deviceChannels)
    if outChannels != deviceChannels {
      Label(
        "The pipeline ends with \(outChannels) channels but the device has \(deviceChannels). "
          + (outChannels < deviceChannels
            ? "The extra device channels are silent."
            : "Channels beyond \(deviceChannels) are dropped."),
        systemImage: "exclamationmark.triangle.fill"
      )
      .font(.callout)
      .foregroundStyle(.orange)
    }
  }
}

// MARK: - Channel Selector

struct StageChannelSelector: View {
  @Bindable var stage: PipelineStage
  @Environment(AudioDeviceManager.self) var devices
  @Environment(DSPEngineController.self) var dsp
  @Environment(PipelineStore.self) var pipeline

  var body: some View {
    let index = pipeline.stages.firstIndex(where: { $0.id == stage.id }) ?? 0
    let incomingChannels = pipeline.channelCount(
      beforeStageAtIndex: index, captureChannels: devices.playbackConfig.channels)

    GroupBox("Target Channels") {
      VStack(alignment: .leading, spacing: 10) {
        if stage.type.isStereoPair {
          // Stereo channel pair picker
          HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
              Text("Left Input").font(.caption).foregroundStyle(.secondary)
              Picker("", selection: $stage.leftChannel) {
                ForEach(0..<incomingChannels, id: \.self) { ch in
                  Text("Channel \(ch + 1)").tag(ch)
                }
              }
              .frame(width: 140)
            }

            VStack(alignment: .leading, spacing: 4) {
              Text("Right Input").font(.caption).foregroundStyle(.secondary)
              Picker("", selection: $stage.rightChannel) {
                ForEach(0..<incomingChannels, id: \.self) { ch in
                  Text("Channel \(ch + 1)").tag(ch)
                }
              }
              .frame(width: 140)
            }
            Spacer()
          }
          .onChange(of: stage.leftChannel) { _, _ in dsp.applyConfig() }
          .onChange(of: stage.rightChannel) { _, _ in dsp.applyConfig() }

          if stage.leftChannel == stage.rightChannel {
            Text("Pick two different channels; the stage is bypassed until then.")
              .font(.caption)
              .foregroundStyle(.orange)
          }
          Text(
            "The stage processes the selected left and right channels. Other channels pass through unchanged."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(.top, 4)
        } else {
          // Multi-channel pill buttons
          if incomingChannels > 0 {
            ScrollView(.horizontal, showsIndicators: false) {
              HStack(spacing: 6) {
                ForEach(0..<incomingChannels, id: \.self) { ch in
                  let isSelected = stage.channels.contains(ch)
                  Button(action: {
                    if isSelected {
                      if stage.channels.count > 1 {
                        stage.channels.remove(ch)
                      }
                    } else {
                      stage.channels.insert(ch)
                    }
                    dsp.applyConfig()
                  }) {
                    Text("\(ch + 1)")
                      .font(.caption.bold())
                      .frame(minWidth: ch + 1 >= 10 ? 28 : 22)
                      .padding(.horizontal, 6)
                      .padding(.vertical, 4)
                      .background(isSelected ? Color.accentColor : Color.secondary.opacity(0.1))
                      .foregroundStyle(isSelected ? Color.white : Color.primary)
                      .cornerRadius(4)
                  }
                  .buttonStyle(.plain)
                }
              }
            }
          } else {
            Text("No audio channels available.")
              .foregroundStyle(.secondary)
          }
        }
      }
      .padding(.vertical, 4)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .onAppear {
      sanitizeStereoChannels(incomingChannels: incomingChannels)
    }
    .onChange(of: incomingChannels) { _, newCount in
      sanitizeStereoChannels(incomingChannels: newCount)
    }
  }

  private func sanitizeStereoChannels(incomingChannels: Int) {
    guard incomingChannels > 0 else { return }
    if stage.leftChannel >= incomingChannels {
      stage.leftChannel = 0
    }
    if stage.rightChannel >= incomingChannels {
      stage.rightChannel = min(1, incomingChannels - 1)
    }
  }
}

// MARK: - Balance

struct BalanceOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp

  var body: some View {
    GroupBox("Balance") {
      VStack(spacing: 12) {
        HStack {
          Text("L")
            .font(.system(.body, design: .monospaced).bold())
            .foregroundStyle(.secondary)
          Slider(value: $stage.balancePosition, in: -1.0...1.0, step: 0.01)
            .onChange(of: stage.balancePosition) { _, _ in dsp.applyConfig() }
          Text("R")
            .font(.system(.body, design: .monospaced).bold())
            .foregroundStyle(.secondary)
        }

        HStack {
          Text("Left: \(stage.balanceLeftPercent)%")
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
          Button("Center") {
            stage.balancePosition = 0.0
            dsp.applyConfig()
          }
          .controlSize(.small)
          Text("Right: \(stage.balanceRightPercent)%")
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
      }
      .padding(.vertical, 4)
    }
  }
}

// MARK: - Width

struct WidthOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp

  var body: some View {
    GroupBox("Stereo Width") {
      VStack(spacing: 12) {
        HStack {
          Text("Swapped")
            .font(.caption)
            .foregroundStyle(.secondary)
          Slider(value: $stage.widthAmount, in: -1.0...2.0, step: 0.01)
            .onChange(of: stage.widthAmount) { _, _ in dsp.applyConfig() }
          Text("Wide")
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        HStack {
          Text("\(stage.widthPercent)%")
            .font(.system(.title3, design: .monospaced).bold())
          Spacer()
          HStack(spacing: 12) {
            Button("-100%") {
              stage.widthAmount = -1.0
              dsp.applyConfig()
            }
            .controlSize(.small)
            Button("Mono") {
              stage.widthAmount = 0.0
              dsp.applyConfig()
            }
            .controlSize(.small)
            Button("100%") {
              stage.widthAmount = 1.0
              dsp.applyConfig()
            }
            .controlSize(.small)
          }
        }

        Text(stage.widthDescription)
          .font(.caption)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(.vertical, 4)
    }
  }
}

// MARK: - M/S Proc

struct MSProcDescription: View {
  var body: some View {
    GroupBox("Mid/Side Processing") {
      Text("Encodes stereo to Mid (L+R) and Side (L-R) signals at -6.02 dB")
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }
  }
}

// MARK: - Phase Invert

struct PhaseInvertDescription: View {
  var body: some View {
    GroupBox("Phase Inversion") {
      Text("Inverts the polarity of the selected channels")
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }
  }
}

// MARK: - Crossfeed

struct CrossfeedOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      GroupBox("Preset") {
        VStack(alignment: .leading, spacing: 10) {
          HStack(spacing: 16) {
            Text("Level")
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .fixedSize()

            Picker("", selection: $stage.crossfeedLevel) {
              Text("L1").tag(CrossfeedLevel.l1)
              Text("L2").tag(CrossfeedLevel.l2)
              Text("L3").tag(CrossfeedLevel.l3)
              Text("L4").tag(CrossfeedLevel.l4)
              Text("L5").tag(CrossfeedLevel.l5)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(stage.cxCustomEnabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minWidth: 400)
            .onChange(of: stage.crossfeedLevel) { _, _ in dsp.applyConfig() }

            Spacer()
          }

          if let preset = PipelineStage.crossfeedPresets[stage.crossfeedLevel] {
            Text(
              "Fc = \(preset.fc.fixed(0)) Hz, Level = \(preset.db.fixed(1)) dB — \(stage.crossfeedLevel.description)"
            )
            .font(.caption)
            .foregroundStyle(.tertiary)
          }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .opacity(stage.cxCustomEnabled ? 0.5 : 1.0)

      GroupBox {
        VStack(alignment: .leading, spacing: 12) {
          Toggle("Custom Parameters", isOn: $stage.cxCustomEnabled)
            .onChange(of: stage.cxCustomEnabled) { _, enabled in
              if enabled {
                if let preset = PipelineStage.crossfeedPresets[stage.crossfeedLevel] {
                  stage.cxFc = preset.fc
                  stage.cxDb = preset.db
                }
              }
              dsp.applyConfig()
            }

          if stage.cxCustomEnabled {
            VStack(spacing: 12) {
              HStack(spacing: 16) {
                Text("Fc (Hz)")
                  .font(.subheadline)
                  .foregroundStyle(.secondary)
                  .fixedSize()
                Slider(value: $stage.cxFc, in: 300...1200, step: 10)
                  .frame(maxWidth: .infinity)
                  .frame(minWidth: 300)
                  .onChange(of: stage.cxFc) { _, _ in dsp.applyConfig() }
                Text("\(stage.cxFc.fixed(0))")
                  .font(.system(.body, design: .monospaced))
                  .fixedSize()
                Spacer()
              }
              HStack(spacing: 16) {
                Text("Level (dB)")
                  .font(.subheadline)
                  .foregroundStyle(.secondary)
                  .fixedSize()
                Slider(value: $stage.cxDb, in: 1...20, step: 0.5)
                  .frame(maxWidth: .infinity)
                  .frame(minWidth: 300)
                  .onChange(of: stage.cxDb) { _, _ in dsp.applyConfig() }
                Text("\(stage.cxDb.fixed(1))")
                  .font(.system(.body, design: .monospaced))
                  .fixedSize()
                Spacer()
              }
            }
            .transition(.opacity)
          }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
      }

      let cx = stage.activeCrossfeedParams
      GroupBox("Computed Filter Parameters") {
        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
          GridRow {
            Text("Lowshelf").foregroundStyle(.secondary).bold()
            Text("\("\(cx.hiFreq.fixed(1)) Hz")").font(
              .system(.body, design: .monospaced))
            Text("\("\(cx.hiGain.fixed(2)) dB")").font(
              .system(.body, design: .monospaced))
            Text("Q 0.5").font(.system(.body, design: .monospaced)).foregroundStyle(.tertiary)
          }
          GridRow {
            Text("Lowpass").foregroundStyle(.secondary).bold()
            Text("\("\(cx.loFreq.fixed(0)) Hz")").font(
              .system(.body, design: .monospaced))
            Text("1st order").font(.caption).foregroundStyle(.tertiary)
            Text("")
          }
          GridRow {
            Text("Cross gain").foregroundStyle(.secondary).bold()
            Text("\("\(cx.loGain.fixed(2)) dB")").font(
              .system(.body, design: .monospaced))
            Text("")
            Text("")
          }
        }
        .font(.subheadline)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }
}

// MARK: - EQ

struct EQOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp
  @Environment(PipelineStore.self) var pipeline
  @Environment(AudioDeviceManager.self) var devices

  var body: some View {
    GroupBox("EQ Preset") {
      VStack(alignment: .leading, spacing: 12) {
        if pipeline.eqPresets.isEmpty {
          Text("No EQ presets yet. Create one under EQ Presets.")
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
          HStack(spacing: 16) {
            Text("Preset")
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .fixedSize()
            EQPresetPicker(selectedID: $stage.eqPresetID, presets: pipeline.eqPresets)
              .frame(maxWidth: 400)
              .onChange(of: stage.eqPresetID) { _, _ in dsp.applyConfig() }
            Spacer()
          }
          if let preset = pipeline.eqPresets.first(where: { $0.id == stage.eqPresetID }) {
            EQSummaryCard(preset: preset, sampleRate: devices.playbackConfig.sampleRate)
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.vertical, 4)
    }
  }
}

struct EQSummaryCard: View {
  let preset: EQPreset
  let sampleRate: Int

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Preamp Gain").foregroundStyle(.secondary)
        Spacer()
        Text("\("\(preset.preampGain.fixed(1, sign: true)) dB")").font(
          .system(.body, design: .monospaced))
      }
      EQFrequencyResponseView(
        preset: preset, selectedBandID: .constant(nil), sampleRate: sampleRate
      )
      .frame(height: 150)
      .padding(.horizontal, 16)
      .allowsHitTesting(false)
    }
    .frame(maxWidth: .infinity)
  }
}

struct EQPresetPicker: View {
  @Binding var selectedID: UUID?
  let presets: [EQPreset]
  var body: some View {
    Picker("", selection: $selectedID) {
      Text("None").tag(nil as UUID?)
      ForEach(presets) { preset in Text(preset.name).tag(preset.id as UUID?) }
    }
    .labelsHidden()
  }
}

// MARK: - Loudness

struct LoudnessOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp

  var body: some View {
    GroupBox("Loudness Compensation") {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 16) {
          Text("Reference Level")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()
          Slider(value: $stage.loudnessReference, in: -50...20, step: 1)
            .frame(maxWidth: .infinity)
            .frame(minWidth: 200)
            .onChange(of: stage.loudnessReference) { _, _ in dsp.applyConfig() }
          Text("\("\(stage.loudnessReference.fixed(0)) dB")").font(
            .system(.body, design: .monospaced)
          ).fixedSize()
          Spacer()
        }
        HStack(spacing: 16) {
          Text("Low Boost")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()
          Slider(value: $stage.loudnessLowBoost, in: 0...15, step: 0.5)
            .frame(maxWidth: .infinity)
            .frame(minWidth: 200)
            .onChange(of: stage.loudnessLowBoost) { _, _ in dsp.applyConfig() }
          Text("\("\(stage.loudnessLowBoost.fixed(1)) dB")").font(
            .system(.body, design: .monospaced)
          ).fixedSize()
          Spacer()
        }
        HStack(spacing: 16) {
          Text("High Boost")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()
          Slider(value: $stage.loudnessHighBoost, in: 0...15, step: 0.5)
            .frame(maxWidth: .infinity)
            .frame(minWidth: 200)
            .onChange(of: stage.loudnessHighBoost) { _, _ in dsp.applyConfig() }
          Text("\("\(stage.loudnessHighBoost.fixed(1)) dB")").font(
            .system(.body, design: .monospaced)
          ).fixedSize()
          Spacer()
        }
        HStack(spacing: 16) {
          Text("Follows Fader")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()
          FaderPicker(selection: $stage.loudnessFader, faders: Fader.allCases)
            .onChange(of: stage.loudnessFader) { _, _ in dsp.applyConfig() }
          Spacer()
        }
        Toggle("Attenuate mids instead of boosting the ends", isOn: $stage.loudnessAttenuateMid)
          .onChange(of: stage.loudnessAttenuateMid) { _, _ in dsp.applyConfig() }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.vertical, 4)
    }
  }
}

// MARK: - Emphasis

struct EmphasisOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp

  var body: some View {
    GroupBox("Emphasis") {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 16) {
          Text("Mode")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()

          Picker("", selection: $stage.emphasisMode) {
            Text("De-Emphasis").tag(EmphasisMode.deEmphasis)
            Text("Pre-Emphasis").tag(EmphasisMode.preEmphasis)
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .frame(maxWidth: .infinity, alignment: .leading)
          .frame(minWidth: 300)
          .onChange(of: stage.emphasisMode) { _, _ in dsp.applyConfig() }

          Spacer()
        }

        Text(stage.emphasisMode.description)
          .font(.caption)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(.vertical, 4)
    }
  }
}

// MARK: - DC Protection

struct DCProtectionDescription: View {
  var body: some View {
    GroupBox("DC Protection") {
      Text("First-order highpass at 7 Hz — removes DC offset and subsonic content")
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }
  }
}

// MARK: - Gain

struct GainOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp

  var body: some View {
    GroupBox("Gain / Mute Settings") {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 16) {
          Text("Gain")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()

          Slider(value: $stage.gainValue, in: -60...20, step: 0.1)
            .onChange(of: stage.gainValue) { _, _ in dsp.applyConfig() }

          Text("\(stage.gainValue.fixed(1, sign: true)) dB")
            .font(.system(.body, design: .monospaced))
            .fixedSize()

          Button("Reset") {
            stage.gainValue = 0.0
            dsp.applyConfig()
          }
          .controlSize(.small)
        }

        Divider()

        HStack(spacing: 24) {
          Toggle("Invert Polarity", isOn: $stage.gainInverted)
            .onChange(of: stage.gainInverted) { _, _ in dsp.applyConfig() }

          Toggle("Mute", isOn: $stage.gainMuted)
            .onChange(of: stage.gainMuted) { _, _ in dsp.applyConfig() }
        }
      }
      .padding(.vertical, 4)
    }
  }
}

// MARK: - Volume

struct VolumeOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp

  var body: some View {
    GroupBox("Volume Control") {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 16) {
          Text("Fader")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()
          FaderPicker(selection: $stage.volumeFader, faders: Fader.auxFaders)
            .onChange(of: stage.volumeFader) { _, _ in dsp.applyConfig() }
          Spacer()
        }

        FaderControlView(fader: stage.volumeFader)

        Divider()

        HStack(spacing: 16) {
          Text("Ramp Time")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()
          Slider(value: $stage.volumeRampTime, in: 0...2000, step: 50)
            .frame(maxWidth: .infinity)
            .frame(minWidth: 200)
            .onChange(of: stage.volumeRampTime) { _, _ in dsp.applyConfig() }
          Text("\(Int(stage.volumeRampTime)) ms")
            .font(.system(.body, design: .monospaced))
            .fixedSize()
          Spacer()
        }

        HStack(spacing: 16) {
          Text("Limit")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()
          Slider(value: $stage.volumeLimit, in: -50...20, step: 0.5)
            .frame(maxWidth: .infinity)
            .frame(minWidth: 200)
            .onChange(of: stage.volumeLimit) { _, _ in dsp.applyConfig() }
          Text("\(stage.volumeLimit.fixed(1, sign: true)) dB")
            .font(.system(.body, design: .monospaced))
            .fixedSize()
          Spacer()
        }

        Text(
          "Applies the chosen aux fader to this stage's channels. Volume and mute changes ramp over the ramp time; the fader never goes above the limit."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.vertical, 4)
    }
  }
}

// MARK: - Matrix Mixer

struct MatrixMixerOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(AudioDeviceManager.self) var devices
  @Environment(DSPEngineController.self) var dsp
  @Environment(PipelineStore.self) var pipeline

  var body: some View {
    let index = pipeline.stages.firstIndex(where: { $0.id == stage.id }) ?? 0
    let incomingChannels = pipeline.channelCount(
      beforeStageAtIndex: index, captureChannels: devices.playbackConfig.channels)

    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 24) {
        VStack(alignment: .leading, spacing: 4) {
          Text("Input Channels").font(.caption).foregroundStyle(.secondary)
          HStack {
            Text("\(incomingChannels) Channels")
              .font(.callout)
              .foregroundStyle(.secondary)
            Spacer()
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 5)
          .frame(width: 160, alignment: .leading)
          .background(Color.secondary.opacity(0.12))
          .clipShape(RoundedRectangle(cornerRadius: 6))
        }

        VStack(alignment: .leading, spacing: 4) {
          Text("Output Channels").font(.caption).foregroundStyle(.secondary)
          Picker("", selection: $stage.mixerChannelsOut) {
            ForEach(1...16, id: \.self) { ch in
              Text("\(ch) Channels").tag(ch)
            }
          }
          .frame(width: 140)
          .labelsHidden()
          .onChange(of: stage.mixerChannelsOut) { _, _ in dsp.applyConfig() }
        }

        Spacer()
      }

      GroupBox("Matrix Mixer Mapping") {
        ScrollView([.horizontal, .vertical]) {
          VStack(alignment: .leading, spacing: 10) {
            // Headers: Inputs
            HStack(spacing: 0) {
              Text("Out \\ In")
                .font(.caption.bold())
                .frame(width: 80, alignment: .leading)

              ForEach(0..<incomingChannels, id: \.self) { inCh in
                Text("Ch \(inCh + 1)")
                  .font(.caption.bold())
                  .frame(width: 90, alignment: .center)
              }
            }

            Divider()

            // Rows: Outputs
            ForEach(0..<stage.mixerChannelsOut, id: \.self) { outCh in
              HStack(spacing: 0) {
                Text("Ch \(outCh + 1)")
                  .font(.body.bold())
                  .frame(width: 80, alignment: .leading)

                ForEach(0..<incomingChannels, id: \.self) { inCh in
                  MatrixCell(stage: stage, dest: outCh, src: inCh)
                    .frame(width: 90)
                }
              }
              Divider()
            }
          }
          .padding(4)
        }

        Button("Reset to 1:1 Passthrough") {
          stage.mixerMappings = (0..<stage.mixerChannelsOut).map { i in
            i < incomingChannels
              ? MixerMapping(dest: i, sources: [MixerSource(channel: i, gain: 0.0)])
              : MixerMapping(dest: i, sources: [])
          }
          dsp.applyConfig()
        }
        .controlSize(.small)
        .padding(.top, 8)
      }
    }
  }
}

struct MatrixCell: View {
  @Bindable var stage: PipelineStage
  let dest: Int
  let src: Int
  @Environment(DSPEngineController.self) var dsp

  var body: some View {
    let mappingIndex = stage.mixerMappings.firstIndex(where: { $0.dest == dest })
    let sourceIndex: Int? = {
      guard let mappingIndex else { return nil }
      return stage.mixerMappings[mappingIndex].sources.firstIndex(where: { $0.channel == src })
    }()

    let isConnected = sourceIndex != nil

    VStack(spacing: 0) {
      if isConnected, let mappingIndex, let sourceIndex {
        // Connected state: Checkbox at the top, inputs below
        Image(systemName: "checkmark.square.fill")
          .font(.system(size: 12))
          .foregroundStyle(Color.accentColor)
          .frame(width: 90, height: 24)
          .contentShape(Rectangle())
          .highPriorityGesture(
            TapGesture().onEnded {
              updateConnection(connected: false)
            }
          )

        let source = stage.mixerMappings[mappingIndex].sources[sourceIndex]

        VStack(spacing: 3) {
          TextField(
            "",
            value: $stage[mixerSourceGain: mappingIndex, sourceIndex],
            format: .number
          )
          .onSubmit { dsp.applyConfig() }
          .textFieldStyle(.roundedBorder)
          .font(.system(size: 10, design: .monospaced))
          .multilineTextAlignment(.center)
          .frame(width: 60)

          HStack(spacing: 8) {
            Button(action: {
              var mappings = stage.mixerMappings
              let inv = mappings[mappingIndex].sources[sourceIndex].inverted ?? false
              mappings[mappingIndex].sources[sourceIndex].inverted = !inv
              stage.mixerMappings = mappings
              dsp.applyConfig()
            }) {
              Text("Ø")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle((source.inverted ?? false) ? Color.orange : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("Invert Phase")

            Button(action: {
              var mappings = stage.mixerMappings
              let muted = mappings[mappingIndex].sources[sourceIndex].mute ?? false
              mappings[mappingIndex].sources[sourceIndex].mute = !muted
              stage.mixerMappings = mappings
              dsp.applyConfig()
            }) {
              Image(systemName: (source.mute ?? false) ? "speaker.slash.fill" : "speaker.fill")
                .font(.system(size: 8))
                .foregroundStyle((source.mute ?? false) ? Color.red : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("Mute Source")

            Button(action: {
              var mappings = stage.mixerMappings
              let current = mappings[mappingIndex].sources[sourceIndex].scale ?? .dB
              mappings[mappingIndex].sources[sourceIndex].scale = (current == .dB) ? .linear : .dB
              stage.mixerMappings = mappings
              dsp.applyConfig()
            }) {
              Text((source.scale ?? .dB) == .dB ? "dB" : "lin")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(
                  (source.scale ?? .dB) == .linear ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("Toggle Gain Scale (dB / Linear)")
          }
        }
        .frame(height: 56)
      } else {
        // Unconnected state: Checkbox fills the entire cell
        VStack {
          Spacer()
          Image(systemName: "square")
            .font(.system(size: 12))
            .foregroundStyle(Color.secondary)
          Spacer()
        }
        .frame(width: 90, height: 80)
        .contentShape(Rectangle())
        .highPriorityGesture(
          TapGesture().onEnded {
            updateConnection(connected: true)
          }
        )
      }
    }
    .frame(width: 90, height: 80)
    .background(isConnected ? Color.accentColor.opacity(0.05) : Color.clear)
  }

  private func updateConnection(connected: Bool) {
    var mappings = stage.mixerMappings

    if !mappings.contains(where: { $0.dest == dest }) {
      mappings.append(MixerMapping(dest: dest, sources: []))
    }

    guard let mappingIndex = mappings.firstIndex(where: { $0.dest == dest }) else { return }

    if connected {
      if !mappings[mappingIndex].sources.contains(where: { $0.channel == src }) {
        mappings[mappingIndex].sources.append(MixerSource(channel: src, gain: 0.0))
      }
    } else {
      mappings[mappingIndex].sources.removeAll { $0.channel == src }
    }

    stage.mixerMappings = mappings
    dsp.applyConfig()
  }
}

// MARK: - Split Width

struct SplitWidthOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp

  var body: some View {
    VStack(spacing: 20) {
      GroupBox("Crossover Frequency") {
        VStack(alignment: .leading, spacing: 12) {
          HStack {
            Text("Crossover")
              .font(.caption)
              .foregroundStyle(.secondary)
            Slider(value: $stage.splitWidthCrossover, in: 40...1000, step: 5)
              .onChange(of: stage.splitWidthCrossover) { _, _ in dsp.applyConfig() }
            Text("\(Int(stage.splitWidthCrossover)) Hz")
              .font(.system(.body, design: .monospaced).bold())
              .frame(width: 70, alignment: .trailing)
          }

          Text(
            "A fourth-order crossover splits the pair here. Frequencies below pass through unchanged; frequencies above get the width below."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
      }

      GroupBox("High Band Stereo Width") {
        VStack(spacing: 12) {
          HStack {
            Text("Mono")
              .font(.caption)
              .foregroundStyle(.secondary)
            Slider(value: $stage.splitWidthAmount, in: 0.0...2.0, step: 0.05)
              .onChange(of: stage.splitWidthAmount) { _, _ in dsp.applyConfig() }
            Text("Wide")
              .font(.caption)
              .foregroundStyle(.secondary)
          }

          HStack {
            Text("\(Int(stage.splitWidthAmount * 100))%")
              .font(.system(.title3, design: .monospaced).bold())
            Spacer()
            HStack(spacing: 12) {
              Button("Mono") {
                stage.splitWidthAmount = 0.0
                dsp.applyConfig()
              }
              .controlSize(.small)
              Button("100% (Normal)") {
                stage.splitWidthAmount = 1.0
                dsp.applyConfig()
              }
              .controlSize(.small)
              Button("150% (Wide)") {
                stage.splitWidthAmount = 1.5
                dsp.applyConfig()
              }
              .controlSize(.small)
            }
          }

          Text(
            "Adjusts the stereo width of frequencies above the crossover point. 0% is full mono, 100% is normal stereo, and 150%+ is enhanced width."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
      }
    }
  }
}
