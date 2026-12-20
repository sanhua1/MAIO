# ADR-0033：回声消除换成 LocalVQE v1.4-AEC（ggml 编进 SPM），8 kHz 以上按低频压制比例同步压，彻底删除 WebRTC AEC3

- 状态：已采纳
- 日期：2026-12-19
- 取代：ADR-0030（WebRTC AEC3 选型）、ADR-0031（AEC3 参考对齐与调参中与 AEC3 绑定的部分）、ADR-0032（回声体检）
- 需求与离线验证数据：`docs/specs/M10-neural-aec.md`

## 背景

AEC3 在用户真实录音里只压掉 5～25 dB（有一段只压 5 dB），说话段 SI-SDR 13 dB，链路延迟 49 ms；为它做的参考对齐、
自适应安全延迟、一键体检都没有根本改善。离线对比（spec 表格）显示 LocalVQE v1.4-AEC（20 万参数，经典自适应滤波
DAF 前端 + 小型神经掩码，只去回声、保留人声 / 噪声 / 房间声）说话段 SI-SDR 32.9 dB、只有音乐时压到房间底噪、
算法延迟 16 ms、M1 Pro 单核约 18%。用户试听后拍板换掉 AEC3，回声消除与降噪彻底分开。

## 决定

1. **第三方白名单新增两个 C/C++ 静态 target，只给 `FeatureMicrophone` 依赖**（取代 `CWebRTCAEC3`，后者整体删除）：
   - `CGGML`：ggml（MIT），`localai-org/LocalVQE` 子模块固定的 commit `c044a8eeae2591faa0950c8b5e514cbc4bbfc4ca`，
     **未打** LocalVQE 的 `ggml_gru` 补丁（只有 GTCRN 用它）。只编 CPU 后端（arm64 NEON + `GGML_USE_ACCELERATE`），
     不编 Metal / BLAS / AMX / 动态后端加载。
   - `CLocalVQE`：LocalVQE 推理代码（Apache 2.0），commit `cf5bac96b3b1b49d6b0ca2ca2d75534785fc038c`，
     只取 `localvqe_api` / `localvqe_graph` / `daf_frontend` / `common` / `model_hash`，不编 GTCRN；公开头文件只有 `localvqe_api.h`。
   - 两个目录都保留上游 LICENSE，并在目录 README 写明来源、commit、改动。`references/manifest.tsv` 登记 LocalVQE。
2. **模型**：`localvqe-v1.4-aec-200K-f32.gguf`（2.9 MB，SHA256 `b6e43138…c731`）作为 `FeatureMicrophone` 的 SPM 资源打进 App；
   加载时库按内置白名单校验哈希。用 f32 不用 bf16（质量相同，f32 是离线验证用的那份，省得再验证一次）。
   权重用微软 DNS / AEC Challenge 数据训练（CC BY 4.0），在功能 README 的第三方声明里署名。
3. **回声消除级（`EchoCancellationStage`）**：48 kHz 每 768 样本（16 ms）一帧，正好对应 LocalVQE 的一个 256 样本 hop，
   不需要额外的 hop 拼帧缓冲。
   - mic 与参考（立体声先混单声道）各经同一组线性相位 FIR 抗混叠滤波 3:1 降采样到 16 kHz；
   - LocalVQE 逐 hop 处理（`threads = 1`，在 DSP 线程同步调用；噪声门保持关闭，降噪归 MAIO 自己）；流式输出比输入晚正好一个 hop（实测）；
   - **方案 C（高频同步压制）**：低频 = 升采样后的 LocalVQE 输出；高频 = 延迟对齐的原始 48 kHz 信号 − 升采样后的
     「延迟对齐的 16 kHz 输入」（同一组滤波器，所以 LocalVQE 不动信号时两路相加严格等于原信号延迟，8 kHz 附近没有坑或峰）；
     高频乘以增益 g：g 来自 LocalVQE 在 4～7.5 kHz 实际压掉的比例（输出能量 / 输入能量的平方根），攻快释慢平滑，下限 −60 dB。
     思路参考 NWPU TBNN（arXiv 2303.06828，宽带与高频带分开处理）。
4. **参考流与因果性**：保留 `SystemAudioTapCapture`、`EchoReferencePipeline`（时间戳漂移补偿、到多少送多少）、`LoopbackCanceller`。
   - 回声消除级把参考混成单声道放进 `EchoReferenceFIFO`，与采集逐样本配对：参考不够就补零，**不记欠账**
     （最初按累计序号严格配对 + 欠账，模拟器里参考稳定晚到一帧时永久错位、模型一直拿到零参考，ERLE 0 dB）；
     每约 1 秒看一次积压最小值，长期多于 8 ms 就丢掉旧样本只留 4 ms 抖动余量，让参考尽量新。
   - LocalVQE 的 GCC-PHAT 预对齐 + 1.024 s 自适应滤波会自己找延迟，参考早多少都行，**只怕参考晚于回声**。
     模拟「低延迟扬声器（8 ms）+ Tap 1024 帧回调」时参考确实会晚到（ERLE 只有 10 dB），所以保留采集安全延迟的思路，
     重写为 `CaptureDelayController`：按配对参考落后量（时间戳测得、含 FIFO 积压）每 1 秒取窗口最大值，
     用最近 5 个窗口里**第二大**的（偶发一次卡顿不加），需要的延迟 = 落后量 + 2 ms − 5 ms（假设的最短物理回声路径），
     0～40 ms，只增不减、两次增加间隔 ≥ 2 秒；换输出设备时重来。延迟在整级入口对麦克风生效（`SampleDelayLine`）。
5. **删除回声体检（ADR-0032）整套**：它测的延迟扣除 / 滤波器长度只对 AEC3 有意义，LocalVQE 自己估计延迟、滤波器固定 1 s。
   体检的「设备检查」价值不足以单独保留一套播放 + 分析代码。底噪采样（1 秒倒计时）与菜单栏降噪部分不受影响。
6. **设置与界面**：删除 `echoCancellationStrength`（标准 / 强力）与 `useEchoCalibration`，只保留 `echoCancellationEnabled`；
   旧配置里多余的 key 解码时忽略。卡片与菜单栏只显示开关、参考电平和实时抑制量（16 kHz 段输入 / 输出能量比）。
7. **诊断录音保留**：`mic.wav`（回声消除级输入，已含采集安全延迟）、`reference.wav`（实际配对送入的参考，48 kHz 单声道）、`aec.wav`（级输出，降噪前），
   `frames.csv` 每 16 ms 一行（抑制量、高频增益、参考落后量、漂移）。离线回归 `AECReplayTests` 读用户录音跑新级。

## 备选方案

- **转 Core ML**：v1.4 只发布了 GGUF，没有 PyTorch 权重，否决（用户拍板）。
- **8 kHz 以上直接丢掉 / 原样放过**：用户否决（丢掉发闷，放过会漏音乐高频）。
- **高频另训一个模型或做独立自适应滤波**：工作量大，先做方案 C，效果不好再说。
- **保留体检只做设备检查**：价值有限，按「不留残留」删除。

## 验证（2026-12-19）

- **用户两段真实录音**（`AECReplayTests`，录音在本机 `~/Downloads`，不在仓库）：
  - 音乐：只有音箱声的 3 段 0～8 kHz 从 −24～−32 压到 −62.5～−75.9 dBFS（离线 CLI −52～−71），8.5 kHz 以上压到 −92～−105 dBFS；
    说话段 SI-SDR 35.4 dB（全频带，离线 CLI 16 kHz 为 32.9），电平不变；边放音乐边说话的段落人声电平、8.5 kHz 以上都只变 ≤ 1.6 dB。
  - 游戏视频：只有音箱声的 4 段压到 −48.6～−56.4 dBFS（房间底噪）；这只麦克风 8.5 kHz 以上本来只有约 −72 dBFS，只能再压 8～24 dB。
- **模拟器**（`AECRealisticTests`，合成类语音）：7 个场景 ERLE 33.5～47.8 dB；左右声道完全不相关的立体声只有 16.6 dB（单声道参考的固有限制）。
- **CPU**：M1 Pro，整级（降采样 + LocalVQE + 方案 C）每 16 ms 帧约 2.5 ms，单核约 16%（Debug / Release 相同，热点在 ggml `ggml_vec_dot_f32` 的 NEON 路径，已 -O3）。
  装进 App 实际运行时 `ps -M` 看 DSP 线程约 35～40%（推测空闲时在能效核上），仍远低于实时预算。

## 后果

- 首次编译多约 20 s（ggml C/C++），App 增大约 3 MB 模型 + 约 1 MB 代码。
- 链路延迟：16 ms 帧缓冲 + 整级 18 ms（降采样 1 ms + LocalVQE 一个 hop 16 ms + 升采样 1 ms）+ 采集安全延迟（模拟器常规场景 6～8 ms，
  Tap 大回调块 / 抖动大时 24 ms）。AEC3 时代链路约 49 ms。
- 立体声只用混缩参考：左右声道内容差别极大的宽声场音乐消除量会下降。
- `make release` 有「发布包里不能有本机路径」检查：ggml 的断言用 `__FILE__`，C target 加了 `-fmacro-prefix-map` 去掉包路径。
