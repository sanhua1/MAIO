import AppKit
import VisionKit

/// 贴图的内容：图片（可旋转、缩放）、自绘阴影（有焦点时主题色、没有时灰色）、缩放比例提示；处理鼠标和键盘。
@MainActor
final class PinView: NSView {
    weak var window_: PinWindow?
    private var hint: String?
    private var hintTask: Task<Void, Never>?
    /// 滚轮一格 = 一步（开了平滑滚动时一格会变成一串事件）
    private var zoomWheel = WheelStepper()
    private var opacityWheel = WheelStepper()

    override var acceptsFirstResponder: Bool {
        true
    }

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self,
        ))
    }

    // MARK: 可选中的文字

    private weak var textView: ImageAnalysisOverlayView?
    /// 正在把按下转交给文字层
    private var forwardingToText = false
    /// 拖动贴图：按下时的鼠标位置和窗口原点（屏幕坐标）
    private var dragStart: (mouse: CGPoint, origin: CGPoint)?
    /// 键盘焦点是鼠标移进来时拿到的（没点过）
    private var hoverFocused = false

    /// 放上实况文本层（盖在图片上，大小跟着贴图内容）
    func install(_ overlay: ImageAnalysisOverlayView) {
        textView = overlay
        addSubview(overlay)
        layoutTextView()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutTextView()
    }

    /// 文字层的大小必须和图片完全一致：不用 autoresizingMask（视图大小还是 0 时加进来，内部会多出一截，
    /// 实测文字区域整体往上偏约 12 pt），每次手动设好，再让系统重新计算文字位置
    private func layoutTextView() {
        guard let textView,
              bounds.width > PinState.margin * 2, bounds.height > PinState.margin * 2 else { return }
        textView.frame = bounds.insetBy(dx: PinState.margin, dy: PinState.margin)
        textView.setContentsRectNeedsUpdate()
    }

    /// 按住选字修饰键（默认 ⌥）时，鼠标交给文字层（光标、拖选）；选中文字上的右键出系统菜单；其他一律给贴图（拖动、双击关闭）
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard let hit, let textView, hit.isDescendant(of: textView), let pin = window_ else { return hit }
        if isSelecting {
            return hit
        }
        if NSApp.currentEvent?.type == .rightMouseDown, pin.textOverlay.selectedText != nil {
            let local = superview.map { convert(point, from: $0) } ?? point
            return pin.textOverlay.hasText(at: local, in: self) ? hit : self
        }
        return self
    }

    /// 现在是不是选字：开了选字、识别出了文字、按着选字修饰键。
    /// 读当前键盘状态：经过 MAIO 自己的事件处理后，鼠标事件里的修饰键可能丢失（实测按住 ⌘ 拖动时 flags 是 0）
    private var isSelecting: Bool {
        guard let pin = window_, pin.textOverlay.isReady else { return false }
        let controls = pin.controls()
        let flags = controls.selectModifier.flags
        return controls.selectsText && !flags.isEmpty && NSEvent.modifierFlags.contains(flags)
    }

    // MARK: 绘制

    override func draw(_: NSRect) {
        guard let pin = window_, let context = NSGraphicsContext.current?.cgContext else { return }
        let state = pin.state
        let content = bounds.insetBy(dx: PinState.margin, dy: PinState.margin)
        context.saveGState()
        // 阴影：发光跟着图片的形状（透明圆角也贴合）。有键盘焦点时是系统主题色，没有时是灰色。
        // 关掉阴影后就是一张纯粹的图
        if state.showsShadow {
            let color = pin.isKeyWindow
                ? NSColor.controlAccentColor.withAlphaComponent(0.95) : NSColor.gray.withAlphaComponent(0.55)
            context.setShadow(offset: .zero, blur: 10, color: color.cgColor)
        }
        context.interpolationQuality = state.zoom >= 2 ? .none : .high
        context.translateBy(x: content.midX, y: content.midY)
        context.rotate(by: -CGFloat(state.quarterTurns) * .pi / 2)
        let size = CGSize(width: state.imageSize.width * state.zoom, height: state.imageSize.height * state.zoom)
        context.draw(pin.image, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
        context.restoreGState()
        drawHint(in: content)
    }

    private func drawHint(in content: CGRect) {
        guard let hint else { return }
        let text = NSAttributedString(string: hint, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white,
        ])
        let size = text.size()
        let box = CGRect(x: content.minX + 6, y: content.maxY - size.height - 12, width: size.width + 12, height: size.height + 6)
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        text.draw(at: CGPoint(x: box.minX + 6, y: box.minY + 3))
    }

    /// 短暂显示提示（缩放比例、透明度）
    func flash(_ text: String) {
        hint = text
        needsDisplay = true
        hintTask?.cancel()
        hintTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.hint = nil
            self?.needsDisplay = true
        }
    }

    // MARK: 鼠标

    override func mouseEntered(with _: NSEvent) {
        focusOnHover()
    }

    override func mouseExited(with _: NSEvent) {
        returnHoverFocus()
    }

    /// 鼠标移到贴图上就拿到键盘焦点：⌘ 等按键发给贴图，不会触发后面 App 的快捷键。
    /// 贴图是不激活 App 的面板，成为 key 后键盘归它，前台 App 不变
    private func focusOnHover() {
        guard let window, !window.isKeyWindow else { return }
        window.makeKey()
        // 只 makeKey 时第一响应者是窗口本身，按键到不了贴图（点击时系统才会自动设成被点的视图）
        window.makeFirstResponder(self)
        hoverFocused = true
    }

    /// 只是路过（没点过）就移出去：把键盘焦点还给前台 App；点过贴图则焦点留在贴图上
    private func returnHoverFocus() {
        guard hoverFocused else { return }
        hoverFocused = false
        // 贴图成为 key 后 NSApp.isActive 也是 true（实测），所以按前台 App 判断：前台不是 MAIO 就交出键盘
        guard window?.isKeyWindow == true, let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        NSApp.deactivate()
        front.activate()
    }

    override func mouseDown(with event: NSEvent) {
        hoverFocused = false
        window?.makeKey()
        // 选字：文字层在贴图刚成为 key 时可能不接收按下，会转回这里，再交给它一次（只转一次，防止来回转）
        if !forwardingToText, isSelecting, let textView {
            forwardingToText = true
            defer { forwardingToText = false }
            textView.mouseDown(with: event)
            return
        }
        guard !forwardingToText else { return }
        window_?.textOverlay.clearSelection()
        if event.clickCount >= 2 {
            window_?.perform(.close)
            return
        }
        // 自己跟着鼠标移动窗口：盖上实况文本层后 performDrag 不再生效（实测窗口不动）
        if let window {
            dragStart = (window.convertPoint(toScreen: event.locationInWindow), window.frame.origin)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart, let window else { return }
        let mouse = window.convertPoint(toScreen: event.locationInWindow)
        window.setFrameOrigin(CGPoint(
            x: dragStart.origin.x + mouse.x - dragStart.mouse.x, y: dragStart.origin.y + mouse.y - dragStart.mouse.y,
        ))
    }

    override func mouseUp(with _: NSEvent) {
        dragStart = nil
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let pin = window_ else { return }
        NSMenu.popUpContextMenu(PinMenu.make(for: pin), with: event, for: self)
    }

    /// 修饰键 + 滚轮：缩放（以鼠标为中心）或调透明度，每格 5%。用哪个修饰键在设置里改（默认 ⌃ 缩放、⌘ 透明度）
    override func scrollWheel(with event: NSEvent) {
        guard let pin = window_, let target = Self.target(for: event.modifierFlags, controls: pin.controls()) else {
            super.scrollWheel(with: event)
            return
        }
        let precise = event.hasPreciseScrollingDeltas
        switch target {
        case .zoom:
            let steps = zoomWheel.feed(delta: event.scrollingDeltaY, precise: precise, time: event.timestamp)
            if steps != 0 {
                pin.zoom(steps: steps, at: CaptureSession.globalMouseLocation())
            }
        case .opacity:
            let steps = opacityWheel.feed(delta: event.scrollingDeltaY, precise: precise, time: event.timestamp)
            if steps != 0 {
                pin.stepOpacity(steps)
            }
        }
    }

    private enum Target {
        case zoom
        case opacity
    }

    /// 按下的修饰键对应调什么；两个设置成同一个键时缩放优先
    private static func target(for flags: NSEvent.ModifierFlags, controls: PinControls) -> Target? {
        let pressed = flags.intersection([.command, .control, .option, .shift])
        if pressed == controls.zoomModifier.flags {
            return .zoom
        }
        if pressed == controls.opacityModifier.flags {
            return .opacity
        }
        return nil
    }

    /// 触控板双指缩放
    override func magnify(with event: NSEvent) {
        window_?.zoom(by: 1 + event.magnification, at: CaptureSession.globalMouseLocation())
    }

    // MARK: 键盘

    override func keyDown(with event: NSEvent) {
        guard let pin = window_ else { return }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if handleStepKey(event, modifiers: modifiers, pin: pin) || handleTextKey(event, modifiers: modifiers, pin: pin) {
            return
        }
        switch (key, modifiers) {
        case ("c", .command): pin.perform(.copy)
        case ("s", .command): pin.perform(.save)
        case ("w", .command): pin.perform(.close)
        case ("r", []): pin.apply { $0.rotate(clockwise: true) }
        case ("r", .shift): pin.apply { $0.rotate(clockwise: false) }
        case ("e", []): pin.perform(.edit)
        default:
            if event.keyCode == 53 {
                pin.perform(.close)
            } else if modifiers.isEmpty, let digit = Int(key), let opacity = PinState.opacity(forDigit: digit) {
                pin.setOpacity(opacity)
            } else {
                super.keyDown(with: event)
            }
        }
    }

    /// 选中了文字时：⌘C 复制文字（否则照常复制图片），Esc 先取消选择（再按一次才关闭）
    private func handleTextKey(_ event: NSEvent, modifiers: NSEvent.ModifierFlags, pin: PinWindow) -> Bool {
        guard let text = pin.textOverlay.selectedText else { return false }
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "c" {
            pin.perform(.copyText(text))
            return true
        }
        if event.keyCode == 53 {
            pin.textOverlay.clearSelection()
            return true
        }
        return false
    }

    /// 修饰键 + - / =：缩放或透明度，每次 5%（按物理键位，24 是 =，27 是 -）
    private func handleStepKey(_ event: NSEvent, modifiers: NSEvent.ModifierFlags, pin: PinWindow) -> Bool {
        guard event.keyCode == 24 || event.keyCode == 27,
              let target = Self.target(for: modifiers, controls: pin.controls()) else { return false }
        let steps = event.keyCode == 24 ? 1 : -1
        switch target {
        case .zoom: pin.zoom(steps: steps, at: CaptureSession.globalMouseLocation())
        case .opacity: pin.stepOpacity(steps)
        }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.isKeyWindow == true, event.modifierFlags.contains(.command) else { return false }
        keyDown(with: event)
        return true
    }
}

extension PinModifier {
    var flags: NSEvent.ModifierFlags {
        switch self {
        case .none: []
        case .command: .command
        case .control: .control
        case .option: .option
        case .shift: .shift
        }
    }
}
