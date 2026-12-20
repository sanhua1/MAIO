import CDeepFilterNet
import Foundation

/// 逐帧神经网络降噪模型：48 kHz 单声道，每帧 480 个样本（10 ms）。
/// 只由单一实时线程独占调用；`process` 里不分配内存、不加锁。
public protocol FrameDenoiser: AnyObject, Sendable {
    /// 输出比输入晚多少个样本
    var latencySamples: Int { get }
    func process(_ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>)
    func reset()
}

public enum FrameDenoiserConstants {
    public static let frameSize = 480
}

/// DeepFilterNet3 的 Swift 封装（MAIO 自己的 C 移植 `CDeepFilterNet`，ADR-0034）。
public final class DeepFilterNetDenoiser: FrameDenoiser, @unchecked Sendable {
    public static let modelResourceName = "deepfilternet3"

    public enum LoadError: Error, Equatable {
        case modelMissing
        case loadFailed(String)
    }

    private let context: OpaquePointer

    public static var bundledModelURL: URL? {
        Bundle.module.url(forResource: modelResourceName, withExtension: "dfn")
    }

    public init(modelURL: URL? = DeepFilterNetDenoiser.bundledModelURL) throws {
        guard let modelURL else { throw LoadError.modelMissing }
        var err = [CChar](repeating: 0, count: 256)
        guard let ctx = dfn_create(modelURL.path, &err, Int32(err.count)) else {
            let bytes = err.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            throw LoadError.loadFailed(String(bytes: bytes, encoding: .utf8) ?? "未知错误")
        }
        context = ctx
    }

    deinit {
        dfn_destroy(context)
    }

    public var latencySamples: Int {
        Int(DFN_LATENCY_SAMPLES)
    }

    public func process(_ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>) {
        dfn_process(context, input, output)
    }

    public func reset() {
        dfn_reset(context)
    }
}

/// 加载 App 自带的 DeepFilterNet3（非实时线程）。失败返回 nil：降噪级原样放过，界面提示。
public enum NeuralDenoiseModelLoader {
    public static func loadBundled() -> (any FrameDenoiser)? {
        try? DeepFilterNetDenoiser()
    }
}
