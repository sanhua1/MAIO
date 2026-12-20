// DeepFilterNet3 基础算子的实现（ADR-0034）。语义逐个对照 PyTorch：
// 参考：references/DeepFilterNet/DeepFilterNet/df/modules.py（Conv2dNormAct / ConvTranspose2dNormAct / GroupedLinearEinsum）
#include "dfn_ops.h"

#include <Accelerate/Accelerate.h>
#include <math.h>
#include <string.h>

void dfn_affine(float *x, int channels, int freqs, const float *scale, const float *shift) {
    for (int c = 0; c < channels; c++) {
        float *row = x + (size_t)c * freqs;
        vDSP_vsmsa(row, 1, &scale[c], &shift[c], row, 1, (vDSP_Length)freqs);
    }
}

void dfn_relu(float *x, int n) {
    const float zero = 0;
    vDSP_vthres(x, 1, &zero, x, 1, (vDSP_Length)n);
}

void dfn_sigmoid(float *x, int n) {
    for (int i = 0; i < n; i++) x[i] = 1.0f / (1.0f + expf(-x[i]));
}

void dfn_tanh(float *x, int n) {
    int len = n;
    vvtanhf(x, x, &len);
}

void dfn_conv2d(const float *const *hist, int kt, int in_ch, int in_f, const float *w, int out_ch, int kf,
                int fstride, int groups, float *out) {
    const int pad = kf / 2;
    const int out_f = (in_f + 2 * pad - kf) / fstride + 1;
    const int in_per_g = in_ch / groups;
    const int out_per_g = out_ch / groups;
    for (int co = 0; co < out_ch; co++) {
        const int g = co / out_per_g;
        float *o = out + (size_t)co * out_f;
        memset(o, 0, sizeof(float) * (size_t)out_f);
        for (int ci = 0; ci < in_per_g; ci++) {
            const int cin = g * in_per_g + ci;
            for (int t = 0; t < kt; t++) {
                const float *src = hist[t] + (size_t)cin * in_f;
                const float *wk = w + (((size_t)co * in_per_g + ci) * kt + t) * kf;
                for (int fo = 0; fo < out_f; fo++) {
                    float acc = 0;
                    for (int k = 0; k < kf; k++) {
                        const int fi = fo * fstride + k - pad;
                        if (fi >= 0 && fi < in_f) acc += wk[k] * src[fi];
                    }
                    o[fo] += acc;
                }
            }
        }
    }
}

void dfn_dwconv_f3(const float *in, int ch, int in_f, const float *w, int fstride, float *out) {
    const int out_f = (in_f + 2 - 3) / fstride + 1;
    for (int c = 0; c < ch; c++) {
        const float *src = in + (size_t)c * in_f;
        const float *wk = w + (size_t)c * 3;
        float *o = out + (size_t)c * out_f;
        for (int fo = 0; fo < out_f; fo++) {
            float acc = 0;
            for (int k = 0; k < 3; k++) {
                const int fi = fo * fstride + k - 1;
                if (fi >= 0 && fi < in_f) acc += wk[k] * src[fi];
            }
            o[fo] = acc;
        }
    }
}

void dfn_dwconvt_f3_s2(const float *in, int ch, int in_f, const float *w, float *out) {
    // 转置卷积：输入第 i 个点贡献到输出 o = 2i - 1 + k（padding 1）；输出长度 2*in_f（output_padding 1）
    const int out_f = 2 * in_f;
    for (int c = 0; c < ch; c++) {
        const float *src = in + (size_t)c * in_f;
        const float *wk = w + (size_t)c * 3;
        float *o = out + (size_t)c * out_f;
        memset(o, 0, sizeof(float) * (size_t)out_f);
        for (int i = 0; i < in_f; i++) {
            for (int k = 0; k < 3; k++) {
                const int fo = 2 * i - 1 + k;
                if (fo >= 0 && fo < out_f) o[fo] += src[i] * wk[k];
            }
        }
    }
}

void dfn_pointwise(const float *in, int in_ch, int freqs, const float *w, int out_ch, float *out) {
    // out[out_ch][freqs] = w[out_ch][in_ch] × in[in_ch][freqs]
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, out_ch, freqs, in_ch, 1.0f, w, in_ch, in, freqs, 0.0f,
                out, freqs);
}

void dfn_grouped_linear(const float *x, int in_size, const float *w, int out_size, int groups, float *out) {
    const int gi = in_size / groups;
    const int go = out_size / groups;
    for (int g = 0; g < groups; g++) {
        // out_g[go] = x_g[gi] · w_g[gi][go]  → 转置矩阵乘向量
        cblas_sgemv(CblasRowMajor, CblasTrans, gi, go, 1.0f, w + (size_t)g * gi * go, go, x + (size_t)g * gi, 1,
                    0.0f, out + (size_t)g * go, 1);
    }
}

void dfn_gru_step(const float *x, int in_size, float *h, int hidden, const float *w_ih, const float *w_hh,
                  const float *b_ih, const float *b_hh, float *scratch) {
    float *gi = scratch;              // 3*hidden
    float *gh = scratch + 3 * hidden; // 3*hidden
    memcpy(gi, b_ih, sizeof(float) * 3 * (size_t)hidden);
    memcpy(gh, b_hh, sizeof(float) * 3 * (size_t)hidden);
    cblas_sgemv(CblasRowMajor, CblasNoTrans, 3 * hidden, in_size, 1.0f, w_ih, in_size, x, 1, 1.0f, gi, 1);
    cblas_sgemv(CblasRowMajor, CblasNoTrans, 3 * hidden, hidden, 1.0f, w_hh, hidden, h, 1, 1.0f, gh, 1);
    for (int j = 0; j < hidden; j++) {
        const float r = 1.0f / (1.0f + expf(-(gi[j] + gh[j])));
        const float z = 1.0f / (1.0f + expf(-(gi[hidden + j] + gh[hidden + j])));
        const float n = tanhf(gi[2 * hidden + j] + r * gh[2 * hidden + j]);
        h[j] = (1.0f - z) * n + z * h[j];
    }
}
