// DeepFilterNet3 外层信号处理（ADR-0034）：STFT、特征、掩码、深度滤波、重叠相加。
// 参考：references/DeepFilterNet/libDF/src/lib.rs（frame_analysis / frame_synthesis / feat_erb / band_unit_norm）
//       references/DeepFilterNet/libDF/src/tract.rs（流式 process：掩码作用在前瞻之前那一帧，深度滤波用前后各 2 帧）
#include "dfn_api.h"

#include <Accelerate/Accelerate.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "dfn_net.h"
#include "dfn_weights.h"

#define N_FFT 960
#define N_FREQ 481
#define LOOKAHEAD 2
#define NORM_ALPHA 0.99f // libDF get_norm_alpha：exp(-480/48000) 保留 3 位小数

struct dfn_ctx {
    dfn_weights weights;
    dfn_net *net;
    vDSP_DFT_Setup fwd, inv;
    float window[N_FFT];
    int band_width[DFN_NB_ERB];
    float analysis_mem[DFN_HOP], synthesis_mem[DFN_HOP];
    float frame[N_FFT], even[N_FFT / 2], odd[N_FFT / 2];
    // 最近 5 帧频谱（实部 / 虚部分开），spec[0] 最旧；spec[2] 是当前输出帧
    float spec_re[DFN_DF_ORDER][N_FREQ], spec_im[DFN_DF_ORDER][N_FREQ];
    float out_re[N_FREQ], out_im[N_FREQ];
    float mean_norm[DFN_NB_ERB], unit_norm[DFN_NB_DF];
    float feat_erb[DFN_NB_ERB], feat_spec[2 * DFN_NB_DF];
    float mask[DFN_NB_ERB], coefs[DFN_NB_DF * 10];
    float lim; // 原始频谱的混入比例
    long frames;
};

static void init_norm(dfn_ctx *c) {
    for (int i = 0; i < DFN_NB_ERB; i++) c->mean_norm[i] = -60.0f + (-30.0f) * (float)i / (DFN_NB_ERB - 1);
    for (int i = 0; i < DFN_NB_DF; i++) c->unit_norm[i] = 0.001f + (-0.0009f) * (float)i / (DFN_NB_DF - 1);
}

dfn_ctx *dfn_create(const char *model_path, char *err, int err_len) {
    dfn_ctx *c = calloc(1, sizeof(dfn_ctx));
    if (!c) return NULL;
    if (dfn_weights_load(model_path, &c->weights, err, (size_t)err_len)) {
        free(c);
        return NULL;
    }
    const float *widths = dfn_weights_get(&c->weights, "erb_widths", DFN_NB_ERB);
    c->net = widths ? dfn_net_create(&c->weights, err, (size_t)err_len) : NULL;
    c->fwd = vDSP_DFT_zrop_CreateSetup(NULL, N_FFT, vDSP_DFT_FORWARD);
    c->inv = vDSP_DFT_zrop_CreateSetup(c->fwd, N_FFT, vDSP_DFT_INVERSE);
    if (!widths || !c->net || !c->fwd || !c->inv) {
        if (!widths) snprintf(err, (size_t)err_len, "模型缺少 erb_widths");
        dfn_destroy(c);
        return NULL;
    }
    int total = 0;
    for (int i = 0; i < DFN_NB_ERB; i++) total += (c->band_width[i] = (int)widths[i]);
    if (total != N_FREQ) {
        snprintf(err, (size_t)err_len, "ERB 频带宽度之和 %d ≠ 481", total);
        dfn_destroy(c);
        return NULL;
    }
    // Vorbis 窗（libDF DFState::new）
    for (int i = 0; i < N_FFT; i++) {
        double s = sin(0.5 * M_PI * (i + 0.5) / (N_FFT / 2));
        c->window[i] = (float)sin(0.5 * M_PI * s * s);
    }
    dfn_reset(c);
    return c;
}

void dfn_destroy(dfn_ctx *c) {
    if (!c) return;
    if (c->net) dfn_net_free(c->net);
    if (c->inv) vDSP_DFT_DestroySetup(c->inv);
    if (c->fwd) vDSP_DFT_DestroySetup(c->fwd);
    dfn_weights_free(&c->weights);
    free(c);
}

void dfn_reset(dfn_ctx *c) {
    memset(c->analysis_mem, 0, sizeof(c->analysis_mem));
    memset(c->synthesis_mem, 0, sizeof(c->synthesis_mem));
    memset(c->spec_re, 0, sizeof(c->spec_re));
    memset(c->spec_im, 0, sizeof(c->spec_im));
    init_norm(c);
    dfn_net_reset(c->net);
    c->frames = 0;
}

void dfn_set_atten_lim_db(dfn_ctx *c, float db) { c->lim = db > 0 ? powf(10.0f, -db / 20.0f) : 0.0f; }

// libDF frame_analysis：[上一帧 480, 本帧 480] 乘窗 → 实 FFT → 乘 wnorm（1/960）。
// vDSP zrop 正变换结果是标准 DFT 的 2 倍；输出 re[0] = DC、im[0] = 奈奎斯特。
static void analysis(dfn_ctx *c, const float *in, float *re, float *im) {
    for (int i = 0; i < DFN_HOP; i++) {
        c->frame[i] = c->analysis_mem[i] * c->window[i];
        c->frame[DFN_HOP + i] = in[i] * c->window[DFN_HOP + i];
    }
    memcpy(c->analysis_mem, in, sizeof(float) * DFN_HOP);
    for (int i = 0; i < N_FFT / 2; i++) {
        c->even[i] = c->frame[2 * i];
        c->odd[i] = c->frame[2 * i + 1];
    }
    vDSP_DFT_Execute(c->fwd, c->even, c->odd, re, im);
    const float scale = 0.5f / (float)N_FFT;
    re[N_FFT / 2] = im[0] * scale;
    im[N_FFT / 2] = 0;
    re[0] *= scale;
    im[0] = 0;
    for (int k = 1; k < N_FFT / 2; k++) {
        re[k] *= scale;
        im[k] *= scale;
    }
}

// libDF frame_synthesis：未归一化的逆 FFT → 乘窗 → 重叠相加。vDSP zrop 逆变换输入真实频谱时输出就是未归一化逆 DFT。
static void synthesis(dfn_ctx *c, const float *re, const float *im, float *out) {
    c->even[0] = re[0];
    c->odd[0] = re[N_FFT / 2];
    memcpy(c->even + 1, re + 1, sizeof(float) * (N_FFT / 2 - 1));
    memcpy(c->odd + 1, im + 1, sizeof(float) * (N_FFT / 2 - 1));
    float tr[N_FFT / 2], ti[N_FFT / 2];
    vDSP_DFT_Execute(c->inv, c->even, c->odd, tr, ti);
    for (int i = 0; i < N_FFT / 2; i++) {
        c->frame[2 * i] = tr[i] * c->window[2 * i];
        c->frame[2 * i + 1] = ti[i] * c->window[2 * i + 1];
    }
    for (int i = 0; i < DFN_HOP; i++) {
        out[i] = c->frame[i] + c->synthesis_mem[i];
        c->synthesis_mem[i] = c->frame[DFN_HOP + i];
    }
}

static void features(dfn_ctx *c, const float *re, const float *im) {
    int bin = 0;
    for (int b = 0; b < DFN_NB_ERB; b++) {
        float acc = 0;
        for (int j = 0; j < c->band_width[b]; j++, bin++) acc += re[bin] * re[bin] + im[bin] * im[bin];
        float v = 10.0f * log10f(acc / (float)c->band_width[b] + 1e-10f);
        c->mean_norm[b] = v * (1.0f - NORM_ALPHA) + c->mean_norm[b] * NORM_ALPHA;
        c->feat_erb[b] = (v - c->mean_norm[b]) / 40.0f;
    }
    for (int f = 0; f < DFN_NB_DF; f++) {
        float mag = sqrtf(re[f] * re[f] + im[f] * im[f]);
        c->unit_norm[f] = mag * (1.0f - NORM_ALPHA) + c->unit_norm[f] * NORM_ALPHA;
        float inv = 1.0f / sqrtf(c->unit_norm[f]);
        c->feat_spec[f] = re[f] * inv;
        c->feat_spec[DFN_NB_DF + f] = im[f] * inv;
    }
}

// 当前输出帧 t = spec[2]：高频乘 ERB 掩码，低 96 个频点用 spec[0..4] 做 5 阶复数深度滤波
static void enhance(dfn_ctx *c) {
    const float *sr = c->spec_re[LOOKAHEAD], *si = c->spec_im[LOOKAHEAD];
    int bin = 0;
    for (int b = 0; b < DFN_NB_ERB; b++) {
        for (int j = 0; j < c->band_width[b]; j++, bin++) {
            c->out_re[bin] = sr[bin] * c->mask[b];
            c->out_im[bin] = si[bin] * c->mask[b];
        }
    }
    for (int f = 0; f < DFN_NB_DF; f++) {
        float ar = 0, ai = 0;
        for (int o = 0; o < DFN_DF_ORDER; o++) {
            const float cr = c->coefs[f * 10 + 2 * o], ci = c->coefs[f * 10 + 2 * o + 1];
            const float xr = c->spec_re[o][f], xi = c->spec_im[o][f];
            ar += xr * cr - xi * ci;
            ai += xr * ci + xi * cr;
        }
        c->out_re[f] = ar;
        c->out_im[f] = ai;
    }
    if (c->lim > 0) {
        for (int k = 0; k < N_FREQ; k++) {
            c->out_re[k] = c->out_re[k] * (1.0f - c->lim) + sr[k] * c->lim;
            c->out_im[k] = c->out_im[k] * (1.0f - c->lim) + si[k] * c->lim;
        }
    }
}

void dfn_process(dfn_ctx *c, const float *in, float *out) {
    // 频谱历史左移一帧，新帧放在最后
    memmove(c->spec_re[0], c->spec_re[1], sizeof(float) * N_FREQ * (DFN_DF_ORDER - 1));
    memmove(c->spec_im[0], c->spec_im[1], sizeof(float) * N_FREQ * (DFN_DF_ORDER - 1));
    float *re = c->spec_re[DFN_DF_ORDER - 1], *im = c->spec_im[DFN_DF_ORDER - 1];
    analysis(c, in, re, im);
    features(c, re, im);
    c->frames++;
    // 模型输入特征比输出早 2 帧（PyTorch pad_feat）：前 2 帧只更新归一化状态，不跑网络
    if (c->frames <= LOOKAHEAD) {
        memset(out, 0, sizeof(float) * DFN_HOP);
        return;
    }
    dfn_net_step(c->net, c->feat_erb, c->feat_spec, c->mask, c->coefs);
    enhance(c);
    synthesis(c, c->out_re, c->out_im, out);
}
