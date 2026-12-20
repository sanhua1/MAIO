# 回声消除离线评估脚本（M10，见 docs/specs/M10-neural-aec.md）

> 2026-12-19 起 App 已内置 LocalVQE（ADR-0033），App 里实际的回声消除级用 `AECReplayTests` 离线复现（见功能 README「回声消除诊断录音」）。
> 下面的脚本是选型时对比上游 CLI 与旧录音的工具，旧录音里的 `aec.wav` 是被替换掉的旧引擎输出。

用户在设置页「录制诊断样本」导出的 `~/Downloads/MAIO-回声诊断-<时间>/`（mic.wav / reference.wav / aec.wav）做输入。

```sh
# 准备 LocalVQE CLI（只用于离线对比，不进 App）
git clone --recursive https://github.com/localai-org/LocalVQE.git /tmp/maio-exp/LocalVQE
uvx cmake -S /tmp/maio-exp/LocalVQE/ggml -B /tmp/maio-exp/LocalVQE/ggml/build -DCMAKE_BUILD_TYPE=Release
uvx cmake --build /tmp/maio-exp/LocalVQE/ggml/build -j8
curl -L -o /tmp/maio-exp/models/localvqe-v1.4-aec-200K-f32.gguf \
  https://hf-mirror.com/LocalAI-io/LocalVQE/resolve/main/localvqe-v1.4-aec-200K-f32.gguf   # huggingface.co 本机连不上
/tmp/maio-exp/LocalVQE/ggml/build/localvqe <model.gguf> --in-wav mic.wav reference.wav --out-wav out.wav --stream

# 评估（每 0.5 s 电平表 / 单独说话段 SI-SDR）；脚本里的路径按需修改
uv run --with numpy --with scipy --with soundfile python scripts/aec-eval/levels.py
uv run --with numpy --with scipy --with soundfile python scripts/aec-eval/sisdr.py
```
