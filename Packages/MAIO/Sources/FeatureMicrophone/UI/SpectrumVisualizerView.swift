import SwiftUI

/// 60 fps 双轨实时频谱画布：浅灰底层展示原始输入，主题色上层展示处理后输出。
struct SpectrumVisualizerView: View {
    let probe: SpectrumProbe
    let denoiseEnabled: Bool
    let isMuted: Bool
    let isRunning: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isRunning)) { _ in
            let snapshot = isRunning ? probe.latestSnapshot() : .empty
            canvasCard(snapshot: snapshot)
        }
        .onAppear { probe.beginObserving() }
        .onDisappear { probe.endObserving() }
    }

    private func canvasCard(snapshot: AudioVisualSnapshot) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .fill(.background.secondary)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.separator.opacity(0.6), lineWidth: 0.5),
                )

            spectrumCanvas(snapshot: snapshot)
                .padding(.horizontal, 12)
                .padding(.top, 28)
                .padding(.bottom, 10)

            VStack {
                topMetricsBar(snapshot: snapshot)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                Spacer()
            }

            if snapshot.isAuditionRecording {
                auditionOverlay(snapshot: snapshot)
            } else if !isRunning {
                idleOverlay
            }
        }
        .frame(height: 128)
    }

    private func spectrumCanvas(snapshot: AudioVisualSnapshot) -> some View {
        Canvas { context, size in
            let count = snapshot.rawBands.count
            guard count > 0, size.width > 0, size.height > 0 else { return }

            let gap: CGFloat = 2.5
            let barWidth = max(2, (size.width - gap * CGFloat(count - 1)) / CGFloat(count))
            let radius = min(barWidth * 0.45, 3)

            drawGridLines(context: &context, size: size)

            for i in 0 ..< count {
                let x = CGFloat(i) * (barWidth + gap)
                let rawH = max(2, CGFloat(snapshot.rawBands[i]) * size.height)
                let procH = max(2, CGFloat(snapshot.processedBands[i]) * size.height)

                let rawRect = CGRect(x: x, y: size.height - rawH, width: barWidth, height: rawH)
                context.fill(
                    Path(roundedRect: rawRect, cornerRadius: radius),
                    with: .color(.secondary.opacity(0.24)),
                )

                let procRect = CGRect(x: x, y: size.height - procH, width: barWidth, height: procH)
                context.fill(
                    Path(roundedRect: procRect, cornerRadius: radius),
                    with: .linearGradient(
                        Gradient(colors: processedGradientColors),
                        startPoint: CGPoint(x: x, y: size.height),
                        endPoint: CGPoint(x: x, y: size.height - procH),
                    ),
                )
            }
        }
    }

    private var processedGradientColors: [Color] {
        if isMuted {
            return [.secondary.opacity(0.3), .secondary.opacity(0.15)]
        }
        if denoiseEnabled {
            return [Color.accentColor.opacity(0.55), Color.accentColor]
        }
        return [.teal.opacity(0.45), .teal.opacity(0.8)]
    }

    private func drawGridLines(context: inout GraphicsContext, size: CGSize) {
        for fraction in [0.25, 0.5, 0.75] {
            let y = size.height * fraction
            var path = Path()
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: size.width, y: y))
            context.stroke(path, with: .color(.secondary.opacity(0.08)), lineWidth: 0.5)
        }
    }

    private func topMetricsBar(snapshot: AudioVisualSnapshot) -> some View {
        HStack(spacing: 10) {
            legendDot(color: .secondary.opacity(0.45), title: "原始")
            legendDot(
                color: isMuted ? .secondary : (denoiseEnabled ? .accentColor : .teal),
                title: isMuted ? "已静音" : (denoiseEnabled ? "降噪输出" : "直通输出"),
            )
            Spacer()
            if isRunning {
                Text("\(formatDB(snapshot.rawDBFS)) → \(formatDB(snapshot.processedDBFS)) dB")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func legendDot(color: Color, title: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func auditionOverlay(snapshot: AudioVisualSnapshot) -> some View {
        let remain = max(0, (1.0 - snapshot.auditionProgress) * 5.0)
        return HStack(spacing: 10) {
            Circle().fill(.red).frame(width: 8, height: 8)
            Text("请正常说话，正在录制 5 秒 A/B 试听（剩余 \(String(format: "%.1f", remain)) 秒）")
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: .capsule)
    }

    private var idleOverlay: some View {
        Text("音频引擎待机中")
            .font(.caption)
            .foregroundStyle(.tertiary)
    }

    private func formatDB(_ db: Float) -> String {
        db <= -85 ? "-∞" : String(format: "%.0f", db)
    }
}
