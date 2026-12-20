import AudioToolbox
import CoreAudio
import Foundation
import os

public enum AudioIOEngineError: LocalizedError, Sendable {
    case inputDeviceNotFound
    case bridgeDeviceNotFound
    case audioUnitFailed(String, OSStatus)

    public var errorDescription: String? {
        switch self {
        case .inputDeviceNotFound: "找不到选中的物理麦克风"
        case .bridgeDeviceNotFound: "找不到 MAIO 虚拟麦克风桥接设备，请确认驱动已安装"
        case let .audioUnitFailed(step, status): "音频引擎启动失败（\(step): \(status)）"
        }
    }
}

/// 实时音频 I/O 引擎：
/// - 输入端：AUHAL 绑定任意真实物理麦克风，内置硬件格式与采样率转换，输出 48 kHz 单声道 Float32；
/// - 中间层：`AudioProcessingKernel`（实时 DSP + 可视化探针 + ASRC）；
/// - 输出端：CoreAudio IOProc 绑定内置隐藏桥 `app.maio.audio.bridge`，驱动侧直连「MAIO 麦克风」。
public final class AudioIOEngine: @unchecked Sendable {
    private let kernel: AudioProcessingKernel
    private let catalog: AudioDeviceCatalog
    private let logger: Logger
    private let systemTap: SystemAudioTapCapture

    private var inputUnit: AudioUnit?
    private var inputScratch: UnsafeMutablePointer<Float>?
    private var inputScratchCapacity: Int = 0
    private var bridgeDeviceID: AudioObjectID = kAudioObjectUnknown
    private var bridgeIOProcID: AudioDeviceIOProcID?
    private var outputScratch: UnsafeMutablePointer<Float>?
    private var outputScratchCapacity: Int = 0
    private var isRunning = false

    public init(kernel: AudioProcessingKernel, catalog: AudioDeviceCatalog, logger: Logger) {
        self.kernel = kernel
        self.catalog = catalog
        self.logger = logger
        systemTap = SystemAudioTapCapture(logger: logger)
    }

    deinit {
        stop()
        inputScratch?.deallocate()
        outputScratch?.deallocate()
    }

    public func start(inputDeviceUID: String) throws {
        stop()
        guard let inDeviceID = catalog.deviceID(forUID: inputDeviceUID) else {
            throw AudioIOEngineError.inputDeviceNotFound
        }
        guard let bridgeID = catalog.deviceID(forUID: AudioConstants.bridgeDeviceUID) else {
            throw AudioIOEngineError.bridgeDeviceNotFound
        }

        ensureScratchBuffers(capacity: 4096)
        kernel.start()

        do {
            try startInputUnit(deviceID: inDeviceID)
            try startBridgeOutput(deviceID: bridgeID)
            isRunning = true
            logger.info("音频引擎已启动：input=\(inputDeviceUID) → MAIO 麦克风")
        } catch {
            stop()
            throw error
        }
    }

    public func setReferenceTapEnabled(_ enabled: Bool) throws {
        guard isRunning else {
            systemTap.stop()
            return
        }
        if enabled {
            let k = kernel
            try systemTap.start { samples, frames, hostSeconds in
                k.pushReferenceSamples(interleaved: samples, frames: frames, hostSeconds: hostSeconds)
            }
            kernel.configureReference(sourceSampleRate: systemTap.sourceSampleRate)
        } else {
            systemTap.stop()
        }
    }

    public func stop() {
        let wasRunning = isRunning || inputUnit != nil || bridgeIOProcID != nil
        isRunning = false
        systemTap.stop()

        if let proc = bridgeIOProcID, bridgeDeviceID != kAudioObjectUnknown {
            AudioDeviceStop(bridgeDeviceID, proc)
            AudioDeviceDestroyIOProcID(bridgeDeviceID, proc)
        }
        bridgeIOProcID = nil
        bridgeDeviceID = kAudioObjectUnknown

        if let unit = inputUnit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        inputUnit = nil
        kernel.stop()

        if wasRunning {
            logger.info("音频引擎已停止")
        }
    }

    private func ensureScratchBuffers(capacity: Int) {
        if inputScratchCapacity < capacity {
            inputScratch?.deallocate()
            inputScratch = .allocate(capacity: capacity)
            inputScratchCapacity = capacity
        }
        if outputScratchCapacity < capacity {
            outputScratch?.deallocate()
            outputScratch = .allocate(capacity: capacity)
            outputScratchCapacity = capacity
        }
    }

    private func startInputUnit(deviceID: AudioObjectID) throws {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0,
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw AudioIOEngineError.audioUnitFailed("FindAUHAL", -1)
        }
        var unit: AudioUnit?
        try check(AudioComponentInstanceNew(comp, &unit), step: "NewAUHAL")
        guard let unit else { throw AudioIOEngineError.audioUnitFailed("NewAUHAL", -1) }
        inputUnit = unit

        var enableInput: UInt32 = 1
        var disableOutput: UInt32 = 0
        try check(AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
            &enableInput, UInt32(MemoryLayout<UInt32>.size),
        ), step: "EnableInput")
        try check(AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
            &disableOutput, UInt32(MemoryLayout<UInt32>.size),
        ), step: "DisableOutput")

        var devID = deviceID
        try check(AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &devID, UInt32(MemoryLayout<AudioObjectID>.size),
        ), step: "SetInputDevice")

        var format = monoFloat48kFormat()
        try check(AudioUnitSetProperty(
            unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
            &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
        ), step: "SetStreamFormat")

        var maxFrames: UInt32 = 4096
        _ = AudioUnitSetProperty(
            unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
            &maxFrames, UInt32(MemoryLayout<UInt32>.size),
        )

        try configureInputCallback(on: unit)
        try check(AudioUnitInitialize(unit), step: "InitAUHAL")
        try check(AudioOutputUnitStart(unit), step: "StartAUHAL")
    }

    private func configureInputCallback(on unit: AudioUnit) throws {
        var callback = AURenderCallbackStruct(
            inputProc: { refCon, actionFlags, timeStamp, busNumber, numberFrames, _ in
                let engine = Unmanaged<AudioIOEngine>.fromOpaque(refCon).takeUnretainedValue()
                return engine.handleInputCallback(
                    actionFlags: actionFlags,
                    timeStamp: timeStamp,
                    busNumber: busNumber,
                    numberFrames: numberFrames,
                )
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque(),
        )
        try check(AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
            &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size),
        ), step: "SetInputCallback")
    }

    private func startBridgeOutput(deviceID: AudioObjectID) throws {
        bridgeDeviceID = deviceID
        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, nil) { [weak self] _, _, _, outData, _ in
            self?.renderBridgeOutput(outData)
        }
        try check(status, step: "CreateBridgeIOProc")
        bridgeIOProcID = procID
        try check(AudioDeviceStart(deviceID, procID), step: "StartBridgeIO")
    }

    fileprivate func handleInputCallback(
        actionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timeStamp: UnsafePointer<AudioTimeStamp>,
        busNumber: UInt32,
        numberFrames: UInt32,
    ) -> OSStatus {
        guard let unit = inputUnit, let scratch = inputScratch else { return noErr }
        let frames = min(Int(numberFrames), inputScratchCapacity)
        guard frames > 0 else { return noErr }

        var bufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
                mData: scratch,
            ),
        )
        let status = AudioUnitRender(unit, actionFlags, timeStamp, busNumber, UInt32(frames), &bufferList)
        guard status == noErr else { return status }

        kernel.pushInputSamples(scratch, count: frames, hostSeconds: Self.hostSeconds(timeStamp))
        return noErr
    }

    private func renderBridgeOutput(_ outputData: UnsafeMutablePointer<AudioBufferList>) {
        guard let scratch = outputScratch else { return }
        let abl = UnsafeMutableAudioBufferListPointer(outputData)
        guard let first = abl.first, let rawData = first.mData else { return }
        let channels = max(Int(first.mNumberChannels), 1)
        let frames = min(Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels), outputScratchCapacity)
        guard frames > 0 else { return }

        kernel.pullOutputSamples(into: scratch, count: frames)
        let outPtr = rawData.assumingMemoryBound(to: Float.self)
        if channels == 1 {
            outPtr.update(from: scratch, count: frames)
        } else {
            for i in 0 ..< frames {
                let sample = scratch[i]
                for c in 0 ..< channels {
                    outPtr[i * channels + c] = sample
                }
            }
        }
    }

    /// 回调缓冲首帧的主机时间（秒）；时间戳无效时退回当前主机时间。
    static func hostSeconds(_ timeStamp: UnsafePointer<AudioTimeStamp>) -> Double {
        let ts = timeStamp.pointee
        let host = ts.mFlags.contains(.hostTimeValid) ? ts.mHostTime : AudioGetCurrentHostTime()
        return Double(AudioConvertHostTimeToNanos(host)) * 1e-9
    }

    private func monoFloat48kFormat() -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: AudioConstants.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0,
        )
    }

    private func check(_ status: OSStatus, step: String) throws {
        guard status == noErr else {
            throw AudioIOEngineError.audioUnitFailed(step, status)
        }
    }
}
