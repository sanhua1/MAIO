// DeepFilterNet3 实时降噪（MAIO 自己的 C 移植，ADR-0034）。
// 48 kHz 单声道，每次 480 个样本（10 ms）。输出比输入晚 1440 个样本（30 ms：STFT 10 ms + 模型前瞻 20 ms）。
// 实时安全：dfn_process 里不分配内存、不加锁；create / destroy 在非实时线程调用。
#ifndef DFN_API_H
#define DFN_API_H

#ifdef __cplusplus
extern "C" {
#endif

#define DFN_SAMPLE_RATE 48000
#define DFN_HOP 480
#define DFN_LATENCY_SAMPLES 1440

typedef struct dfn_ctx dfn_ctx;

// 读模型文件（scripts/dfn-export/export_dfn3.py 导出的 .dfn）。失败返回 NULL，原因写进 err。
dfn_ctx *dfn_create(const char *model_path, char *err, int err_len);
void dfn_destroy(dfn_ctx *ctx);
void dfn_reset(dfn_ctx *ctx);

// 最多压多少 dB（官方 atten_lim）：0 或负数 = 不限。
void dfn_set_atten_lim_db(dfn_ctx *ctx, float db);

// in / out 各 480 个样本（可以是同一块内存）
void dfn_process(dfn_ctx *ctx, const float *in, float *out);

#ifdef __cplusplus
}
#endif

#endif
