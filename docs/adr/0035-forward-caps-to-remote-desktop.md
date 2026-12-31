# ADR-0035：远程桌面在前台时转发 Caps 的按下 / 松开

- 状态：已采纳
- 日期：2026-12-31
- 修订：ADR-0027（"远程电脑收不到 Caps"这条后果）
- 关联：ADR-0022（Caps 分层）

## 背景

远程桌面 App 在前台时，ADR-0027 让出了 event tap 层的 Super Caps，但 Caps 在 HID 层仍是"无操作"。
用户在 UU 远程里按 Caps+WASD，Windows 只收到普通的 WASD。Windows 上的 WAIO 有自己的 Super Caps，用户希望把 Caps 透传过去，
并且放在「通用 › 远程桌面」里管（起初只跟总开关，同日按用户要求加了单独的「透传 Caps」开关，默认打开）。

**只撤掉"无操作"映射不够**（2026-12-31 反汇编 UU 远程 Mac 版得出）：
- macOS 对 Caps 只在大写锁定切换时发 flagsChanged，不报告按住；
- UU 收到键码 57 的 flagsChanged 后，等一小段时间，再给远程发一次"切到大写 / 小写"的状态同步，不是按下 / 松开；
- WAIO 要收到 Caps 的按下，并在松开之前一直当作按住，所以分层不会生效。
- UU 的 keyDown / keyUp 走另一条普通键的路径，没有看到对键码 57 的过滤（用户实测确认会转发，WAIO 能识别按住）。

## 决定

1. HID 层映射不变（Caps 仍是"无操作"）。`CapsKeyMonitor` 本来就从硬件读到真实的按下 / 松开；远程桌面在前台时，
   `CapsForwarder` 按这个状态补发键码 57 的 **keyDown / keyUp**（不是 flagsChanged）。
2. `MAIOKit` 新增：
   - `SyntheticEvent.key(keyCode:isDown:)`：单独的按下 / 抬起；
   - `SystemEventService.forwardsCapsToRemote` / `capsForwardingChanges()`：现在该不该转发（总开关和「透传 Caps」都打开，且名单里的 App 在前台）。
     功能不自己判断名单和开关，由 `RemoteDesktopMode` 统一给出。
3. 离开远程桌面时还按着 Caps：立即补发松开。按着 Caps 进入时不补发按下，那次按下属于本机。

## 备选方案

- 本机翻译好再发（Caps+W → ↑）：不依赖远程电脑，但行首 / 行尾等键两个系统不同，层里的键要维护两份。用户选择透传。
- 前台是远程桌面时撤掉 Caps 的映射：见背景，分层不会生效，还会切换本机的大写锁定。
- 换成 F18 等冷门键转发：要改 WAIO，而且用户不希望占用 F 区。

## 后果

- 远程电脑要自己处理 Caps（例如 WAIO 的 Super Caps）；没有的话，按 Caps 就是远程电脑上普通的 Caps Lock。
- 关掉 Super Caps 时不转发，Caps 是系统原本的行为。
- 名单里的软件不在远程会话里（例如停在 UU 的设备列表）时也会收到键码 57 的 keyDown，没有文字，最多响一声提示音。
- 别的远程软件怎么处理键码 57 的 keyDown 没有验证。
