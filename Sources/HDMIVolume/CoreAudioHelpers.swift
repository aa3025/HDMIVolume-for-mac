import Foundation
import CoreAudio
import AudioToolbox

struct AudioOutputDevice: Identifiable, Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transportType: UInt32
    let hasNativeVolume: Bool
    let hasNativeMute: Bool
    let isDefault: Bool

    var transportLabel: String {
        switch transportType {
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        default: return "Audio"
        }
    }

    var symbolName: String {
        switch transportType {
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return "display"
        case kAudioDeviceTransportTypeBuiltIn:
            return "hifispeaker.fill"
        case kAudioDeviceTransportTypeUSB:
            return "cable.connector"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return "headphones"
        case kAudioDeviceTransportTypeAirPlay:
            return "airplayaudio"
        default:
            return "speaker.wave.2"
        }
    }
}

enum CoreAudioHelpers {
    static func systemPropertyAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = systemPropertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    @discardableResult
    static func setDefaultOutputDevice(_ deviceID: AudioDeviceID) -> Bool {
        var id = deviceID
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = systemPropertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            size,
            &id
        )
        return status == noErr
    }

    static func currentProcessAudioObjectID() -> AudioObjectID? {
        var pid = ProcessInfo.processInfo.processIdentifier
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = systemPropertyAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &objectID
        )
        guard status == noErr, objectID != kAudioObjectUnknown else { return nil }
        return objectID
    }

    static func allDeviceIDs() -> [AudioDeviceID] {
        var addr = systemPropertyAddress(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    static func stringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = systemPropertyAddress(selector)
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &unmanaged)
        guard status == noErr, let cf = unmanaged?.takeRetainedValue() else { return nil }
        return cf as String
    }

    static func uint32Property(
        _ deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> UInt32? {
        var addr = systemPropertyAddress(selector, scope: scope, element: element)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    static func nominalSampleRate(_ deviceID: AudioDeviceID) -> Double {
        var addr = systemPropertyAddress(kAudioDevicePropertyNominalSampleRate)
        var rate: Double = 48_000.0
        var size = UInt32(MemoryLayout<Double>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate)
        return (status == noErr && rate > 0) ? rate : 48_000.0
    }

    static func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool {
        (uint32Property(deviceID, selector: kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0
    }

    static func outputChannelCount(_ deviceID: AudioDeviceID) -> Int {
        var addr = systemPropertyAddress(
            kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeOutput
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw)
        guard status == noErr else { return 0 }
        let listPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func isPrivateOrInternalAggregate(_ deviceID: AudioDeviceID) -> Bool {
        if let uid = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID),
           uid.hasPrefix("com.local.HDMIVolume.aggregate") {
            return true
        }
        return false
    }

    static func hasNativeVolumeControl(_ deviceID: AudioDeviceID) -> Bool {
        var virtualAddr = systemPropertyAddress(
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            scope: kAudioDevicePropertyScopeOutput
        )
        if AudioObjectHasProperty(deviceID, &virtualAddr) {
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(deviceID, &virtualAddr, &settable) == noErr, settable.boolValue {
                return true
            }
        }
        for channel: UInt32 in [0, 1] {
            var scalarAddr = systemPropertyAddress(
                kAudioDevicePropertyVolumeScalar,
                scope: kAudioDevicePropertyScopeOutput,
                element: channel
            )
            if AudioObjectHasProperty(deviceID, &scalarAddr) {
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(deviceID, &scalarAddr, &settable) == noErr, settable.boolValue {
                    return true
                }
            }
        }
        return false
    }

    static func hasNativeMuteControl(_ deviceID: AudioDeviceID) -> Bool {
        for channel: UInt32 in [0, 1] {
            var muteAddr = systemPropertyAddress(
                kAudioDevicePropertyMute,
                scope: kAudioDevicePropertyScopeOutput,
                element: channel
            )
            if AudioObjectHasProperty(deviceID, &muteAddr) {
                var settable: DarwinBoolean = false
                if AudioObjectIsPropertySettable(deviceID, &muteAddr, &settable) == noErr, settable.boolValue {
                    return true
                }
            }
        }
        return false
    }

    static func getNativeVolume(_ deviceID: AudioDeviceID) -> Float? {
        var virtualAddr = systemPropertyAddress(
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            scope: kAudioDevicePropertyScopeOutput
        )
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        if AudioObjectHasProperty(deviceID, &virtualAddr),
           AudioObjectGetPropertyData(deviceID, &virtualAddr, 0, nil, &size, &vol) == noErr {
            return min(max(vol, 0), 1)
        }
        for channel: UInt32 in [0, 1] {
            var addr = systemPropertyAddress(
                kAudioDevicePropertyVolumeScalar,
                scope: kAudioDevicePropertyScopeOutput,
                element: channel
            )
            if AudioObjectHasProperty(deviceID, &addr),
               AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &vol) == noErr {
                return min(max(vol, 0), 1)
            }
        }
        return nil
    }

    static func setNativeVolume(_ deviceID: AudioDeviceID, volume: Float) {
        var clamped = Float32(min(max(volume, 0), 1))
        let size = UInt32(MemoryLayout<Float32>.size)

        var virtualAddr = systemPropertyAddress(
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            scope: kAudioDevicePropertyScopeOutput
        )
        if AudioObjectHasProperty(deviceID, &virtualAddr) {
            var settable: DarwinBoolean = false
            if AudioObjectIsPropertySettable(deviceID, &virtualAddr, &settable) == noErr, settable.boolValue {
                _ = AudioObjectSetPropertyData(deviceID, &virtualAddr, 0, nil, size, &clamped)
                return
            }
        }

        for channel: UInt32 in [0, 1, 2] {
            var addr = systemPropertyAddress(
                kAudioDevicePropertyVolumeScalar,
                scope: kAudioDevicePropertyScopeOutput,
                element: channel
            )
            var settable: DarwinBoolean = false
            if AudioObjectHasProperty(deviceID, &addr),
               AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr,
               settable.boolValue {
                _ = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &clamped)
            }
        }
    }

    static func getNativeMute(_ deviceID: AudioDeviceID) -> Bool {
        for channel: UInt32 in [0, 1] {
            var addr = systemPropertyAddress(
                kAudioDevicePropertyMute,
                scope: kAudioDevicePropertyScopeOutput,
                element: channel
            )
            var muted: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectHasProperty(deviceID, &addr),
               AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &muted) == noErr {
                return muted != 0
            }
        }
        return false
    }

    static func setNativeMute(_ deviceID: AudioDeviceID, muted: Bool) {
        var value: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        for channel: UInt32 in [0, 1, 2] {
            var addr = systemPropertyAddress(
                kAudioDevicePropertyMute,
                scope: kAudioDevicePropertyScopeOutput,
                element: channel
            )
            var settable: DarwinBoolean = false
            if AudioObjectHasProperty(deviceID, &addr),
               AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr,
               settable.boolValue {
                _ = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &value)
            }
        }
    }

    static func outputDevices() -> [AudioOutputDevice] {
        let defaultID = defaultOutputDeviceID()
        return allDeviceIDs().compactMap { id -> AudioOutputDevice? in
            guard !isPrivateOrInternalAggregate(id) else { return nil }
            guard outputChannelCount(id) > 0 else { return nil }
            guard let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, selector: kAudioObjectPropertyName) else {
                return nil
            }
            let transport = uint32Property(id, selector: kAudioDevicePropertyTransportType) ?? 0
            return AudioOutputDevice(
                id: id,
                uid: uid,
                name: name,
                transportType: transport,
                hasNativeVolume: hasNativeVolumeControl(id),
                hasNativeMute: hasNativeMuteControl(id),
                isDefault: id == defaultID
            )
        }
    }
}
