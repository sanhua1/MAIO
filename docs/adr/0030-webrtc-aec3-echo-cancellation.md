# ADR-0030：引入 WebRTC AEC3（白名单第三方依赖）与 CoreAudio Process Tap 消除音响外放回声

- 状态：已被 ADR-0033 取代（2026-12-19，WebRTC AEC3 已整体删除；正文保留作历史）
- 日期：2026-12-19

## 背景

用户在通话或语音时使用外接音响（如显示器 3.5 mm 音箱）外放对方人声、音乐、视频或游戏音效，导致桌面麦克风录进大量音响背景声。现有的频谱减法/MCRA 降噪（M10）只能压制稳态底噪（风扇、空调、电流声），无法分辨非稳态的音响外放声与用户人声，需要引入成熟的**声学回声消除（AEC）**。

## 决定

1. **将独立版 WebRTC AEC3 加入第三方依赖白名单（target `CWebRTCAEC3`）**：
   - 来源：`Enaium/webrtc-aec3`（commit `4252234fc2101396d30820ada8c9fc28050cc697`，源自 Google WebRTC AEC3），**BSD-3-Clause** 许可证，零外部依赖。
   - 存放位置：`Packages/MAIO/Sources/CWebRTCAEC3/`（保留上游 `LICENSE`，仅暴露极简 C99 头文件 `include/maio_aec3.h`），随 SPM 原生编译为静态目标（C++20、arm64 NEON 优化），**仅限 `FeatureMicrophone` 依赖**，不对其他模块开放。
2. **使用 macOS 原生 CoreAudio Process Tap 捕获全系统外放参考流**：
   - 使用 `CATapDescription(monoGlobalTapButExcludeProcesses:)` + `AudioHardwareCreateProcessTap` + 私有 Aggregate Device 实时捕获全系统外放音频作为 AEC3 的远端参考信号（Far-end Reference）。
   - **排除 MAIO 自身进程**（通过 `kAudioHardwarePropertyTranslatePIDToProcessObject` 查得本进程 `AudioObjectID`）：避免把 MAIO 写往隐藏桥接设备 `MAIO Audio Bridge` 或 5 秒 A/B 试听回放的音频混入参考流。
   - 在 `App/Info.plist` 添加 `NSAudioCaptureUsageDescription` 说明“仅系统录音”用途；若用户尚未授予系统录音权限或 Tap 创建失败，AEC 优雅降级为不生效，**不影响常规麦克风降噪运行**。
3. **接入效果链的位置与时钟对齐**：
   - 效果链顺序固定为：`80 Hz 高通 → [WebRTC AEC3 回声消除 (10 ms / 480 帧)] → [频谱降噪 (STFT 512 Hop)] → 「MAIO 麦克风」`（AEC 必须位于非线性频谱降噪之前，以免破坏线性声学传递函数）。
   - 远端参考流与物理麦采集流通过独立无锁环形缓冲 + 轻量 ASRC 保持 48 kHz 同步。

## 备选方案

- **Apple `AUVoiceIO`（VoiceProcessingIO）**：零第三方依赖，但在 macOS 上易触发系统音频 Ducking（压低外放音量或降质），且对跨 App 游戏/音乐外放 + 外接 DP 显示器音箱的消除可控性弱、内置黑盒降噪易与自有降噪冲突。用户确认直接采用更成熟的 WebRTC AEC3。
- **SpeexDSP**：代码轻但对双讲、音箱非线性失真和延迟抖动的鲁棒性远逊于 WebRTC AEC3。否决。
- **ScreenCaptureKit 捕获系统音频**：需要“屏幕与系统录音”完整录屏权限且延迟偏高；CoreAudio Process Tap 专为低延迟音频设计且仅需“仅系统录音”权限，更轻更贴合。

## 后果

- `Packages/MAIO/Package.swift` 新增 C++20 静态目标 `CWebRTCAEC3`，由 `FeatureMicrophone` 白名单依赖；首次编译增加约数秒 C++ 编译耗时，增量构建无感知。
- 最终 App 体积增加约 1 MB。
- 用户首次打开「消除音响外放」开关时，macOS 会弹出一次“仅系统录音”授权框；授权后永久生效。
