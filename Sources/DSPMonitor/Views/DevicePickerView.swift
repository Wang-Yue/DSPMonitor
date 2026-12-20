// DevicePickerView - Audio device selection and configuration

import DSPLib
import Observation
import SwiftUI

struct DevicePickerView: View {
  @Environment(AudioDeviceManager.self) var devices
  @Environment(AudioSettings.self) var settings

  var body: some View {
    @Bindable var bindableDevices = devices
    @Bindable var bindableSettings = settings
    ScrollView {
      VStack(spacing: 20) {
        DeviceSection(
          title: "Audio Device (Output + Tap Input)",
          icon: "hifispeaker.2.fill",
          iconColor: .green,
          devices: bindableDevices.playbackDevices,
          selectedDevice: $bindableDevices.deviceName
        ) {
          VStack(alignment: .leading, spacing: 8) {
            HStack {
              Text("Channels")
                .frame(width: 100, alignment: .leading)
              Text("\(devices.channels)")
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
            }

            HStack {
              Text("Sample Rate")
                .frame(width: 100, alignment: .leading)
              Text(formatRate(devices.sampleRate))
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
            }

            Text(
              "Input is captured from this output using a CoreAudio tap. Processing follows the device's own sample rate and channel count, and restarts when the device changes them (for example in Audio MIDI Setup)."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Toggle("Main fader follows system volume", isOn: $bindableDevices.followSystemVolume)
              .padding(.top, 4)
            Text(
              "The main fader shows this device's volume from the menu bar or the volume keys, and macOS applies it. Loudness compensation follows it. Devices without a volume control keep a manual main fader."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          }
        }

        // Processing settings
        GroupBox {
          VStack(alignment: .leading, spacing: 12) {
            Label("Processing", systemImage: "cpu")
              .font(.headline)

            HStack {
              Text("Chunk Size")
                .frame(width: 100, alignment: .leading)
              Picker("", selection: $bindableSettings.chunkSize) {
                Text("256 samples").tag(256)
                Text("512 samples").tag(512)
                Text("1024 samples").tag(1024)
                Text("2048 samples").tag(2048)
                Text("4096 samples").tag(4096)
                Text("8192 samples").tag(8192)
                Text("16384 samples").tag(16384)
                Text("32768 samples").tag(32768)
              }
              .labelsHidden()

              Text(latencyText)
                .font(.caption)
                .foregroundStyle(.secondary)
            }

          }
          .padding(4)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .padding()
    }
    .background(Color(nsColor: .controlBackgroundColor))
  }

  private var latencyText: String {
    let latency = "\(devices.latencyMs.fixed(1)) ms latency"
    if let running = devices.runningChunkSize, running != settings.chunkSize {
      return "(device runs \(running) frames, \(latency))"
    }
    return "(\(latency))"
  }
}

// MARK: - Device Section

struct DeviceSection<ExtraContent: View>: View {
  let title: String
  let icon: String
  let iconColor: Color
  let devices: [AudioDevice]
  @Binding var selectedDevice: String?
  let extraContent: ExtraContent

  init(
    title: String, icon: String, iconColor: Color, devices: [AudioDevice],
    selectedDevice: Binding<String?>,
    @ViewBuilder extraContent: () -> ExtraContent
  ) {
    self.title = title
    self.icon = icon
    self.iconColor = iconColor
    self.devices = devices
    self._selectedDevice = selectedDevice
    self.extraContent = extraContent()
  }

  var body: some View {
    GroupBox {
      VStack(alignment: .leading, spacing: 12) {
        Label(title, systemImage: icon)
          .font(.headline)
          .foregroundStyle(iconColor)

        if devices.isEmpty {
          HStack {
            Image(systemName: "exclamationmark.triangle")
              .foregroundStyle(.orange)
            Text("No devices found")
              .foregroundStyle(.secondary)
          }
        } else {
          VStack(alignment: .leading, spacing: 6) {
            DeviceRow(
              name: "System Default",
              isSelected: selectedDevice == nil,
              onSelect: { selectedDevice = nil }
            )

            Divider()

            ForEach(devices) { device in
              DeviceRow(
                name: device.name,
                isSelected: selectedDevice == device.name,
                onSelect: { selectedDevice = device.name }
              )
            }
          }
        }

        extraContent
      }
      .padding(4)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

struct DeviceRow: View {
  let name: String
  var detail: String? = nil
  let isSelected: Bool
  let onSelect: () -> Void

  var body: some View {
    Button(action: onSelect) {
      HStack {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
          .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)

        VStack(alignment: .leading) {
          Text(name)
            .foregroundStyle(.primary)
          if let detail = detail {
            Text(detail)
              .font(.caption)
              .foregroundStyle(.tertiary)
          }
        }

        Spacer()

        if isSelected {
          Image(systemName: "checkmark")
            .foregroundStyle(Color.accentColor)
            .font(.caption)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .padding(.vertical, 2)
  }
}
