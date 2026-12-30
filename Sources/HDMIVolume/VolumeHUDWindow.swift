import AppKit
import SwiftUI

private struct VolumeHUDContentView: View {
    let symbolName: String
    let deviceName: String
    let volume: Double
    let isMuted: Bool

    private let segmentCount = 16

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbolName)
                .font(.system(size: 46, weight: .regular))
                .foregroundStyle(.primary)
                .frame(height: 52)
                .contentTransition(.symbolEffect(.replace))

            Text(deviceName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            HStack(spacing: 3) {
                let effective = isMuted ? 0.0 : volume
                let filled = effective * Double(segmentCount)
                ForEach(0..<segmentCount, id: \.self) { index in
                    let fillAmount = min(max(filled - Double(index), 0.0), 1.0)
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(fillAmount > 0.05 ? Color.primary.opacity(0.3 + 0.7 * fillAmount) : Color.primary.opacity(0.15))
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.top, 2)

            Text(isMuted ? "Muted" : "\(Int((volume * 100).rounded()))%")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(width: 196, height: 158)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.primary.opacity(0.12), lineWidth: 0.75)
        )
    }
}

@MainActor
final class VolumeHUDController {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<VolumeHUDContentView>?
    private var hideTask: Task<Void, Never>?

    func show(symbolName: String, deviceName: String, volume: Double, isMuted: Bool) {
        let content = VolumeHUDContentView(
            symbolName: symbolName,
            deviceName: deviceName,
            volume: volume,
            isMuted: isMuted
        )

        if let panel, let hostingView {
            hostingView.rootView = content
            positionPanel(panel)
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        } else {
            let newPanel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 196, height: 158),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            newPanel.isOpaque = false
            newPanel.backgroundColor = .clear
            newPanel.hasShadow = true
            newPanel.ignoresMouseEvents = true
            newPanel.level = .statusBar
            newPanel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

            let host = NSHostingView(rootView: content)
            host.frame = newPanel.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 196, height: 158)
            host.autoresizingMask = [.width, .height]
            newPanel.contentView = host

            positionPanel(newPanel)
            newPanel.alphaValue = 1.0
            newPanel.orderFrontRegardless()

            self.panel = newPanel
            self.hostingView = host
        }

        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1100))
            guard !Task.isCancelled, let panel = self?.panel else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.28
                panel.animator().alphaValue = 0.0
            } completionHandler: { [weak panel] in
                Task { @MainActor in
                    if let panel, panel.alphaValue <= 0.01 {
                        panel.orderOut(nil)
                    }
                }
            }
        }
    }

    private func positionPanel(_ panel: NSPanel) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let frame = screen?.visibleFrame else { return }
        let x = frame.midX - panel.frame.width / 2
        let y = frame.minY + 92
        panel.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
    }
}
