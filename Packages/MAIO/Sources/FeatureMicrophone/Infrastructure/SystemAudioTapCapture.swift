import CoreAudio
import Foundation
import os

public enum SystemAudioTapError: LocalizedError, Sendable {
    case tapCreationFailed(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case ioStartFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case let .tapCreationFailed(st): "无法捕获系统外放音频（错误 \(st)），请检查「仅系统录音」权限"
        case let .aggregateCreationFailed(st): "创建系统音频参考设备失败（错误 \(st)）"
        case let .ioStartFailed(st): "启动系统外放捕获失败（错误 \(st)）"
        }
    }
}

/// 基于 macOS 原生 CoreAudio Process Tap（`CATapDescription`）的全系统外放参考流捕获器（ADR-0030 / ADR-0033）。
/// 自动排除 MAIO 自身进程，避免把写向虚拟麦桥接设备或 5 秒试听的音频混入参考信号；
/// 以 Tap 原生采样率输出交错立体声 Float32（ADR-0031）：重采样与时钟漂移补偿统一在 `EchoReferencePipeline` 中完成，
/// 这里只做声道整理（单声道复制为双声道，多声道取前两路），不在回调线程做任何有损处理。
public final class SystemAudioTapCapture: @unchecked Sendable {
    private let logger: Logger
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var nativeSampleRate: Double = AudioConstants.sampleRate
    private var stereoScratch: UnsafeMutablePointer<Float>?
    private var stereoCapacityFrames: Int = 0

    public init(logger: Logger) {
        self.logger = logger
    }

    deinit {
        stop()
        stereoScratch?.deallocate()
    }

    /// 当前参考流的原生采样率（`start` 成功后有效）。
    public var sourceSampleRate: Double {
        nativeSampleRate
    }

    /// 启动捕获；`onSamples(交错立体声, 帧数, 首帧主机时间秒)` 在 CoreAudio 实时线程回调。
    public func start(onSamples: @escaping @Sendable (UnsafePointer<Float>, Int, Double) -> Void) throws {
        stop()

        let created = try createTapDescriptionAndID()
        tapID = created.tapID

        let aggID = try createAggregateDevice(tapUID: created.tapUID)
        aggregateDeviceID = aggID
        nativeSampleRate = readSampleRate(of: aggID)
        ensureScratch(capacity: 8192)

        var procID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) { [weak self] _, inData, inTime, _, _ in
            self?.handleTapBuffer(inData, time: inTime, onSamples: onSamples)
        }
        guard procStatus == noErr, let procID else {
            stop()
            throw SystemAudioTapError.ioStartFailed(procStatus)
        }
        ioProcID = procID

        let startStatus = AudioDeviceStart(aggID, procID)
        guard startStatus == noErr else {
            stop()
            throw SystemAudioTapError.ioStartFailed(startStatus)
        }
        logger.info("Process Tap 已启动（系统外放，已排除 MAIO 自身，\(Int(self.nativeSampleRate)) Hz）")
    }

    private func createTapDescriptionAndID() throws -> (tapID: AudioObjectID, tapUID: String) {
        let excluded = currentProcessAudioObjectID().map { [$0] } ?? []
        let ownBundleID = Bundle.main.bundleIdentifier

        // 优先直接绑定到当前默认物理输出设备，绝不触碰隐藏桥 MAIO Audio Bridge
        if let outUID = defaultOutputDeviceUID(),
           outUID != AudioConstants.bridgeDeviceUID,
           outUID != AudioConstants.micDeviceUID {
            let deviceTap = CATapDescription()
            deviceTap.name = "MAIO AEC Reference"
            deviceTap.deviceUID = outUID
            deviceTap.stream = 0
            deviceTap.processes = excluded
            deviceTap.isExclusive = true
            deviceTap.isMono = false
            deviceTap.isMixdown = true
            deviceTap.muteBehavior = .unmuted
            deviceTap.isPrivate = true
            if let ownBundleID {
                deviceTap.bundleIDs = [ownBundleID]
            }
            var id = AudioObjectID(kAudioObjectUnknown)
            if AudioHardwareCreateProcessTap(deviceTap, &id) == noErr, id != kAudioObjectUnknown {
                logger.info("AEC 参考流已绑定默认输出设备：\(outUID)")
                return (id, deviceTap.uuid.uuidString)
            }
        }

        // 兜底：全局立体声 Tap，按 PID + BundleID 双重排除 MAIO 自身
        let globalTap = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        globalTap.name = "MAIO AEC Reference"
        globalTap.muteBehavior = .unmuted
        globalTap.isPrivate = true
        if let ownBundleID {
            globalTap.bundleIDs = [ownBundleID]
        }
        var id = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(globalTap, &id)
        guard status == noErr, id != kAudioObjectUnknown else {
            throw SystemAudioTapError.tapCreationFailed(status)
        }
        return (id, globalTap.uuid.uuidString)
    }

    private func defaultOutputDeviceUID() -> String? {
        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var devID = AudioObjectID(kAudioObjectUnknown)
        var devSize = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &devAddr, 0, nil, &devSize, &devID,
        ) == noErr, devID != kAudioObjectUnknown else { return nil }

        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var uidRef: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(devID, &uidAddr, 0, nil, &uidSize, &uidRef) == noErr,
              let uid = uidRef?.takeRetainedValue()
        else { return nil }
        return uid as String
    }

    private func createAggregateDevice(tapUID: String) throws -> AudioObjectID {
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MAIO AEC Reference",
            kAudioAggregateDeviceUIDKey: "app.maio.audio.aec.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true,
                ],
            ],
        ]
        var aggID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
        guard status == noErr, aggID != kAudioObjectUnknown else {
            stop()
            throw SystemAudioTapError.aggregateCreationFailed(status)
        }
        return aggID
    }

    public func stop() {
        let wasActive = ioProcID != nil || aggregateDeviceID != kAudioObjectUnknown || tapID != kAudioObjectUnknown

        if let proc = ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateDeviceID, proc)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, proc)
        }
        ioProcID = nil

        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        aggregateDeviceID = kAudioObjectUnknown

        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        tapID = kAudioObjectUnknown

        if wasActive {
            logger.info("系统外放参考流捕获已停止")
        }
    }

    private func handleTapBuffer(
        _ inputData: UnsafePointer<AudioBufferList>,
        time: UnsafePointer<AudioTimeStamp>,
        onSamples: @Sendable (UnsafePointer<Float>, Int, Double) -> Void,
    ) {
        guard let stereo = stereoScratch else { return }
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard let first = abl.first, let rawData = first.mData else { return }

        let channels = max(Int(first.mNumberChannels), 1)
        let frames = min(Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels), stereoCapacityFrames)
        guard frames > 0 else { return }

        let src = rawData.assumingMemoryBound(to: Float.self)
        if abl.count >= 2, channels == 1, let rightData = abl[1].mData {
            // 非交错：两个独立缓冲
            let right = rightData.assumingMemoryBound(to: Float.self)
            for i in 0 ..< frames {
                stereo[2 * i] = src[i]
                stereo[2 * i + 1] = right[i]
            }
        } else if channels == 1 {
            for i in 0 ..< frames {
                stereo[2 * i] = src[i]
                stereo[2 * i + 1] = src[i]
            }
        } else {
            for i in 0 ..< frames {
                stereo[2 * i] = src[i * channels]
                stereo[2 * i + 1] = src[i * channels + 1]
            }
        }
        onSamples(stereo, frames, AudioIOEngine.hostSeconds(time))
    }

    private func ensureScratch(capacity: Int) {
        guard stereoCapacityFrames < capacity else { return }
        stereoScratch?.deallocate()
        stereoScratch = .allocate(capacity: capacity * 2)
        stereoCapacityFrames = capacity
    }

    private func currentProcessAudioObjectID() -> AudioObjectID? {
        var pid = ProcessInfo.processInfo.processIdentifier
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var objID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &objID,
        )
        guard status == noErr, objID != kAudioObjectUnknown else { return nil }
        return objID
    }

    private func readSampleRate(of deviceID: AudioObjectID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var rate: Float64 = AudioConstants.sampleRate
        var size = UInt32(MemoryLayout<Float64>.size)
        _ = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate)
        return rate > 1000 ? rate : AudioConstants.sampleRate
    }
}
