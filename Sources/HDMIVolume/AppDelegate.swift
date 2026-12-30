import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var audioController: AudioController?
    private var hudController: VolumeHUDController?
    private var mediaKeyMonitor: MediaKeyMonitor?
    private var launchAtLogin: LaunchAtLoginManager?
    private var statusBarController: StatusBarController?

    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure we stay menu-bar only with no Dock icon.
        NSApp.setActivationPolicy(.accessory)

        // Prevent duplicate instances running at the same time.
        if let bundleID = Bundle.main.bundleIdentifier {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            let others = running.filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }

        let audio = AudioController()
        let hud = VolumeHUDController()
        let mediaKeys = MediaKeyMonitor(audio: audio, hud: hud)
        let login = LaunchAtLoginManager()

        let statusBar = StatusBarController(
            audio: audio,
            mediaKeys: mediaKeys,
            launchAtLogin: login,
            hud: hud,
            onQuit: {
                NSApp.terminate(nil)
            }
        )

        self.audioController = audio
        self.hudController = hud
        self.mediaKeyMonitor = mediaKeys
        self.launchAtLogin = login
        self.statusBarController = statusBar

        installSignalHandlers()
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanup()
    }

    private func cleanup() {
        mediaKeyMonitor?.stop()
        statusBarController?.cleanup()
        audioController?.shutdown()
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in
            self?.cleanup()
            NSApp.terminate(nil)
        }
        term.resume()
        self.sigTermSource = term

        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intr.setEventHandler { [weak self] in
            self?.cleanup()
            NSApp.terminate(nil)
        }
        intr.resume()
        self.sigIntSource = intr
    }
}
