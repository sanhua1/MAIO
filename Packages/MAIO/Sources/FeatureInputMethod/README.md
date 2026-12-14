# 输入法固定（`inputMethod`）

读取 macOS 当前已开启的输入法，供用户选择一个输入法进行固定；固定后，无论是手动切换、切换应用还是系统自动切换，都会立即切回已选输入法。

## 默认行为

- **功能开关**：默认关闭（`enabledByDefault: false`），用户在设置中自行开启。
- **默认固定目标**：微信输入法（`com.tencent.inputmethod.wetype.pinyin`），可在设置页随时改为系统当前开启的任何其他输入法。

## 命令

无（纯后台守护功能，通过设置页配置）。

## 设置项（`config/features/inputMethod.json`）

| 字段 | 默认值 | 说明 |
|---|---|---|
| `pinnedInputSourceID` | `"com.tencent.inputmethod.wetype.pinyin"` | 固定的输入法 ID（默认微信输入法） |
| `pinnedInputSourceName` | `"微信输入法"` | 上次选择时的显示名称，用于在对应输入法未开启时展示提示 |

## 所需权限

无。基于 Carbon TIS（Text Input Sources）接口工作，不需要辅助功能、输入监控或屏幕录制权限。

## 守护机制与边界处理

- **实时监听**：通过 `CFNotificationCenterGetDistributedCenter()` 订阅 `kTISNotifySelectedKeyboardInputSourceChanged` 和 `kTISNotifyEnabledKeyboardInputSourcesChanged`，切换发生时毫秒级切回。
- **多通道兜底**：同时监听前台 App 变化（`SystemEventService`）、系统睡眠/屏幕唤醒，并配 500 ms 轻量巡检与切回后短延迟复核（35 ms / 180 ms），覆盖漏发通知或系统延迟覆盖的场景。
- **密码框避让**：检测到 `IsSecureEventInputEnabled()` 为真时暂停切回，避免干扰密码输入；离开密码框后自动恢复。
- **防风暴保护**：极端异常下连续切回失败或短时间高频触发时自动短暂退避（0.5 s），避免 CPU 占满。

## 已知限制

- 目标输入法必须已在「系统设置 › 键盘 › 输入法」中启用；若被移除，界面会提示未找到该输入法，不会强制切换。
