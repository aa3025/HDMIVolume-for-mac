import Foundation
import AppKit
import CoreGraphics

private let kNXKeyTypeSoundUp: Int = 0
private let kNXKeyTypeSoundDown: Int = 1
private let kNXKeyTypeMute: Int = 7
private let kNXSystemDefinedEventType = CGEventType(rawValue: 14)!

@MainActor
final class MediaKeyMonitor: ObservableObject {
    @Published private(set) var isEnabled: Bool
    @Published private(set) var hasAccessibilityPermission: Bool

    private weak var audio: AudioController?
    private weak var hud: VolumeHUDController?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var pollTimer: Timer?

    private let enabledKey = "settings.mediaKeysEnabled"

    init(audio: AudioController, hud: VolumeHUDController) {
        self.audio = audio
        self.hud = hud
        self.hasAccessibilityPermission = AXIsProcessTrusted()
        self.isEnabled = UserDefaults.standard.bool(forKey: enabledKey)

        if isEnabled {
            startIfPermitted(prompt: false)
        }
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: enabledKey)
        if enabled {
            startIfPermitted(prompt: true)
        } else {
            stop()
        }
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil

        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
    }

    private func startIfPermitted(prompt: Bool) {
        let trusted: Bool
        if prompt {
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            trusted = AXIsProcessTrustedWithOptions(options)
        } else {
            trusted = AXIsProcessTrusted()
        }
        hasAccessibilityPermission = trusted

        guard trusted else {
            startPermissionPoll()
            return
        }

        pollTimer?.invalidate()
        pollTimer = nil
        installEventTap()
    }

    private func startPermissionPoll() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled else { return }
                let nowTrusted = AXIsProcessTrusted()
                self.hasAccessibilityPermission = nowTrusted
                if nowTrusted {
                    self.pollTimer?.invalidate()
                    self.pollTimer = nil
                    self.installEventTap()
                }
            }
        }
    }

    private func installEventTap() {
        guard eventTap == nil else { return }
        let mask = CGEventMask(1 << kNXSystemDefinedEventType.rawValue)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo -> Unmanaged<CGEvent>? in
                guard let userInfo else {
                    return Unmanaged.passUnretained(event)
                }
                let monitor = Unmanaged<MediaKeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                let eventPtr = Unmanaged.passUnretained(event).toOpaque()
                let shouldSwallow: Bool = MainActor.assumeIsolated {
                    let cgEvent = Unmanaged<CGEvent>.fromOpaque(eventPtr).takeUnretainedValue()
                    return monitor.handleEvent(type: type, event: cgEvent)
                }
                return shouldSwallow ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: selfPtr
        ) else {
            hasAccessibilityPermission = AXIsProcessTrusted()
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
    }

    /// Returns `true` if the event should be swallowed (consumed), `false` to pass through.
    private func handleEvent(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        }

        guard type == kNXSystemDefinedEventType,
              let audio,
              audio.mode == .softwareTap,
              let nsEvent = NSEvent(cgEvent: event),
              nsEvent.subtype.rawValue == 8 else {
            return false
        }

        let data1 = nsEvent.data1
        let keyCode = (data1 & 0xFFFF0000) >> 16
        let keyFlags = data1 & 0x0000FFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        let isKeyDown = (keyState == 0x0A)
        let isRepeat = (keyFlags & 0x0001) != 0

        guard keyCode == kNXKeyTypeSoundUp || keyCode == kNXKeyTypeSoundDown || keyCode == kNXKeyTypeMute else {
            return false
        }

        // Only act on key down (and repeats for volume up/down). Always swallow both down and up
        // so macOS does not flash the prohibited volume HUD on HDMI outputs.
        if isKeyDown {
            let mods = nsEvent.modifierFlags
            let fineStep = mods.contains(.shift) && mods.contains(.option)
            let step = fineStep ? (1.0 / 64.0) : (1.0 / 16.0)

            switch keyCode {
            case kNXKeyTypeSoundUp:
                audio.adjustVolume(by: step)
                showHUD()
            case kNXKeyTypeSoundDown:
                audio.adjustVolume(by: -step)
                showHUD()
            case kNXKeyTypeMute:
                if !isRepeat {
                    audio.toggleMute()
                    showHUD()
                }
            default:
                break
            }
        }

        return true
    }

    private func showHUD() {
        guard let audio, let hud else { return }
        hud.show(
            symbolName: audio.menuBarSymbolName,
            deviceName: audio.currentDevice?.name ?? "Audio",
            volume: audio.volume,
            isMuted: audio.isMuted
        )
    }
}
