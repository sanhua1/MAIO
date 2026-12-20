# CDeepFilterNet（DeepFilterNet3 逐帧推理，ADR-0034）

- **代码是 MAIO 自己写的 C 移植**，结构与数值逐层对照上游 PyTorch / libDF：
  `Rikorose/DeepFilterNet` commit `7b14b895fe`（`references/DeepFilterNet/`），
  网络 `DeepFilterNet/df/deepfilternet3.py` + `df/modules.py`，信号处理 `libDF/src/lib.rs`，流式对齐 `libDF/src/tract.rs`。
- **权重**：官方 DeepFilterNet3 预训练模型（MIT OR Apache-2.0，见同目录 `LICENSE-MIT` / `LICENSE-APACHE`），
  用 `scripts/dfn-export/export_dfn3.py` 导出为 `FeatureMicrophone/Resources/deepfilternet3.dfn`（BatchNorm 已折叠）。
- 只依赖系统 Accelerate（vDSP 实数 DFT 960 点、cblas）。`dfn_process` 里不分配内存、不加锁。
- 验证（2026-12-19）：与 PyTorch 原版逐样本比较，误差 −118～−130 dB（只剩浮点舍入）；M1 Pro 单线程每 10 ms 帧平均 0.39 ms（约 4% 单核）。
- 文件：`dfn_api.c`（STFT / 特征 / 掩码 / 深度滤波）、`dfn_net.c`（网络单步）、`dfn_ops.c`（算子）、`dfn_weights.c`（读权重）。
