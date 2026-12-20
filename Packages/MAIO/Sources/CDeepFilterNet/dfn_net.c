// DeepFilterNet3 网络逐帧推理（ADR-0034）。
// 参考：references/DeepFilterNet/DeepFilterNet/df/deepfilternet3.py（Encoder / ErbDecoder / DfDecoder 的 forward）。
// 时间方向只有 3 个卷积要看历史：erb_conv0、df_conv0（kernel_t 3），df_convp（kernel_t 5）；其余都是逐帧的。
#include "dfn_net.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "dfn_ops.h"

#define CH DFN_CH
#define E DFN_NB_ERB
#define NDF DFN_NB_DF
#define H DFN_HIDDEN

typedef struct {
    // Encoder
    const float *erb_conv0_w, *erb_conv0_scale, *erb_conv0_shift;
    dfn_sep erb_conv1, erb_conv2, erb_conv3;
    const float *df_conv0_w;
    dfn_sep df_conv0; // dw 不用（df_conv0 是分组 3×3），只用 pw / scale / shift
    dfn_sep df_conv1;
    const float *df_fc_emb, *enc_lin_in, *enc_lin_out;
    dfn_gru enc_gru;
    // ErbDecoder
    const float *dec_lin_in, *dec_lin_out;
    dfn_gru dec_gru;
    dfn_sep conv3p, conv2p, conv1p, conv0p; // 只用 dw（逐通道缩放）+ scale / shift
    dfn_sep convt3, convt2, convt1;
    const float *conv0_out_w, *conv0_out_scale, *conv0_out_shift;
    // DfDecoder
    const float *df_convp_w;
    dfn_sep df_convp; // pw 10×10 + scale / shift
    const float *df_lin_in, *df_skip, *df_out;
    dfn_gru df_gru;
} dfn_params;

struct dfn_net {
    dfn_params p;
    // 状态
    float erb_hist[3][E];
    float spec_hist[3][2 * NDF];
    float c0_hist[5][CH * NDF];
    int c0_pos; // c0_hist 里最新一帧的位置
    float h_enc[H], h_dec[2][H], h_df[2][H];
    // 中间结果
    float e0[CH * E], e1[CH * E / 2], e2[CH * E / 4], e3[CH * E / 4];
    float c1[CH * NDF / 2];
    float emb[DFN_EMB], emb_enc[DFN_EMB];
    float tmp[CH * NDF], tmp2[CH * NDF];
    float flat[CH * NDF / 2];
    float v256[H], v256b[H], v512[DFN_EMB], v960[NDF * 10];
    float d3[CH * E / 4], d2[CH * E / 2], d1[CH * E];
    float c0p[10 * NDF];
    float gru_scratch[6 * H];
};

static int bind(const dfn_weights *w, const float **dst, const char *name, size_t n, char *err, size_t err_len) {
    *dst = dfn_weights_get(w, name, n);
    if (!*dst) snprintf(err, err_len, "模型缺少或形状不对：%s", name);
    return *dst ? 0 : -1;
}

#define BIND(dst, name, n)                                                                                         \
    if (bind(w, &(dst), (name), (n), err, err_len)) return -1

static int bind_sep(const dfn_weights *w, dfn_sep *s, const char *prefix, int dw, int pw, int bn_ch, char *err,
                    size_t err_len) {
    char name[96];
    if (dw > 0) {
        snprintf(name, sizeof(name), "%s.0.weight", prefix);
        BIND(s->dw, name, (size_t)dw);
    }
    if (pw > 0) {
        snprintf(name, sizeof(name), "%s.1.weight", prefix);
        BIND(s->pw, name, (size_t)pw);
    }
    snprintf(name, sizeof(name), "%s.scale", prefix);
    BIND(s->scale, name, (size_t)bn_ch);
    snprintf(name, sizeof(name), "%s.shift", prefix);
    BIND(s->shift, name, (size_t)bn_ch);
    return 0;
}

static int bind_gru(const dfn_weights *w, dfn_gru *g, const char *prefix, int layers, char *err, size_t err_len) {
    char name[96];
    g->layers = layers;
    for (int l = 0; l < layers; l++) {
        snprintf(name, sizeof(name), "%s.gru.weight_ih_l%d", prefix, l);
        BIND(g->w_ih[l], name, 3 * H * H);
        snprintf(name, sizeof(name), "%s.gru.weight_hh_l%d", prefix, l);
        BIND(g->w_hh[l], name, 3 * H * H);
        snprintf(name, sizeof(name), "%s.gru.bias_ih_l%d", prefix, l);
        BIND(g->b_ih[l], name, 3 * H);
        snprintf(name, sizeof(name), "%s.gru.bias_hh_l%d", prefix, l);
        BIND(g->b_hh[l], name, 3 * H);
    }
    return 0;
}

static int bind_encoder(const dfn_weights *w, dfn_params *p, char *err, size_t err_len) {
    BIND(p->erb_conv0_w, "enc.erb_conv0.1.weight", CH * 9);
    BIND(p->erb_conv0_scale, "enc.erb_conv0.scale", CH);
    BIND(p->erb_conv0_shift, "enc.erb_conv0.shift", CH);
    if (bind_sep(w, &p->erb_conv1, "enc.erb_conv1", CH * 3, CH * CH, CH, err, err_len)) return -1;
    if (bind_sep(w, &p->erb_conv2, "enc.erb_conv2", CH * 3, CH * CH, CH, err, err_len)) return -1;
    if (bind_sep(w, &p->erb_conv3, "enc.erb_conv3", CH * 3, CH * CH, CH, err, err_len)) return -1;
    BIND(p->df_conv0_w, "enc.df_conv0.1.weight", CH * 9);
    BIND(p->df_conv0.pw, "enc.df_conv0.2.weight", CH * CH);
    BIND(p->df_conv0.scale, "enc.df_conv0.scale", CH);
    BIND(p->df_conv0.shift, "enc.df_conv0.shift", CH);
    if (bind_sep(w, &p->df_conv1, "enc.df_conv1", CH * 3, CH * CH, CH, err, err_len)) return -1;
    BIND(p->df_fc_emb, "enc.df_fc_emb.0.weight", CH * NDF / 2 * DFN_EMB / 32);
    BIND(p->enc_lin_in, "enc.emb_gru.linear_in.0.weight", DFN_EMB * H / 16);
    BIND(p->enc_lin_out, "enc.emb_gru.linear_out.0.weight", H * DFN_EMB / 16);
    return bind_gru(w, &p->enc_gru, "enc.emb_gru", 1, err, err_len);
}

static int bind_decoders(const dfn_weights *w, dfn_params *p, char *err, size_t err_len) {
    BIND(p->dec_lin_in, "erb_dec.emb_gru.linear_in.0.weight", DFN_EMB * H / 16);
    BIND(p->dec_lin_out, "erb_dec.emb_gru.linear_out.0.weight", H * DFN_EMB / 16);
    if (bind_gru(w, &p->dec_gru, "erb_dec.emb_gru", 2, err, err_len)) return -1;
    dfn_sep *ps[4] = {&p->conv3p, &p->conv2p, &p->conv1p, &p->conv0p};
    const char *pn[4] = {"erb_dec.conv3p", "erb_dec.conv2p", "erb_dec.conv1p", "erb_dec.conv0p"};
    for (int i = 0; i < 4; i++) {
        if (bind_sep(w, ps[i], pn[i], CH, 0, CH, err, err_len)) return -1;
    }
    if (bind_sep(w, &p->convt3, "erb_dec.convt3", CH * 3, CH * CH, CH, err, err_len)) return -1;
    if (bind_sep(w, &p->convt2, "erb_dec.convt2", CH * 3, CH * CH, CH, err, err_len)) return -1;
    if (bind_sep(w, &p->convt1, "erb_dec.convt1", CH * 3, CH * CH, CH, err, err_len)) return -1;
    BIND(p->conv0_out_w, "erb_dec.conv0_out.0.weight", CH * 3);
    BIND(p->conv0_out_scale, "erb_dec.conv0_out.scale", 1);
    BIND(p->conv0_out_shift, "erb_dec.conv0_out.shift", 1);
    BIND(p->df_convp_w, "df_dec.df_convp.1.weight", 10 * 32 * 5);
    BIND(p->df_convp.pw, "df_dec.df_convp.2.weight", 100);
    BIND(p->df_convp.scale, "df_dec.df_convp.scale", 10);
    BIND(p->df_convp.shift, "df_dec.df_convp.shift", 10);
    BIND(p->df_lin_in, "df_dec.df_gru.linear_in.0.weight", DFN_EMB * H / 8);
    BIND(p->df_skip, "df_dec.df_skip.weight", DFN_EMB * H / 16);
    BIND(p->df_out, "df_dec.df_out.0.weight", H * NDF * 10 / 16);
    return bind_gru(w, &p->df_gru, "df_dec.df_gru", 2, err, err_len);
}

dfn_net *dfn_net_create(const dfn_weights *w, char *err, size_t err_len) {
    dfn_net *net = calloc(1, sizeof(dfn_net));
    if (!net) {
        snprintf(err, err_len, "内存不足");
        return NULL;
    }
    if (bind_encoder(w, &net->p, err, err_len) || bind_decoders(w, &net->p, err, err_len)) {
        free(net);
        return NULL;
    }
    return net;
}

void dfn_net_free(dfn_net *net) { free(net); }

void dfn_net_reset(dfn_net *net) {
    dfn_params p = net->p;
    memset(net, 0, sizeof(*net));
    net->p = p;
}

// 可分离卷积层：逐通道频率卷积（步长 fstride）→ 1×1 → BN → ReLU
static void sep_layer(const dfn_sep *s, const float *in, int in_f, int fstride, float *scratch, float *out) {
    const int out_f = (in_f - 1) / fstride + 1;
    dfn_dwconv_f3(in, CH, in_f, s->dw, fstride, scratch);
    dfn_pointwise(scratch, CH, out_f, s->pw, CH, out);
    dfn_affine(out, CH, out_f, s->scale, s->shift);
    dfn_relu(out, CH * out_f);
}

// 逐通道 1×1（pathway 卷积）→ BN → ReLU，再加上 skip：out = relu(bn(x * dw)) + add
static void pathway(const dfn_sep *s, const float *x, int freqs, const float *add, float *out) {
    for (int c = 0; c < CH; c++) {
        for (int f = 0; f < freqs; f++) out[c * freqs + f] = x[c * freqs + f] * s->dw[c];
    }
    dfn_affine(out, CH, freqs, s->scale, s->shift);
    dfn_relu(out, CH * freqs);
    for (int i = 0; i < CH * freqs; i++) out[i] += add[i];
}

static void squeezed_gru(dfn_net *n, const dfn_gru *g, float (*h)[H], const float *x, const float *lin_in,
                         int in_groups, float *out_h) {
    dfn_grouped_linear(x, DFN_EMB, lin_in, H, in_groups, n->v256);
    dfn_relu(n->v256, H);
    const float *layer_in = n->v256;
    for (int l = 0; l < g->layers; l++) {
        dfn_gru_step(layer_in, H, h[l], H, g->w_ih[l], g->w_hh[l], g->b_ih[l], g->b_hh[l], n->gru_scratch);
        layer_in = h[l];
    }
    memcpy(out_h, layer_in, sizeof(float) * H);
}

static void shift_hist(float *hist, int frames, int frame_len, const float *newest) {
    memmove(hist, hist + frame_len, sizeof(float) * (size_t)frame_len * (size_t)(frames - 1));
    memcpy(hist + (size_t)frame_len * (size_t)(frames - 1), newest, sizeof(float) * (size_t)frame_len);
}

static void encoder(dfn_net *n, const float *feat_erb, const float *feat_spec) {
    const dfn_params *p = &n->p;
    shift_hist(&n->erb_hist[0][0], 3, E, feat_erb);
    const float *eh[3] = {n->erb_hist[0], n->erb_hist[1], n->erb_hist[2]};
    dfn_conv2d(eh, 3, 1, E, p->erb_conv0_w, CH, 3, 1, 1, n->e0);
    dfn_affine(n->e0, CH, E, p->erb_conv0_scale, p->erb_conv0_shift);
    dfn_relu(n->e0, CH * E);
    sep_layer(&p->erb_conv1, n->e0, E, 2, n->tmp, n->e1);
    sep_layer(&p->erb_conv2, n->e1, E / 2, 2, n->tmp, n->e2);
    sep_layer(&p->erb_conv3, n->e2, E / 4, 1, n->tmp, n->e3);

    shift_hist(&n->spec_hist[0][0], 3, 2 * NDF, feat_spec);
    const float *sh[3] = {n->spec_hist[0], n->spec_hist[1], n->spec_hist[2]};
    dfn_conv2d(sh, 3, 2, NDF, p->df_conv0_w, CH, 3, 1, 2, n->tmp);
    n->c0_pos = (n->c0_pos + 1) % 5;
    float *c0 = n->c0_hist[n->c0_pos];
    dfn_pointwise(n->tmp, CH, NDF, p->df_conv0.pw, CH, c0);
    dfn_affine(c0, CH, NDF, p->df_conv0.scale, p->df_conv0.shift);
    dfn_relu(c0, CH * NDF);
    sep_layer(&p->df_conv1, c0, NDF, 2, n->tmp, n->c1);

    // cemb：c1 [C][F] → [F][C] 展平 → 分组线性（32 组）→ ReLU
    for (int c = 0; c < CH; c++) {
        for (int f = 0; f < NDF / 2; f++) n->flat[f * CH + c] = n->c1[c * (NDF / 2) + f];
    }
    dfn_grouped_linear(n->flat, CH * NDF / 2, p->df_fc_emb, DFN_EMB, 32, n->v512);
    dfn_relu(n->v512, DFN_EMB);
    for (int c = 0; c < CH; c++) {
        for (int f = 0; f < E / 4; f++) n->emb[f * CH + c] = n->e3[c * (E / 4) + f] + n->v512[f * CH + c];
    }
    float h_out[H];
    squeezed_gru(n, &p->enc_gru, &n->h_enc, n->emb, p->enc_lin_in, 16, h_out);
    dfn_grouped_linear(h_out, H, p->enc_lin_out, DFN_EMB, 16, n->emb_enc);
    dfn_relu(n->emb_enc, DFN_EMB);
}

static void erb_decoder(dfn_net *n, float *mask) {
    const dfn_params *p = &n->p;
    float h_out[H];
    squeezed_gru(n, &p->dec_gru, n->h_dec, n->emb_enc, p->dec_lin_in, 16, h_out);
    dfn_grouped_linear(h_out, H, p->dec_lin_out, DFN_EMB, 16, n->v512);
    dfn_relu(n->v512, DFN_EMB);
    // [F/4][C] → [C][F/4]
    for (int c = 0; c < CH; c++) {
        for (int f = 0; f < E / 4; f++) n->tmp2[c * (E / 4) + f] = n->v512[f * CH + c];
    }
    pathway(&p->conv3p, n->e3, E / 4, n->tmp2, n->flat);
    sep_layer(&p->convt3, n->flat, E / 4, 1, n->tmp, n->d3);

    pathway(&p->conv2p, n->e2, E / 4, n->d3, n->flat);
    dfn_dwconvt_f3_s2(n->flat, CH, E / 4, p->convt2.dw, n->tmp);
    dfn_pointwise(n->tmp, CH, E / 2, p->convt2.pw, CH, n->d2);
    dfn_affine(n->d2, CH, E / 2, p->convt2.scale, p->convt2.shift);
    dfn_relu(n->d2, CH * E / 2);

    pathway(&p->conv1p, n->e1, E / 2, n->d2, n->flat);
    dfn_dwconvt_f3_s2(n->flat, CH, E / 2, p->convt1.dw, n->tmp);
    dfn_pointwise(n->tmp, CH, E, p->convt1.pw, CH, n->d1);
    dfn_affine(n->d1, CH, E, p->convt1.scale, p->convt1.shift);
    dfn_relu(n->d1, CH * E);

    pathway(&p->conv0p, n->e0, E, n->d1, n->flat);
    const float *x[1] = {n->flat};
    dfn_conv2d(x, 1, CH, E, p->conv0_out_w, 1, 3, 1, 1, mask);
    dfn_affine(mask, 1, E, p->conv0_out_scale, p->conv0_out_shift);
    dfn_sigmoid(mask, E);
}

static void df_decoder(dfn_net *n, float *coefs) {
    const dfn_params *p = &n->p;
    float c[H];
    squeezed_gru(n, &p->df_gru, n->h_df, n->emb_enc, p->df_lin_in, 8, c);
    dfn_grouped_linear(n->emb_enc, DFN_EMB, p->df_skip, H, 16, n->v256b);
    for (int i = 0; i < H; i++) c[i] += n->v256b[i];

    // df_convp：最近 5 帧 c0（最旧在前），分组 2，kernel (5,1) → 1×1 → BN → ReLU
    const float *hist[5];
    for (int t = 0; t < 5; t++) hist[t] = n->c0_hist[(n->c0_pos + 1 + t) % 5];
    dfn_conv2d(hist, 5, CH, NDF, p->df_convp_w, 10, 1, 1, 2, n->tmp);
    dfn_pointwise(n->tmp, 10, NDF, p->df_convp.pw, 10, n->c0p);
    dfn_affine(n->c0p, 10, NDF, p->df_convp.scale, p->df_convp.shift);
    dfn_relu(n->c0p, 10 * NDF);

    dfn_grouped_linear(c, H, p->df_out, NDF * 10, 16, n->v960);
    dfn_tanh(n->v960, NDF * 10);
    for (int f = 0; f < NDF; f++) {
        for (int j = 0; j < 10; j++) coefs[f * 10 + j] = n->v960[f * 10 + j] + n->c0p[j * NDF + f];
    }
}

void dfn_net_step(dfn_net *net, const float *feat_erb, const float *feat_spec, float *mask, float *coefs) {
    encoder(net, feat_erb, feat_spec);
    erb_decoder(net, mask);
    df_decoder(net, coefs);
}
