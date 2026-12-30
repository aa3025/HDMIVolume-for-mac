import AppKit
import SwiftUI
import Combine

@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private let audio: AudioController
    private let hud: VolumeHUDController

    private var cancellables = Set<AnyCancellable>()
    private var localScrollMonitor: Any?
    private var globalClickMonitor: Any?

    init(
        audio: AudioController,
        mediaKeys: MediaKeyMonitor,
        launchAtLogin: LaunchAtLoginManager,
        hud: VolumeHUDController,
        onQuit: @escaping () -> Void
    ) {
        self.audio = audio
        self.hud = hud
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        super.init()

        let rootView = VolumePopoverView(
            audio: audio,
            mediaKeys: mediaKeys,
            launchAtLogin: launchAtLogin,
            onQuit: onQuit
        )
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = [.intrinsicContentSize]
        popover.contentViewController = hostingController
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusButtonClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "HDMIVolume — Click for volume, scroll to adjust, right-click to mute"
        }

        updateStatusIcon()
        bindAudioUpdates()
        installScrollMonitor()
    }

    func cleanup() {
        if let localScrollMonitor {
            NSEvent.removeMonitor(localScrollMonitor)
            self.localScrollMonitor = nil
        }
        removeGlobalClickMonitor()
    }

    private func bindAudioUpdates() {
        Publishers.CombineLatest4(audio.$volume, audio.$isMuted, audio.$statusError, audio.$isTapActive)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _, _ in
                self?.updateStatusIcon()
            }
            .store(in: &cancellables)
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let symbolName = audio.menuBarSymbolName
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "HDMI Volume")?
            .withSymbolConfiguration(config) {
            image.isTemplate = true
            button.image = image
        }
        let devName = audio.currentDevice?.name ?? "Audio"
        let volText = audio.isMuted ? "Muted" : "\(audio.volumePercentage)%"
        button.toolTip = "\(devName): \(volText)\nScroll to adjust • Right-click to mute"
    }

    @objc private func handleStatusButtonClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover()
            return
        }

        if event.type == .rightMouseUp || event.modifierFlags.contains(.option) {
            audio.toggleMute()
            showHUD()
            return
        }

        togglePopover()
    }

    private func togglePopover() {
        if popover.isShown {
            closePopover()
        } else {
            openPopover()
        }
    }

    private func openPopover() {
        guard let button = statusItem.button else { return }
        audio.refreshAudioState(forceRestartTap: false)
        audio.setPopoverOpen(true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        installGlobalClickMonitor()
    }

    private func closePopover() {
        popover.performClose(nil)
        audio.setPopoverOpen(false)
        removeGlobalClickMonitor()
    }

    func popoverDidClose(_ notification: Notification) {
        audio.setPopoverOpen(false)
        removeGlobalClickMonitor()
    }

    private func installGlobalClickMonitor() {
        removeGlobalClickMonitor()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                if self?.popover.isShown == true {
                    self?.closePopover()
                }
            }
        }
    }

    private func removeGlobalClickMonitor() {
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
    }

    private func installScrollMonitor() {
        localScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self,
                  let button = self.statusItem.button,
                  let buttonWindow = button.window,
                  event.window === buttonWindow else {
                return event
            }
            let dy = event.scrollingDeltaY
            if abs(dy) > 0.01 {
                let scale: Double = event.hasPreciseScrollingDeltas ? 0.004 : 0.04
                let direction: Double = event.isDirectionInvertedFromDevice ? -1.0 : 1.0
                let delta = Double(dy) * scale * direction
                self.audio.adjustVolume(by: delta)
                self.showHUD()
            }
            return nil
        }
    }

    private func showHUD() {
        hud.show(
            symbolName: audio.menuBarSymbolName,
            deviceName: audio.currentDevice?.name ?? "Audio",
            volume: audio.volume,
            isMuted: audio.isMuted
        )
    }
}
