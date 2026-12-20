#include "dfn_weights.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int read_exact(FILE *f, void *dst, size_t n) { return fread(dst, 1, n, f) == n ? 0 : -1; }

static int read_tensor(FILE *f, dfn_tensor *t) {
    uint16_t name_len = 0;
    uint32_t ndim = 0;
    if (read_exact(f, &name_len, 2) || name_len == 0 || name_len >= sizeof(t->name)) return -1;
    if (read_exact(f, t->name, name_len)) return -1;
    t->name[name_len] = 0;
    if (read_exact(f, &ndim, 4) || ndim == 0 || ndim > 4) return -1;
    t->ndim = (int)ndim;
    t->count = 1;
    for (uint32_t d = 0; d < ndim; d++) {
        uint32_t v = 0;
        if (read_exact(f, &v, 4) || v == 0 || v > (1u << 24)) return -1;
        t->dims[d] = (int)v;
        t->count *= v;
    }
    t->data = malloc(t->count * sizeof(float));
    if (!t->data) return -1;
    return read_exact(f, t->data, t->count * sizeof(float));
}

int dfn_weights_load(const char *path, dfn_weights *out, char *err, size_t err_len) {
    memset(out, 0, sizeof(*out));
    FILE *f = fopen(path, "rb");
    if (!f) {
        snprintf(err, err_len, "无法打开模型文件");
        return -1;
    }
    char magic[4];
    uint32_t count = 0;
    if (read_exact(f, magic, 4) || memcmp(magic, "DFN3", 4) || read_exact(f, &count, 4) || count == 0 ||
        count > 1024) {
        fclose(f);
        snprintf(err, err_len, "模型文件格式不对");
        return -1;
    }
    out->tensors = calloc(count, sizeof(dfn_tensor));
    if (!out->tensors) {
        fclose(f);
        snprintf(err, err_len, "内存不足");
        return -1;
    }
    for (uint32_t i = 0; i < count; i++) {
        out->count = (int)i + 1;
        if (read_tensor(f, &out->tensors[i])) {
            fclose(f);
            snprintf(err, err_len, "模型文件第 %u 个张量损坏", i);
            dfn_weights_free(out);
            return -1;
        }
    }
    fclose(f);
    return 0;
}

void dfn_weights_free(dfn_weights *w) {
    for (int i = 0; i < w->count; i++) free(w->tensors[i].data);
    free(w->tensors);
    memset(w, 0, sizeof(*w));
}

const float *dfn_weights_get(const dfn_weights *w, const char *name, size_t expected_count) {
    for (int i = 0; i < w->count; i++) {
        if (strcmp(w->tensors[i].name, name) == 0) {
            return w->tensors[i].count == expected_count ? w->tensors[i].data : NULL;
        }
    }
    return NULL;
}
