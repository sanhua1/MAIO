# 降噪离线评估脚本（M10 降噪升级，见 docs/specs/M10-denoise-upgrade.md）

- `mk.py`：测试集。干净人声 = 用户回声诊断录音经 LocalVQE 去掉音乐后的前 18 s（Razer Seiren Mini，停顿底噪约 −75 dBFS）；
  混入合成稳态噪声（风扇 / 50 Hz 嗡嗡声 / 电流嘶声 / 混合），噪声电平 −48 与 −36 dBFS。
- `algos.py`：`current` = 现有 `SpectralDenoiser` 的逐行移植（`tracker='spp'` 换成 SPP-MMSE 噪声追踪）；`new` = SPP-MMSE + OM-LSA 原型。
- `run.py`：跑各方法（含 DeepFilterNet3 / DPDFNet / RNNoise 的 Python 包，只用于对比，不进 App）。
- `ev.py`：对齐延迟后算 SI-SDR、PESQ-WB、停顿段剩余噪声、说话段各频带电平变化（负数 = 变薄）。

```sh
cd /tmp/maio-exp/ns   # 工作目录，脚本复制过去
uv venv -p 3.11 venv-dnn && . venv-dnn/bin/activate
uv pip install numpy scipy soundfile "torch==2.2.2" "torchaudio==2.2.2" deepfilternet dpdfnet pyrnnoise pesq
python mk.py
HF_ENDPOINT=https://hf-mirror.com python run.py cur,cur_spp,dfn3_18,dpdf2_18   # huggingface.co 本机连不上
python ev.py input,cur,cur_spp,dfn3_18
```

注意：`pyrnnoise` 封装的输出高频 +12 dB，结果不可信，没纳入结论。
