import Foundation
import Observation
import os

/// 回声消除诊断录音会话（主线程）：预分配 → 等 DSP 线程录满 → 后台写文件到「下载」文件夹。
@MainActor
@Observable
public final class EchoDiagnosticsSession {
    public enum State: Equatable, Sendable {
        case idle
        case recording(progress: Double)
        case saved(URL)
        case failed(String)
    }

    public static let seconds = 20.0

    public private(set) var state: State = .idle
    private let recorder: EchoDiagnosticsRecorder
    private let logger: Logger
    private var task: Task<Void, Never>?

    init(recorder: EchoDiagnosticsRecorder, logger: Logger) {
        self.recorder = recorder
        self.logger = logger
    }

    public var isRecording: Bool {
        if case .recording = state {
            return true
        }
        return false
    }

    /// 开始录制；`info` 写入 info.txt（设备、开关状态等）。
    func start(info: String) {
        guard !isRecording, recorder.arm(seconds: Self.seconds) else { return }
        state = .recording(progress: 0)
        task = Task { [weak self] in
            await self?.waitAndExport(info: info)
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        if isRecording {
            recorder.cancel()
            state = .idle
        }
    }

    private func waitAndExport(info: String) async {
        let deadline = Date().addingTimeInterval(Self.seconds + 5)
        while recorder.isRecording {
            if Task.isCancelled {
                return
            }
            if Date() > deadline { // 引擎没在跑（例如 AEC 被关闭），录不满
                recorder.cancel()
                state = .failed("诊断录音超时：请确认音频引擎正在运行且「消除音响外放」已开启")
                return
            }
            state = .recording(progress: recorder.progress)
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard let capture = recorder.collect() else {
            state = .failed("诊断录音被中断")
            return
        }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        do {
            let folder = try await Task.detached(priority: .utility) {
                try EchoDiagnosticsExporter.write(capture, info: info, into: downloads)
            }.value
            logger.info("回声诊断录音已保存：\(folder.path, privacy: .public)")
            state = .saved(folder)
        } catch {
            state = .failed("保存诊断录音失败：\(error.localizedDescription)")
        }
    }
}
