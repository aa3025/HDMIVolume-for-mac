import Foundation
import CoreAudio
import AudioToolbox
import Synchronization

enum ProcessTapError: LocalizedError {
    case processObjectNotFound
    case emptyProcessList
    case tapCreationFailed(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case startFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .processObjectNotFound:
            return "Could not identify this app's CoreAudio process to prevent feedback."
        case .emptyProcessList:
            return "No audio processes to tap."
        case .tapCreationFailed(let status):
            return "Could not create system audio tap (OSStatus \(status)). Check System Audio Recording permission."
        case .aggregateCreationFailed(let status):
            return "Could not create aggregate audio device (OSStatus \(status))."
        case .ioProcCreationFailed(let status):
            return "Could not register audio IO processor (OSStatus \(status))."
        case .startFailed(let status):
            return "Could not start audio processing (OSStatus \(status))."
        }
    }
}

enum ProcessTapScope: Equatable {
    /// Tap all audio processes except the listed process object IDs (always excludes our own process).
    case globalExcluding([AudioObjectID])
    /// Tap only the specified process object IDs.
    case onlyProcesses([AudioObjectID])
}

/// Real-time lock-free state shared between control thread and CoreAudio IO thread.
final class TapIOContext: @unchecked Sendable {
    let targetGainBits: Atomic<UInt32>
    let callbackCount: Atomic<UInt64>
    var currentGain: Float
    var rampCoeff: Float

    init(initialGain: Float, sampleRate: Double) {
        let clamped = min(max(initialGain, 0), 1)
        self.targetGainBits = Atomic<UInt32>(clamped.bitPattern)
        self.callbackCount = Atomic<UInt64>(0)
        self.currentGain = clamped
        // ~5 ms exponential smoothing time constant to eliminate clicks and pops.
        let sr = max(sampleRate, 8_000.0)
        self.rampCoeff = Float(1.0 - exp(-1.0 / (0.005 * sr)))
    }

    func setTargetGain(_ gain: Float) {
        let clamped = min(max(gain, 0), 1)
        targetGainBits.store(clamped.bitPattern, ordering: .relaxed)
    }

    @inline(__always)
    func loadTargetGain() -> Float {
        Float(bitPattern: targetGainBits.load(ordering: .relaxed))
    }
}

/// CoreAudio IOProc callback. Runs on the real-time audio thread:
/// no allocations, no locks, no Objective-C/Swift runtime calls.
private func tapAudioIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let rawCtx = inClientData else {
        zeroOutput(outOutputData)
        return noErr
    }
    let ctx = Unmanaged<TapIOContext>.fromOpaque(rawCtx).takeUnretainedValue()
    ctx.callbackCount.wrappingAdd(1, ordering: .relaxed)

    let outList = UnsafeMutableAudioBufferListPointer(outOutputData)
    guard !outList.isEmpty else { return noErr }

    let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
    guard !inList.isEmpty else {
        zeroOutput(outOutputData)
        return noErr
    }

    let floatSize = MemoryLayout<Float>.size
    guard let firstOut = outList.first, firstOut.mNumberChannels > 0, firstOut.mDataByteSize > 0 else {
        return noErr
    }
    let outFrames = Int(firstOut.mDataByteSize) / (Int(firstOut.mNumberChannels) * floatSize)
    guard outFrames > 0 else { return noErr }

    guard let firstIn = inList.first, firstIn.mNumberChannels > 0, firstIn.mDataByteSize > 0 else {
        zeroOutput(outOutputData)
        return noErr
    }
    let inFrames = Int(firstIn.mDataByteSize) / (Int(firstIn.mNumberChannels) * floatSize)
    let frameCount = min(inFrames, outFrames)

    let targetGain = ctx.loadTargetGain()
    let coeff = ctx.rampCoeff
    var gain = ctx.currentGain

    // Fast path: 1 interleaved buffer in -> 1 interleaved buffer out.
    if inList.count == 1 && outList.count == 1,
       let inRaw = firstIn.mData,
       let outRaw = firstOut.mData {
        let inCh = Int(firstIn.mNumberChannels)
        let outCh = Int(firstOut.mNumberChannels)
        let inPtr = inRaw.assumingMemoryBound(to: Float.self)
        let outPtr = outRaw.assumingMemoryBound(to: Float.self)

        if inCh == outCh {
            for f in 0..<frameCount {
                gain += (targetGain - gain) * coeff
                let base = f * inCh
                for c in 0..<inCh {
                    let s = inPtr[base + c]
                    outPtr[base + c] = s.isFinite ? (s * gain) : 0
                }
            }
        } else {
            for f in 0..<frameCount {
                gain += (targetGain - gain) * coeff
                let inBase = f * inCh
                let outBase = f * outCh
                for c in 0..<outCh {
                    let srcCh = c < inCh ? c : (inCh == 1 ? 0 : -1)
                    if srcCh >= 0 {
                        let s = inPtr[inBase + srcCh]
                        outPtr[outBase + c] = s.isFinite ? (s * gain) : 0
                    } else {
                        outPtr[outBase + c] = 0
                    }
                }
            }
        }

        if frameCount < outFrames {
            let startSample = frameCount * outCh
            let totalSamples = outFrames * outCh
            for i in startSample..<totalSamples {
                outPtr[i] = 0
            }
        }

        if abs(targetGain - gain) < 1e-6 { gain = targetGain }
        ctx.currentGain = gain
        return noErr
    }

    // General path: handles non-interleaved <-> interleaved combinations and multi-channel HDMI outputs.
    let inInterleaved = (inList.count == 1 && Int(firstIn.mNumberChannels) > 1)
    let inTotalCh = inInterleaved ? Int(firstIn.mNumberChannels) : inList.count

    let outInterleaved = (outList.count == 1 && Int(firstOut.mNumberChannels) > 1)
    let outTotalCh = outInterleaved ? Int(firstOut.mNumberChannels) : outList.count

    for f in 0..<frameCount {
        gain += (targetGain - gain) * coeff

        for c in 0..<outTotalCh {
            let sample: Float
            let srcCh = c < inTotalCh ? c : (inTotalCh == 1 ? 0 : -1)
            if srcCh >= 0 {
                if inInterleaved {
                    if let base = firstIn.mData?.assumingMemoryBound(to: Float.self) {
                        let v = base[f * inTotalCh + srcCh]
                        sample = v.isFinite ? (v * gain) : 0
                    } else {
                        sample = 0
                    }
                } else {
                    if let base = inList[srcCh].mData?.assumingMemoryBound(to: Float.self) {
                        let v = base[f]
                        sample = v.isFinite ? (v * gain) : 0
                    } else {
                        sample = 0
                    }
                }
            } else {
                sample = 0
            }

            if outInterleaved {
                if let base = firstOut.mData?.assumingMemoryBound(to: Float.self) {
                    base[f * outTotalCh + c] = sample
                }
            } else {
                if let base = outList[c].mData?.assumingMemoryBound(to: Float.self) {
                    base[f] = sample
                }
            }
        }
    }

    if frameCount < outFrames {
        for f in frameCount..<outFrames {
            for c in 0..<outTotalCh {
                if outInterleaved {
                    if let base = firstOut.mData?.assumingMemoryBound(to: Float.self) {
                        base[f * outTotalCh + c] = 0
                    }
                } else {
                    if let base = outList[c].mData?.assumingMemoryBound(to: Float.self) {
                        base[f] = 0
                    }
                }
            }
        }
    }

    if abs(targetGain - gain) < 1e-6 { gain = targetGain }
    ctx.currentGain = gain
    return noErr
}

@inline(__always)
private func zeroOutput(_ outOutputData: UnsafeMutablePointer<AudioBufferList>) {
    let outList = UnsafeMutableAudioBufferListPointer(outOutputData)
    for buf in outList {
        if let data = buf.mData, buf.mDataByteSize > 0 {
            memset(data, 0, Int(buf.mDataByteSize))
        }
    }
}

/// Manages a macOS CoreAudio Process Tap + private Aggregate Device to provide
/// smooth software volume control for either global audio (excluding specified processes)
/// or a specific app's process list.
final class ProcessTapEngine {
    private let label: String
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var tapUUID: UUID?
    private var aggregateDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var context: TapIOContext?
    private var unmanagedContext: Unmanaged<TapIOContext>?

    private(set) var targetDeviceUID: String?
    private(set) var currentScope: ProcessTapScope?
    private(set) var isRunning: Bool = false

    init(label: String = "HDMIVolume Tap") {
        self.label = label
    }

    var callbackCount: UInt64 {
        context?.callbackCount.load(ordering: .relaxed) ?? 0
    }

    func setGain(_ gain: Float) {
        context?.setTargetGain(gain)
    }

    private func buildDescription(scope: ProcessTapScope, uuid: UUID) throws -> CATapDescription {
        guard let myProcessObject = CoreAudioHelpers.currentProcessAudioObjectID() else {
            throw ProcessTapError.processObjectNotFound
        }

        let tapDesc: CATapDescription
        switch scope {
        case .globalExcluding(let extraExcluded):
            var excluded = Set(extraExcluded)
            excluded.insert(myProcessObject)
            tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: Array(excluded).sorted())
        case .onlyProcesses(let included):
            let filtered = Array(Set(included).subtracting([myProcessObject])).sorted()
            guard !filtered.isEmpty else {
                throw ProcessTapError.emptyProcessList
            }
            tapDesc = CATapDescription(stereoMixdownOfProcesses: filtered)
        }

        tapDesc.uuid = uuid
        tapDesc.name = label
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped
        return tapDesc
    }

    func start(targetDevice: AudioOutputDevice, scope: ProcessTapScope, initialGain: Float) throws {
        stop()

        let uuid = UUID()
        let tapDesc = try buildDescription(scope: scope, uuid: uuid)

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard tapStatus == noErr, newTapID != kAudioObjectUnknown else {
            throw ProcessTapError.tapCreationFailed(tapStatus)
        }
        self.tapID = newTapID
        self.tapUUID = uuid

        let aggregateUID = "com.local.HDMIVolume.aggregate.\(UUID().uuidString)"
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: label,
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: targetDevice.uid
                ]
            ],
            kAudioAggregateDeviceMainSubDeviceKey: targetDevice.uid,
            kAudioAggregateDeviceClockDeviceKey: targetDevice.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        var newAggID = AudioDeviceID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(description as CFDictionary, &newAggID)
        guard aggStatus == noErr, newAggID != kAudioObjectUnknown else {
            stop()
            throw ProcessTapError.aggregateCreationFailed(aggStatus)
        }
        self.aggregateDeviceID = newAggID

        let sampleRate = CoreAudioHelpers.nominalSampleRate(newAggID)
        let ctx = TapIOContext(initialGain: initialGain, sampleRate: sampleRate)
        let unmanaged = Unmanaged.passRetained(ctx)
        self.context = ctx
        self.unmanagedContext = unmanaged

        var newIOProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcID(
            newAggID,
            tapAudioIOProc,
            unmanaged.toOpaque(),
            &newIOProcID
        )
        guard procStatus == noErr, let validProcID = newIOProcID else {
            stop()
            throw ProcessTapError.ioProcCreationFailed(procStatus)
        }
        self.ioProcID = validProcID

        let startStatus = AudioDeviceStart(newAggID, validProcID)
        guard startStatus == noErr else {
            stop()
            throw ProcessTapError.startFailed(startStatus)
        }

        self.targetDeviceUID = targetDevice.uid
        self.currentScope = scope
        self.isRunning = true
    }

    /// Attempts to update the tap's included/excluded process list live via `kAudioTapPropertyDescription`
    /// without restarting the aggregate device. Falls back to restarting if live update is unsupported.
    func updateScope(_ newScope: ProcessTapScope, targetDevice: AudioOutputDevice, currentGain: Float) throws {
        guard isRunning, tapID != kAudioObjectUnknown, let uuid = tapUUID else {
            try start(targetDevice: targetDevice, scope: newScope, initialGain: currentGain)
            return
        }
        if currentScope == newScope && targetDeviceUID == targetDevice.uid {
            return
        }

        let updatedDesc = try buildDescription(scope: newScope, uuid: uuid)
        var unmanagedDesc = Unmanaged.passUnretained(updatedDesc)
        let size = UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size)
        var addr = CoreAudioHelpers.systemPropertyAddress(kAudioTapPropertyDescription)
        let status = AudioObjectSetPropertyData(tapID, &addr, 0, nil, size, &unmanagedDesc)
        if status == noErr {
            self.currentScope = newScope
        } else {
            try start(targetDevice: targetDevice, scope: newScope, initialGain: currentGain)
        }
    }

    func stop() {
        let aggID = aggregateDeviceID
        if aggID != kAudioObjectUnknown {
            if let procID = ioProcID {
                _ = AudioDeviceStop(aggID, procID)
                _ = AudioDeviceDestroyIOProcID(aggID, procID)
                ioProcID = nil
            }
            _ = AudioHardwareDestroyAggregateDevice(aggID)
            aggregateDeviceID = AudioDeviceID(kAudioObjectUnknown)
        }

        if tapID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }

        if let unmanaged = unmanagedContext {
            unmanaged.release()
            unmanagedContext = nil
        }
        context = nil
        tapUUID = nil
        targetDeviceUID = nil
        currentScope = nil
        isRunning = false
    }

    deinit {
        stop()
    }
}
