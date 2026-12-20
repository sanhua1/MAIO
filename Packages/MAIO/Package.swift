// swift-tools-version: 6.2
// MAIO 模块边界在此声明，规则见 docs/ARCHITECTURE.md §2。
import PackageDescription

/// ★ 所有功能模块（不带 "Feature" 前缀）。`make new-feature` 会自动在标记处追加。
/// 每个功能只能依赖 MAIOKit 和 MAIOUI，不要在这里给单个功能加例外依赖。
let features: [String] = [
    "SystemActions",
    "Scroll",
    "Switcher",
    "Translate",
    "Clipboard",
    "Screenshot",
    "Finder",
    "Launcher",
    "Keys",
    "Display",
    "InputMethod",
    "Microphone",
    // @new-feature-marker
]

let strict: [SwiftSetting] = [.treatAllWarnings(as: .error)]

/// 热循环很多、不优化就慢几十倍的功能，Debug 也开 -O（启动器的文件索引：Debug 下单字母搜索 4 秒，开 -O 后 0.17 秒；
/// 截图的长截图匹配、GIF 编码逐像素处理）
let alwaysOptimized: Set<String> = ["Launcher", "Screenshot", "Microphone"]

func settings(for name: String) -> [SwiftSetting] {
    alwaysOptimized.contains(name) ? strict + [.unsafeFlags(["-O"])] : strict
}

/// 第三方白名单依赖映射（见 docs/adr/0033-localvqe-neural-aec.md）。
let extraFeatureDependencies: [String: [Target.Dependency]] = [
    "Microphone": ["CLocalVQE", "CDeepFilterNet"],
]

/// 功能自带的资源（打进 SPM 资源包，代码里用 `Bundle.module` 读取）。
let featureResources: [String: [Resource]] = [
    "Microphone": [
        .copy("Resources/localvqe-v1.4-aec-200K-f32.gguf"),
        .copy("Resources/deepfilternet3.dfn"),
    ],
]

let featureTargets: [Target] = features.flatMap { name -> [Target] in
    [
        .target(
            name: "Feature\(name)",
            dependencies: ["MAIOKit", "MAIOUI"] + (extraFeatureDependencies[name] ?? []),
            exclude: ["README.md"],
            resources: featureResources[name],
            swiftSettings: settings(for: name),
        ),
        .testTarget(
            name: "Feature\(name)Tests",
            dependencies: [.target(name: "Feature\(name)"), "MAIOTesting"],
            swiftSettings: strict,
        ),
    ]
}

/// vendored C/C++ 的 `__FILE__`（ggml 断言）会把本机绝对路径编进二进制，发布包检查不允许，这里去掉包路径前缀。
let packageDirectory = String(#filePath.dropLast("/Package.swift".count))
let vendoredFlags: [String] = ["-O3", "-w", "-fmacro-prefix-map=\(packageDirectory)/="]

/// ggml（MIT，ADR-0033）：只编 CPU 后端（arm64 NEON + Accelerate），不编 Metal / BLAS / 动态后端加载。
let ggmlDefines: [(String, String?)] = [
    ("NDEBUG", nil),
    ("GGML_USE_CPU", nil),
    ("GGML_USE_ACCELERATE", nil),
    ("ACCELERATE_NEW_LAPACK", nil),
    ("ACCELERATE_LAPACK_ILP64", nil),
    ("GGML_SCHED_MAX_COPIES", "4"),
    ("GGML_VERSION", "\"0.9.8\""),
    ("GGML_COMMIT", "\"c044a8ee\""),
    ("_DARWIN_C_SOURCE", nil),
    ("_XOPEN_SOURCE", "600"),
]
let ggmlHeaderPaths = ["src", "src/ggml-cpu"]

let ggmlTarget: Target = .target(
    name: "CGGML",
    exclude: ["LICENSE", "README.md"],
    publicHeadersPath: "include",
    cSettings: ggmlDefines.map { CSetting.define($0.0, to: $0.1) }
        + ggmlHeaderPaths.map { CSetting.headerSearchPath($0) } + [.unsafeFlags(vendoredFlags)],
    cxxSettings: ggmlDefines.map { CXXSetting.define($0.0, to: $0.1) }
        + ggmlHeaderPaths.map { CXXSetting.headerSearchPath($0) } + [.unsafeFlags(vendoredFlags)],
    linkerSettings: [.linkedFramework("Accelerate")],
)

/// LocalVQE 推理（Apache 2.0，ADR-0033）。`daf_frontend.cpp` 上游要求 `-ffp-contract=off`（与 PyTorch 参考逐级对齐），
/// SPM 不能按文件设置编译选项，整个 target 都关掉 FMA 合并（这几个文件不是热点，ggml 本身在 CGGML 里不受影响）。
let localVQETarget: Target = .target(
    name: "CLocalVQE",
    dependencies: ["CGGML"],
    exclude: ["LICENSE", "README.md"],
    publicHeadersPath: "include",
    cxxSettings: [
        .define("NDEBUG"),
        .define("LOCALVQE_BUILD"),
        .define("LOCALVQE_STATIC_CPU_ONLY"),
        .headerSearchPath("include"),
        .unsafeFlags(vendoredFlags + ["-ffp-contract=off"]),
    ],
)

/// DeepFilterNet3 逐帧推理（MAIO 自己的 C 移植 + 官方权重 MIT / Apache 2.0，ADR-0034）。只依赖系统 Accelerate。
let deepFilterNetTarget: Target = .target(
    name: "CDeepFilterNet",
    exclude: ["README.md", "LICENSE-MIT", "LICENSE-APACHE"],
    publicHeadersPath: "include",
    cSettings: [.define("NDEBUG"), .define("ACCELERATE_NEW_LAPACK"), .unsafeFlags(["-O3"])],
    linkerSettings: [.linkedFramework("Accelerate")],
)

let package = Package(
    name: "MAIO",
    platforms: [.macOS(.v26)],
    products: [
        // App 壳只依赖这一个产品
        .library(name: "MAIOApp", targets: ["MAIOShell"] + features.map { "Feature\($0)" }),
    ],
    targets: [
        ggmlTarget,
        localVQETarget,
        deepFilterNetTarget,
        .target(name: "MAIOKit", exclude: ["Contracts/README.md"], swiftSettings: strict),
        .target(name: "MAIOUI", dependencies: ["MAIOKit"], swiftSettings: strict),
        .target(name: "MAIOCore", dependencies: ["MAIOKit"], swiftSettings: strict),
        .target(name: "MAIOShell", dependencies: ["MAIOKit", "MAIOUI", "MAIOCore"], swiftSettings: strict),
        .target(name: "MAIOTesting", dependencies: ["MAIOKit"], swiftSettings: strict),
        .testTarget(name: "MAIOKitTests", dependencies: ["MAIOKit"], swiftSettings: strict),
        .testTarget(name: "MAIOCoreTests", dependencies: ["MAIOCore", "MAIOTesting"], swiftSettings: strict),
        .testTarget(name: "MAIOShellTests", dependencies: ["MAIOShell", "MAIOUI"], swiftSettings: strict),
    ] + featureTargets,
    cLanguageStandard: .gnu11,
    cxxLanguageStandard: .gnucxx17,
)
