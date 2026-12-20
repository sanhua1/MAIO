# 麦克风（FeatureMicrophone）

把任意真实物理麦克风的声音经原生 DSP 实时处理后，输出到 MAIO 内置虚拟麦克风 **「MAIO 麦克风」**，供微信、飞书、腾讯会议、AU 等任意软件选用。

## 特点

- **内置 CoreAudio HAL 驱动（`AudioDriver/`）**：不依赖 Homebrew 或第三方虚拟声卡；采用「公开纯输入 + 隐藏纯输出桥」双设备架构，不会在系统扬声器输出列表中多出假喇叭。
- **消除音响外放回声（神经网络 LocalVQE v1.4-AEC + CoreAudio Process Tap，ADR-0033）**：捕获全系统外放音频（自动排除 MAIO 自身），
  在通话时消除麦克风录进的音箱声（语音 / 音乐 / 视频 / 游戏），**只去回声**，人声、房间声、底噪原样保留（底噪交给下面独立的降噪），不影响外放音质。
  - 模型：LocalVQE v1.4-AEC（20 万参数，经典自适应滤波 + 小型神经掩码），ggml 编进 App、纯 CPU 推理，在 DSP 线程同步运行；
    M1 Pro 上每 16 ms 帧约 2.5 ms（基准测试约占单核 16%；装进 App 后 `ps -M` 看 DSP 线程约 35～40%，推测空闲时被调度到能效核，仍远低于实时预算）。
  - 模型只处理 16 kHz（0～8 kHz）。8 kHz 以上不丢、也不原样放过：按模型在 4～7.5 kHz 实际压掉的比例同步压低（快压慢放），
    两路用同一组 FIR 滤波器互补分频，没有回声时输出与输入一致、高频不发闷。
  - 参考流：用回调硬件时间戳测两颗晶振的真实采样率并补偿漂移；立体声混成单声道后与麦克风逐样本配对，参考尽量用最新的；
    参考可能晚于回声（低延迟扬声器 + Tap 大回调块等）时自动给麦克风加采集安全延迟（只增不减，最多 40 ms，换输出设备重来）；
  - 自身回环保护：检测到「MAIO 麦克风」被实时放回音箱（录音软件输入监听、回环测试）时，自动从参考中减去自己的输出，避免把人声一起消掉，并在卡片中提示；
  - 设置页显示实时抑制量、参考落后量、安全延迟、时钟漂移、8 kHz 以上同步压制量；「录制诊断样本」可导出 20 秒真实场景录音用于离线复现。
  - 处理延迟：16 ms 帧 + 本级 18 ms（降采样 1 ms + 模型 16 ms + 升采样 1 ms）+ 采集安全延迟（常见 0～10 ms）。
  - 已知限制：立体声只用混缩参考，左右声道内容差别极大的宽声场音乐消除量会下降（模拟极端情况约 17 dB，正常约 40 dB）。
- **菜单栏面板**：消外放 / 降噪 / 静音开关、回声消除实时状态、降噪强度都能在菜单栏里完成。
- **支持任意物理麦克风**：自动排除 MAIO 虚拟设备防自回环，按设备 UID 记忆选择，拔插自动恢复。
- **DeepFilterNet3 神经网络降噪（ADR-0034）**：48 kHz 全频带，去掉风扇、电流、交流嗡嗡声、键盘声等，人声饱满不缺频段；
  MAIO 自己的 C 移植（`Sources/CDeepFilterNet`，只依赖 Accelerate），约 4% 单核，额外延迟约 40 ms（模型 30 ms + 拼帧 10 ms）。
  - 强度滑块表示「最多压多少 dB」：轻柔约 18 dB、均衡约 25 dB、强力约 32 dB，拉满不限（停顿处接近静音）。
  - 关闭降噪时模型继续运行、原声比例平滑升到 100%，开关不爆音、延迟不跳。模型加载失败时原声直通并在设置页提示。
- **无漂移咔声**：内置轻量 ASRC 自适应时钟漂移重采样，消除物理麦与虚拟设备晶振微差引起的欠载/溢出咔声。
- **面向未来扩展**：基于 `AudioProcessor` 效果链协议，后续可直接叠加噪声门、参数 EQ、压缩器、限幅器、混响。

## 所需权限

- **麦克风**（`Permission.microphone`）：在「通用 › 权限」统一管理。
- **内置虚拟麦克风驱动**：首次使用在「麦克风」设置页点「安装虚拟麦克风」，通过一次管理员授权安装到 `/Library/Audio/Plug-Ins/HAL/MAIOAudio.driver`（无需重启电脑）。

## 命令

| 命令 ID | 说明 |
|---|---|
| `microphone.toggleEchoCancellation` | 开启或关闭「消除音响外放」（LocalVQE 神经网络回声消除），并弹出 HUD 提示 |
| `microphone.toggleDenoise` | 在「降噪」与「直通」之间切换，并弹出 HUD 提示 |
| `microphone.toggleMute` | 一键静音或恢复「MAIO 麦克风」虚拟输出，并弹出 HUD 提示 |

## 设置项（`config/features/microphone.json`）

| 字段 | 默认值 | 说明 |
|---|---|---|
| `inputDeviceUID` | `""` | 指定上游物理麦克风 UID；空串表示自动选择默认真实麦克风 |
| `echoCancellationEnabled` | `false` | 是否开启音响外放回声消除（LocalVQE v1.4-AEC）。旧版的 `echoCancellationStrength`、`useEchoCalibration` 已删除，配置里残留的会被忽略 |
| `denoiseEnabled` | `true` | 是否开启降噪（关闭即直通）。旧版经典降噪的 `denoiseEngine`、`denoiseMode`、`useCustomParameters`、`custom*` 已删除，配置里残留的会被忽略 |
| `strength` | `0.55` | 降噪强度 `[0, 1]`：最多压 18 / 25 / 32 dB（轻柔 0.25 / 均衡 0.55 / 强力 0.85），≥ 0.97 不限 |
| `highPassEnabled` | `true` | 是否启用 2 阶 Butterworth 低切高通 |
| `highPassFrequency` | `80` | 高通截止频率（Hz） |
| `isMuted` | `false` | 虚拟麦克风全局静音开关 |

## 回声消除诊断录音

「消除音响外放」开启且引擎运行时，点卡片里的 **「录制诊断样本」**：录 20 秒（请保持音箱外放，中途自己说几句话），
保存到 `~/Downloads/MAIO-回声诊断-<时间>/`：`mic.wav`（回声消除前，已过高通、已含采集安全延迟）、`reference.wav`（与 mic 逐样本配对送入模型的系统外放参考，单声道）、
`aec.wav`（回声消除后、降噪前，比 mic 晚 18 ms）、`frames.csv`（每 16 ms 的抑制量 / 高频增益 / 参考落后量 / 漂移）、`info.txt`。
离线复现（逐 0.5 s 打印电平）：`MAIO_AEC_DIAG_DIR=<文件夹> swift test --package-path Packages/MAIO --filter AECReplayTests`，
加 `MAIO_AEC_REPLAY_WRITE=1` 会写出 `replay-localvqe.wav` 供试听。旧版导出的立体声 reference.wav 也能读（自动混成单声道）。

## 测试

- `AECReplayTests`：用户两段真实录音（本机 `~/Downloads/MAIO-回声诊断-20261219-202719`、`-202838`，不在仓库里，找不到自动跳过）回归：
  只有音箱声的片段剩余回声、说话段 SI-SDR、边放边说时人声电平与高频。
- `AECRealisticTests`：模拟器（两套时钟、回调抖动、漂移、混响、失真、输入监听回环）走与 App 相同的参考管线。
- `NeuralDenoiseTests`：DeepFilterNet3 模型加载、压噪、重置一致性；降噪级 512 → 480 拼帧与干湿对齐；旧配置字段兼容。
- `EchoStageComponentTests`：模型加载与哈希白名单、流式延迟、分频互补、参考 FIFO、安全延迟、高频增益。
- 实机（会用音箱放声音，默认跳过）：`MAIO_AEC_LIVE_CAPTURE=<麦克风 UID>` 采集、`MAIO_AEC_LIVE_REPLAY=1` 回放，见 `Tests/FeatureMicrophoneTests/Live/AECLiveTests.swift`。

## 第三方声明

- **LocalVQE**（`Sources/CLocalVQE`）：Copyright 2024-2026 Richard Sherwood Palethorpe（LocalAI team），Apache License 2.0。
  DeepVQE（Indenbom et al., Interspeech 2023）的流式衍生实现。
- **LocalVQE v1.4-AEC 模型权重**（`Resources/localvqe-v1.4-aec-200K-f32.gguf`，来自 https://huggingface.co/LocalAI-io/LocalVQE ）：
  训练数据为 ICASSP 2023 DNS Challenge（Microsoft，CC BY 4.0），并用 ICASSP 2022/2023 AEC Challenge 数据微调。
  上游提示：训练数据经 DNSMOS 过滤，尖叫、哭喊等可能被当作噪声削弱，不要用于紧急或安全关键场合。
- **ggml**（`Sources/CGGML`）：Copyright The ggml authors，MIT License。
- **DeepFilterNet3 模型权重**（`Resources/deepfilternet3.dfn`，由官方预训练模型导出）：Copyright Hendrik Schröter，
  MIT OR Apache-2.0（`Sources/CDeepFilterNet/LICENSE-MIT`、`LICENSE-APACHE`）。推理代码是 MAIO 按上游实现写的 C 移植。

## 卸载与清理

在「麦克风」设置页底部点击 **「卸载驱动」** 即可干净移除 `/Library/Audio/Plug-Ins/HAL/MAIOAudio.driver`；若已提前删除 `MAIO.app`，也可手动删除该目录后执行 `sudo killall -9 coreaudiod`。
