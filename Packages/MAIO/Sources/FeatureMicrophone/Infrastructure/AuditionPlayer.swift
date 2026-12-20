import AVFoundation
import Foundation
import Observation

/// 5 秒 A/B 试听对比播放器：
/// 将原始音轨与降噪后音轨同步加载到两个 AVAudioPlayerNode，切换「原声 / 降噪后」时
/// 实时切换两轨音量，实现零延迟同时间点 A/B 对比（输出至系统默认扬声器）。
@MainActor
@Observable
public final class AuditionPlayer {
    public enum Track: String, CaseIterable, Identifiable, Sendable {
        case processed
        case raw

        public var id: String {
            rawValue
        }

        public var displayName: String {
            switch self {
            case .processed: "降噪后"
            case .raw: "原始声音"
            }
        }
    }

    public private(set) var hasRecording = false
    public private(set) var isPlaying = false
    public var activeTrack: Track = .processed {
        didSet { applyTrackVolumes() }
    }

    private var recording: AuditionRecordingPair?
    private var engine: AVAudioEngine?
    private var rawNode: AVAudioPlayerNode?
    private var processedNode: AVAudioPlayerNode?

    public init() {}

    public func load(_ pair: AuditionRecordingPair) {
        stop()
        recording = pair
        hasRecording = !pair.rawSamples.isEmpty && !pair.processedSamples.isEmpty
        activeTrack = .processed
    }

    public func clear() {
        stop()
        recording = nil
        hasRecording = false
    }

    public func togglePlayback() {
        if isPlaying {
            stop()
        } else {
            play()
        }
    }

    public func play() {
        guard let pair = recording,
              let format = AVAudioFormat(standardFormatWithSampleRate: pair.sampleRate, channels: 1),
              let rawBuffer = makeBuffer(samples: pair.rawSamples, format: format),
              let procBuffer = makeBuffer(samples: pair.processedSamples, format: format)
        else { return }

        stop()

        let audioEngine = AVAudioEngine()
        let rawPlayer = AVAudioPlayerNode()
        let procPlayer = AVAudioPlayerNode()
        audioEngine.attach(rawPlayer)
        audioEngine.attach(procPlayer)
        audioEngine.connect(rawPlayer, to: audioEngine.mainMixerNode, format: format)
        audioEngine.connect(procPlayer, to: audioEngine.mainMixerNode, format: format)

        do {
            try audioEngine.start()
        } catch {
            return
        }

        engine = audioEngine
        rawNode = rawPlayer
        processedNode = procPlayer
        applyTrackVolumes()

        rawPlayer.scheduleBuffer(rawBuffer, at: nil, options: .loops)
        procPlayer.scheduleBuffer(procBuffer, at: nil, options: .loops)
        rawPlayer.play()
        procPlayer.play()
        isPlaying = true
    }

    public func stop() {
        rawNode?.stop()
        processedNode?.stop()
        engine?.stop()
        rawNode = nil
        processedNode = nil
        engine = nil
        isPlaying = false
    }

    private func applyTrackVolumes() {
        rawNode?.volume = activeTrack == .raw ? 1.0 : 0.0
        processedNode?.volume = activeTrack == .processed ? 1.0 : 0.0
    }

    private func makeBuffer(samples: [Float], format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let count = AVAudioFrameCount(samples.count)
        guard count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let channelData = buffer.floatChannelData
        else { return nil }
        buffer.frameLength = count
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            channelData[0].update(from: base, count: samples.count)
        }
        return buffer
    }
}
