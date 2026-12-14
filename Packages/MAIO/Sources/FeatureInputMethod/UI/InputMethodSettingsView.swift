import MAIOKit
import MAIOUI
import SwiftUI

struct InputMethodSettingsView: View {
    let settings: any SettingsService
    let controller: InputMethodController?
    @State private var value: InputMethodSettings

    init(settings: any SettingsService, controller: InputMethodController?) {
        self.settings = settings
        self.controller = controller
        _value = State(initialValue: settings.load(InputMethodSettings.self))
    }

    var body: some View {
        Group {
            Picker("固定输入法", selection: selectionBinding) {
                if !isSelectionInAvailableList {
                    Text("\(missingDisplayName)（未在系统中开启）")
                        .tag(value.pinnedInputSourceID)
                }
                ForEach(availableSources) { source in
                    Text(source.name).tag(source.id)
                }
            }
            Text("读取 macOS 当前已开启的输入法。固定后，即使手动切到其他输入法或切换应用，也会立即切回这里选中的输入法；进入密码框时会暂时避让，离开后自动恢复。")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let controller {
                LabeledContent("当前输入法") {
                    Text(controller.currentSourceName)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("守护状态") {
                    statusBadge(for: controller.status)
                }
                LabeledContent("自动切回") {
                    Text(restoreSummary(for: controller))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                HStack {
                    Button("刷新输入法列表") {
                        controller.refreshSources()
                    }
                    Button("立即切回") {
                        controller.enforceNow()
                    }
                    .disabled(controller.resolvedTarget == nil)
                    Spacer()
                    Button("恢复默认（微信输入法）") {
                        value = .defaultValue
                    }
                    .disabled(value == .defaultValue)
                }
            }
        }
        .onChange(of: value) { _, newValue in
            settings.save(newValue)
        }
    }

    private var availableSources: [InputSourceInfo] {
        controller?.availableSources ?? []
    }

    private var isSelectionInAvailableList: Bool {
        availableSources.contains { $0.id == value.pinnedInputSourceID }
    }

    private var missingDisplayName: String {
        value.pinnedInputSourceName.isEmpty ? value.pinnedInputSourceID : value.pinnedInputSourceName
    }

    private var selectionBinding: Binding<String> {
        Binding(
            get: { value.pinnedInputSourceID },
            set: { newID in
                let matchedName = availableSources.first { $0.id == newID }?.name
                value.pinnedInputSourceID = newID
                if let matchedName {
                    value.pinnedInputSourceName = matchedName
                }
            },
        )
    }

    @ViewBuilder
    private func statusBadge(for status: InputMethodController.Status) -> some View {
        switch status {
        case .idle:
            StatusBadge("未启动", tone: .neutral)
        case let .locked(target):
            StatusBadge("已固定为 \(target.name)", tone: .positive)
        case .waitingSecureInput:
            StatusBadge("密码输入中，结束后自动切回", tone: .warning)
        case let .targetUnavailable(configuredName):
            StatusBadge("未在系统已开启输入法中找到「\(configuredName)」", tone: .warning)
        case .throttled:
            StatusBadge("等待重试切回…", tone: .warning)
        }
    }

    private func restoreSummary(for controller: InputMethodController) -> String {
        guard controller.restoreCount > 0 else { return "0 次" }
        guard let last = controller.lastRestoredAt else {
            return "\(controller.restoreCount) 次"
        }
        let time = last.formatted(date: .omitted, time: .standard)
        return "\(controller.restoreCount) 次（最近 \(time)）"
    }
}
