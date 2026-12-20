# ADR-0029：内置 CoreAudio HAL 虚拟麦克风驱动，MAIOKit 新增麦克风权限

- 状态：已采纳
- 日期：2026-12-19

## 背景

M10「麦克风」功能（`FeatureMicrophone`，见 `docs/specs/M10-microphone.md`）需要把任意真实物理麦克风的声音经 MAIO 实时 DSP 处理（降噪，以及未来扩展的 EQ / 压缩 / 混响）后，作为一个系统级虚拟麦克风暴露给微信、飞书、腾讯会议、AU 等任意 App 使用。

有两个核心架构决策需要定案：
1. **虚拟麦克风如何实现**：复用第三方 BlackHole，还是在 MAIO 内置自研的 `AudioServerPlugIn`（CoreAudio HAL 驱动）？MAIO 发布版使用自签名证书（ADR-0016，无 Team ID），系统是否接受自签名 HAL 插件，以及能否隐藏输出端避免污染系统扬声器列表？
2. **麦克风权限放哪里**：`MAIOKit.Permission` 目前只有 `.accessibility`、`.inputMonitoring`、`.screenRecording`。麦克风功能（以及已有的录屏功能）都需要麦克风 TCC 权限，是否升级到 `MAIOKit` 统一管理？

## 实测（2026-12-19，macOS 27.2 arm64）

实验程序位于 `/tmp/maio-exp/audio-hal/`（纯 C99 `MAIOAudioProbe.driver` + Swift 客户端 `verify`），使用 MAIO 发布自签名证书（`DCD134758750C8627302A10DBC898AAB7488877F`，Hardened Runtime，无 Team ID）签名：

- **自签名加载**：安装到 `/Library/Audio/Plug-Ins/HAL/` 并重启 `coreaudiod` 后，macOS 27.2 的远程驱动服务（`HALS_RemotePlugInRegistrar`）零报错加载并激活全部设备。
- **单驱动双设备隐身桥**：插件内同时暴露两台共享时钟域的虚拟设备——公开纯输入设备 `MAIO 麦克风`（`IsHidden = 0`, 2ch in / 0ch out）与隐藏纯输出桥 `MAIO Audio Bridge`（`IsHidden = 1`, 0ch in / 2ch out）：
  - `kAudioHardwarePropertyDevices` 与 `system_profiler SPAudioDataType` 中仅出现「MAIO 麦克风」，**系统扬声器输出列表完全干净**。
  - 普通用户态进程通过 `kAudioHardwarePropertyTranslateUIDToDevice` 正常获取隐藏桥 DeviceID（`status = 0`）并开启 IO。
- **端到端回环**：普通用户态进程向隐藏桥写入 440 Hz（幅值 0.5）正弦波，同时从公开「MAIO 麦克风」读回，实测 `RMS = 0.3535`（理论 `0.3536`）、估算频率 `438.6 Hz`，无锁 SPSC FIFO 稳定运行。
- **顺带发现的坑**：无麦克风 TCC 权限的进程调用 CoreAudio 读取任何输入设备时，`AudioDeviceStart` 和 IO 回调均返回 `noErr`，但系统会**静默把输入缓冲全部清零**（不会报错）。因此必须先通过 TCC 权限检查再启动音频引擎。

## 决定

1. **新增内置 HAL 驱动目标 `MAIOAudio`（`AudioDriver/`，`project.yml`）**：
   - 纯 C99 实现（零第三方依赖），编译为 `MAIOAudio.driver` bundle，打包进 `MAIO.app/Contents/Resources/MAIOAudio.driver`。
   - 驱动版本号随工程 `CFBundleVersion` 递增；主程序通过比对内置驱动与 `/Library/Audio/Plug-Ins/HAL/MAIOAudio.driver` 的版本号检测未安装 / 需更新 / 已就绪。
   - 发布流程（`Makefile` 的 `release` 目标）由内向外先签 `MAIOAudio.driver` 与 `MAIOFinderSync.appex`，再签主程序。
2. **驱动内部采用「公开纯输入 + 隐藏纯输出桥」双设备架构**：
   - 公开设备：`MAIO 麦克风`（UID `app.maio.audio.mic`，2ch 输入 / 0ch 输出，48 kHz Float32，`IsHidden = 0`）。
   - 隐藏设备：`MAIO Audio Bridge`（UID `app.maio.audio.bridge`，0ch 输入 / 2ch 输出，48 kHz Float32，`IsHidden = 1`）。
   - 两台设备在同一驱动进程内存内通过无锁 SPSC 环形缓冲直连，共享同一主机时钟域；Bridge 无活跃写入时，「MAIO 麦克风」自动输出静音（全 0）。
   - 安装 / 更新 / 卸载通过主程序内一键触发管理员授权（拷贝或删除 `/Library/Audio/Plug-Ins/HAL/MAIOAudio.driver` 并重启 `coreaudiod`），无需用户使用终端或 Homebrew。
3. **DSP 全部原生运行在 MAIO 主程序内**：
   - 使用 Swift + `Accelerate`（`vDSP`）+ `CoreAudio`，零第三方依赖，不内嵌 Python。
   - 物理麦克风与虚拟桥之间因硬件时钟不同源产生的漂移，由主程序侧的自适应重采样（ASRC）平滑吸收，避免硬丢帧产生的咔哒声。
   - 驱动保持极薄透明管道定位，后续迭代降噪算法、EQ、压缩、混响只需升级主程序，无需重新安装驱动。
4. **`MAIOKit.Permission` 新增 `.microphone`**：
   - `SystemPermissions` 使用 `AVCaptureDevice.authorizationStatus(for: .audio)` 检测、`AVCaptureDevice.requestAccess(for: .audio)` 申请，并在需要时打开系统设置 `Privacy_Microphone`。
   - 「通用 › 权限」总表统一展示麦克风权限状态；`FeatureMicrophone` 在 `manifest.requiredPermissions` 中声明 `[.microphone]`。

## 备选方案

- **复用 BlackHole 2ch**：需要用户借助 Homebrew 或手动安装第三方软件；系统里显示「BlackHole 2ch」而非 MAIO，且会在扬声器输出列表中多出一个容易误切的假输出设备。用户明确否决。
- **AudioDriverKit（DriverKit 系统扩展）**：需要向 Apple 申请专属付费 Entitlement 审核，无法使用 MAIO 现有的自签名分发链路。否决。
- **驱动与主程序通过 POSIX 共享内存 / XPC 通信**：macOS 下驱动运行在受限沙盒的远程驱动服务中，跨进程共享内存和权限配置复杂易踩坑；采用同驱动内隐藏输出桥走标准 CoreAudio IO，零沙盒与 IPC 风险。否决。
- **麦克风权限只放在 `FeatureMicrophone` 内部**：录屏功能也会使用麦克风，且无 TCC 时 CoreAudio 静默返 0 的特性要求启动前强拦截；放进 `MAIOKit.Permission` 由 `FeatureHost` 统一门禁更清晰。否决。

## 后果

- `MAIOKit` 的 `Permission` 枚举增加 `.microphone` case，需同步更新 `MAIOCore/Permissions/SystemPermissions.swift`、`MAIOTesting` 假实现和 `MAIOShell` 权限 UI。
- 首次启用「麦克风」功能或极少数驱动本身升级时，需要用户点一次授权框并接受 `coreaudiod` 重启带来的约 1 秒声音中断。
- 用户卸载 `MAIO.app` 时若未在设置页先点“卸载虚拟麦克风”，`/Library/Audio/Plug-Ins/HAL/MAIOAudio.driver` 会保留在系统目录（保持静默无害）；设置页提供显式一键卸载入口并在 README 中说明手动清理路径。
