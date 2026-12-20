// DeepFilterNet3 逐帧推理的基础算子（ADR-0034）。所有缓冲由调用方预分配，函数内不分配内存。
// 张量布局：特征图 [通道][频率]（只有当前帧）；时间方向的历史由调用方用环形 / 移位缓冲给出。
#ifndef DFN_OPS_H
#define DFN_OPS_H

#include <stddef.h>

// 通道仿射（折叠后的 BatchNorm）：x[c][f] = x[c][f] * scale[c] + shift[c]
void dfn_affine(float *x, int channels, int freqs, const float *scale, const float *shift);
void dfn_relu(float *x, int n);
void dfn_sigmoid(float *x, int n);
void dfn_tanh(float *x, int n);

// 普通 / 分组二维卷积，只算当前帧：
// hist：kt 帧输入（最旧在前），每帧 [in_ch][in_f]；w：[out_ch][in_ch/groups][kt][kf]；
// 频率方向 padding = kf/2，步长 fstride。out：[out_ch][out_f]，out_f = (in_f + 2*(kf/2) - kf)/fstride + 1。
void dfn_conv2d(const float *const *hist, int kt, int in_ch, int in_f, const float *w, int out_ch, int kf,
                int fstride, int groups, float *out);

// 逐通道（depthwise）一维频率卷积，kernel 3，padding 1，步长 fstride：w [ch][3]
void dfn_dwconv_f3(const float *in, int ch, int in_f, const float *w, int fstride, float *out);

// 逐通道转置卷积（PyTorch ConvTranspose2d，kernel 3，stride 2，padding 1，output_padding 1）：输出 2*in_f
void dfn_dwconvt_f3_s2(const float *in, int ch, int in_f, const float *w, float *out);

// 1×1 卷积：out[co][f] = Σ w[co][ci] · in[ci][f]
void dfn_pointwise(const float *in, int in_ch, int freqs, const float *w, int out_ch, float *out);

// PyTorch GroupedLinearEinsum：x 分成 groups 组，w [groups][in/groups][out/groups]
void dfn_grouped_linear(const float *x, int in_size, const float *w, int out_size, int groups, float *out);

// PyTorch GRU 单层单步（门顺序 r, z, n）。scratch 至少 6*hidden。h 原地更新。
void dfn_gru_step(const float *x, int in_size, float *h, int hidden, const float *w_ih, const float *w_hh,
                  const float *b_ih, const float *b_hh, float *scratch);

#endif
