import AudioToolbox
import CoreAudio
import FeatureMicrophone
import Foundation
import os

/// 实机采集到的一个回调块。
struct LiveChunk: Codable {
    var samples: [Float]
    var firstSampleHost: Double
    var arrivalHost: Double
}

/// 实机录音：物理麦克风（AUHAL，48 kHz 单声道）+ 系统外放 Tap（原生采样率立体声），保存每个回调块与时间戳。
struct LiveRecording: Codable {
    var micChunks: [LiveChunk]
    var refChunks: [LiveChunk]
    var refSampleRate: Double
    var far: [Float]

    static func load(_ url: URL) throws -> LiveRecording {
        try PropertyListDecoder().decode(LiveRecording.self, from: Data(contentsOf: url))
    }

    func save(_ url: URL) throws {
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        try enc.encode(self).write(to: url)
    }
}

final class LiveCollector: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var mic: [LiveChunk] = []
    private(set) var ref: [LiveChunk] = []

    static func now() -> Double {
        Double(AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())) * 1e-9
    }

    func addMic(_ p: UnsafePointer<Float>, _ n: Int, _ t: Double) {
        let chunk = LiveChunk(
            samples: Array(UnsafeBufferPointer(start: p, count: n)),
            firstSampleHost: t,
            arrivalHost: Self.now(),
        )
        lock.lock(); mic.append(chunk); lock.unlock()
    }

    func addRef(_ p: UnsafePointer<Float>, _ n: Int, _ t: Double) {
        let chunk = LiveChunk(
            samples: Array(UnsafeBufferPointer(start: p, count: n * 2)),
            firstSampleHost: t,
            arrivalHost: Self.now(),
        )
        lock.lock(); ref.append(chunk); lock.unlock()
    }
}

/// 最小 AUHAL 输入采集（与 AudioIOEngine 相同的格式设置）。
final class LiveMicInput {
    private var unit: AudioUnit?
    private let collector: LiveCollector
    private var scratch = [Float](repeating: 0, count: 8192)

    init(collector: LiveCollector) {
        self.collector = collector
    }

    func start(deviceID: AudioObjectID) throws {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0,
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw NSError(domain: "live", code: 1) }
        var u: AudioUnit?
        AudioComponentInstanceNew(comp, &u)
        guard let u else { throw NSError(domain: "live", code: 2) }
        unit = u
        var one: UInt32 = 1, zero: UInt32 = 0, dev = deviceID
        AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4)
        AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, 4)
        AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, 4)
        var fmt = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0,
        )
        AudioUnitSetProperty(
            u,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            1,
            &fmt,
            UInt32(MemoryLayout.size(ofValue: fmt)),
        )
        var cb = AURenderCallbackStruct(inputProc: { refCon, flags, ts, bus, frames, _ in
            let me = Unmanaged<LiveMicInput>.fromOpaque(refCon).takeUnretainedValue()
            return me.render(flags, ts, bus, frames)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        AudioUnitSetProperty(
            u,
            kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global,
            0,
            &cb,
            UInt32(MemoryLayout.size(ofValue: cb)),
        )
        guard AudioUnitInitialize(u) == noErr, AudioOutputUnitStart(u) == noErr else { throw NSError(domain: "live", code: 3) }
    }

    private func render(
        _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ ts: UnsafePointer<AudioTimeStamp>, _ bus: UInt32,
        _ frames: UInt32,
    ) -> OSStatus {
        guard let unit else { return noErr }
        let n = min(Int(frames), scratch.count)
        return scratch.withUnsafeMutableBufferPointer { p in
            var abl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: p.baseAddress,
            ))
            let st = AudioUnitRender(unit, flags, ts, bus, UInt32(n), &abl)
            if st == noErr, let base = p.baseAddress {
                let host = Double(AudioConvertHostTimeToNanos(ts.pointee.mHostTime)) * 1e-9
                collector.addMic(base, n, host)
            }
            return st
        }
    }

    func stop() {
        if let unit {
            AudioOutputUnitStop(unit)
            AudioComponentInstanceDispose(unit)
        }
        unit = nil
    }
}
