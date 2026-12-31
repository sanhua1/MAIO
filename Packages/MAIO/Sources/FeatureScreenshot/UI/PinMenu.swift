import AppKit

/// 贴图的右键菜单（spec 3.3）
@MainActor
enum PinMenu {
    static func make(for pin: PinWindow) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, _ key: String = "", action: @escaping () -> Void) {
            menu.addItem(ClosureMenuItem.make(title: title, keyEquivalent: key, action: action))
        }
        item("复制", "c") { pin.perform(.copy) }
        item("保存…", "s") { pin.perform(.save) }
        item("编辑标注", "e") { pin.perform(.edit) }
        if !pin.textOverlay.view.text.isEmpty {
            let text = pin.textOverlay.view.text
            item("复制图中全部文字") { pin.perform(.copyText(text)) }
        }
        item("识别文字") { pin.perform(.ocr) }
        item("翻译") { pin.perform(.translate) }
        if pin.hasTranslation {
            let toggleTitle = pin.showsTranslation ? "显示原图" : "显示译图"
            item(toggleTitle, "t") { pin.toggleTranslationDisplay() }
            if let translatedText = pin.translatedText, !translatedText.isEmpty {
                item("复制全部译文") { pin.perform(.copyText(translatedText)) }
            }
            item("重新原图翻译") { pin.perform(.translateOverlay) }
            item("清除译图") { pin.clearTranslation() }
        } else {
            item(pin.isTranslatingImage ? "正在原图翻译…" : "原图翻译", "t") { pin.perform(.translateOverlay) }
        }
        menu.addItem(.separator())
        item("顺时针旋转", "r") { pin.apply { $0.rotate(clockwise: true) } }
        item("逆时针旋转") { pin.apply { $0.rotate(clockwise: false) } }
        item("恢复原始大小") { pin.apply { $0.zoom = 1 } }
        let opacity = NSMenu()
        for percent in stride(from: 100, through: 20, by: -20) {
            let entry = ClosureMenuItem.make(title: "\(percent)%", keyEquivalent: "") {
                pin.setOpacity(CGFloat(percent) / 100)
            }
            entry.state = Int((pin.state.opacity * 100).rounded()) == percent ? .on : .off
            opacity.addItem(entry)
        }
        let opacityItem = NSMenuItem(title: "透明度", action: nil, keyEquivalent: "")
        opacityItem.submenu = opacity
        menu.addItem(opacityItem)
        let shadow = ClosureMenuItem.make(title: "阴影", keyEquivalent: "") { pin.apply { $0.showsShadow.toggle() } }
        shadow.state = pin.state.showsShadow ? .on : .off
        menu.addItem(shadow)
        menu.addItem(.separator())
        item("关闭", "w") { pin.perform(.close) }
        item("关闭全部贴图") { pin.perform(.closeAll) }
        return menu
    }
}

/// 用闭包响应的菜单项。target 是弱引用，所以把动作对象同时放进 representedObject 保持住
@MainActor
enum ClosureMenuItem {
    static func make(title: String, keyEquivalent: String, action handler: @escaping () -> Void) -> NSMenuItem {
        let action = MenuAction(handler)
        let item = NSMenuItem(title: title, action: #selector(MenuAction.run), keyEquivalent: keyEquivalent)
        item.target = action
        item.representedObject = action
        return item
    }
}

private final class MenuAction: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func run() {
        handler()
    }
}
