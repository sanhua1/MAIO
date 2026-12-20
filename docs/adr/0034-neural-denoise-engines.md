# ADR-0034：降噪只用 DeepFilterNet3（自写 C 移植），删除经典频谱降噪与 RNNoise

- 状态：已采纳
- 日期：2026-12-19
- 需求与离线数据：`docs/specs/M10-denoise-upgrade.md`

## 背景

经典频谱降噪换成 SPP-MMSE 噪声追踪后，用户反馈"还是有点空、怪怪的"。试听离线对比（`~/Downloads/MAIO-降噪-对比/`）后，
用户认为 DeepFilterNet3"基本上不空了，人声非常饱满，没有缺频段的感觉"，并要求 RNNoise 也集成进来比较。比较后用户拍板只保留 DeepFilterNet3：RNNoise 删除（第 4 条），经典频谱降噪也删除（第 1 条）。

## 决定

1. **只有 DeepFilterNet3 一种降噪**（2026-12-20 用户拍板"经典引擎也删干净"）：删除 `SpectralDenoiser`、底噪指纹（`NoiseProfile` /
   `NoiseProfileStore` / 底噪采样按钮、倒计时与 HUD / 命令 `microphone.captureNoiseProfile`）、底噪模式、alpha / floor / smooth 高级参数、
   频谱图的底噪基线。设置里 `denoiseEngine` / `denoiseMode` / `useCustomParameters` / `custom*` 删除，旧配置残留解码时忽略；
   本机旧指纹目录 `data/microphone/profiles/` 已手动删除。模型加载失败时原声直通、设置页与菜单栏提示（不再有经典兜底）。
2. **强度滑块的含义**：最多压多少 dB（官方 `atten_lim` 的做法：输出 = 模型输出 ×(1−lim) + 原始 × lim）。
   轻柔 0.25 ≈ 18 dB，均衡 0.55 ≈ 25 dB，强力 0.85 ≈ 32 dB，拉满（≥ 0.97）不限（`DenoisePreset.dryMix`）。
3. **DeepFilterNet3 = MAIO 自己写的 C 移植**（新 target `CDeepFilterNet`，只依赖系统 Accelerate），
   不引入 ONNX Runtime / tract（Rust）/ Core ML：
   - 实时线程里不能分配内存；Core ML 每次预测都会分配，ONNX Runtime 体积大，tract 需要 Rust 工具链。
   - 网络只有 3 个卷积层在时间方向看历史、3 个 GRU 有状态，逐帧流式实现不复杂；与 PyTorch 原版逐样本比较误差 −118～−130 dB。
   - 权重：官方 DeepFilterNet3（MIT OR Apache-2.0），`scripts/dfn-export/export_dfn3.py` 导出（BatchNorm 折叠）为
     `FeatureMicrophone/Resources/deepfilternet3.dfn`（8.6 MB，SHA256 `d862202e…dd56`）。
   - M1 Pro 单线程每 10 ms 帧平均 0.39 ms（约 4% 单核）；延迟 30 ms（STFT 10 ms + 模型前瞻 20 ms）。
4. **RNNoise 曾集成后删除**（2026-12-20，用户比较后拍板）：vendored 上游 C + 用 `write_weights.c` 导出的 3.5 MB 权重。
   离线数据（`scripts/ns-eval/`）它也不削弱人声，但 PESQ 明显低于 DFN3（安静 2.95 vs 4.15）；代码、权重、`references/rnnoise` 都已删除。
   留给以后的经验：用 `USE_WEIGHTS_FILE` 时不能用 `rnnoise_init` 重置（会清零权重指针）；它的延迟是 960 样本。
5. **处理链不变**：高通 → 回声消除（可选）→ 降噪 → 静音。神经网络引擎在 `NeuralDenoiseStage` 里运行：
   把内核每次 512 样本的节奏适配到模型的 480 样本帧（输出 FIFO 预垫 480 个零，多 10 ms 延迟），
   干声按模型延迟对齐后做混合；关闭降噪时模型继续跑、干声比例平滑升到 1，开关不爆音、延迟不跳。
   频谱图的「原始 / 处理后」两条线各由一个 `SpectrumAnalyzer`（1024 点加窗 FFT）算出。
6. 模型在内核初始化时加载（非实时线程）；加载失败时降噪级原样放过，界面提示。
7. `references/manifest.tsv` 登记 `DeepFilterNet`。`CDeepFilterNet` 只给 `FeatureMicrophone` 依赖。

## 备选方案

- **DPDFNet（2025，Apache 2.0）**：保真度略好，但计算量约为 DFN3 的 7 倍，不符合"开销尽量小"。
- **GTCRN**：只有 16 kHz，高频要另外处理；第三方实测在真实录音上提升不明显。
- **保留经典引擎作兜底**：用户要求删干净；模型随 App 打包、加载失败概率极低，失败时直通并提示即可。

## 后果

- App 增大约 8.6 MB（DFN3 权重）。
- 降噪链路延迟约 40 ms（模型 30 ms + 拼帧 10 ms），比原来的经典频谱降噪（约 11 ms）多约 30 ms。
- DFN3 会压掉键盘声等非稳态噪声，不只去稳态噪声；这是用户想要的"更干净"。
