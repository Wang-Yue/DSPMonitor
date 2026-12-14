// ConvolutionOptions - Stage editor for a convolution (FIR) preset

import Foundation
import SwiftUI

struct ConvolutionOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp
  @Environment(PipelineStore.self) var pipeline
  @Environment(AudioDeviceManager.self) var devices

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      if pipeline.convPresets.isEmpty {
        Text("No convolution presets yet. Use Import IR File(s)… or Room Correction → Generate FIR in the sidebar to create one.")
          .font(.callout)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 4)
      } else {
        GroupBox("Convolution Preset") {
          VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
              Text("Preset")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize()
              ConvPresetPicker(
                selectedID: $stage.convPresetID, presets: pipeline.convPresets
              )
              .frame(maxWidth: 400)
              .onChange(of: stage.convPresetID) { _, _ in dsp.applyConfig() }
              Spacer()
            }

            if let preset = pipeline.convPresets.first(where: { $0.id == stage.convPresetID }) {
              ConvolutionSummaryCard(preset: preset, sampleRate: liveRate)
            }
          }
          .padding(.vertical, 4)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
  }

  private var liveRate: Int { devices.playbackConfig.sampleRate }
}

struct ConvolutionSummaryCard: View {
  let preset: ConvolutionPreset
  let sampleRate: Int

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 12) {
        metaCell("Kind", preset.kindLabel)
        metaCell("Taps", "\(preset.taps)")
        metaCell("Rate", rateLabel)
        let ms = preset.latencyMilliseconds(atSampleRate: effectiveRate)
        metaCell("Latency", ms > 0 ? "\(ms.fixed(1)) ms" : "≈ 0 ms")
        Spacer()
      }
      .font(.caption)

      if let path = preset.irPath(forSampleRate: sampleRate) {
        ConvolutionIRPlot(irPath: path)
          .frame(height: 110)
          .allowsHitTesting(false)
      } else {
        Text("No IR available for \(sampleRate) Hz.")
          .font(.callout)
          .foregroundStyle(.secondary)
          .padding(.vertical, 8)
      }
    }
    .padding(.vertical, 4)
    .padding(.horizontal, 4)
  }

  private var rateLabel: String {
    let liveRate = sampleRate
    if preset.irPaths[liveRate] != nil {
      return "\(liveRate) Hz"
    }
    let chosen = effectiveRate
    return "\(chosen) Hz · fallback (live = \(liveRate))"
  }

  private var effectiveRate: Int {
    let liveRate = sampleRate
    if preset.irPaths[liveRate] != nil { return liveRate }
    let available = preset.availableSampleRates
    guard !available.isEmpty else { return liveRate }
    let target = log(Double(liveRate))
    return available.min(by: {
      abs(log(Double($0)) - target) < abs(log(Double($1)) - target)
    }) ?? liveRate
  }

  private func metaCell(_ label: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(label).foregroundStyle(.secondary)
      Text(value).font(.system(.caption, design: .monospaced))
    }
  }
}

struct ConvPresetPicker: View {
  @Binding var selectedID: UUID?
  let presets: [ConvolutionPreset]
  var body: some View {
    Picker("", selection: $selectedID) {
      Text("None").tag(nil as UUID?)
      ForEach(presets) { preset in
        Text("\(preset.name)  \(preset.kindLabel) · \(preset.taps) taps").tag(preset.id as UUID?)
      }
    }
    .labelsHidden()
  }
}
