# CGGML（vendored，第三方白名单，ADR-0033）

- 来源：`ggml-org/ggml`，取自 `localai-org/LocalVQE` 子模块 `ggml/vendor/ggml` 固定的 commit `c044a8eeae2591faa0950c8b5e514cbc4bbfc4ca`（上游版本 0.9.8）。
- 许可证：MIT（见同目录 `LICENSE`）。
- 只取 LocalVQE 推理需要的部分：`include/` 中 ggml / gguf / alloc / backend / cpu 头文件，`src/` 中核心、CPU 后端（`ggml-cpu/`，只保留 `arch/arm`）。
  没有 Metal / BLAS / CUDA / Vulkan / AMX 实现 / KleidiAI / llamafile；`ggml-cpu/amx/amx.h` 只是为了让 `ggml-cpu.cpp` 能编译（内容全部被宏关掉）。
- **未打** LocalVQE 的 `ggml_gru` 补丁（`patches/ggml-gru.patch`，只有 GTCRN 用）。文件内容与上游 commit 完全相同，没有改动。
- 只给 `CLocalVQE` 依赖。编译选项见 `Packages/MAIO/Package.swift` 的 `ggmlTarget`。
