import AppKit

/// 贴图窗口的键盘快捷键：复制、保存、关闭、旋转、编辑、透明度、缩放、原图翻译与空格对比。
extension PinView {
    override func keyDown(with event: NSEvent) {
        guard let pin = window_ else { return }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if handleStepKey(event, modifiers: modifiers, pin: pin)
            || handleTextKey(event, modifiers: modifiers, pin: pin)
            || handleTranslationKey(event, key: key, modifiers: modifiers, pin: pin) {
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

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            window_?.setPeekingOriginal(false)
            return
        }
        super.keyUp(with: event)
    }

    /// T 键触发/切换原图翻译；按住空格临时透视原图
    private func handleTranslationKey(
        _ event: NSEvent, key: String, modifiers: NSEvent.ModifierFlags, pin: PinWindow,
    ) -> Bool {
        guard modifiers.isEmpty else { return false }
        if key == "t" {
            if pin.hasTranslation {
                pin.toggleTranslationDisplay()
            } else {
                pin.perform(.translateOverlay)
            }
            return true
        }
        if event.keyCode == 49, pin.hasTranslation {
            pin.setPeekingOriginal(true)
            return true
        }
        return false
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
