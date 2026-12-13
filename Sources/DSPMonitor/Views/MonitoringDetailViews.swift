// MonitoringDetailViews - Full-page monitoring views with their settings panels

import Observation
import SwiftUI

// MARK: - Analog VU Detail (with interactive controls)

struct AnalogVUDetailView: View {
  @Environment(VUSettings.self) var vuSettings

  var body: some View {
    @Bindable var vuSettings = vuSettings
    VStack(spacing: 0) {
      ScrollView {
        AnalogVUCard()
          .padding(32)
      }

      Divider()

      // PERSISTENT CALIBRATION CONTROLS
      VStack(alignment: .leading, spacing: 16) {
        HStack {
          Label("VU Calibration & Lighting", systemImage: "slider.horizontal.3")
            .font(.headline)
          Spacer()
          Button("Reset to Defaults") {
            vuSettings.reset()
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        Grid(alignment: .leading, horizontalSpacing: 32, verticalSpacing: 16) {
          GridRow {
            VStack(alignment: .leading, spacing: 4) {
              Text("Scale Radius").font(.caption).foregroundStyle(.secondary)
              HStack {
                Slider(value: $vuSettings.radiusScale, in: 1.0...1.5)
                Text(vuSettings.radiusScale.fixed(2)).font(
                  .system(.body, design: .monospaced)
                ).frame(width: 45)
              }
            }
            VStack(alignment: .leading, spacing: 4) {
              Text("Pivot Position (Y)").font(.caption).foregroundStyle(.secondary)
              HStack {
                Slider(value: $vuSettings.pivotY, in: 1.0...2.0)
                Text(vuSettings.pivotY.fixed(2)).font(
                  .system(.body, design: .monospaced)
                ).frame(width: 45)
              }
            }
          }

          GridRow {
            VStack(alignment: .leading, spacing: 4) {
              Text("Needle Extension").font(.caption).foregroundStyle(.secondary)
              HStack {
                Slider(value: $vuSettings.needleExtension, in: 0...60)
                Text(vuSettings.needleExtension.fixed(1)).font(
                  .system(.body, design: .monospaced)
                ).frame(width: 45)
              }
            }
            VStack(alignment: .leading, spacing: 4) {
              Text("Ambient Glow").font(.caption).foregroundStyle(.secondary)
              HStack {
                Slider(value: $vuSettings.ambientGlow, in: 0.0...1.0)
                Text(vuSettings.ambientGlow.fixed(2)).font(
                  .system(.body, design: .monospaced)
                ).frame(width: 45)
              }
            }
          }

          GridRow {
            VStack(alignment: .leading, spacing: 4) {
              Text("Focused Hot Spot").font(.caption).foregroundStyle(.secondary)
              HStack {
                Slider(value: $vuSettings.hotSpotAlpha, in: 0.0...1.0)
                Text(vuSettings.hotSpotAlpha.fixed(2)).font(
                  .system(.body, design: .monospaced)
                ).frame(width: 45)
              }
            }
            VStack(alignment: .leading, spacing: 4) {
              Text("Overall Light Wash").font(.caption).foregroundStyle(.secondary)
              HStack {
                Slider(value: $vuSettings.lightWash, in: 0.0...0.4)
                Text(vuSettings.lightWash.fixed(2)).font(
                  .system(.body, design: .monospaced)
                ).frame(width: 45)
              }
            }
          }
        }
      }
      .padding(24)
      .background(.thinMaterial)
    }
    .background(Color(nsColor: .controlBackgroundColor))
  }
}

// MARK: - Spectrum Detail (with interactive controls)

struct SpectrumDetailView: View {
  @Environment(SpectrumEngine.self) var spectrum
  @Environment(AudioDeviceManager.self) var devices

  var body: some View {
    @Bindable var spectrum = spectrum
    let channelCount = devices.playbackConfig.channels
    VStack(spacing: 0) {
      ScrollView {
        SpectrumCard()
          .padding(32)
      }

      Divider()

      // SPECTRUM SETTINGS CONTROLS
      VStack(alignment: .leading, spacing: 16) {
        HStack {
          Label("Spectrum Settings", systemImage: "slider.horizontal.3")
            .font(.headline)
          Spacer()
          Button("Reset to Defaults") {
            spectrum.resetToDefaults()
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        HStack(spacing: 20) {
          VStack(alignment: .leading, spacing: 4) {
            Text("Source").font(.caption).foregroundStyle(.secondary)
            Picker("", selection: $spectrum.isCapture) {
              Text("Capture").tag(true)
              Text("Playback").tag(false)
            }
            .pickerStyle(.segmented)
            .frame(width: 140)
          }

          VStack(alignment: .leading, spacing: 4) {
            Text("Channel").font(.caption).foregroundStyle(.secondary)
            Picker("", selection: Binding(
              get: { spectrum.channel ?? -1 },
              set: { spectrum.channel = ($0 == -1 ? nil : $0) }
            )) {
              Text("Average").tag(-1)
              ForEach(0..<channelCount, id: \.self) { ch in
                Text("Channel \(ch + 1)").tag(ch)
              }
            }
            .frame(width: 120)
          }

          VStack(alignment: .leading, spacing: 4) {
            Text("Bins").font(.caption).foregroundStyle(.secondary)
            Stepper("\(Int(spectrum.nBins))", value: $spectrum.nBins, in: 2...100)
              .frame(width: 100)
          }

          VStack(alignment: .leading, spacing: 4) {
            Text("Range: \(Int(spectrum.minFreq)) - \(Int(spectrum.maxFreq)) Hz").font(.caption)
              .foregroundStyle(.secondary)
            LogRangeSlider(
              minValue: $spectrum.minFreq, maxValue: $spectrum.maxFreq, range: 20...20000
            )
            .frame(maxWidth: .infinity)
          }

          Spacer()
        }
        .padding(.vertical, 8)
      }
      .padding(24)
      .background(.thinMaterial)
    }
    .background(Color(nsColor: .controlBackgroundColor))
  }
}

// MARK: - Spectroscope Detail (with interactive controls)

struct SpectroscopeDetailView: View {
  @Environment(SpectrogramEngine.self) var spectroscope
  @Environment(AudioDeviceManager.self) var devices

  var body: some View {
    @Bindable var spectroscope = spectroscope
    let channelCount = devices.playbackConfig.channels
    VStack(spacing: 0) {
      ScrollView {
        SpectrogramCard()
          .padding(32)
      }

      Divider()

      // SPECTROSCOPE SETTINGS CONTROLS
      VStack(alignment: .leading, spacing: 16) {
        HStack {
          Label("Spectroscope Settings", systemImage: "slider.horizontal.3")
            .font(.headline)
          Spacer()
          Button("Reset to Defaults") {
            spectroscope.resetToDefaults()
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        HStack(spacing: 20) {
          VStack(alignment: .leading, spacing: 4) {
            Text("Source").font(.caption).foregroundStyle(.secondary)
            Picker("", selection: $spectroscope.isCapture) {
              Text("Capture").tag(true)
              Text("Playback").tag(false)
            }
            .pickerStyle(.segmented)
            .frame(width: 140)
          }

          VStack(alignment: .leading, spacing: 4) {
            Text("Channel").font(.caption).foregroundStyle(.secondary)
            Picker("", selection: Binding(
              get: { spectroscope.channel ?? -1 },
              set: { spectroscope.channel = ($0 == -1 ? nil : $0) }
            )) {
              Text("Average").tag(-1)
              ForEach(0..<channelCount, id: \.self) { ch in
                Text("Channel \(ch + 1)").tag(ch)
              }
            }
            .frame(width: 120)
          }

          VStack(alignment: .leading, spacing: 4) {
            Text("Bins").font(.caption).foregroundStyle(.secondary)
            Stepper(
              "\(Int(spectroscope.nBins))", value: $spectroscope.nBins, in: 20...500, step: 20
            )
            .frame(width: 120)
          }

          VStack(alignment: .leading, spacing: 4) {
            Text("Display Mode").font(.caption).foregroundStyle(.secondary)
            Picker("", selection: $spectroscope.show3D) {
              Text("2D Waterfall").tag(false)
              Text("3D Landscape").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 200)
          }

          Spacer()
        }
        .padding(.vertical, 8)
      }
      .padding(24)
      .background(.thinMaterial)
    }
    .background(Color(nsColor: .controlBackgroundColor))
  }
}

// MARK: - Vector Scope Detail (with interactive controls)

struct VectorScopeDetailView: View {
  @Environment(VectorScopeEngine.self) var vectorscope

  var body: some View {
    @Bindable var vectorscope = vectorscope
    VStack(spacing: 0) {
      VectorScopeView()
        .padding(32)

      Divider()

      // VECTOR SCOPE SETTINGS CONTROLS
      VStack(alignment: .leading, spacing: 16) {
        HStack {
          Label("Vector Scope Settings", systemImage: "slider.horizontal.3")
            .font(.headline)
          Spacer()
          Button("Reset to Defaults") {
            vectorscope.resetToDefaults()
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }

        HStack(spacing: 20) {
          VStack(alignment: .leading, spacing: 4) {
            Text("Source").font(.caption).foregroundStyle(.secondary)
            Picker("", selection: $vectorscope.isCapture) {
              Text("Capture").tag(true)
              Text("Playback").tag(false)
            }
            .pickerStyle(.segmented)
            .frame(width: 140)
          }

          VStack(alignment: .leading, spacing: 4) {
            Text("Window / Duration").font(.caption).foregroundStyle(.secondary)
            Picker("", selection: $vectorscope.window) {
              ForEach(VectorScopeWindow.allCases) { opt in
                Text(opt.title).tag(opt)
              }
            }
            .frame(width: 250)
          }

          VStack(alignment: .leading, spacing: 4) {
            Text("Display Mode").font(.caption).foregroundStyle(.secondary)
            Picker("", selection: $vectorscope.showParticles) {
              Text("Line").tag(false)
              Text("Particles").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 160)
          }

          VStack(alignment: .leading, spacing: 4) {
            Text("Auto Scale").font(.caption).foregroundStyle(.secondary)
            Toggle("", isOn: $vectorscope.autoScale)
              .toggleStyle(.switch)
              .labelsHidden()
              .frame(height: 24)
          }

          Spacer()
        }
        .padding(.vertical, 8)
      }
      .padding(24)
      .background(.thinMaterial)
    }
    .background(Color(nsColor: .controlBackgroundColor))
  }
}
