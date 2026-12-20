# M10 补充：回声消除换成神经网络 LocalVQE v1.4-AEC（彻底移除 WebRTC AEC3）

- 状态：**已实现**（2026-12-19，ADR-0033；实现中的取舍与实测数据见 ADR-0033，待用户实机试用）
- 取代：ADR-0030（WebRTC AEC3）、ADR-0031（AEC3 参考对齐与调参）、ADR-0032（回声体检）中与 AEC3 绑定的部分。实现时新写 **ADR-0033**，并把这三份 ADR 的状态改为「已被 ADR-0033 取代」（保留正文作历史）。

## 用户已拍板的决定（不要再改）

1. **回声消除与降噪彻底分开**：回声消除只去掉音箱放出来的声音；降噪继续用 MAIO 自己的 `SpectralDenoiser`，开关、强度、底噪采样都不变。以后可能单独升级降噪（例如 DeepFilterNet3，48 kHz，MIT/Apache），与本次无关。
2. **模型：LocalVQE v1.4-AEC（只消回声，20 万参数）**。用户试听了 v1.3 联合 / v1.2 联合 / v1.4 只消回声，认为 v1.4 最好。
3. **接入方式：直接用 ggml（C++）编译成 SPM 静态 target**（类似现在的 `CWebRTCAEC3`），不转 Core ML（v1.4 只发布了 GGUF，没有 PyTorch 权重）。引入第三方依赖需要 ADR-0033 把它加进白名单。
4. **高频方案 C**：LocalVQE 只处理 16 kHz（0～8 kHz）。8～24 kHz 不能直接丢（用户：「会显得很怪异，少了很多质感」），也不能原样放过（音乐高频会漏）。做法：低频用 LocalVQE 输出，高频按 LocalVQE 在低频（建议 4～8 kHz 一段）实际压掉的比例逐帧同步压低（平滑，攻快释慢），两路延迟对齐后合成 48 kHz。思路参考 NWPU TBNN（arXiv 2303.06828，宽带 + 高频带分开处理）。先做 C，效果不好再说。
5. **AEC3 不保留，不留任何残留**：删除 `Packages/MAIO/Sources/CWebRTCAEC3/` 整个 target、`Package.swift` 里的白名单与设置、`EchoCanceller.swift`（含 `EchoCancellerTuning`）、AEC3 专用的调参 / 档位、`references/manifest.tsv` 中 webrtc-aec3 条目（若有）、第三方声明、README 里的相关描述、只为 AEC3 存在的测试。
6. **其余细节由实现者自行决定**（用户原话「你自己来吧」），包括下面「待实现者决定」的各项。

## 验证依据（2026-12-19，离线，用户真实录音）

- 录音：`~/Downloads/MAIO-回声诊断-20261219-202719`（放音乐 + 说话）、`-202838`（游戏视频 + 说话）。每个文件夹有 `mic.wav`（AEC 前，已过高通，48 kHz 单声道）、`reference.wav`（送入 AEC 的系统外放参考，48 kHz 立体声，按调用顺序与 mic 帧数对齐）、`aec.wav`（AEC3 输出）。
- 试听对比：`~/Downloads/MAIO-LocalVQE-对比/`。
- 评估脚本与复现步骤：`scripts/aec-eval/`（每 0.5 s 电平表、单独说话段 SI-SDR）。

| | 只有音乐时剩余回声（0～8 kHz） | 单独说话段 SI-SDR（相对原始麦克风） | 算法延迟 | M1 Pro 单线程 ggml CPU |
|---|---|---|---|---|
| 现 AEC3 | −38～−55 dBFS（有一段只消 5 dB） | 13.0 dB | 链路 49 ms（安全延迟跑到上限 40 ms） | — |
| v1.3 联合 4.8M | −86～−96 | 22.7 | 16 ms | ≈ 100% 单核 |
| v1.2 联合 1.3M | −83～−96 | 27.5 | 16 ms | ≈ 36% |
| **v1.4-AEC 0.2M（选定）** | −47～−65（保留房间底噪，交给降噪） | **32.9** | 16 ms | **≈ 18%**（含读文件 / 加载） |

说话段所有方法输出电平与原始麦克风相差 ≤ 1 dB。v1.4 在游戏录音里把回声压到房间底噪（−46～−50 dBFS）。

## LocalVQE 事实（已核实）

- 仓库 `localai-org/LocalVQE`，验证用 commit `cf5bac96b3b1b49d6b0ca2ca2d75534785fc038c`，子模块 ggml `c044a8eeae2591faa0950c8b5e514cbc4bbfc4ca`。代码 **Apache 2.0**；权重用微软 DNS Challenge（CC BY 4.0）训练、AEC Challenge 微调——需要在第三方声明里署名。DeepVQE 衍生（Interspeech 2023）。
- 模型文件 `localvqe-v1.4-aec-200K-f32.gguf`，2,924,224 字节，SHA256 `b6e43138588a83bfe903ab5e143b4020b91c1e1629f5a575ac5855ff0003c731`（另有 `-bf16.gguf` 约小 12%，质量相同）。下载：`https://hf-mirror.com/LocalAI-io/LocalVQE/resolve/main/<文件名>`（**huggingface.co 在本机网络 SSL 被断，用镜像**）。加载时库会按 `ggml/model_hash.cpp` 内置白名单校验哈希。
- 结构：经典自适应滤波前端（DAF）+ 小型神经掩码；只去回声，保留人声、噪声、房间声。
- 流式 C API（`ggml/localvqe_api.h`）：`localvqe_new(path)` / `localvqe_new_with_options` + `localvqe_options_set_threads`；`localvqe_process_frame_f32(ctx, mic, ref, 256, out)`——**16 kHz 单声道 mic + 单声道 ref，每次 256 样本（16 ms）**；`localvqe_reset`；`localvqe_set_noise_gate`（默认关，**保持关闭**，降噪归 MAIO 自己）；`localvqe_last_error`。
- 编译：本机没装 cmake，用 `uvx cmake`（不要往系统装）。SPM 集成时不需要 cmake，直接把需要的 .c/.cpp 作为 target 源文件；只要 CPU 后端（不要 Metal / Vulkan / BLAS 以外的东西），注意 ggml 的 CPU 变体按指令集选择的逻辑在 arm64 上只需 NEON。
- 需要按 CLAUDE.md 在 `references/manifest.tsv` 登记 LocalVQE（地址、commit、许可证），`references/` 下只读；集成代码另放 `Packages/MAIO/Sources/CLocalVQE/`（vendored，注明来源与 commit）。

## 实现要点（建议，可调整）

- **处理链**：`InputRing` → 高通 → 回声消除级（新）→ `SpectralDenoiser` → 静音 → 输出。回声消除级内部：48 kHz → 16 kHz 抗混叠降采样（mic 与 ref 都要；ref 立体声先混单声道）→ LocalVQE 每 256 样本一帧 → 16 kHz → 48 kHz 升采样作为低频；48 kHz 原信号经高通（> 8 kHz）并延迟到与 LocalVQE 输出对齐（16 ms 算法延迟 + 重采样滤波器群延迟）→ 乘上方案 C 的高频增益 → 与低频相加。分频滤波器要互补，避免 8 kHz 附近出现坑或峰；用 vDSP 自己实现，不引入新依赖。
- **参考流**：保留 `SystemAudioTapCapture`、`EchoReferencePipeline`（漂移补偿、到多少送多少）、`LoopbackCanceller`（输入监听回环保护对任何 AEC 都需要）。LocalVQE 有自己的延迟估计（软对齐），但前提仍是**参考不能晚于回声**：上次实测参考落后量约 8～13 ms，而真实回声路径约 17.6 ms，余量不大。先实测 LocalVQE 在 MAIO 实时链路里的表现；若需要，在采集侧加固定小延迟（由实现者决定是否保留 `CaptureDelayPlanner` 的思路）。
- **线程**：LocalVQE 在 DSP 线程同步调用（`threads = 1`，避免 ggml 线程池在实时线程里自旋）。实测 CPU，并在 README 写明。模型文件放进 App 资源（SPM resource 或 `project.yml`），路径传给 `localvqe_new`。
- **设置与界面**：删掉「标准 / 强力」档位（AEC3 专属，LocalVQE 没有对应参数），菜单栏「回声」行和设置卡片相应简化。`MicrophoneSettings` 删字段即可（解码会忽略多余 key），保留 `echoCancellationEnabled`。
- **诊断录音**：保留 `EchoDiagnosticsRecorder`（mic / ref / 输出 + 指标），改成记录新级的输入输出，便于以后继续用真实录音离线调。
- **测试**：用 `AECScenario` 模拟器 + 两段真实录音做回归（只有回声段的剩余电平、单独说话段 SI-SDR 不低于上表）。`AECRealisticTests` / `AECReplayTests` / `AECLiveTests` / `PipelineStrategy` 改写到新级上；只为 AEC3 存在的测试删掉。

## 待实现者决定

- **回声体检（ADR-0032）怎么处理**：它测出的「路径延迟扣除 / 滤波器长度」是给 AEC3 用的，换引擎后失效。可选：整套删除；或只保留「设备检查」价值（削波、音箱失真、底噪、输入监听提示）与必要的延迟参考。按「不要残留」原则倾向于删除，除非新引擎确实需要它测出的延迟。底噪采样 1 秒倒计时、菜单栏面板的降噪部分与此无关，保留。
- 高频增益的具体计算（参考哪段频带、平滑常数、下限）、分频点（8 kHz 附近）与滤波器设计。
- 是否用 bf16 模型。

## 遗留问题（与本需求有关）

- 用户诊断录音显示运行时采集安全延迟跑到了上限 40 ms（体检算出应为 2 ms），AEC3 前 13 s 几乎没收敛。用户要求不再追查（AEC3 将被整体删除），但新引擎同样依赖参考流时序，接入后要确认参考不晚于回声。

## 验收

- 实机：放音乐 / 游戏视频时，对方听不到音箱声；边放边说话，人声自然、高频不发闷；只说话时与关闭回声消除听感接近。
- 代码库里不再有 AEC3 / WebRTC 相关代码与文案。
- `make check` 全绿；README（特点、设置项、命令、第三方声明）、PROGRESS、ADR-0033 同步；`make install` 给用户试。
