import SwiftUI

/// 菜单栏面板里的开关按钮样式：开着 = 实心强调色（或指定颜色）+ 白字，关着 = 灰底。
/// 不用 `.bordered` + `.tint`：NSMenu 里的视图所在窗口不是 key window，系统会把 tint 画成灰色，开关看起来一样。
struct MenuToggleChipStyle: ButtonStyle {
    let isOn: Bool
    var onColor: Color = .accentColor

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: isOn ? .semibold : .regular))
            .foregroundStyle(isOn ? Color.white : Color.primary.opacity(0.75))
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isOn ? onColor : Color.secondary.opacity(0.18)),
            )
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}
