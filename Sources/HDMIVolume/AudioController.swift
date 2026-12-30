import Foundation
import AppKit
import CoreAudio
import AudioToolbox
import Combine

enum VolumeEngineMode: Equatable {
    case softwareTap
    case nativeHardware
    case unavailable
}

@MainActor
final class AudioController: ObservableObject {
    @Published private(set) var outputDevices: [AudioOutputDevice] = []
    @Published private(set) var currentDevice: AudioOutputDevice?
    @Published private(set) var mode: VolumeEngineMode = .unavailable
    @Published var volume: Double = 0.75
    @Published var isMuted: Bool = false
    @Published private(set) var statusError: String?
    @Published private(set) var isTapActive: Bool = false

    // Per-app audio state
    @Published private(set) var activeApps: [AudioAppInfo] = []
    @Published private(set) var appVolumes: [String: Double] = [:]
    @Published private(set) var appMutes: [String: Bool] = [:]

    private let masterTapEngine = ProcessTapEngine(label: "HDMIVolume Master Tap")
    private var appTapEngines: [String: ProcessTapEngine] = [:]
    private let defaults = UserDefaults.standard

    private var systemListenersInstalled = false
    private var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceListListenerBlock: AudioObjectPropertyListenerBlock?
    private var processListListenerBlock: AudioObjectPropertyListenerBlock?

    private var watchedDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var devicePropertyListenerBlock: AudioObjectPropertyListenerBlock?

    private var wakeObserver: NSObjectProtocol?
    private var pendingRefreshTask: Task<Void, Never>?
    private var processPollTimer: Timer?
    private var isPopoverOpen: Bool = false

    var volumePercentage: Int {
        Int((volume * 100.0).rounded())
    }

    var activeOutputtingAppCount: Int {
        activeApps.filter { $0.isOutputtingAudio }.count
    }

    var hasCustomizedAppVolumes: Bool {
        activeApps.contains { app in
            isAppMuted(for: app.id) || appVolume(for: app.id) < 0.999
        }
    }

    var menuBarSymbolName: String {
        if statusError != nil && mode == .softwareTap && !isTapActive {
            return "speaker.badge.exclamationmark.fill"
        }
        if isMuted || volume <= 0.001 {
            return "speaker.slash.fill"
        }
        if volume < 0.34 {
            return "speaker.wave.1.fill"
        }
        if volume < 0.67 {
            return "speaker.wave.2.fill"
        }
        return "speaker.wave.3.fill"
    }

    init() {
        installSystemListeners()
        installWakeObserver()
        refreshAudioState(forceRestartTap: true)
    }

    func shutdown() {
        pendingRefreshTask?.cancel()
        stopProcessPollTimer()
        removeDeviceListeners()
        removeSystemListeners()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        stopAllAppTaps()
        masterTapEngine.stop()
        isTapActive = false
    }

    func setPopoverOpen(_ open: Bool) {
        isPopoverOpen = open
        if open {
            refreshActiveApps()
            startProcessPollTimer()
        } else {
            stopProcessPollTimer()
        }
    }

    // MARK: - Master User Actions

    func setVolume(_ newValue: Double, persist: Bool = true) {
        let clamped = min(max(newValue, 0.0), 1.0)
        volume = clamped
        if clamped > 0.001 && isMuted {
            isMuted = false
        }
        applyCurrentGainToAllEngines()
        if persist, let uid = currentDevice?.uid {
            saveState(volume: volume, muted: isMuted, for: uid)
        }
    }

    func adjustVolume(by delta: Double) {
        let base = isMuted && delta > 0 ? 0.0 : volume
        let next = min(max(base + delta, 0.0), 1.0)
        if next <= 0.001 {
            volume = 0.0
            isMuted = true
        } else {
            volume = next
            isMuted = false
        }
        applyCurrentGainToAllEngines()
        if let uid = currentDevice?.uid {
            saveState(volume: volume, muted: isMuted, for: uid)
        }
    }

    func toggleMute() {
        setMuted(!isMuted)
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        if !muted && volume <= 0.001 {
            volume = 0.125
        }
        applyCurrentGainToAllEngines()
        if let uid = currentDevice?.uid {
            saveState(volume: volume, muted: isMuted, for: uid)
        }
    }

    func selectOutputDevice(_ device: AudioOutputDevice) {
        guard device.id != currentDevice?.id else { return }
        _ = CoreAudioHelpers.setDefaultOutputDevice(device.id)
        scheduleRefresh(delayMs: 120, forceRestartTap: true)
    }

    func reconnectTap() {
        refreshAudioState(forceRestartTap: true)
    }

    func openAudioPermissionsSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ]
        for str in urls {
            if let url = URL(string: str), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    // MARK: - Per-App Volume Actions

    func appVolume(for appID: String) -> Double {
        appVolumes[appID] ?? 1.0
    }

    func isAppMuted(for appID: String) -> Bool {
        appMutes[appID] ?? false
    }

    func setAppVolume(_ newValue: Double, for app: AudioAppInfo) {
        let clamped = min(max(newValue, 0.0), 1.0)
        appVolumes[app.id] = clamped
        if clamped > 0.001 && (appMutes[app.id] == true) {
            appMutes[app.id] = false
        }
        ensureAndUpdateAppTap(for: app)
    }

    func toggleAppMute(for app: AudioAppInfo) {
        let nextMuted = !isAppMuted(for: app.id)
        appMutes[app.id] = nextMuted
        if !nextMuted && appVolume(for: app.id) <= 0.001 {
            appVolumes[app.id] = 0.5
        }
        ensureAndUpdateAppTap(for: app)
    }

    func resetAppVolume(for app: AudioAppInfo) {
        appVolumes.removeValue(forKey: app.id)
        appMutes.removeValue(forKey: app.id)
        if let engine = appTapEngines.removeValue(forKey: app.id) {
            engine.stop()
            syncMasterTapExclusions()
        }
        refreshActiveApps()
    }

    func resetAllAppVolumes() {
        appVolumes.removeAll()
        appMutes.removeAll()
        stopAllAppTaps()
        syncMasterTapExclusions()
        refreshActiveApps()
    }

    // MARK: - Gain Mapping

    /// Perceptual volume curve so 50% feels like natural half loudness and 100% is unity (0 dB).
    private func perceptualGain(volume: Double, muted: Bool) -> Float {
        if muted || volume <= 0.001 { return 0.0 }
        if volume >= 0.999 { return 1.0 }
        return Float(pow(volume, 2.3))
    }

    private func effectiveMasterGainForSoftwareTaps() -> Float {
        switch mode {
        case .softwareTap:
            return perceptualGain(volume: volume, muted: isMuted)
        case .nativeHardware:
            // Hardware output applies master volume itself; per-app taps only apply relative app attenuation.
            return 1.0
        case .unavailable:
            return 0.0
        }
    }

    private func effectiveGainForApp(_ appID: String) -> Float {
        let master = effectiveMasterGainForSoftwareTaps()
        let appGain = perceptualGain(volume: appVolume(for: appID), muted: isAppMuted(for: appID))
        return master * appGain
    }

    private func applyCurrentGainToAllEngines() {
        guard let device = currentDevice else { return }
        switch mode {
        case .softwareTap:
            masterTapEngine.setGain(perceptualGain(volume: volume, muted: isMuted))
        case .nativeHardware:
            CoreAudioHelpers.setNativeVolume(device.id, volume: Float(volume))
            if device.hasNativeMute {
                CoreAudioHelpers.setNativeMute(device.id, muted: isMuted)
            }
        case .unavailable:
            break
        }

        // Update all active per-app taps atomically (lock-free, zero pops).
        for (appID, engine) in appTapEngines {
            engine.setGain(effectiveGainForApp(appID))
        }
    }

    // MARK: - Per-App Tap Lifecycle

    private func ensureAndUpdateAppTap(for app: AudioAppInfo) {
        guard let device = currentDevice else { return }
        let targetGain = effectiveGainForApp(app.id)

        // If this app already has a dedicated tap, update gain atomically (and scope if its PIDs changed).
        if let existing = appTapEngines[app.id] {
            existing.setGain(targetGain)
            let desiredScope = ProcessTapScope.onlyProcesses(app.processObjectIDs)
            if existing.currentScope != desiredScope || existing.targetDeviceUID != device.uid {
                do {
                    try existing.updateScope(desiredScope, targetDevice: device, currentGain: targetGain)
                    syncMasterTapExclusions()
                } catch {
                    statusError = error.localizedDescription
                }
            }
            return
        }

        // Only spin up a dedicated per-app tap once the user actually lowers or mutes the app.
        let isCustomized = isAppMuted(for: app.id) || appVolume(for: app.id) < 0.999
        guard isCustomized, !app.processObjectIDs.isEmpty else { return }

        let engine = ProcessTapEngine(label: "HDMIVolume App (\(app.name))")
        do {
            // Start at gain 0.0 -> exclude from master tap -> ramp smoothly to targetGain
            // to guarantee zero loud spike and zero double-playback during handoff.
            try engine.start(
                targetDevice: device,
                scope: .onlyProcesses(app.processObjectIDs),
                initialGain: 0.0
            )
            appTapEngines[app.id] = engine
            syncMasterTapExclusions()
            engine.setGain(targetGain)
            statusError = nil
        } catch {
            engine.stop()
            statusError = error.localizedDescription
        }
    }

    private func allPerAppTappedProcessIDs() -> [AudioObjectID] {
        var ids = Set<AudioObjectID>()
        for engine in appTapEngines.values {
            if case .onlyProcesses(let list) = engine.currentScope {
                ids.formUnion(list)
            }
        }
        return Array(ids).sorted()
    }

    private func syncMasterTapExclusions() {
        guard mode == .softwareTap, let device = currentDevice, masterTapEngine.isRunning else { return }
        let excluded = allPerAppTappedProcessIDs()
        let gain = perceptualGain(volume: volume, muted: isMuted)
        do {
            try masterTapEngine.updateScope(.globalExcluding(excluded), targetDevice: device, currentGain: gain)
        } catch {
            statusError = error.localizedDescription
        }
    }

    private func stopAllAppTaps() {
        for engine in appTapEngines.values {
            engine.stop()
        }
        appTapEngines.removeAll()
    }

    func refreshActiveApps() {
        let retainedIDs = Set(appTapEngines.keys)
            .union(appVolumes.filter { $0.value < 0.999 }.keys)
            .union(appMutes.filter { $0.value }.keys)

        let discovered = AudioProcessDiscovery.activeAudioApps(retainedAppIDs: retainedIDs)
        if self.activeApps != discovered {
            self.activeApps = discovered
        }

        // Reconcile running per-app taps with current process IDs (handles exited apps or newly spawned helpers).
        let discoveredByID = Dictionary(uniqueKeysWithValues: discovered.map { ($0.id, $0) })
        var masterExclusionsDirty = false

        for (appID, engine) in Array(appTapEngines) {
            guard let app = discoveredByID[appID], !app.processObjectIDs.isEmpty else {
                // App exited completely: tear down its tap cleanly.
                engine.stop()
                appTapEngines.removeValue(forKey: appID)
                appVolumes.removeValue(forKey: appID)
                appMutes.removeValue(forKey: appID)
                masterExclusionsDirty = true
                continue
            }

            if let device = currentDevice {
                let desiredScope = ProcessTapScope.onlyProcesses(app.processObjectIDs)
                if engine.currentScope != desiredScope || engine.targetDeviceUID != device.uid {
                    do {
                        try engine.updateScope(desiredScope, targetDevice: device, currentGain: effectiveGainForApp(appID))
                        masterExclusionsDirty = true
                    } catch {
                        // Keep existing tap if live update fails temporarily.
                    }
                }
            }
        }

        if masterExclusionsDirty {
            syncMasterTapExclusions()
        }
    }

    private func startProcessPollTimer() {
        stopProcessPollTimer()
        processPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPopoverOpen else { return }
                self.refreshActiveApps()
            }
        }
    }

    private func stopProcessPollTimer() {
        processPollTimer?.invalidate()
        processPollTimer = nil
    }

    // MARK: - State Synchronization

    private func scheduleRefresh(delayMs: UInt64, forceRestartTap: Bool) {
        pendingRefreshTask?.cancel()
        pendingRefreshTask = Task { @MainActor [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled else { return }
            self?.refreshAudioState(forceRestartTap: forceRestartTap)
        }
    }

    func refreshAudioState(forceRestartTap: Bool = false) {
        let devices = CoreAudioHelpers.outputDevices()
        self.outputDevices = devices

        guard let active = devices.first(where: { $0.isDefault }) ?? devices.first else {
            stopAllAppTaps()
            masterTapEngine.stop()
            isTapActive = false
            currentDevice = nil
            mode = .unavailable
            statusError = "No audio output device found."
            removeDeviceListeners()
            return
        }

        let deviceChanged = (currentDevice?.uid != active.uid || currentDevice?.id != active.id)
        self.currentDevice = active
        watchDevice(active.id)

        // Refresh active apps first so we have up-to-date process IDs.
        let retainedIDs = Set(appTapEngines.keys)
            .union(appVolumes.filter { $0.value < 0.999 }.keys)
            .union(appMutes.filter { $0.value }.keys)
        self.activeApps = AudioProcessDiscovery.activeAudioApps(retainedAppIDs: retainedIDs)

        if active.hasNativeVolume {
            masterTapEngine.stop()
            isTapActive = false
            mode = .nativeHardware
            statusError = nil
            syncFromNativeHardware(active)

            // Restart any customized per-app taps onto the new output device if device changed.
            if deviceChanged || forceRestartTap {
                rebuildCustomizedAppTaps(targetDevice: active)
            } else {
                for (appID, engine) in appTapEngines {
                    engine.setGain(effectiveGainForApp(appID))
                }
            }
        } else {
            mode = .softwareTap
            if deviceChanged || !defaultsHasSavedState(for: active.uid) {
                let saved = loadState(for: active.uid)
                self.volume = saved.volume
                self.isMuted = saved.muted
            }

            if deviceChanged || forceRestartTap {
                rebuildCustomizedAppTaps(targetDevice: active)
            }

            let excluded = allPerAppTappedProcessIDs()
            let desiredMasterScope = ProcessTapScope.globalExcluding(excluded)
            let needsStart = forceRestartTap
                || !masterTapEngine.isRunning
                || masterTapEngine.targetDeviceUID != active.uid

            if needsStart {
                do {
                    let gain = perceptualGain(volume: volume, muted: isMuted)
                    try masterTapEngine.start(targetDevice: active, scope: desiredMasterScope, initialGain: gain)
                    isTapActive = true
                    statusError = nil
                } catch {
                    isTapActive = false
                    statusError = error.localizedDescription
                }
            } else {
                if masterTapEngine.currentScope != desiredMasterScope {
                    try? masterTapEngine.updateScope(
                        desiredMasterScope,
                        targetDevice: active,
                        currentGain: perceptualGain(volume: volume, muted: isMuted)
                    )
                }
                applyCurrentGainToAllEngines()
                isTapActive = true
                statusError = nil
            }
        }
    }

    private func rebuildCustomizedAppTaps(targetDevice: AudioOutputDevice) {
        stopAllAppTaps()
        for app in activeApps {
            let isCustomized = isAppMuted(for: app.id) || appVolume(for: app.id) < 0.999
            guard isCustomized, !app.processObjectIDs.isEmpty else { continue }
            let engine = ProcessTapEngine(label: "HDMIVolume App (\(app.name))")
            do {
                try engine.start(
                    targetDevice: targetDevice,
                    scope: .onlyProcesses(app.processObjectIDs),
                    initialGain: effectiveGainForApp(app.id)
                )
                appTapEngines[app.id] = engine
            } catch {
                engine.stop()
            }
        }
    }

    private func syncFromNativeHardware(_ device: AudioOutputDevice) {
        if let nativeVol = CoreAudioHelpers.getNativeVolume(device.id) {
            self.volume = Double(nativeVol)
        }
        if device.hasNativeMute {
            self.isMuted = CoreAudioHelpers.getNativeMute(device.id)
        } else {
            self.isMuted = self.volume <= 0.001
        }
    }

    // MARK: - Persistence (Per Device UID)

    private func volumeKey(_ uid: String) -> String { "device.volume.\(uid)" }
    private func muteKey(_ uid: String) -> String { "device.muted.\(uid)" }

    private func defaultsHasSavedState(for uid: String) -> Bool {
        defaults.object(forKey: volumeKey(uid)) != nil
    }

    private func loadState(for uid: String) -> (volume: Double, muted: Bool) {
        let vol = defaults.object(forKey: volumeKey(uid)) as? Double ?? 0.75
        let muted = defaults.bool(forKey: muteKey(uid))
        return (min(max(vol, 0.0), 1.0), muted)
    }

    private func saveState(volume: Double, muted: Bool, for uid: String) {
        defaults.set(volume, forKey: volumeKey(uid))
        defaults.set(muted, forKey: muteKey(uid))
    }

    // MARK: - CoreAudio Listeners & Wake Recovery

    private func installSystemListeners() {
        guard !systemListenersInstalled else { return }

        let defaultBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.scheduleRefresh(delayMs: 150, forceRestartTap: true)
            }
        }
        let devicesBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.scheduleRefresh(delayMs: 250, forceRestartTap: false)
            }
        }
        let processListBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshActiveApps()
            }
        }

        var defaultAddr = CoreAudioHelpers.systemPropertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            DispatchQueue.main,
            defaultBlock
        )

        var devicesAddr = CoreAudioHelpers.systemPropertyAddress(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            DispatchQueue.main,
            devicesBlock
        )

        var processAddr = CoreAudioHelpers.systemPropertyAddress(kAudioHardwarePropertyProcessObjectList)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &processAddr,
            DispatchQueue.main,
            processListBlock
        )

        self.defaultDeviceListenerBlock = defaultBlock
        self.deviceListListenerBlock = devicesBlock
        self.processListListenerBlock = processListBlock
        self.systemListenersInstalled = true
    }

    private func removeSystemListeners() {
        guard systemListenersInstalled else { return }
        if let block = defaultDeviceListenerBlock {
            var addr = CoreAudioHelpers.systemPropertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block)
        }
        if let block = deviceListListenerBlock {
            var addr = CoreAudioHelpers.systemPropertyAddress(kAudioHardwarePropertyDevices)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block)
        }
        if let block = processListListenerBlock {
            var addr = CoreAudioHelpers.systemPropertyAddress(kAudioHardwarePropertyProcessObjectList)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block)
        }
        defaultDeviceListenerBlock = nil
        deviceListListenerBlock = nil
        processListListenerBlock = nil
        systemListenersInstalled = false
    }

    private func watchDevice(_ deviceID: AudioDeviceID) {
        guard watchedDeviceID != deviceID else { return }
        removeDeviceListeners()
        watchedDeviceID = deviceID

        let block: AudioObjectPropertyListenerBlock = { [weak self] numAddresses, addresses in
            var needsRestart = false
            var nativeVolChanged = false
            for i in 0..<Int(numAddresses) {
                let sel = addresses[i].mSelector
                if sel == kAudioDevicePropertyNominalSampleRate || sel == kAudioDevicePropertyDeviceIsAlive {
                    needsRestart = true
                } else if sel == kAudioHardwareServiceDeviceProperty_VirtualMainVolume
                            || sel == kAudioDevicePropertyVolumeScalar
                            || sel == kAudioDevicePropertyMute {
                    nativeVolChanged = true
                }
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if needsRestart {
                    self.scheduleRefresh(delayMs: 300, forceRestartTap: true)
                } else if nativeVolChanged, let dev = self.currentDevice, self.mode == .nativeHardware {
                    self.syncFromNativeHardware(dev)
                }
            }
        }

        for selector in [
            kAudioDevicePropertyNominalSampleRate,
            kAudioDevicePropertyDeviceIsAlive
        ] {
            var addr = CoreAudioHelpers.systemPropertyAddress(selector)
            if AudioObjectHasProperty(deviceID, &addr) {
                AudioObjectAddPropertyListenerBlock(deviceID, &addr, DispatchQueue.main, block)
            }
        }

        for selector in [
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyMute
        ] {
            var addr = CoreAudioHelpers.systemPropertyAddress(selector, scope: kAudioDevicePropertyScopeOutput)
            if AudioObjectHasProperty(deviceID, &addr) {
                AudioObjectAddPropertyListenerBlock(deviceID, &addr, DispatchQueue.main, block)
            }
        }

        self.devicePropertyListenerBlock = block
    }

    private func removeDeviceListeners() {
        guard watchedDeviceID != kAudioObjectUnknown, let block = devicePropertyListenerBlock else { return }
        let id = watchedDeviceID
        for selector in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyDeviceIsAlive] {
            var addr = CoreAudioHelpers.systemPropertyAddress(selector)
            AudioObjectRemovePropertyListenerBlock(id, &addr, DispatchQueue.main, block)
        }
        for selector in [
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyMute
        ] {
            var addr = CoreAudioHelpers.systemPropertyAddress(selector, scope: kAudioDevicePropertyScopeOutput)
            AudioObjectRemovePropertyListenerBlock(id, &addr, DispatchQueue.main, block)
        }
        watchedDeviceID = AudioDeviceID(kAudioObjectUnknown)
        devicePropertyListenerBlock = nil
    }

    private func installWakeObserver() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // Give HDMI display handshake a moment to settle after sleep wake.
                self?.scheduleRefresh(delayMs: 1200, forceRestartTap: true)
            }
        }
    }
}
