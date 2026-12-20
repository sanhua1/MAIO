# M10 麦克风（FeatureMicrophone）

> **2026-12-20 注**：本文的降噪部分（`SpectralDenoiser`、自适应 / 噪声指纹双模式、底噪采样、alpha / floor / smooth）已整体删除，
> 降噪改为 DeepFilterNet3（ADR-0034）。下文相关段落只是历史。

> 2026-12-19 用户提出，架构决策见 [ADR-0029](../adr/0029-virtual-microphone-hal-and-permission.md)。
> 原型参考：作者本机的一个频谱减法降噪原型（未公开）。

---

## 1. 背景与目标

桌面电容麦 / 耳机麦在日常语音、开会、录屏时常带有风扇、空调、电流声等稳态底噪，此前通过独立 Python 原型验证了“高通 + STFT 频谱减法 → 虚拟声卡”的降噪可行性，但存在明显痛点：
- 依赖外部 Python 环境与第三方虚拟声卡（BlackHole），且 BlackHole 会污染系统扬声器输出列表；
- 默认只面向单一麦克风（Razer），参数全部命令行配置，缺乏直观可视化和 A/B 对比；
- 物理麦与虚拟声卡时钟不同源，长时间运行会因硬丢帧产生轻微“咔”声。

**目标**：在 MAIO 中新增原生模块 **「麦克风」**（`FeatureMicrophone`，id `microphone`，`enabledByDefault: false`）：
1. **自带虚拟麦克风**：内置极薄 CoreAudio HAL 驱动，系统里直接提供纯输入设备 **「MAIO 麦克风」**，不依赖 Homebrew/BlackHole，不污染扬声器列表；
2. **支持任意上游麦克风**：可任选系统中的真实物理麦克风（拔插自动重连），并按设备独立保存噪声指纹；
3. **开箱即用 + 可精准校准**：同时提供**免采样自适应模式**（打开即降噪）和**手动采样精准模式**（采样几秒环境底噪，精准消除风扇/电流等稳态噪声）；
4. **界面优雅且克制**：默认极简（一个强度滑块 + 采样 + 5 秒试听对比），配合 60 fps 实时频谱/电平与采样可视化，高级参数折叠隐藏；
5. **面向未来扩展**：DSP 引擎与设置页均按“效果链”设计，V1 先落地降噪，后续可直接叠加噪声门、参数 EQ、压缩器、限幅器、混响，无需重构底层。

---

## 2. 用户故事与验收标准

| 编号 | 场景 | 验收标准 |
|---|---|---|
| F1 | 权限与驱动一键就绪 | 未授权麦克风时，在「通用 › 权限」和「麦克风」页均可一键授权；未安装内置驱动时，点「安装 MAIO 虚拟麦克风」弹管理员授权框，1~2 秒后自动完成安装并点亮就绪态，无需重启 MAIO 或电脑 |
| F2 | 系统设备干净 | 安装驱动后，系统设置 / 微信 / 飞书 / AU 的**输入**列表出现「MAIO 麦克风」（2ch 48 kHz），**输出（扬声器）列表不出现**任何 MAIO 虚拟设备 |
| F3 | 任意上游麦克风与防回环 | 可在设置页选择任意真实物理麦克风；列表自动排除「MAIO 麦克风」；按 `DeviceUID` 记忆选择，USB 麦克风拔掉后平滑静音，插回后自动恢复处理 |
| F4 | 免采样即刻降噪 | 用户从未采样过噪声指纹时，直接打开降噪即可明显压制环境底噪（自适应底噪追踪模式），无明显破音或吞字头 |
| F5 | 鲁棒底噪采样与可视化 | 点击「采样环境底噪」，画布原地进入 4 秒平滑倒计时并显示实时环境波形；采样期间偶发轻微磕碰自动剔除离群帧；完成后在频谱图底部以细虚线标出该设备的噪声指纹，并按设备 `UID` 持久化 |
| F6 | 实时双轨可视化 | 设置页开启时，以 ~60 fps 柔和展示「原始输入（浅灰）」与「处理后输出（主题色）」的实时频谱及 dBFS 电平，关闭设置窗口时自动停止采集可视化快照，零额外 UI 功耗 |
| F7 | 极简调节 + 高级折叠 | 默认只露「降噪强度」连续滑块（轻柔 / 均衡 / 强力）；展开「高级参数」后可微调高通截止频率、过减 `alpha`、底噪下限 `floor`、时间平滑 `smooth`、以及“恢复默认”，修改实时生效无爆音 |
| F8 | 内置 5 秒 A/B 试听对比 | 在设置页点「试听对比」可录 5 秒语音，当场切换回放「原始声音」与「处理后声音」（播放时不经麦克风环回，避免扬声器啸叫） |
| F9 | 长时间无漂移咔声 | 连续运行 ≥ 30 分钟（USB 物理麦 → MAIO → 虚拟麦），无周期性欠载/溢出导致的咔哒声 |
| F10 | 菜单栏与全局快捷键 | 开启功能时，菜单栏顶部出现紧凑麦克风状态条（实时微电平 + 降噪/直通切换 + 一键静音）；支持绑定 `microphone.toggleDenoise`、`microphone.toggleMute`、`microphone.captureNoiseProfile` 命令，触发时给出 HUD 提示 |
| F11 | 优雅关闭与卸载 | 关闭功能或退出 MAIO 时，「MAIO 麦克风」立即输出纯静音（全 0），不留杂音或残留线程；设置页提供「卸载虚拟麦克风」按钮，点击后干净移除系统 HAL 插件 |

---

## 3. 内置虚拟麦克风驱动设计（`AudioDriver/`）

基于 ADR-0029 探针实测结果，驱动代码放在仓库根目录 `AudioDriver/`（与 `FinderSync/` 同级），纯 C99，零第三方依赖：

### 3.1 对象拓扑与属性

| ObjectID | 类型 | 名称 | UID | `IsHidden` | 方向 / 格式 |
|---|---|---|---|---|---|
| 1 | PlugIn | — | — | — | 拥有设备 2、3 |
| 2 | AudioDevice | `MAIO 麦克风` | `app.maio.audio.mic` | `0`（公开） | 纯输入：2ch, 48 kHz, Float32 interleaved |
| 3 | AudioDevice | `MAIO Audio Bridge` | `app.maio.audio.bridge` | `1`（隐藏） | 纯输出：2ch, 48 kHz, Float32 interleaved |
| 4 | AudioStream | Mic Input Stream | — | — | `direction = 1`（input）, `TerminalType = Microphone` |
| 5 | AudioStream | Bridge Output Stream | — | — | `direction = 0`（output）, `TerminalType = Speaker` |

### 3.2 数据通路与时钟

- 两台设备声明同一时钟域（`kAudioDevicePropertyClockDomain = 'MAIO'`），共享同一 `mach_absolute_time()` 基准与 `ZeroTimeStampPeriod = 16384`，消除驱动内部两端的相对漂移。
- 驱动内部使用 **16384 帧无锁 SPSC 环形缓冲**（~341 ms 容量，目标水位 512 帧 ≈ 10.7 ms，超过 4096 帧自动平滑追齐）。
- 仅当 `Bridge` 有活跃写入端时，`Mic` 的 `ReadInput` 从缓冲消费数据；`Bridge` 停止写入或 MAIO 退出时，原子标记 `gBridgeRunning = 0`，`Mic` 立即输出全 0 静音。
- **工程打包**：`project.yml` 新增 `MAIOAudio` bundle target（`WRAPPER_EXTENSION: driver`），通过 Copy Files 打包进 `MAIO.app/Contents/Resources/MAIOAudio.driver`；`Makefile` 的 `release` 目标由内向外先签 `MAIOAudio.driver` 再签主程序。

### 3.3 驱动生命周期管理（`DriverManager`）

- **状态检测**：对比 `Bundle.main` 内置驱动的 `CFBundleVersion` 与 `/Library/Audio/Plug-Ins/HAL/MAIOAudio.driver/Contents/Info.plist`，同时查询 CoreAudio 中 `app.maio.audio.mic` 与 `app.maio.audio.bridge` 是否已激活，得出明确状态：
  - `.notInstalled`（未安装）
  - `.needsUpdate(installed: String, bundled: String)`（版本落后，需更新）
  - `.installedNeedsRestart`（文件在但 CoreAudio 未加载，极少见）
  - `.ready`（就绪）
- **一键安装 / 更新 / 卸载**：通过 `osascript`（`with administrator privileges`，带清晰中文提示说明声音会短暂中断约 1 秒）执行最小化原子脚本（拷贝/删除目标目录、设 `root:wheel` `755`、`killall -9 coreaudiod`），随后监听 CoreAudio `kAudioHardwarePropertyDevices` 自动刷新状态，无需重启 MAIO。

---

## 4. 原生音频引擎与可扩展 DSP 管线

### 4.1 端到端数据流

```text
物理麦克风 (任意采样率/声道，AUHAL 输入回调)
  │
  ▼ [1. 输入适配层] 混缩为单声道 Float32 + 若非 48kHz 则经 AudioConverter 转为 48kHz
  │                 写入锁无关 SPSC RingBuffer (InputRing)
  ▼
[2. 独立 DSP 实时处理线程 (Real-Time Priority / Fixed 512-sample Hop)]
  ├─ 若处于「试听录音」：同步拷贝原始样本到临时 RawBuffer
  ├─ 推送原始帧到 [输入可视化探针]（仅当 UI 订阅时计算，锁无关原子交换快照）
  ├─ 顺序执行 AudioEffectPipeline（可扩展效果链）：
  │    ├─ Node 1: HighPassFilter（2 阶 Butterworth Biquad，默认 80 Hz，支持直通）
  │    ├─ Node 2: SpectralDenoiser（降噪核心，见 §4.2，支持直通）
  │    └─ [预留扩展点: NoiseGate → ParametricEQ → Compressor → Limiter → Reverb]
  ├─ 若「全局静音」：平滑 5 ms 淡出至 0（防静音切换咔声）
  ├─ 若处于「试听录音」：同步拷贝处理后样本到临时 ProcessedBuffer
  ├─ 推送处理后帧到 [输出可视化探针]
  │
  ▼ 写入锁无关 SPSC RingBuffer (OutputRing)
  │
[3. 虚拟桥输出回调 (AUHAL 输出至隐藏设备 app.maio.audio.bridge, 48kHz 2ch)]
  ├─ [ASRC 自适应时钟漂移补偿]：根据 OutputRing 平滑水位微调读取步长（1.0 ± 0.0015），
  │   线性/三次插值平滑输出，消除物理麦与虚拟桥时钟微差引起的长期欠载/溢出咔声
  └─ 单声道复制到双声道输出给 Bridge → 「MAIO 麦克风」
```

> **总延迟预算**：STFT 帧长 1024（Hop 512 = 10.7 ms）+ 输出缓冲 ~10.7 ms + 驱动内部缓冲 ~10.7 ms ≈ **32 ms**，语音通话、会议与日常录屏无明显感知延迟。

### 4.2 降噪算法设计（原生 Swift + `Accelerate/vDSP`）

延续并优化原型的固定帧长 STFT 架构（`SR = 48000`, `FRAME = 1024`, `HOP = 512`, periodic `sqrt-Hann` 分析/合成窗，使用 `vDSP.FFT` 加速）：

1. **双模式底噪估计（核心优化）**：
   - **免采样自适应模式（默认兜底，打开即用）**：采用**轻量最小值追踪（Minima Controlled Recursive Averaging / 滑动窗口分位数追踪）**，在实时 STFT 功率谱上按各频点持续追踪慢速底噪下包络：
     - 语音帧能量高时冻结/慢跟，停顿空隙快速收敛（约 1~2 秒进入稳定状态）；
     - 环境变化（比如突然开了空调/风扇）能自动适应。
   - **精准指纹模式（手动采样后自动激活，可随时切回自适应）**：
     - 用户点击「采样环境底噪」（4 秒）：丢弃前 0.3 秒启动瞬态 → 对剩余帧计算总能量 → **剔除能量最高的 25% 离群帧**（抗偶然敲键盘/碰桌子干扰）→ 对剩余安静帧计算逐 bin 功率中位数/均值作为精准噪声指纹；
     - 采样过程中实时监测最大帧能量与中位数的比值，若环境明显有人声/巨响，温和提示“刚才环境有波动，建议安静时重新采样”；
     - 按上游物理麦的 `DeviceUID` 存盘为轻量 JSON/二进制（仅 513 个 `Float` ≈ 2 KB）。
2. **听感优化（减轻“水下声 / 音乐噪声”）**：
   - 使用 **Decision-Directed 先验信噪比估计 + 改进频谱减法/维纳平滑增益**：先对当前帧功率做轻微跨频点 3-bin 三角平滑以抑孤立毛刺，再计算目标增益并钳位至 `floor`；
   - 保留原型的非对称时间平滑：增益上升快跟（保住辅音和字头不发闷）、增益下降按 `smooth` 缓降（抑制背景孤立点闪烁）；
   - 参数切换（包括开关直通/切换强度）在时域做 **10 ms 交叉淡化**，拖动滑块绝无爆音。
3. **单一强度滑块到内部参数的映射（默认极简）**：
   - 滑块值 `strength ∈ [0.0, 1.0]`，带 3 个直观刻度锚点：
     - **轻柔（0.25）**：`alpha = 1.3`, `floor = 0.16`, `smooth = 0.55`（最自然，适合安静房间）
     - **均衡（0.55，默认）**：`alpha = 2.0`, `floor = 0.08`, `smooth = 0.65`（日常推荐）
     - **强力（0.85）**：`alpha = 3.0`, `floor = 0.04`, `smooth = 0.75`（强风扇/空调/机械键盘背景）
   - 展开「高级参数」修改具体值时自动标记为自定义，点击「恢复默认」回到均衡档。

### 4.3 面向未来的效果链扩展接口

```swift
// FeatureMicrophone/Domain/AudioProcessor.swift
public protocol AudioProcessor: Sendable {
    var id: String { get }
    var isBypassed: Bool { get set }
    /// 实时线程原地处理单声道 48kHz 帧（固定 hop 长度，严禁堆分配与锁）
    mutating func process(_ samples: UnsafeMutableBufferPointer<Float>)
    mutating func reset()
}
```

未来新增「噪声门」「参数均衡器 EQ」「压缩器」「混响」只需：
1. 在 `Domain/` 实现一个 `AudioProcessor` 节点 + 单元测试；
2. 在 `MicrophoneSettings` 追加对应设置字段（符合 `FeatureSettings` 字段只增不删原则）；
3. 在 `UI/` 效果卡片列表中追加一张卡片。

---

## 5. 界面与交互设计

遵循 MAIO 现有 macOS 26 原生质感与 `MAIOUI` 组件风格，做到**一眼看懂、默认不复杂、动效优雅克制**。

### 5.1 设置页布局（`MicrophoneSettingsView`）

1. **顶部环境引导区（就绪后自动收起，不占版面）**
   - 仅在缺少麦克风权限或内置驱动未安装/需更新时展示一张柔和提示卡：
     - 说明原理：“安装 MAIO 内置虚拟麦克风后，在微信、飞书、腾讯会议或 AU 里把麦克风设为「MAIO 麦克风」即可。”
     - 主按钮：**「安装 MAIO 虚拟麦克风」**（或「更新驱动」/「授权麦克风」），下方一行小字提示“安装过程需输入密码，声音会短暂中断约 1 秒”。
2. **信号流与设备条（始终置顶，单行清爽）**
   - 左：**上游麦克风**下拉菜单（显示图标 + 真实设备名，带当前状态绿点；拔出时显示“已断开，等待重连”）。
   - 中：柔和流动箭头（开启降噪时为主题色，直通/静音时为灰色）。
   - 右：静态状态胶囊 **`MAIO 麦克风 · 运行中`**（hover 或点击小提示图标展示“在会议软件中选择此麦克风”）。
3. **实时可视化画布（核心亮点，高度约 120 pt，圆角卡片）**
   - **常态（实时频谱模式）**：
     - 对数频率轴（80 Hz – 16 kHz，32~48 根圆角平滑频谱柱或渐变面积曲线），SwiftUI `Canvas` + `TimelineView(.animation(minimumInterval: 1/60))` 驱动（窗口不可见时暂停渲染）；
     - 底层半透明浅灰描绘**原始输入频谱**，上层主题色渐变描绘**处理后输出频谱**，底噪压制效果肉眼可见；
     - 若该设备已有手动噪声指纹，在底部叠加一条细虚线标出底噪基线；
     - 画布右上角叠加紧凑实时电平表（`原始 -42 dB → 输出 -64 dB`）与「直通对比」小开关。
   - **采样态（点击「采样底噪」后原地平滑过渡）**：
     - 画布无缝切入 4 秒平滑进度波形，中间提示“请保持安静（剩余 3.2 秒）”；
     - 若检测到环境突响，波形短暂泛琥珀色并提示“检测到杂音，已自动忽略该段”；
     - 采样完成出现柔和完成动效，指纹曲线落地定格在频谱底部。
4. **效果卡片区（面向未来多效果扩展）**
   - V1 包含一张主卡片 **「智能降噪」**（右上角独立开关）：
     - **模式分段开关**：`自适应（免采样）` / `噪声指纹（精准）`（若尚未采样过指纹，选到指纹模式或点旁边「采样底噪」按钮立即在上方画布采样；显示上次采样时间与当前设备名）。
     - **核心滑块**：单一 **「降噪强度」** 滑块（轻柔 · 均衡 · 强力）。
     - **便捷动作行**：**「采样环境底噪」** + **「5 秒试听对比」**（点击录 5 秒，录完弹出紧凑内联播放条，支持在「原声 / 降噪后」间无缝切换回放）。
     - **折叠区「高级参数 ▸」**（默认收起）：高通滤波开关与频率（默认 80 Hz）、过减强度 `alpha`、底噪下限 `floor`、平滑系数 `smooth`、恢复默认。
   - 页面底部（低权重次要区）：驱动状态一行（`MAIO 虚拟麦克风 v1 · 正常` + 「重新安装」「卸载驱动」次要按钮）。

### 5.2 菜单栏快捷条（`Feature.makeMenuBarView()`）

复用 ADR-0028 机制（与外接显示器亮度条同一套宽度 280 pt 紧凑设计）：
- 仅在「麦克风」功能启用且驱动就绪时显示；
- 单行紧凑布局：左侧麦克风图标 + 迷你实时电平条（5 格柔和跳动）+ 右侧两个快捷按钮：**「降噪 / 直通」** 与 **「静音」**。

### 5.3 命令与快捷键

| CommandID | 标题 | 说明 | 默认快捷键 |
|---|---|---|---|
| `microphone.toggleDenoise` | 切换麦克风降噪 | 在「降噪」与「直通」间切换，弹出 HUD 提示 | 无（用户自绑） |
| `microphone.toggleMute` | 切换麦克风静音 | 虚拟麦输出纯静音 / 恢复，弹出 HUD 提示 | 无（用户自绑） |
| `microphone.captureNoiseProfile` | 采样环境底噪 | 静默触发 4 秒底噪采样，开始/结束弹 HUD 提示 | 无（用户自绑） |

---

## 6. 模块结构与架构边界

完全遵守 `docs/ARCHITECTURE.md` 与 `scripts/check-architecture.sh`（单文件 ≤ 400 行，单函数 ≤ 60 行，`Domain/` 不 import AppKit/SwiftUI，`Realtime/` 不碰主线程 API）：

```text
AudioDriver/                           # 内置 CoreAudio HAL 驱动（纯 C99）
├── MAIOAudioDriver.c                  # AudioServerPlugIn 实现（双设备 + 无锁 SPSC FIFO）
└── Info.plist                         # CFPlugInFactories / CFPlugInTypes / SandboxSafe

Packages/MAIO/Sources/FeatureMicrophone/
├── README.md                          # 模块说明、命令、设置、权限、驱动清理说明
├── MicrophoneFeature.swift            # Feature 协议：manifest、activate/deactivate、菜单栏视图
├── MicrophoneCommands.swift           # 命令路由（toggleDenoise / toggleMute / captureNoiseProfile）
├── MicrophoneSettings.swift           # FeatureSettings（schemaVersion = 1）
├── Domain/                            # 纯逻辑，不 import AppKit / SwiftUI，100% 单测
│   ├── AudioProcessor.swift           # 可扩展效果链协议 + AudioEffectPipeline
│   ├── HighPassFilter.swift           # 2 阶 Butterworth Biquad 高通
│   ├── SpectralDenoiser.swift         # STFT + 自适应底噪追踪 + 精准指纹 + MMSE/频域平滑
│   ├── NoiseProfileBuilder.swift      # 鲁棒分帧统计（剔除离群帧 + 质量评分）
│   ├── DenoisePreset.swift            # 强度滑块 <-> (alpha, floor, smooth) 映射
│   └── DeviceSelectionRule.swift      # 上游设备过滤（防回环排除虚拟设备）与重连决策
├── Realtime/                          # 实时线程代码（无 @MainActor / AppKit / SwiftUI）
│   ├── LockFreeRingBuffer.swift       # 单生产单消费无锁 Float32 环形缓冲
│   ├── AdaptiveResampler.swift        # 轻量 ASRC 漂移补偿（平滑微调步长）
│   ├── SpectrumProbe.swift            # 锁无关原子可视化快照（双轨频谱 + RMS/Peak）
│   └── AudioProcessingKernel.swift    # 实时 DSP 线程主循环（Hop 512 调度 + 静音淡入淡出）
├── Infrastructure/                    # 系统与持久化接口
│   ├── AudioDeviceCatalog.swift       # CoreAudio 物理麦枚举、UID 查询、热插拔监听
│   ├── AudioIOEngine.swift            # AUHAL 物理麦采集 + 隐藏桥输出 + Kernel 装配
│   ├── DriverManager.swift            # HAL 驱动版本检测 + 一键管理员安装/升级/卸载
│   ├── NoiseProfileStore.swift        # 按 DeviceUID 读写噪声指纹（context.storage）
│   └── AuditionRecorder.swift         # 5 秒 A/B 试听缓冲与回放播放器
└── UI/
    ├── MicrophoneSettingsView.swift   # 主设置页（组合入口）
    ├── DriverSetupBanner.swift        # 权限/驱动环境体检与一键安装引导卡
    ├── SpectrumVisualizerView.swift   # 60fps 双轨频谱 + 原地噪声采样动效 Canvas
    ├── DenoiseEffectCard.swift        # 降噪卡片（极简滑块 + 试听条 + 折叠高级参数）
    └── MicrophoneMenuBarView.swift    # 菜单栏紧凑状态条

Packages/MAIO/Tests/FeatureMicrophoneTests/
├── SpectralDenoiserTests.swift        # 合成正弦波 + 稳态噪声 SNR 提升、自适应收敛、直通一致性
├── NoiseProfileBuilderTests.swift     # 含突发尖峰的噪声鲁棒剔除测试
├── LockFreeRingBufferTests.swift      # 边界回绕、欠载/溢出保护、ASRC 步长收敛
├── DeviceSelectionRuleTests.swift     # 防回环过滤、断连重连规则
└── MicrophoneFeatureTests.swift       # FakeFeatureContext 集成测试（命令、设置响应、启停）
```

---

## 7. 分阶段实施计划

| 阶段 | 范围 | 验收标准 |
|---|---|---|
| **P1：权限地基 + 内置驱动** | 落地 ADR-0029：`MAIOKit.Permission.microphone` + `SystemPermissions` + 通用权限页；新增 `AudioDriver/` target（`project.yml` & `Makefile` 签名）；实现 `DriverManager` 一键安装/更新/卸载 | `make check` 全绿；设置页一键安装后系统出现纯输入「MAIO 麦克风」，扬声器列表无污染，一键卸载可删干净 |
| **P2：原生音频引擎与降噪 DSP** | 实现 `Domain/` 全部算法与 `Realtime/` 实时内核 + `AudioIOEngine`（任意物理麦采集 → ASRC → 高通 → 自适应/指纹降噪 → 隐藏桥输出）+ 按设备持久化指纹 | Domain + Realtime 单测全绿（含 SNR 提升量化断言）；真实麦克风直连到 AU / 会议软件实测人声清晰、底噪显著下降、长跑无咔声 |
| **P3：优雅设置页与可视化** | 实现 `MicrophoneSettingsView`：环境体检卡、顶部信号流条、60 fps 双轨频谱与原地采样可视化、极简降噪卡（含折叠高级参数）、5 秒 A/B 试听对比 | 实机验证界面观感、实时频谱流畅度、采样离群提示、5 秒 A/B 试听回放无啸叫 |
| **P4：菜单栏、快捷键与收尾** | 实现 `MicrophoneMenuBarView`、三个全局命令 + HUD 提示、热插拔与睡眠唤醒恢复、补齐 `FeatureMicrophone/README.md` 与 `docs/PROGRESS.md` | `make check` 全绿；`make release` 验签通过且无本机路径泄露；用户日常实测验收 |

---

## 8. 不做 / 以后再说

- **EQ / 压缩器 / 限幅器 / 噪声门 / 混响**：本次先把 `AudioProcessor` 管线与卡片式 UI 骨架预留好，待降噪日常稳定后再逐个独立迭代。
- **AI 神经网络降噪（如 RNNoise / DeepFilterNet）**：先用零依赖纯 `vDSP` 频域算法跑通（延迟低、功耗极低、可控性强）；若后续有消除突发非稳态噪声（如键盘敲击、狗叫）的强需求，可作为新的 `AudioProcessor` 节点引入并单发 ADR。
- **系统扬声器侧处理**：本模块只处理上行麦克风链路，不介入系统输出设备。
