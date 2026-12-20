import CLocalVQE
import Foundation

/// LocalVQE v1.4-AEC 神经网络回声消除的 Swift 封装（ADR-0033）。
/// 16 kHz 单声道 mic + 单声道参考，每次一个 hop（256 样本 = 16 ms）；只去回声，保留人声、噪声、房间声。
/// 只由单一实时线程独占调用（`threads = 1`，推理在调用线程上同步完成，不起 ggml 线程池）。
public final class NeuralEchoCanceller: @unchecked Sendable {
    public static let sampleRate = 16000
    public static let hopSize = 256
    public static let modelResourceName = "localvqe-v1.4-aec-200K-f32"

    public enum LoadError: Error, Equatable {
        case modelMissing
        case loadFailed
    }

    private let context: localvqe_ctx_t

    /// App 资源包里的模型文件。
    public static var bundledModelURL: URL? {
        Bundle.module.url(forResource: modelResourceName, withExtension: "gguf")
    }

    public init(modelURL: URL? = NeuralEchoCanceller.bundledModelURL) throws {
        guard let modelURL else { throw LoadError.modelMissing }
        let options = localvqe_options_new()
        defer { localvqe_options_free(options) }
        _ = localvqe_options_set_model_path(options, modelURL.path)
        _ = localvqe_options_set_threads(options, 1)
        let ctx = localvqe_new_with_options(options)
        guard ctx != 0 else { throw LoadError.loadFailed }
        context = ctx
        _ = localvqe_set_noise_gate(ctx, 0, -45) // 噪声门保持关闭：降噪归 DeepFilterNet3（ADR-0034）
    }

    deinit {
        localvqe_free(context)
    }

    /// 处理一个 hop：`mic`、`reference`、`output` 都是 256 个 16 kHz 样本。失败时输出原样 mic。
    public func process(
        mic: UnsafePointer<Float>,
        reference: UnsafePointer<Float>,
        output: UnsafeMutablePointer<Float>,
    ) {
        let status = localvqe_process_frame_f32(context, mic, reference, Int32(Self.hopSize), output)
        if status != 0 {
            output.update(from: mic, count: Self.hopSize)
        }
    }

    public func reset() {
        localvqe_reset(context)
    }
}
