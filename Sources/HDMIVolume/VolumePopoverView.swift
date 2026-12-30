import SwiftUI
import AppKit

struct VolumePopoverView: View {
    @ObservedObject var audio: AudioController
    @ObservedObject var mediaKeys: MediaKeyMonitor
    @ObservedObject var launchAtLogin: LaunchAtLoginManager
    let onQuit: () -> Void
    var onContentHeightChange: ((CGFloat) -> Void)? = nil

    @AppStorage("ui.appVolumesExpanded") private var isAppVolumesExpanded: Bool = false

    private static let maxUnscrolledAppRows = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            volumeSliderSection

            if let error = audio.statusError {
                errorBanner(error)
            }

            Divider()
            appVolumesSection

            Divider()
            outputDevicesSection

            Divider()
            settingsSection

            Divider()
            footerSection
        }
        .padding(14)
        .frame(width: 304)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { newHeight in
            onContentHeightChange?(newHeight)
        }
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            Image(systemName: audio.currentDevice?.symbolName ?? "speaker.wave.2")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 28, height: 28)
                .background(.tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(audio.currentDevice?.name ?? "No Audio Output")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if let dev = audio.currentDevice {
                        Text(dev.transportLabel)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("•")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    Text(modeBadgeText)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(modeBadgeColor)
                }
            }

            Spacer()

            Text(audio.isMuted ? "Muted" : "\(audio.volumePercentage)%")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(audio.isMuted ? .secondary : .primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary.opacity(0.7), in: Capsule())
        }
    }

    private var modeBadgeText: String {
        switch audio.mode {
        case .softwareTap:
            return audio.isTapActive ? "Software Volume" : "Permission Needed"
        case .nativeHardware:
            return "Native Volume"
        case .unavailable:
            return "Unavailable"
        }
    }

    private var modeBadgeColor: Color {
        switch audio.mode {
        case .softwareTap:
            return audio.isTapActive ? .green : .orange
        case .nativeHardware:
            return .secondary
        case .unavailable:
            return .red
        }
    }

    private var volumeSliderSection: some View {
        HStack(spacing: 10) {
            Button(action: { audio.toggleMute() }) {
                Image(systemName: audio.menuBarSymbolName)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(audio.isMuted ? .secondary : .primary)
                    .frame(width: 26, height: 26)
                    .background(.quaternary.opacity(0.55), in: Circle())
            }
            .buttonStyle(.plain)
            .help(audio.isMuted ? "Unmute" : "Mute")

            Slider(
                value: Binding(
                    get: { audio.isMuted ? 0.0 : audio.volume },
                    set: { audio.setVolume($0) }
                ),
                in: 0.0...1.0
            )
            .controlSize(.regular)

            Button(action: { audio.setVolume(1.0) }) {
                Image(systemName: "speaker.wave.3.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Set to 100%")
        }
    }

    // MARK: - Expandable Per-App Volumes

    private var appVolumesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isAppVolumesExpanded.toggle()
                    }
                    if isAppVolumesExpanded {
                        audio.refreshActiveApps()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("App Volumes")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)

                        if audio.activeOutputtingAppCount > 0 {
                            Text("\(audio.activeOutputtingAppCount)")
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.tint)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1)
                                .background(.tint.opacity(0.14), in: Capsule())
                        }

                        Spacer()

                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isAppVolumesExpanded ? 180 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isAppVolumesExpanded && audio.hasCustomizedAppVolumes {
                    Button("Reset") {
                        audio.resetAllAppVolumes()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tint)
                    .padding(.leading, 4)
                }
            }

            if isAppVolumesExpanded {
                if audio.activeApps.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                        Text("No apps currently outputting audio")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                } else if audio.activeApps.count > Self.maxUnscrolledAppRows {
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 8) {
                            ForEach(audio.activeApps) { app in
                                appVolumeRow(app)
                            }
                        }
                        .padding(.top, 2)
                    }
                    .frame(height: 360)
                } else {
                    VStack(spacing: 8) {
                        ForEach(audio.activeApps) { app in
                            appVolumeRow(app)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    private func appVolumeRow(_ app: AudioAppInfo) -> some View {
        let vol = audio.appVolume(for: app.id)
        let muted = audio.isAppMuted(for: app.id)
        let pct = Int((vol * 100.0).rounded())

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                if let icon = app.icon {
                    Image(nsImage: icon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 17, height: 17)
                } else {
                    Image(systemName: "app.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 17, height: 17)
                }

                Text(app.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)

                if app.isOutputtingAudio {
                    Circle()
                        .fill(.green)
                        .frame(width: 5, height: 5)
                        .help("Currently outputting audio")
                }

                Spacer()

                Button {
                    audio.resetAppVolume(for: app)
                } label: {
                    Text(muted ? "Muted" : "\(pct)%")
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(muted ? .secondary : (pct < 100 ? .primary : .secondary))
                }
                .buttonStyle(.plain)
                .help("Click to reset \(app.name) to 100%")
            }

            HStack(spacing: 8) {
                Button {
                    audio.toggleAppMute(for: app)
                } label: {
                    Image(systemName: appSymbolName(volume: vol, muted: muted))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(muted ? .secondary : .primary)
                        .frame(width: 20, height: 20)
                        .background(.quaternary.opacity(0.45), in: Circle())
                }
                .buttonStyle(.plain)
                .help(muted ? "Unmute \(app.name)" : "Mute \(app.name)")

                Slider(
                    value: Binding(
                        get: { muted ? 0.0 : vol },
                        set: { audio.setAppVolume($0, for: app) }
                    ),
                    in: 0.0...1.0
                )
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func appSymbolName(volume: Double, muted: Bool) -> String {
        if muted || volume <= 0.001 { return "speaker.slash.fill" }
        if volume < 0.34 { return "speaker.wave.1.fill" }
        if volume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    private func errorBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.system(size: 12))
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("Open Audio Permissions…") {
                    audio.openAudioPermissionsSettings()
                }
                .controlSize(.small)

                Button("Retry") {
                    audio.reconnectTap()
                }
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var outputDevicesSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Output Device")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 2)

            ForEach(audio.outputDevices) { device in
                Button {
                    audio.selectOutputDevice(device)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: device.symbolName)
                            .font(.system(size: 12))
                            .frame(width: 16)
                            .foregroundStyle(device.isDefault ? .primary : .secondary)

                        Text(device.name)
                            .font(.system(size: 12, weight: device.isDefault ? .medium : .regular))
                            .lineLimit(1)

                        Spacer()

                        if !device.hasNativeVolume {
                            Text("HDMI/Fixed")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(.quaternary.opacity(0.6), in: Capsule())
                        }

                        if device.isDefault {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.tint)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                    .background(
                        device.isDefault ? Color.accentColor.opacity(0.12) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { mediaKeys.isEnabled },
                set: { mediaKeys.setEnabled($0) }
            )) {
                Text("Keyboard Volume Keys")
                    .font(.system(size: 12))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            if mediaKeys.isEnabled && !mediaKeys.hasAccessibilityPermission {
                HStack(spacing: 6) {
                    Text("Needs Accessibility access.")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Open Settings…") {
                        mediaKeys.openAccessibilitySettings()
                    }
                    .controlSize(.mini)
                }
            }

            Toggle(isOn: Binding(
                get: { launchAtLogin.isEnabled },
                set: { launchAtLogin.setEnabled($0) }
            )) {
                Text("Launch at Login")
                    .font(.system(size: 12))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Text("Scroll on the menu bar icon for volume • Right-click to mute")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .padding(.top, 1)
        }
    }

    private var footerSection: some View {
        HStack {
            if audio.mode == .softwareTap {
                Button("Reconnect") {
                    audio.reconnectTap()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Quit HDMIVolume") {
                onQuit()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
        }
    }
}
