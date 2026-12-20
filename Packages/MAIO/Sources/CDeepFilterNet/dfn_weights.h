// DeepFilterNet3 权重文件读取（格式见 scripts/dfn-export/export_dfn3.py）。只在初始化时调用。
#ifndef DFN_WEIGHTS_H
#define DFN_WEIGHTS_H

#include <stddef.h>

typedef struct {
    char name[96];
    int ndim;
    int dims[4];
    size_t count;
    float *data;
} dfn_tensor;

typedef struct {
    dfn_tensor *tensors;
    int count;
} dfn_weights;

// 成功返回 0；失败返回非 0，并把原因写进 err（最多 err_len 字节）
int dfn_weights_load(const char *path, dfn_weights *out, char *err, size_t err_len);
void dfn_weights_free(dfn_weights *w);
// 找名字对应的张量并校验元素个数；找不到或个数不对返回 NULL
const float *dfn_weights_get(const dfn_weights *w, const char *name, size_t expected_count);

#endif
