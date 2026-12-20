import Foundation

/// 回声消除状态文案（设置页卡片与菜单栏面板共用）。
enum EchoStatusText {
    struct Summary {
        let text: String
        let isWarning: Bool
        let hasReference: Bool
    }

    /// 参考电平高于这个值才算「正在外放」。
    static let referenceThresholdDBFS: Float = -68

    @MainActor
    static func summary(controller: MicrophoneController, snapshot snap: AudioVisualSnapshot) -> Summary {
        let hasRef = snap.referenceDBFS > referenceThresholdDBFS
        guard case .running = controller.engineStatus else {
            return Summary(text: "等待音频引擎启动…", isWarning: false, hasReference: false)
        }
        if !snap.echoModelLoaded {
            return Summary(text: "回声消除模型加载失败，当前直通（请重新安装 MAIO）", isWarning: true, hasReference: hasRef)
        }
        if snap.echoReferenceStalled {
            return Summary(text: "系统外放参考流暂停（输出设备休眠或无数据），恢复后自动接续", isWarning: false, hasReference: false)
        }
        if !hasRef {
            return Summary(text: "监听系统外放中（当前无外放声音）", isWarning: false, hasReference: false)
        }
        if snap.echoSuppressionDB >= 1 {
            return Summary(
                text: String(format: "正在消除音响声 · 实时抑制 %.0f dB", snap.echoSuppressionDB),
                isWarning: false,
                hasReference: true,
            )
        }
        return Summary(text: "已捕获系统外放参考流，正在适应声场…", isWarning: false, hasReference: true)
    }

    /// 次要诊断行：参考落后量、安全延迟、时钟漂移、高频同步压制。
    static func detail(_ snap: AudioVisualSnapshot) -> String {
        var parts: [String] = []
        if let lag = snap.echoReferenceLagMs {
            parts.append(lag > 0 ? String(format: "参考晚于麦克风 %.0f ms", lag) : String(format: "参考早于麦克风 %.0f ms", -lag))
        }
        if snap.echoCaptureDelayMs > 0 {
            parts.append(String(format: "安全延迟 %.0f ms", snap.echoCaptureDelayMs))
        }
        parts.append(String(format: "时钟漂移 %+.0f ppm（已补偿）", snap.echoDriftPPM))
        parts.append(String(format: "8 kHz 以上同步压制 %.0f dB", -snap.echoHighBandGainDB))
        return parts.joined(separator: " · ")
    }
}
