import SwiftUI

/// 内置虚拟麦克风驱动未就绪时的极简引导卡片（驱动就绪后自动隐藏）。
struct DriverSetupBanner: View {
    let status: DriverStatus
    let isBusy: Bool
    let onInstall: () -> Void
    let onRefresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: iconName)
                    .font(.title2)
                    .foregroundStyle(iconColor)
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.headline)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                actionButton
            }

            Text("原理：MAIO 会把降噪后的声音送入内置「MAIO 麦克风」，在微信、飞书、腾讯会议或 AU 里选中它即可。安装需输入管理员密码，系统声音会短暂中断约 1 秒，无需重启电脑。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 10))
    }

    @ViewBuilder
    private var actionButton: some View {
        if isBusy {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("处理中…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            switch status {
            case .notInstalled:
                Button("安装虚拟麦克风", action: onInstall)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
            case .needsUpdate:
                Button("更新驱动", action: onInstall)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
            case .installedNeedsRestart:
                HStack(spacing: 6) {
                    Button("重新检测", action: onRefresh)
                    Button("重新安装", action: onInstall)
                        .buttonStyle(.borderedProminent)
                }
            case .bundleMissing:
                Button("重新检测", action: onRefresh)
            case .ready:
                EmptyView()
            }
        }
    }

    private var iconName: String {
        switch status {
        case .needsUpdate: "arrow.triangle.2.circlepath.circle.fill"
        case .bundleMissing: "exclamationmark.triangle.fill"
        default: "waveform.badge.plus"
        }
    }

    private var iconColor: Color {
        switch status {
        case .bundleMissing: .orange
        default: .accentColor
        }
    }

    private var title: String {
        switch status {
        case .notInstalled: "需要安装 MAIO 内置虚拟麦克风"
        case let .needsUpdate(installed, bundled): "虚拟麦克风驱动有新版本（v\(installed) → v\(bundled)）"
        case .installedNeedsRestart: "虚拟麦克风驱动尚未激活"
        case .bundleMissing: "未找到内置驱动文件"
        case .ready: "驱动已就绪"
        }
    }

    private var subtitle: String {
        switch status {
        case .notInstalled:
            "无需安装 Homebrew 或第三方声卡，点击右侧按钮一键启用纯输入「MAIO 麦克风」，不会污染系统扬声器列表。"
        case .needsUpdate:
            "一键更新以保持与当前 MAIO 版本一致。"
        case .installedNeedsRestart:
            "驱动文件已存在，但系统音频服务未加载它，点击重新安装以重载音频服务。"
        case .bundleMissing:
            "请使用完整构建的 MAIO.app 运行以启用内置虚拟麦克风驱动。"
        case .ready:
            ""
        }
    }
}
