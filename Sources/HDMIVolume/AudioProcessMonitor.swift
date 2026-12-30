import Foundation
import AppKit
import CoreAudio
import Darwin
import UniformTypeIdentifiers

struct AudioAppInfo: Identifiable, Equatable {
    /// Stable grouping identifier (parent app bundle ID, or fallback `pid:<n>`).
    let id: String
    let name: String
    let bundleID: String?
    let icon: NSImage?
    /// All CoreAudio process object IDs belonging to this app (including helper processes).
    let processObjectIDs: [AudioObjectID]
    /// True if at least one of this app's processes is actively outputting audio right now.
    let isOutputtingAudio: Bool

    static func == (lhs: AudioAppInfo, rhs: AudioAppInfo) -> Bool {
        lhs.id == rhs.id
            && lhs.name == rhs.name
            && lhs.bundleID == rhs.bundleID
            && lhs.processObjectIDs == rhs.processObjectIDs
            && lhs.isOutputtingAudio == rhs.isOutputtingAudio
    }
}

@MainActor
enum AudioProcessDiscovery {
    private static let ignoredBundlePrefixes: [String] = [
        "com.local.HDMIVolume",
        "com.apple.audio.",
        "com.apple.audiomxd",
        "com.apple.mediaremoted",
        "com.apple.cmio.",
        "com.apple.CoreSpeech",
        "com.apple.accessibility.heard",
        "com.apple.assistantd"
    ]

    /// Returns grouped user-facing apps that currently have audio processes.
    /// Includes apps actively outputting audio, plus any app whose `id` is in `retainedAppIDs`
    /// (for example, apps with a custom per-app volume/mute while still running).
    static func activeAudioApps(retainedAppIDs: Set<String> = []) -> [AudioAppInfo] {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let processObjects = allAudioProcessObjectIDs()
        guard !processObjects.isEmpty else { return [] }

        let runningApps = NSWorkspace.shared.runningApplications
        let regularApps = runningApps.filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }

        struct Bucket {
            var name: String
            var bundleID: String?
            var icon: NSImage?
            var objectIDs: [AudioObjectID] = []
            var isOutputting: Bool = false
        }

        var buckets: [String: Bucket] = [:]

        for objID in processObjects {
            guard let pid = processPID(objID), pid > 0, pid != myPID else { continue }
            let rawBundle = processBundleID(objID) ?? ""

            if ignoredBundlePrefixes.contains(where: { rawBundle == $0 || rawBundle.hasPrefix($0) }) {
                continue
            }

            let isOutputting = isProcessRunningOutput(objID)
            let resolved = resolveOwnerApp(
                pid: pid,
                rawBundleID: rawBundle,
                runningApps: runningApps,
                regularApps: regularApps
            )

            // Skip anonymous system daemons unless they are actively outputting audio.
            if resolved.isDaemonLike && !isOutputting && !retainedAppIDs.contains(resolved.key) {
                continue
            }

            if var existing = buckets[resolved.key] {
                existing.objectIDs.append(objID)
                existing.isOutputting = existing.isOutputting || isOutputting
                if existing.icon == nil, let icon = resolved.icon {
                    existing.icon = icon
                }
                buckets[resolved.key] = existing
            } else {
                buckets[resolved.key] = Bucket(
                    name: resolved.name,
                    bundleID: resolved.bundleID,
                    icon: resolved.icon,
                    objectIDs: [objID],
                    isOutputting: isOutputting
                )
            }
        }

        let results: [AudioAppInfo] = buckets.compactMap { key, bucket in
            guard bucket.isOutputting || retainedAppIDs.contains(key) else { return nil }
            return AudioAppInfo(
                id: key,
                name: bucket.name,
                bundleID: bucket.bundleID,
                icon: bucket.icon,
                processObjectIDs: bucket.objectIDs.sorted(),
                isOutputtingAudio: bucket.isOutputting
            )
        }

        return results.sorted { lhs, rhs in
            if lhs.isOutputtingAudio != rhs.isOutputtingAudio {
                return lhs.isOutputtingAudio && !rhs.isOutputtingAudio
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    // MARK: - CoreAudio Process Queries

    static func allAudioProcessObjectIDs() -> [AudioObjectID] {
        var addr = CoreAudioHelpers.systemPropertyAddress(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    private static func processPID(_ objID: AudioObjectID) -> pid_t? {
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        var addr = CoreAudioHelpers.systemPropertyAddress(kAudioProcessPropertyPID)
        guard AudioObjectGetPropertyData(objID, &addr, 0, nil, &size, &pid) == noErr else { return nil }
        return pid
    }

    private static func processBundleID(_ objID: AudioObjectID) -> String? {
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = CoreAudioHelpers.systemPropertyAddress(kAudioProcessPropertyBundleID)
        guard AudioObjectGetPropertyData(objID, &addr, 0, nil, &size, &unmanaged) == noErr,
              let cf = unmanaged?.takeRetainedValue() else {
            return nil
        }
        return cf as String
    }

    private static func isProcessRunningOutput(_ objID: AudioObjectID) -> Bool {
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = CoreAudioHelpers.systemPropertyAddress(kAudioProcessPropertyIsRunningOutput)
        guard AudioObjectGetPropertyData(objID, &addr, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }

    // MARK: - Helper-to-Parent App Resolution

    private struct ResolvedApp {
        let key: String
        let name: String
        let bundleID: String?
        let icon: NSImage?
        let isDaemonLike: Bool
    }

    private static func resolveOwnerApp(
        pid: pid_t,
        rawBundleID: String,
        runningApps: [NSRunningApplication],
        regularApps: [NSRunningApplication]
    ) -> ResolvedApp {
        // 1. Direct regular NSRunningApplication match.
        if let direct = NSRunningApplication(processIdentifier: pid),
           direct.activationPolicy == .regular,
           let bid = direct.bundleIdentifier {
            return ResolvedApp(
                key: bid,
                name: direct.localizedName ?? bid,
                bundleID: bid,
                icon: direct.icon,
                isDaemonLike: false
            )
        }

        // 2. Walk up BSD parent PIDs (handles Chromium/Edge/Chrome/Teams/Electron helpers).
        var curPID = pid
        for _ in 0..<8 {
            guard let ppid = parentPID(of: curPID), ppid > 1, ppid != curPID else { break }
            if let parentApp = NSRunningApplication(processIdentifier: ppid),
               parentApp.activationPolicy == .regular,
               let bid = parentApp.bundleIdentifier {
                return ResolvedApp(
                    key: bid,
                    name: parentApp.localizedName ?? bid,
                    bundleID: bid,
                    icon: parentApp.icon,
                    isDaemonLike: false
                )
            }
            curPID = ppid
        }

        // 3. Match helper bundle ID prefix against running regular apps (handles XPC helpers).
        if !rawBundleID.isEmpty {
            let lowerRaw = rawBundleID.lowercased()
            // Safari WebKit audio helpers
            if lowerRaw.hasPrefix("com.apple.webkit.") {
                if let safari = regularApps.first(where: { $0.bundleIdentifier == "com.apple.Safari" }) {
                    return ResolvedApp(
                        key: "com.apple.Safari",
                        name: safari.localizedName ?? "Safari",
                        bundleID: "com.apple.Safari",
                        icon: safari.icon,
                        isDaemonLike: false
                    )
                }
            }

            if let matched = regularApps
                .compactMap({ app -> (NSRunningApplication, String)? in
                    guard let bid = app.bundleIdentifier else { return nil }
                    return (app, bid)
                })
                .filter({ lowerRaw == $0.1.lowercased() || lowerRaw.hasPrefix($0.1.lowercased() + ".") })
                .max(by: { $0.1.count < $1.1.count }) {
                return ResolvedApp(
                    key: matched.1,
                    name: matched.0.localizedName ?? matched.1,
                    bundleID: matched.1,
                    icon: matched.0.icon,
                    isDaemonLike: false
                )
            }
        }

        // 4. Fallback to any NSRunningApplication for this PID (e.g. menu bar apps).
        if let direct = NSRunningApplication(processIdentifier: pid) {
            let bid = direct.bundleIdentifier ?? (rawBundleID.isEmpty ? nil : rawBundleID)
            let name = direct.localizedName ?? friendlyName(from: bid ?? processName(of: pid) ?? "App")
            return ResolvedApp(
                key: bid ?? "pid:\(pid)",
                name: name,
                bundleID: bid,
                icon: direct.icon,
                isDaemonLike: false
            )
        }

        // 5. Standalone CLI / daemon process (e.g. python, mpv, ffplay, systemsoundserverd).
        let procName = processName(of: pid)
        let labelSource = !rawBundleID.isEmpty ? rawBundleID : (procName ?? "Process \(pid)")
        let friendly = friendlyName(from: labelSource)
        let key = !rawBundleID.isEmpty ? rawBundleID : "pid:\(pid)"
        let genericIcon = NSWorkspace.shared.icon(for: .applicationBundle)
        return ResolvedApp(
            key: key,
            name: friendly,
            bundleID: rawBundleID.isEmpty ? nil : rawBundleID,
            icon: genericIcon,
            isDaemonLike: true
        )
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard ret == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    private static func processName(of pid: pid_t) -> String? {
        var buf = [UInt8](repeating: 0, count: 256)
        let len = proc_name(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        let slice = buf.prefix(Int(len)).prefix { $0 != 0 }
        return String(decoding: slice, as: UTF8.self)
    }

    private static func friendlyName(from raw: String) -> String {
        if raw == "systemsoundserverd" {
            return "System Sounds"
        }
        let parts = raw.split(separator: ".").map(String.init)
        if let last = parts.last, !last.isEmpty {
            if last.lowercased() == "helper" && parts.count >= 2 {
                return parts[parts.count - 2].capitalized
            }
            return last.prefix(1).uppercased() + last.dropFirst()
        }
        return raw
    }
}
