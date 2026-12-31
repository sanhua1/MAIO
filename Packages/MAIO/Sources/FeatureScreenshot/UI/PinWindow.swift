import AppKit

/// 贴图窗口的操作（由 PinManager 处理）
enum PinAction {
    case copy
    /// 复制贴图上选中（或全部）的文字
    case copyText(String)
    case save
    case edit
    case ocr
    case translate
    /// 在原图上嵌入译文
    case translateOverlay
    case close
    case closeAll
}

/// 一张钉在屏幕上的贴图（spec 3.3、4.4）。
/// 不抢焦点的面板，层级在 Dock 和菜单栏之上、弹出菜单之下；所有桌面可见，全屏 App 上方也能显示。
@MainActor
final class PinWindow: NSPanel {
    let id = UUID()
    /// 对应的历史记录（ADR-0012：每张贴图对应一条历史记录）
    var recordID: String?
    private(set) var image: CGImage
    /// 原图嵌入翻译后的合成图（与 `image` 保持同朝向、同分辨率）
    private(set) var translatedImage: CGImage?
    private(set) var translatedText: String?
    private(set) var translationServiceName: String?
    /// 当前是否展示译图（false 时切回原图）
    private(set) var showsTranslation = false
    /// 按住空格键临时透视原图
    private(set) var isPeekingOriginal = false
    /// 正在识别并生成原图译文
    private(set) var isTranslatingImage = false
    /// 每 pt 的像素数
    private(set) var scale: CGFloat
    private(set) var state: PinState
    private let pinView: PinView
    /// 贴图上可选中的文字（系统实况文本）
    let textOverlay = PinTextOverlay()
    var onAction: (PinWindow, PinAction) -> Void = { _, _ in }
    /// 缩放、透明度用哪个修饰键（读设置）
    var controls: () -> PinControls = { PinControls() }

    /// contentRect：贴图内容（不含阴影外边距）的全局矩形（左上角原点，pt）
    init(image: CGImage, scale: CGFloat, contentRect: CGRect, recordID: String?, showsShadow: Bool) {
        self.image = image
        self.scale = scale
        self.recordID = recordID
        state = PinState(
            imageSize: CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale),
            showsShadow: showsShadow,
        )
        pinView = PinView(frame: .zero)
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = false
        acceptsMouseMovedEvents = true
        animationBehavior = .utilityWindow
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        pinView.window_ = self
        contentView = pinView
        pinView.install(textOverlay.view)
        setContent(origin: contentRect.origin)
    }

    override var canBecomeKey: Bool {
        true
    }

    /// 发光颜色跟着焦点变（有焦点主题色，没有灰色）
    override func becomeKey() {
        super.becomeKey()
        pinView.needsDisplay = true
    }

    override func resignKey() {
        super.resignKey()
        if isPeekingOriginal {
            setPeekingOriginal(false)
        }
        pinView.needsDisplay = true
    }

    /// 贴图内容左上角的全局坐标
    var contentOrigin: CGPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: frame.minX + PinState.margin, y: primaryHeight - frame.maxY + PinState.margin)
    }

    /// 贴图内容的全局矩形
    var contentRect: CGRect {
        CGRect(origin: contentOrigin, size: state.contentSize)
    }

    func setContent(origin: CGPoint) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let size = state.windowSize
        let frame = CGRect(
            x: origin.x - PinState.margin,
            y: primaryHeight - (origin.y - PinState.margin) - size.height,
            width: size.width, height: size.height,
        )
        setFrame(frame, display: true)
        alphaValue = state.opacity
        pinView.needsDisplay = true
    }

    /// 修改状态后重新布局；anchor 为 nil 时保持中心不动
    func apply(_ change: (inout PinState) -> Void) {
        let oldRect = contentRect
        let oldTurns = state.quarterTurns
        change(&state)
        let new = state.contentSize
        setContent(origin: CGPoint(x: oldRect.midX - new.width / 2, y: oldRect.midY - new.height / 2))
        if state.quarterTurns != oldTurns {
            refreshText()
        }
    }

    /// 识别贴图上的文字（按当前旋转）；设置里关掉了就不识别、不显示
    func refreshText() {
        guard controls().selectsText else {
            textOverlay.cancel()
            textOverlay.view.isHidden = true
            return
        }
        textOverlay.view.isHidden = false
        textOverlay.analyze(outputImage)
    }

    /// 以鼠标为中心连续缩放（触控板双指缩放），范围 10%～500%
    func zoom(by factor: CGFloat, at globalPoint: CGPoint) {
        zoom(at: globalPoint) { $0.zoom(by: factor, anchor: $1, contentOrigin: $2) }
    }

    /// 按步缩放（滚轮一格、- = 一次）：每步 5%
    func zoom(steps: Int, at globalPoint: CGPoint) {
        zoom(at: globalPoint) { $0.zoom(steps: steps, anchor: $1, contentOrigin: $2) }
    }

    private func zoom(at globalPoint: CGPoint, _ change: (inout PinState, CGPoint, CGPoint) -> CGPoint) {
        let rect = contentRect
        // 鼠标不在贴图上（按键缩放）时以中心为准
        let anchor = rect.contains(globalPoint)
            ? CGPoint(x: (globalPoint.x - rect.minX) / rect.width, y: (globalPoint.y - rect.minY) / rect.height)
            : CGPoint(x: 0.5, y: 0.5)
        setContent(origin: change(&state, anchor, rect.origin))
        pinView.flash("\(Int((state.zoom * 100).rounded()))%")
    }

    func setOpacity(_ value: CGFloat) {
        state.setOpacity(value)
        showOpacity()
    }

    func stepOpacity(_ steps: Int) {
        state.stepOpacity(steps)
        showOpacity()
    }

    private func showOpacity() {
        alphaValue = state.opacity
        pinView.flash("透明度 \(Int((state.opacity * 100).rounded()))%")
    }

    /// 编辑标注后换成新图（大小可能不变，位置保持）
    func replace(image: CGImage, scale: CGFloat) {
        let origin = contentOrigin
        self.image = image
        self.scale = scale
        clearTranslationState()
        state.imageSize = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        setContent(origin: origin)
        refreshText()
    }

    // MARK: 原图嵌入翻译

    /// 贴图当前实际显示的基准图（未旋转）
    var displayedImage: CGImage {
        if let translatedImage, showsTranslation, !isPeekingOriginal {
            return translatedImage
        }
        return image
    }

    var hasTranslation: Bool {
        translatedImage != nil
    }

    func setTranslatingImage(_ translating: Bool) {
        isTranslatingImage = translating
        pinView.setPersistentHint(translating ? "正在原图翻译…" : nil)
    }

    func applyTranslation(image composite: CGImage, text: String, serviceName: String) {
        isTranslatingImage = false
        translatedImage = composite
        translatedText = text
        translationServiceName = serviceName
        showsTranslation = true
        isPeekingOriginal = false
        pinView.setPersistentHint(nil)
        pinView.needsDisplay = true
        pinView.flash("已译图（\(serviceName)）· 空格看原图")
        refreshText()
    }

    func toggleTranslationDisplay() {
        guard translatedImage != nil else { return }
        showsTranslation.toggle()
        isPeekingOriginal = false
        pinView.needsDisplay = true
        pinView.flash(showsTranslation ? "显示译图" : "显示原图")
        refreshText()
    }

    func setPeekingOriginal(_ peeking: Bool) {
        guard translatedImage != nil, showsTranslation, isPeekingOriginal != peeking else { return }
        isPeekingOriginal = peeking
        pinView.setPersistentHint(peeking ? "原图对比" : nil)
        pinView.needsDisplay = true
    }

    func clearTranslation() {
        guard translatedImage != nil else { return }
        clearTranslationState()
        pinView.needsDisplay = true
        pinView.flash("已还原原图")
        refreshText()
    }

    private func clearTranslationState() {
        translatedImage = nil
        translatedText = nil
        translationServiceName = nil
        showsTranslation = false
        isPeekingOriginal = false
        isTranslatingImage = false
        pinView.setPersistentHint(nil)
    }

    /// 按当前旋转输出的图片（复制、保存、实况文本用；显示译图时输出合成译图）
    var outputImage: CGImage {
        ImageRotation.rotated(displayedImage, quarterTurns: state.quarterTurns) ?? displayedImage
    }

    func perform(_ action: PinAction) {
        onAction(self, action)
    }
}
