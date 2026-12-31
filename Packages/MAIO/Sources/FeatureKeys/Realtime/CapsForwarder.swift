import MAIOKit
import Synchronization

/// 远程桌面 App 在前台时，把 Caps 的按下 / 松开转发给它（ADR-0035）。
///
/// Super Caps 开启时 Caps 在 HID 层是"无操作"，远程软件收不到；就算恢复原样，macOS 也只报告大写锁定的切换，
/// 不报告按住。所以按硬件的真实状态补发 keyDown / keyUp，远程软件会当普通键转发，本机不切换大写、不亮灯。
///
/// `capsChanged` 在 Caps 监听线程上调用，`setRemote` 在主线程上调用；在锁里发送，保证先按下后松开。
final class CapsForwarder: Sendable {
    /// kVK_CapsLock
    static let keyCode: UInt16 = 57

    private struct State {
        var isRemote: Bool
        /// 已经发了按下、还没发松开
        var isDown = false
    }

    private let state: Mutex<State>
    private let poster: any SyntheticEventPoster

    init(poster: any SyntheticEventPoster, isRemote: Bool = false) {
        self.poster = poster
        state = Mutex(State(isRemote: isRemote))
    }

    /// 离开远程桌面时还按着 Caps：立即补发松开。按着 Caps 进入时不补发按下，那次按下属于本机
    func setRemote(_ isRemote: Bool) {
        state.withLock { value in
            value.isRemote = isRemote
            if !isRemote {
                release(&value)
            }
        }
    }

    func capsChanged(held: Bool) {
        state.withLock { value in
            if !held {
                release(&value)
            } else if value.isRemote, !value.isDown {
                value.isDown = true
                poster.post(.key(keyCode: Self.keyCode, isDown: true))
            }
        }
    }

    private func release(_ value: inout State) {
        guard value.isDown else { return }
        value.isDown = false
        poster.post(.key(keyCode: Self.keyCode, isDown: false))
    }
}
