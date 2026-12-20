# CLocalVQE（vendored，第三方白名单，ADR-0033）

- 来源：`localai-org/LocalVQE` commit `cf5bac96b3b1b49d6b0ca2ca2d75534785fc038c` 的 `ggml/` 目录。
- 许可证：Apache 2.0（见同目录 `LICENSE`）。LocalVQE 是 DeepVQE（Indenbom et al., Interspeech 2023）的流式 CPU 衍生实现。
- 模型权重不在这里，在 `FeatureMicrophone/Resources/localvqe-v1.4-aec-200K-f32.gguf`（DNS Challenge 数据训练、CC BY 4.0，AEC Challenge 微调；署名见功能 README 的第三方声明）。
- 只取推理需要的文件：`localvqe_api.cpp` / `localvqe_graph.*` / `daf_frontend.*` / `common.*` / `model_hash.*` / `noise_gate.h` / `localvqe_model.h`；
  公开头文件只有 `include/localvqe_api.h`。不编 GTCRN（没定义 `LOCALVQE_HAS_GTCRN`）。
- **MAIO 改动（只有一处）**：`localvqe_graph.cpp` 的 `ensure_backends_loaded()` 在定义了 `LOCALVQE_STATIC_CPU_ONLY` 时直接返回，
  不去可执行文件目录 / 当前目录扫描并 `dlopen` `libggml-*.dylib`（CPU 后端已静态注册）。
- 只给 `FeatureMicrophone` 依赖，Swift 封装在 `FeatureMicrophone/Domain/NeuralEchoCanceller.swift`。
