import Carbon
import Foundation

/// 系统输入法访问接口，便于在单元测试中替换为内存假实现。
@MainActor
protocol InputSourceBackend: AnyObject {
    func enabledInputSources() -> [InputSourceInfo]
    func currentInputSourceID() -> String?
    func isSecureInputEnabled() -> Bool
    @discardableResult
    func selectInputSource(id: String) -> Bool
}

/// 基于 Carbon TIS（Text Input Sources）的系统输入法后端。
@MainActor
final class CarbonInputSourceBackend: InputSourceBackend {
    func enabledInputSources() -> [InputSourceInfo] {
        guard let category = kTISCategoryKeyboardInputSource else { return [] }
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceCategory: category,
            kTISPropertyInputSourceIsEnabled: true,
            kTISPropertyInputSourceIsSelectCapable: true,
        ]
        guard let rawList = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue(),
              let sources = rawList as? [TISInputSource]
        else { return [] }

        var seen: Set<String> = []
        var result: [InputSourceInfo] = []
        let layoutType = kTISTypeKeyboardLayout as String? ?? ""
        for source in sources {
            let id = stringProperty(source, key: kTISPropertyInputSourceID)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            let localizedName = stringProperty(source, key: kTISPropertyLocalizedName)
            let name = localizedName.isEmpty ? id : localizedName
            let bundleID = stringProperty(source, key: kTISPropertyBundleID)
            let type = stringProperty(source, key: kTISPropertyInputSourceType)
            result.append(InputSourceInfo(
                id: id,
                name: name,
                bundleID: bundleID,
                isKeyboardLayout: type == layoutType,
            ))
        }
        return result
    }

    func currentInputSourceID() -> String? {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        let id = stringProperty(current, key: kTISPropertyInputSourceID)
        return id.isEmpty ? nil : id
    }

    func isSecureInputEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    @discardableResult
    func selectInputSource(id: String) -> Bool {
        guard !id.isEmpty else { return false }
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceID: id,
            kTISPropertyInputSourceIsEnabled: true,
            kTISPropertyInputSourceIsSelectCapable: true,
        ]
        guard let rawList = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue(),
              let sources = rawList as? [TISInputSource],
              let target = sources.first
        else { return false }
        return TISSelectInputSource(target) == noErr
    }

    private func stringProperty(_ source: TISInputSource, key: CFString) -> String {
        guard let pointer = TISGetInputSourceProperty(source, key) else { return "" }
        return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
    }
}
