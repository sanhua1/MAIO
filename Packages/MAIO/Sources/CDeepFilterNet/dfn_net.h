// DeepFilterNet3 网络的逐帧流式推理（ADR-0034）。
// 结构与 PyTorch 原版一一对应：references/DeepFilterNet/DeepFilterNet/df/deepfilternet3.py
// （Encoder / ErbDecoder / DfDecoder）。每一步输入一帧特征，输出该帧对应的 ERB 掩码与深度滤波系数。
#ifndef DFN_NET_H
#define DFN_NET_H

#include "dfn_weights.h"

#define DFN_NB_ERB 32
#define DFN_NB_DF 96
#define DFN_DF_ORDER 5
#define DFN_CH 64
#define DFN_HIDDEN 256
#define DFN_EMB 512 // DFN_CH * DFN_NB_ERB / 4

typedef struct {
    const float *dw, *pw, *scale, *shift;
} dfn_sep;

typedef struct {
    const float *w_ih[2], *w_hh[2], *b_ih[2], *b_hh[2];
    int layers;
} dfn_gru;

typedef struct dfn_net dfn_net;

// 从已加载的权重建网络（只引用权重内存，不复制）；权重缺失或形状不对返回 NULL，原因写进 err
dfn_net *dfn_net_create(const dfn_weights *w, char *err, size_t err_len);
void dfn_net_free(dfn_net *net);
void dfn_net_reset(dfn_net *net);

// 一步：feat_erb [32]，feat_spec [2][96]（实部通道、虚部通道）。
// 输出 mask [32]（0～1），coefs [96][10]（每个频点 5 阶复数系数，交错存放 re, im）。
void dfn_net_step(dfn_net *net, const float *feat_erb, const float *feat_spec, float *mask, float *coefs);

#endif
