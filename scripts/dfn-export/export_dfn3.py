# 把 DeepFilterNet3 官方权重导出成 CDeepFilterNet 读取的二进制（ADR-0034）。
# 用法（venv 里装好 deepfilternet，见 scripts/ns-eval/README.md）：
#   python scripts/dfn-export/export_dfn3.py Packages/MAIO/Sources/FeatureMicrophone/Resources/deepfilternet3.dfn
# 格式：b"DFN3" + u32 张量数；每个张量：u16 名字长度 + 名字（UTF-8）+ u32 维数 + u32 各维 + float32 数据（小端）。
# BatchNorm 折叠成 `<层>.scale` / `<层>.shift`（eps 1e-5），C 端不再处理 running_mean / running_var。
import struct
import sys

import numpy as np
import torch
from df.enhance import init_df

out_path = sys.argv[1]
model, state, _ = init_df(log_level="error")
sd = {k: v.detach().cpu().numpy().astype(np.float32) for k, v in model.state_dict().items()}

# BN 所在的模块下标：Conv2dNormAct 的 Sequential 里，BN 跟在卷积 / 1×1 之后
bn_layers = sorted({k.rsplit(".", 1)[0] for k in sd if k.endswith("running_var")})
tensors = {}
for name in bn_layers:
    w, b = sd[f"{name}.weight"], sd[f"{name}.bias"]
    mean, var = sd[f"{name}.running_mean"], sd[f"{name}.running_var"]
    scale = w / np.sqrt(var + 1e-5)
    parent = name.rsplit(".", 1)[0]
    tensors[f"{parent}.scale"] = scale
    tensors[f"{parent}.shift"] = b - mean * scale
skip = {f"{n}.{s}" for n in bn_layers for s in ("weight", "bias", "running_mean", "running_var", "num_batches_tracked")}
for k, v in sd.items():
    if k in skip or k == "erb_fb" or k.endswith("num_batches_tracked"):
        continue
    if k.startswith("df_dec.df_fc_a") or k.startswith("enc.lsnr_fc"):
        continue  # 推理不用
    tensors[k] = v
tensors["erb_widths"] = np.asarray(state.erb_widths(), dtype=np.float32)

with open(out_path, "wb") as f:
    f.write(b"DFN3")
    f.write(struct.pack("<I", len(tensors)))
    for name, arr in tensors.items():
        nb = name.encode()
        f.write(struct.pack("<H", len(nb)) + nb)
        f.write(struct.pack("<I", arr.ndim) + struct.pack(f"<{arr.ndim}I", *arr.shape))
        f.write(np.ascontiguousarray(arr, dtype="<f4").tobytes())
total = sum(a.size for a in tensors.values())
print(f"{len(tensors)} 个张量，{total} 个数，写入 {out_path}")
for n, a in tensors.items():
    print(n, a.shape)
