// DelayAndComboOptions - Settings for the Delay, Biquad Combo and Graphic EQ stages

import DSPConfig
import SwiftUI

// MARK: - Delay

struct DelayOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp

  private var range: ClosedRange<Double> {
    switch stage.delayUnit {
    case .samples: 0...96000
    case .us: 0...1_000_000
    case .s: 0...10
    case .ms, .mm: 0...1000
    }
  }

  private var step: Double {
    if stage.delayUnit == .samples { return stage.delaySubsample ? 0.01 : 1 }
    return 0.1
  }

  var body: some View {
    GroupBox("Delay / Time Alignment") {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 16) {
          Text("Unit")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()

          Picker("", selection: $stage.delayUnit) {
            Text("Milliseconds (ms)").tag(DelayUnit.ms)
            Text("Microseconds (µs)").tag(DelayUnit.us)
            Text("Seconds (s)").tag(DelayUnit.s)
            Text("Samples").tag(DelayUnit.samples)
            Text("Millimeters (mm)").tag(DelayUnit.mm)
          }
          .frame(width: 200)
          .labelsHidden()
          .onChange(of: stage.delayUnit) { _, _ in
            stage.delayValue = min(stage.delayValue, range.upperBound)
            dsp.applyConfig()
          }

          Spacer()
        }

        HStack(spacing: 16) {
          Text("Delay")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()

          Slider(value: $stage.delayValue, in: range, step: step)
            .onChange(of: stage.delayValue) { _, _ in dsp.applyConfig() }

          Text("\(stage.delayValue.fixed(2)) \(stage.delayUnit.rawValue)")
            .font(.system(.body, design: .monospaced))
            .fixedSize()

          Button("Zero") {
            stage.delayValue = 0.0
            dsp.applyConfig()
          }
          .controlSize(.small)
        }

        Toggle("Subsample Delay (uses IIR allpass filter)", isOn: $stage.delaySubsample)
          .font(.subheadline)
          .onChange(of: stage.delaySubsample) { _, _ in dsp.applyConfig() }

        Text(
          "Delays this stage's channels, for example to time-align speakers at different distances. Millimeters use the speed of sound, 343 m/s."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.vertical, 4)
    }
  }
}

// MARK: - Biquad Combo

struct BiquadComboOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp

  var body: some View {
    GroupBox("Biquad Combo / Crossovers") {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 16) {
          Text("Combo Type")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(width: 90, alignment: .leading)
          Picker("", selection: $stage.comboType) {
            ForEach(BiquadComboType.stageChoices, id: \.self) { type in
              Text(type.displayName).tag(type)
            }
          }
          .frame(width: 220)
          .labelsHidden()
          .onChange(of: stage.comboType) { _, type in
            // Linkwitz-Riley needs an even order.
            if type.isLinkwitzRiley, stage.comboOrder % 2 != 0 { stage.comboOrder += 1 }
            dsp.applyConfig()
          }
          Spacer()
        }

        if stage.comboType.isCrossover {
          HStack(spacing: 16) {
            Text("Frequency")
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .frame(width: 90, alignment: .leading)
            Slider(value: $stage.comboFreq, in: 20...20000, step: 1)
              .onChange(of: stage.comboFreq) { _, _ in dsp.applyConfig() }
            Text("\(Int(stage.comboFreq)) Hz")
              .font(.system(.body, design: .monospaced))
              .frame(width: 75, alignment: .trailing)
          }

          HStack(spacing: 16) {
            Text("Filter Order")
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .frame(width: 90, alignment: .leading)
            Picker("", selection: $stage.comboOrder) {
              ForEach(orders, id: \.self) { order in
                Text("\(ordinal(order)) Order (\(order * 6) dB/oct)").tag(order)
              }
            }
            .frame(width: 200)
            .labelsHidden()
            .onChange(of: stage.comboOrder) { _, _ in dsp.applyConfig() }
            Spacer()
          }
        }

        if stage.comboType == .tilt {
          HStack(spacing: 16) {
            Text("Gain")
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .frame(width: 90, alignment: .leading)
            Slider(value: $stage.comboGain, in: -99.9...99.9, step: 0.1)
              .onChange(of: stage.comboGain) { _, _ in dsp.applyConfig() }
            Text("\(stage.comboGain.fixed(1, sign: true)) dB")
              .font(.system(.body, design: .monospaced))
              .frame(width: 75, alignment: .trailing)
          }
          Text("Bass shelf at 110 Hz and treble shelf at 3500 Hz, each moved by half the gain.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        if stage.comboType == .nPointPeq {
          NPointPeqFields(stage: stage)
        }
      }
      .padding(.vertical, 4)
    }
  }

  /// Butterworth takes any order; Linkwitz-Riley an even one.
  private var orders: [Int] {
    stage.comboType.isLinkwitzRiley ? [2, 4, 6, 8] : Array(1...8)
  }

  private func ordinal(_ n: Int) -> String {
    switch n {
    case 1: "1st"
    case 2: "2nd"
    case 3: "3rd"
    default: "\(n)th"
    }
  }
}

/// N-point PEQ editor: the first band is a low shelf, the last a high
/// shelf, and any in between are peaks.
struct NPointPeqFields: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp

  /// Keeps the shelves plus a sensible number of peaks.
  private static let maxBands = 32

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("\(stage.peqBands.count)-Point Parametric EQ").font(.subheadline).bold()
        Spacer()
        Button {
          addPeak()
        } label: {
          Label("Add Peak", systemImage: "plus.circle")
        }
        .controlSize(.small)
        .disabled(stage.peqBands.count >= Self.maxBands)
      }
      .padding(.bottom, 4)

      Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
        GridRow {
          Text("Band").font(.caption).foregroundStyle(.secondary)
          Text("Frequency (Hz)").font(.caption).foregroundStyle(.secondary)
          Text("Gain (dB)").font(.caption).foregroundStyle(.secondary)
          Text("Q").font(.caption).foregroundStyle(.secondary)
          Color.clear.frame(width: 1, height: 1)
        }
        Divider()

        ForEach(stage.peqBands.indices, id: \.self) { i in
          GridRow {
            Text(name(of: i)).font(.caption)
            TextField("", value: field(i, \.freq), format: .number)
              .textFieldStyle(.roundedBorder).frame(width: 80)
              .onSubmit { dsp.applyConfig() }
            TextField("", value: field(i, \.gain), format: .number)
              .textFieldStyle(.roundedBorder).frame(width: 60)
              .onSubmit { dsp.applyConfig() }
            TextField("", value: field(i, \.q), format: .number)
              .textFieldStyle(.roundedBorder).frame(width: 60)
              .onSubmit { dsp.applyConfig() }
            Button {
              stage.peqBands.remove(at: i)
              dsp.applyConfig()
            } label: {
              Image(systemName: "minus.circle")
            }
            .buttonStyle(.plain)
            .help("Remove this band")
            .disabled(stage.peqBands.count <= PipelineStage.minPeqBands)
          }
        }
      }

      if !frequenciesRise {
        Label("Band frequencies must rise from the low shelf to the high shelf.",
          systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.orange)
      }
    }
    .padding(.top, 8)
  }

  private func name(of i: Int) -> String {
    if i == 0 { return "Low Shelf" }
    if i == stage.peqBands.count - 1 { return "High Shelf" }
    return "Peak \(i)"
  }

  /// A binding that tolerates the row outliving its band after a removal.
  private func field(_ i: Int, _ key: WritableKeyPath<PeqBand, Double>) -> Binding<Double> {
    Binding(
      get: { stage.peqBands.indices.contains(i) ? stage.peqBands[i][keyPath: key] : 0 },
      set: { if stage.peqBands.indices.contains(i) { stage.peqBands[i][keyPath: key] = $0 } })
  }

  /// Inserts a flat peak in the widest gap (in octaves) between two
  /// neighbouring bands, so the frequencies keep rising.
  private func addPeak() {
    let bands = stage.peqBands
    guard bands.count >= 2 else { return }
    var widest = 1
    var widestOctaves = -Double.infinity
    for k in 1..<bands.count {
      let octaves = log2(max(bands[k].freq, 1) / max(bands[k - 1].freq, 1))
      if octaves > widestOctaves { (widest, widestOctaves) = (k, octaves) }
    }
    let freq = (bands[widest - 1].freq * bands[widest].freq).squareRoot().rounded()
    stage.peqBands.insert(PeqBand(freq: freq, q: 1.0, gain: 0), at: widest)
    dsp.applyConfig()
  }

  private var frequenciesRise: Bool {
    zip(stage.peqBands, stage.peqBands.dropFirst()).allSatisfy { $0.freq <= $1.freq }
  }
}

// MARK: - Graphic EQ

struct GraphicEQOptions: View {
  @Bindable var stage: PipelineStage
  @Environment(DSPEngineController.self) var dsp

  var body: some View {
    GroupBox("Graphic Equalizer Settings") {
      VStack(alignment: .leading, spacing: 16) {
        HStack(spacing: 24) {
          VStack(alignment: .leading, spacing: 4) {
            Text("Frequency Range").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
              TextField("Min", value: $stage.graphicEQFreqMin, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 70)
              Text("to")
              TextField("Max", value: $stage.graphicEQFreqMax, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 80)
              Text("Hz")
            }
            .onSubmit {
              sanitizeRange()
              dsp.applyConfig()
            }
          }

          VStack(alignment: .leading, spacing: 4) {
            Text("Bands").font(.caption).foregroundStyle(.secondary)
            Stepper(
              "\(stage.graphicEQBandCount) Bands",
              value: $stage.graphicEQBandCount, in: 2...64
            )
            .onChange(of: stage.graphicEQBandCount) { _, _ in dsp.applyConfig() }
            .controlSize(.small)
          }

          Spacer()
        }

        Divider()

        ScrollView(.horizontal, showsIndicators: true) {
          HStack(spacing: 14) {
            ForEach(0..<stage.graphicEQBandCount, id: \.self) { index in
              VStack(spacing: 8) {
                Text(stage[graphicEQGain: index].fixed(1))
                  .font(.system(size: 9, design: .monospaced))
                  .foregroundStyle(.secondary)
                  .frame(width: 35)

                VSlider(value: $stage[graphicEQGain: index], in: -40...40)
                  .onChange(of: stage[graphicEQGain: index]) { _, _ in dsp.applyConfig() }
                  .frame(height: 160)

                Text(Self.freqLabel(stage.graphicEQBandFrequency(index)))
                  .font(.system(size: 9, weight: .bold))
                  .rotationEffect(.degrees(-90))
                  .frame(height: 30)
                  .frame(width: 35)
              }
            }
          }
          .padding(.vertical, 8)
          .padding(.horizontal, 4)
        }

        HStack {
          Button("Reset All to 0 dB") {
            stage.graphicEQGains = Array(repeating: 0.0, count: stage.graphicEQBandCount)
            dsp.applyConfig()
          }
          .controlSize(.small)

          Spacer()
        }
      }
      .padding(.vertical, 4)
    }
  }

  /// Keeps the range positive and rising so the stage stays valid.
  private func sanitizeRange() {
    stage.graphicEQFreqMin = min(max(1, stage.graphicEQFreqMin), 20000)
    if stage.graphicEQFreqMax <= stage.graphicEQFreqMin {
      stage.graphicEQFreqMax = min(stage.graphicEQFreqMin * 2, 22000)
    }
  }

  static func freqLabel(_ hz: Double) -> String {
    if hz >= 1000 {
      let khz = hz / 1000
      return khz >= 10 ? "\(Int(khz.rounded()))k" : "\(khz.fixed(1))k"
    }
    return "\(Int(hz.rounded()))"
  }
}

// MARK: - Vertical slider

struct VSlider: View {
  @Binding var value: Double
  let range: ClosedRange<Double>

  init(value: Binding<Double>, in range: ClosedRange<Double>) {
    self._value = value
    self.range = range
  }

  var body: some View {
    GeometryReader { geometry in
      let height = geometry.size.height
      let width = geometry.size.width
      let trackWidth: CGFloat = 4
      let knobSize: CGFloat = 14
      let span = range.upperBound - range.lowerBound

      let pct = CGFloat((value - range.lowerBound) / span)
      let knobY = height - (pct * height)
      // The active track grows from 0 dB.
      let centerPct = CGFloat((0.0 - range.lowerBound) / span)
      let centerY = height - (centerPct * height)
      let activeHeight = abs(knobY - centerY)
      let activeY = min(knobY, centerY)

      ZStack {
        RoundedRectangle(cornerRadius: trackWidth / 2)
          .fill(Color.secondary.opacity(0.2))
          .frame(width: trackWidth)
          .frame(maxHeight: .infinity)

        RoundedRectangle(cornerRadius: trackWidth / 2)
          .fill(Color.accentColor)
          .frame(width: trackWidth, height: activeHeight)
          .position(x: width / 2, y: activeY + activeHeight / 2)

        Rectangle()
          .fill(Color.secondary.opacity(0.5))
          .frame(width: 12, height: 1)
          .position(x: width / 2, y: centerY)

        Circle()
          .fill(Color.white)
          .frame(width: knobSize, height: knobSize)
          .shadow(radius: 2)
          .overlay(Circle().stroke(Color.accentColor, lineWidth: 1.5))
          .position(x: width / 2, y: knobY)
      }
      .contentShape(Rectangle())
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { gesture in
            let clampedY = max(0, min(height, gesture.location.y))
            let newPct = Double((height - clampedY) / height)
            // Snap to 0.1 dB so a drag does not rebuild on every pixel.
            value = ((range.lowerBound + newPct * span) * 10).rounded() / 10
          }
      )
    }
    .frame(width: 20)
  }
}
