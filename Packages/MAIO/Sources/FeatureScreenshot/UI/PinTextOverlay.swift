import AppKit
@preconcurrency import VisionKit

/// 贴图上可以直接选中、复制的文字（系统"实况文本"）。
/// 贴图后自动在后台识别；按住设置里的修饰键（默认 ⌥）拖动是选字，其他操作和原来一样（拖动移动、双击关闭）。
/// 路由在 `PinView.hitTest`：只有按着选字修饰键时鼠标才交给这层。
@MainActor
final class PinTextOverlay: NSObject, ImageAnalysisOverlayViewDelegate {
    let view = ImageAnalysisOverlayView()
    /// 识别出文字后回调（写进历史，供搜索）
    var onRecognized: (String) -> Void = { _ in }
    private var task: Task<Void, Never>?
    /// 识别的是哪张图（旋转、重新编辑后要重新识别）
    private var analyzedImage: CGImage?

    /// 识别模型加载后常驻，所有贴图共用一个
    private static let analyzer = ImageAnalyzer()

    override init() {
        super.init()
        view.delegate = self
        view.preferredInteractionTypes = .textSelection
    }

    /// 识别（或重新识别）这张图；同一张图不重复识别
    func analyze(_ image: CGImage) {
        guard image !== analyzedImage, ImageAnalyzer.isSupported else { return }
        analyzedImage = image
        task?.cancel()
        view.analysis = nil
        task = Task { [weak self] in
            let configuration = ImageAnalyzer.Configuration([.text])
            guard let analysis = try? await Self.analyzer.analyze(image, orientation: .up, configuration: configuration),
                  !Task.isCancelled, let self else { return }
            view.analysis = analysis
            // 右下角的"实况文本"按钮对贴图没用，还会挡住内容（要在设置 analysis 之后隐藏，之前设了不生效）
            view.setSupplementaryInterfaceHidden(true, animated: false)
            let text = analysis.transcript
            if !text.isEmpty {
                onRecognized(text)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    /// 识别出了文字，可以选
    var isReady: Bool {
        view.analysis != nil && !view.isHidden
    }

    /// 某个点（贴图视图坐标）上有没有文字
    func hasText(at point: CGPoint, in container: NSView) -> Bool {
        isReady && view.hasText(at: view.convert(point, from: container))
    }

    var selectedText: String? {
        view.hasActiveTextSelection ? view.selectedText : nil
    }

    func clearSelection() {
        if view.hasActiveTextSelection {
            view.resetSelection()
        }
    }

    // MARK: ImageAnalysisOverlayViewDelegate

    /// 按键都交给贴图处理（⌘C 复制选中的文字由 PinView 负责）
    func overlayView(_: ImageAnalysisOverlayView, shouldHandleKeyDownEvent _: NSEvent) -> Bool {
        false
    }
}
