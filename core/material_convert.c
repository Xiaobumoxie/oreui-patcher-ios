#include "material_convert.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MP_MAGIC 0x0A11DA1AULL
#define MP_MAX_PLATFORMS 16
#define MP_ENCRYPTION_NONE 0x4E4F4E45u

static const char *const kDef = "RenderDragon.CompiledMaterialDefinition";

static const char *const kP22Old[] = {
    "Direct3D_SM40", "Direct3D_SM50", "Direct3D_SM60", "Direct3D_SM65",
    "Direct3D_XB1", "Direct3D_XBX", "GLSL_120", "GLSL_430", "ESSL_100",
    "ESSL_300", "ESSL_310", "Metal", "Vulkan", "Nvn", "PSSL", "Unknown"
};

static const char *const kP22[] = {
    "Direct3D_SM40", "Direct3D_SM50", "Direct3D_SM60", "Direct3D_SM65",
    "Direct3D_XB1", "Direct3D_XBX", "GLSL_120", "GLSL_430", "ESSL_300",
    "ESSL_310", "Metal", "Vulkan", "Nvn", "PSSL", "Unknown"
};

static const char *const kP25_0[] = {
    "Direct3D_SM40", "Direct3D_SM50", "Direct3D_SM60", "Direct3D_SM65",
    "Direct3D_XB1", "Direct3D_XBX", "GLSL_120", "GLSL_430", "ESSL_310",
    "Metal", "Vulkan", "Nvn", "PSSL", "Unknown"
};

static const char *const kP25_1[] = {
    "Direct3D_SM40", "Direct3D_SM50", "Direct3D_SM60", "Direct3D_SM65",
    "Direct3D_XB1", "Direct3D_XBX", "GLSL_120", "GLSL_430", "ESSL_310",
    "Metal", "Vulkan", "PSSL", "Unknown"
};

static const char *const kP26_2[] = {
    "Direct3D_SM40", "Direct3D_SM50", "Direct3D_SM60", "Direct3D_SM65",
    "Direct3D_XB1", "Direct3D_XBX", "GLSL_120", "GLSL_430", "ESSL_310",
    "ESSL_320", "Metal", "Vulkan", "PSSL", "Unknown"
};

typedef struct {
    const uint8_t *data;
    uint32_t len;
} MPShaderRef;

typedef struct {
    const uint8_t *p;
    size_t len;
    size_t off;
} MPReader;

typedef struct {
    uint8_t *p;
    size_t len;
    size_t cap;
} MPWriter;

typedef struct {
    MPReader r;
    MPWriter *w;
    uint32_t in_version;
    int in_iteration;
    uint32_t out_version;
    int out_iteration;
    const char *const *in_platforms;
    int in_platform_count;
    const char *const *out_platforms;
    int out_platform_count;
    MPShaderRef *out_shaders;
    uint32_t out_shader_count;
    uint32_t out_shader_cap;
    OPMaterialPlatformCounts *counts;
    char *err;
    size_t errlen;
    int failed;
} MPCtx;

static void mp_err(MPCtx *c, const char *fmt, ...)
{
    if (c->failed) return;
    c->failed = 1;
    if (c->err && c->errlen) {
        va_list ap;
        va_start(ap, fmt);
        vsnprintf(c->err, c->errlen, fmt, ap);
        va_end(ap);
    }
}

static int mp_list_count(const char *const *list)
{
    return list == kP22Old ? 16 : list == kP22 ? 15 :
           list == kP25_0 ? 14 : list == kP25_1 ? 13 :
           list == kP26_2 ? 14 : 0;
}

static const char *const *mp_platforms(uint32_t version, int iteration)
{
    if (version == 28) return kP26_2;
    if (version == 26) return iteration >= 2 ? kP26_2 : kP25_1;
    if (version == 25) return iteration >= 1 ? kP25_1 : kP25_0;
    if (version == 23) return kP22;
    if (version == 22) return iteration >= 2 ? kP22 : kP22Old;
    return NULL;
}

static int mp_max_iteration(uint32_t version)
{
    if (version == 22) return 3;
    if (version == 23) return 0;
    if (version == 25) return 1;
    if (version == 26) return 2;
    if (version == 28) return 0;
    return -1;
}

static int mp_take(MPCtx *c, size_t n, const uint8_t **out)
{
    if (c->r.off > c->r.len || n > c->r.len - c->r.off) {
        mp_err(c, "material 数据在偏移 %zu 处被截断", c->r.off);
        return -1;
    }
    *out = c->r.p + c->r.off;
    c->r.off += n;
    return 0;
}

static int mp_u8(MPCtx *c, uint8_t *v)
{
    const uint8_t *p;
    if (mp_take(c, 1, &p) != 0) return -1;
    *v = p[0];
    return 0;
}

static int mp_bool(MPCtx *c, int *v)
{
    uint8_t b;
    if (mp_u8(c, &b) != 0) return -1;
    *v = b != 0;
    return 0;
}

static int mp_u16(MPCtx *c, uint16_t *v)
{
    const uint8_t *p;
    if (mp_take(c, 2, &p) != 0) return -1;
    *v = (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
    return 0;
}

static int mp_u32(MPCtx *c, uint32_t *v)
{
    const uint8_t *p;
    if (mp_take(c, 4, &p) != 0) return -1;
    *v = (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
         ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
    return 0;
}

static int mp_u64(MPCtx *c, uint64_t *v)
{
    uint32_t lo, hi;
    if (mp_u32(c, &lo) != 0 || mp_u32(c, &hi) != 0) return -1;
    *v = (uint64_t)lo | ((uint64_t)hi << 32);
    return 0;
}

static int mp_str(MPCtx *c, const uint8_t **s, uint32_t *n)
{
    uint32_t len;
    if (mp_u32(c, &len) != 0) return -1;
    if ((size_t)len > c->r.len - c->r.off) {
        mp_err(c, "material 字符串长度超过文件（偏移 %zu）", c->r.off);
        return -1;
    }
    *s = c->r.p + c->r.off;
    *n = len;
    c->r.off += len;
    return 0;
}

static int mp_noteq(const uint8_t *s, uint32_t n, const char *lit)
{
    size_t l = strlen(lit);
    return n == l && memcmp(s, lit, l) == 0;
}

static int mp_list_index(const char *const *list, int count,
                         const uint8_t *s, uint32_t n)
{
    for (int i = 0; i < count; i++) {
        if (mp_noteq(s, n, list[i])) return i;
    }
    return -1;
}

static const int kStageCount = 4;
static const char *const kStages[] = { "Vertex", "Fragment", "Compute", "Unknown" };

static int mp_stage_index(const uint8_t *s, uint32_t n)
{
    for (int i = 0; i < kStageCount; i++) {
        if (mp_noteq(s, n, kStages[i])) return i;
    }
    return -1;
}

static void mp_count_platform(MPCtx *c, const uint8_t *s, uint32_t n)
{
    if (!c->counts) return;
    if (mp_noteq(s, n, "Metal")) c->counts->metal++;
    else if (n >= 4 && (memcmp(s, "ESSL", 4) == 0 || memcmp(s, "GLSL", 4) == 0)) {
        c->counts->android++;
    } else {
        c->counts->other++;
    }
}

static const char *mp_map_platform(const char *name,
                                   const char *const *dst, int dst_count)
{
    if (strcmp(name, "ESSL_300") == 0) return "ESSL_310";
    for (int i = 0; i < dst_count; i++) {
        if (strcmp(name, dst[i]) == 0) return dst[i];
    }
    return NULL;
}

static int mp_wreserve(MPCtx *c, size_t n)
{
    MPWriter *w = c->w;
    if (n > (size_t)-1 - w->len) {
        mp_err(c, "out of memory");
        return -1;
    }
    size_t need = w->len + n;
    if (need <= w->cap) return 0;
    size_t cap = w->cap ? w->cap : 4096;
    while (cap < need) {
        if (cap > (size_t)-1 / 2) { cap = need; break; }
        cap *= 2;
    }
    uint8_t *p = (uint8_t *)realloc(w->p, cap);
    if (!p) {
        mp_err(c, "out of memory");
        return -1;
    }
    w->p = p;
    w->cap = cap;
    return 0;
}

static int mp_wraw(MPCtx *c, const void *p, size_t n)
{
    if (!n) return 0;
    if (mp_wreserve(c, n) != 0) return -1;
    memcpy(c->w->p + c->w->len, p, n);
    c->w->len += n;
    return 0;
}

static int mp_wu8(MPCtx *c, uint8_t v)
{
    return mp_wraw(c, &v, 1);
}

static int mp_wbool(MPCtx *c, int v)
{
    uint8_t b = v ? 1 : 0;
    return mp_wraw(c, &b, 1);
}

static int mp_wu16(MPCtx *c, uint16_t v)
{
    uint8_t b[2] = { (uint8_t)(v & 0xFF), (uint8_t)(v >> 8) };
    return mp_wraw(c, b, 2);
}

static int mp_wu32(MPCtx *c, uint32_t v)
{
    uint8_t b[4] = { (uint8_t)(v & 0xFF), (uint8_t)((v >> 8) & 0xFF),
                     (uint8_t)((v >> 16) & 0xFF), (uint8_t)(v >> 24) };
    return mp_wraw(c, b, 4);
}

static int mp_wu64(MPCtx *c, uint64_t v)
{
    if (mp_wu32(c, (uint32_t)v) != 0) return -1;
    return mp_wu32(c, (uint32_t)(v >> 32));
}

static int mp_wstrn(MPCtx *c, const uint8_t *s, uint32_t n)
{
    if (mp_wu32(c, n) != 0) return -1;
    return mp_wraw(c, s, n);
}

static int mp_wpatch_u16(MPCtx *c, size_t pos, uint16_t v)
{
    if (pos + 2 > c->w->len) {
        mp_err(c, "internal writer patch error");
        return -1;
    }
    c->w->p[pos] = (uint8_t)(v & 0xFF);
    c->w->p[pos + 1] = (uint8_t)(v >> 8);
    return 0;
}

static int mp_add_shader_ref(MPCtx *c, const uint8_t *data, uint32_t len)
{
    if (c->out_shader_count == c->out_shader_cap) {
        uint32_t cap = c->out_shader_cap ? c->out_shader_cap * 2 : 16;
        MPShaderRef *refs = (MPShaderRef *)realloc(c->out_shaders,
                                                   (size_t)cap * sizeof(*refs));
        if (!refs) {
            mp_err(c, "out of memory");
            return -1;
        }
        c->out_shaders = refs;
        c->out_shader_cap = cap;
    }
    c->out_shaders[c->out_shader_count].data = data;
    c->out_shaders[c->out_shader_count].len = len;
    c->out_shader_count++;
    return 0;
}

static int mp_copy_str(MPCtx *c)
{
    const uint8_t *s;
    uint32_t n;
    if (mp_str(c, &s, &n) != 0) return -1;
    if (c->w) return mp_wstrn(c, s, n);
    return 0;
}

static int mp_buffer(MPCtx *c)
{
    const uint8_t *s;
    uint32_t n;
    uint16_t slot;
    uint8_t b;
    int flag;

    if (mp_copy_str(c) != 0) return -1;
    if (mp_u16(c, &slot) != 0) return -1;
    if (c->w) { if (mp_wu16(c, slot) != 0) return -1; }
    if (mp_u8(c, &b) != 0) return -1;
    if (c->w) { if (mp_wu8(c, b) != 0) return -1; }
    if (mp_u8(c, &b) != 0) return -1;
    if (c->w) { if (mp_wu8(c, b) != 0) return -1; }
    if (mp_bool(c, &flag) != 0) return -1;
    if (c->w) { if (mp_wbool(c, flag) != 0) return -1; }
    if (mp_u8(c, &b) != 0) return -1;
    if (c->w) { if (mp_wu8(c, b) != 0) return -1; }

    if (mp_str(c, &s, &n) != 0) return -1;
    if (c->w) { if (mp_wstrn(c, s, n) != 0) return -1; }
    if (mp_u32(c, &n) != 0) return -1;
    if (c->w) { if (mp_wu32(c, n) != 0) return -1; }
    if (mp_u8(c, &b) != 0) return -1;
    if (c->w) { if (mp_wu8(c, b) != 0) return -1; }

    uint32_t unknown = 0;
    if (c->in_version > 26 || (c->in_version == 26 && c->in_iteration >= 1)) {
        if (mp_u32(c, &unknown) != 0) return -1;
    }
    if (c->w && (c->out_version > 26 || (c->out_version == 26 && c->out_iteration >= 1))) {
        if (mp_wu32(c, unknown) != 0) return -1;
    }

    int has_sampler = 0;
    uint8_t sampler = 0;
    if (c->in_version > 22 || (c->in_version == 22 && c->in_iteration >= 1)) {
        if (mp_bool(c, &has_sampler) != 0) return -1;
        if (has_sampler && mp_u8(c, &sampler) != 0) return -1;
    }
    if (c->w) {
        if (mp_wbool(c, has_sampler) != 0) return -1;
        if (has_sampler && mp_wu8(c, sampler) != 0) return -1;
    }

    if (mp_bool(c, &flag) != 0) return -1;
    if (c->w) { if (mp_wbool(c, flag) != 0) return -1; }
    if (flag) {
        if (mp_str(c, &s, &n) != 0) return -1;
        if (c->w) { if (mp_wstrn(c, s, n) != 0) return -1; }
    }

    if (mp_bool(c, &flag) != 0) return -1;
    if (c->w) { if (mp_wbool(c, flag) != 0) return -1; }
    if (flag) {
        if (mp_str(c, &s, &n) != 0) return -1;
        if (c->w) { if (mp_wstrn(c, s, n) != 0) return -1; }
    }

    if (mp_bool(c, &flag) != 0) return -1;
    if (c->w) { if (mp_wbool(c, flag) != 0) return -1; }
    if (flag) {
        if (mp_str(c, &s, &n) != 0) return -1;
        if (c->w) { if (mp_wstrn(c, s, n) != 0) return -1; }
        uint32_t size;
        if (mp_u32(c, &size) != 0) return -1;
        if (c->w) { if (mp_wu32(c, size) != 0) return -1; }
    }
    return 0;
}

static int mp_uniform(MPCtx *c)
{
    const uint8_t *s;
    uint32_t n;
    uint16_t type;
    uint32_t count = 0;
    int has_data = 0;
    const uint8_t *data = NULL;
    size_t data_len = 0;

    if (mp_copy_str(c) != 0) return -1;
    if (mp_u16(c, &type) != 0) return -1;
    if (c->w) { if (mp_wu16(c, type) != 0) return -1; }
    if (type >= 2 && type <= 4) {
        if (mp_u32(c, &count) != 0 || mp_bool(c, &has_data) != 0) return -1;
        if (c->w) {
            if (mp_wu32(c, count) != 0 || mp_wbool(c, has_data) != 0) return -1;
        }
        data_len = type == 2 ? 16 : type == 3 ? 36 : 64;
        if (has_data) {
            if (mp_take(c, data_len, &data) != 0) return -1;
            if (c->w) { if (mp_wraw(c, data, data_len) != 0) return -1; }
        }
    } else if (type != 5) {
        mp_err(c, "material uniform 类型 %u 不受支持", (unsigned)type);
        return -1;
    }
    (void)s; (void)n;
    return 0;
}

static int mp_overrides(MPCtx *c)
{
    uint16_t count = 0;
    int present = c->in_version > 22 || (c->in_version == 22 && c->in_iteration >= 3);
    if (present && mp_u16(c, &count) != 0) return -1;
    if (c->w) { if (mp_wu16(c, count) != 0) return -1; }
    for (uint16_t i = 0; i < count; i++) {
        if (mp_copy_str(c) != 0) return -1;
        if (mp_copy_str(c) != 0) return -1;
    }
    return 0;
}

static int mp_shader_input(MPCtx *c)
{
    uint8_t b;
    int flag;
    if (mp_copy_str(c) != 0) return -1;
    if (mp_u8(c, &b) != 0) return -1;
    if (c->w) { if (mp_wu8(c, b) != 0) return -1; }
    if (mp_u8(c, &b) != 0) return -1;
    if (c->w) { if (mp_wu8(c, b) != 0) return -1; }
    if (mp_u8(c, &b) != 0) return -1;
    if (c->w) { if (mp_wu8(c, b) != 0) return -1; }
    if (mp_bool(c, &flag) != 0) return -1;
    if (c->w) { if (mp_wbool(c, flag) != 0) return -1; }
    if (mp_bool(c, &flag) != 0) return -1;
    if (c->w) { if (mp_wbool(c, flag) != 0) return -1; }
    if (flag) {
        if (mp_u8(c, &b) != 0) return -1;
        if (c->w) { if (mp_wu8(c, b) != 0) return -1; }
    }
    if (mp_bool(c, &flag) != 0) return -1;
    if (c->w) { if (mp_wbool(c, flag) != 0) return -1; }
    if (flag) {
        if (mp_u8(c, &b) != 0) return -1;
        if (c->w) { if (mp_wu8(c, b) != 0) return -1; }
    }
    return 0;
}

/* Returns 1 when a shader was kept in the output, 0 when dropped/validated only. */
static int mp_shader(MPCtx *c, int *kept)
{
    const uint8_t *stage_name = NULL, *platform_name = NULL;
    uint32_t stage_len = 0, platform_len = 0;
    uint8_t stage_idx = 0, platform_idx = 0;
    const char *mapped = NULL;
    int write_shader = 0;

    /* v28 shader definitions only store the stage/platform indexes and a
       reference into the global shader table appended after all passes. */
    if (c->in_version >= 28) {
        if (mp_u8(c, &stage_idx) != 0 || mp_u8(c, &platform_idx) != 0) return -1;
        if (stage_idx >= kStageCount) {
            mp_err(c, "material shader stage 索引无效");
            return -1;
        }
        if (platform_idx >= c->in_platform_count) {
            mp_err(c, "material shader 平台索引无效");
            return -1;
        }
        if (c->counts) {
            const char *pname = c->in_platforms[platform_idx];
            mp_count_platform(c, (const uint8_t *)pname, (uint32_t)strlen(pname));
        }
        uint16_t input_count;
        if (mp_u16(c, &input_count) != 0) return -1;
        for (uint16_t i = 0; i < input_count; i++) {
            if (mp_shader_input(c) != 0) return -1;
        }
        uint64_t hash;
        if (mp_u64(c, &hash) != 0) return -1;
        uint32_t shader_index;
        if (mp_u32(c, &shader_index) != 0) return -1;
        if (c->w) {
            mp_err(c, "v28 只支持原样复制，不支持在转换路径中重写");
            return -1;
        }
        (void)hash; (void)shader_index;
        return 0;
    }

    if (mp_str(c, &stage_name, &stage_len) != 0) return -1;
    if (mp_str(c, &platform_name, &platform_len) != 0) return -1;
    if (mp_u8(c, &stage_idx) != 0 || mp_u8(c, &platform_idx) != 0) return -1;

    int si = mp_stage_index(stage_name, stage_len);
    if (si < 0 || si != stage_idx) {
        mp_err(c, "material shader stage 名称/索引不匹配");
        return -1;
    }
    int pi = mp_list_index(c->in_platforms, c->in_platform_count,
                           platform_name, platform_len);
    if (pi < 0 || pi != platform_idx) {
        mp_err(c, "material shader 平台名称/索引不匹配");
        return -1;
    }
    if (c->counts) mp_count_platform(c, platform_name, platform_len);
    mapped = mp_map_platform(c->in_platforms[pi], c->out_platforms, c->out_platform_count);
    write_shader = (c->w != NULL && mapped != NULL);
    int out_idx = -1;
    if (write_shader) {
        for (int i = 0; i < c->out_platform_count; i++) {
            if (strcmp(c->out_platforms[i], mapped) == 0) { out_idx = i; break; }
        }
        if (out_idx < 0) write_shader = 0;
    }
    if (write_shader) {
        if (c->out_version >= 28) {
            if (mp_wu8(c, stage_idx) != 0 || mp_wu8(c, (uint8_t)out_idx) != 0) return -1;
        } else {
            if (mp_wstrn(c, stage_name, stage_len) != 0) return -1;
            if (mp_wstrn(c, (const uint8_t *)mapped, (uint32_t)strlen(mapped)) != 0) return -1;
            if (mp_wu8(c, stage_idx) != 0 || mp_wu8(c, (uint8_t)out_idx) != 0) return -1;
        }
    }

    uint16_t input_count;
    if (mp_u16(c, &input_count) != 0) return -1;
    if (write_shader && mp_wu16(c, input_count) != 0) return -1;
    for (uint16_t i = 0; i < input_count; i++) {
        if (write_shader) {
            if (mp_shader_input(c) != 0) return -1;
        } else {
            /* Parse-only path. */
            uint8_t b; int flag;
            const uint8_t *s; uint32_t n;
            if (mp_str(c, &s, &n) != 0) return -1;
            if (mp_u8(c, &b) != 0) return -1;
            if (mp_u8(c, &b) != 0) return -1;
            if (mp_u8(c, &b) != 0) return -1;
            if (mp_bool(c, &flag) != 0) return -1;
            if (mp_bool(c, &flag) != 0) return -1;
            if (flag && mp_u8(c, &b) != 0) return -1;
            if (mp_bool(c, &flag) != 0) return -1;
            if (flag && mp_u8(c, &b) != 0) return -1;
        }
    }

    uint64_t hash;
    if (mp_u64(c, &hash) != 0) return -1;
    if (write_shader && mp_wu64(c, hash) != 0) return -1;

    uint32_t blob_len;
    const uint8_t *blob;
    if (mp_u32(c, &blob_len) != 0) return -1;
    if (mp_take(c, blob_len, &blob) != 0) return -1;
    if (write_shader) {
        if (c->out_version >= 28) {
            if (mp_add_shader_ref(c, blob, blob_len) != 0) return -1;
            if (mp_wu32(c, c->out_shader_count - 1) != 0) return -1;
        } else {
            if (mp_wu32(c, blob_len) != 0) return -1;
            if (mp_wraw(c, blob, blob_len) != 0) return -1;
        }
    }
    if (kept && write_shader) (*kept)++;
    return 0;
}

static int mp_variant(MPCtx *c)
{
    int is_supported = 0;
    uint16_t flag_count = 0, shader_count = 0;
    if (mp_bool(c, &is_supported) != 0) return -1;
    if (mp_u16(c, &flag_count) != 0 || mp_u16(c, &shader_count) != 0) return -1;
    size_t count_pos = 0;
    if (c->w) {
        if (mp_wbool(c, is_supported) != 0 || mp_wu16(c, flag_count) != 0) return -1;
        count_pos = c->w->len;
        if (mp_wu16(c, 0) != 0) return -1;
    }
    for (uint16_t i = 0; i < flag_count; i++) {
        if (mp_copy_str(c) != 0) return -1;
        if (mp_copy_str(c) != 0) return -1;
    }
    int kept = 0;
    for (uint16_t i = 0; i < shader_count; i++) {
        if (mp_shader(c, &kept) != 0) return -1;
    }
    if (c->w && mp_wpatch_u16(c, count_pos, (uint16_t)kept) != 0) return -1;
    return 0;
}

static int mp_pass(MPCtx *c)
{
    const uint8_t *bits;
    uint32_t bits_len;
    uint16_t count;
    int flag;

    if (mp_copy_str(c) != 0) return -1;
    if (mp_str(c, &bits, &bits_len) != 0) return -1;
    if (bits_len != (uint32_t)c->in_platform_count) {
        mp_err(c, "material 平台位图长度 %u 与格式版本 %u.%d 不匹配",
               (unsigned)bits_len, c->in_version, c->in_iteration);
        return -1;
    }
    char out_bits[MP_MAX_PLATFORMS + 1];
    for (int i = 0; i < c->out_platform_count; i++) out_bits[i] = '0';
    out_bits[c->out_platform_count] = '\0';
    for (uint32_t i = 0; i < bits_len; i++) {
        if (bits[i] != '0' && bits[i] != '1') {
            mp_err(c, "material 平台位图包含非法字符");
            return -1;
        }
        if (bits[i] != '1') continue;
        const char *mapped = mp_map_platform(c->in_platforms[i],
                                             c->out_platforms, c->out_platform_count);
        if (!mapped) continue;
        for (int j = 0; j < c->out_platform_count; j++) {
            if (strcmp(c->out_platforms[j], mapped) == 0) {
                out_bits[j] = '1';
                break;
            }
        }
    }
    if (c->w) {
        if (mp_wstrn(c, (const uint8_t *)out_bits,
                     (uint32_t)c->out_platform_count) != 0) return -1;
    }

    if (mp_copy_str(c) != 0) return -1;

    if (mp_bool(c, &flag) != 0) return -1;
    if (c->w) { if (mp_wbool(c, flag) != 0) return -1; }
    if (flag) {
        if (mp_u16(c, &count) != 0) return -1;
        if (c->w) { if (mp_wu16(c, count) != 0) return -1; }
    }

    if (mp_u16(c, &count) != 0) return -1;
    if (c->w) { if (mp_wu16(c, count) != 0) return -1; }
    for (uint16_t i = 0; i < count; i++) {
        const uint8_t *key;
        uint32_t key_len;
        if (mp_str(c, &key, &key_len) != 0) return -1;
        if (c->w) { if (mp_wstrn(c, key, key_len) != 0) return -1; }

        uint16_t value_count;
        if (c->in_version >= 26) {
            if (mp_u16(c, &value_count) != 0) return -1;
        } else {
            value_count = 1;
        }
        if (c->w) { if (mp_wu16(c, value_count) != 0) return -1; }
        for (uint16_t j = 0; j < value_count; j++) {
            if (mp_copy_str(c) != 0) return -1;
        }
    }

    uint32_t output_sig = 0;
    if (c->in_version >= 23) {
        if (mp_u32(c, &output_sig) != 0) return -1;
    }
    if (c->w) { if (mp_wu32(c, output_sig) != 0) return -1; }

    if (mp_u16(c, &count) != 0) return -1;
    if (c->w) { if (mp_wu16(c, count) != 0) return -1; }
    for (uint16_t i = 0; i < count; i++) {
        if (mp_variant(c) != 0) return -1;
    }
    return 0;
}

static int mp_parse_layout(const uint8_t *data, size_t len,
                           uint32_t version, int iteration,
                           MPWriter *out, uint32_t out_version, int out_iteration,
                           OPMaterialPlatformCounts *countsOut,
                           char *err, size_t errlen)
{
    MPCtx c;
    OPMaterialPlatformCounts counts;
    memset(&counts, 0, sizeof(counts));
    memset(&c, 0, sizeof(c));
    c.r.p = data;
    c.r.len = len;
    c.w = out;
    c.in_version = version;
    c.in_iteration = iteration;
    c.out_version = out_version;
    c.out_iteration = out_iteration;
    c.in_platforms = mp_platforms(version, iteration);
    c.in_platform_count = mp_list_count(c.in_platforms);
    c.out_platforms = mp_platforms(out_version, out_iteration);
    c.out_platform_count = mp_list_count(c.out_platforms);
    c.counts = countsOut ? &counts : NULL;
    c.err = err;
    c.errlen = errlen;
    if (!c.in_platforms || !c.out_platforms) {
        mp_err(&c, "不支持该 material 格式版本");
        goto fail;
    }

    uint64_t magic, stored_version;
    const uint8_t *def;
    uint32_t def_len;
    uint32_t encryption;
    if (mp_u64(&c, &magic) != 0) goto fail;
    if (magic != MP_MAGIC) {
        mp_err(&c, "不是 RenderDragon material（magic 不匹配）");
        goto fail;
    }
    if (mp_str(&c, &def, &def_len) != 0) goto fail;
    if (!mp_noteq(def, def_len, kDef)) {
        mp_err(&c, "不是 RenderDragon CompiledMaterialDefinition");
        goto fail;
    }
    if (mp_u64(&c, &stored_version) != 0) goto fail;
    if (stored_version != version) {
        mp_err(&c, "material 版本字段不一致");
        goto fail;
    }
    if (mp_u32(&c, &encryption) != 0) goto fail;
    if (encryption != MP_ENCRYPTION_NONE) {
        mp_err(&c, "material 已加密，无法解析或转换");
        goto fail;
    }
    if (!out && (version > 28 || mp_max_iteration(version) < 0)) {
        mp_err(&c, "不支持该 material 版本（%u）", (unsigned)version);
        goto fail;
    }

    if (c.w) {
        if (mp_wu64(&c, MP_MAGIC) != 0 ||
            mp_wstrn(&c, (const uint8_t *)kDef, (uint32_t)strlen(kDef)) != 0 ||
            mp_wu64(&c, c.out_version) != 0 ||
            mp_wu32(&c, MP_ENCRYPTION_NONE) != 0) goto fail;
    }

    if (mp_copy_str(&c) != 0) goto fail;

    int has_parent;
    if (mp_bool(&c, &has_parent) != 0) goto fail;
    if (c.w) { if (mp_wbool(&c, has_parent) != 0) goto fail; }
    if (has_parent) {
        if (mp_copy_str(&c) != 0) goto fail;
    }

    uint8_t buffer_count;
    if (mp_u8(&c, &buffer_count) != 0) goto fail;
    if (c.w) { if (mp_wu8(&c, buffer_count) != 0) goto fail; }
    for (uint8_t i = 0; i < buffer_count; i++) {
        if (mp_buffer(&c) != 0) goto fail;
    }

    uint16_t uniform_count;
    if (mp_u16(&c, &uniform_count) != 0) goto fail;
    if (c.w) { if (mp_wu16(&c, uniform_count) != 0) goto fail; }
    for (uint16_t i = 0; i < uniform_count; i++) {
        if (mp_uniform(&c) != 0) goto fail;
    }

    if (mp_overrides(&c) != 0) goto fail;

    uint16_t pass_count;
    if (mp_u16(&c, &pass_count) != 0) goto fail;
    if (c.w) { if (mp_wu16(&c, pass_count) != 0) goto fail; }
    for (uint16_t i = 0; i < pass_count; i++) {
        if (mp_pass(&c) != 0) goto fail;
    }

    if (c.in_version >= 28) {
        uint32_t shader_count;
        if (mp_u32(&c, &shader_count) != 0) goto fail;
        for (uint32_t i = 0; i < shader_count; i++) {
            uint32_t n;
            const uint8_t *blob;
            if (mp_u32(&c, &n) != 0) goto fail;
            if (mp_take(&c, n, &blob) != 0) goto fail;
        }
    }

    if (c.w && c.out_version >= 28) {
        if (mp_wu32(&c, c.out_shader_count) != 0) goto fail;
        for (uint32_t i = 0; i < c.out_shader_count; i++) {
            if (mp_wu32(&c, c.out_shaders[i].len) != 0) goto fail;
            if (mp_wraw(&c, c.out_shaders[i].data, c.out_shaders[i].len) != 0) goto fail;
        }
    }

    uint64_t end_magic;
    if (mp_u64(&c, &end_magic) != 0) goto fail;
    if (end_magic != MP_MAGIC) {
        mp_err(&c, "material 结尾 magic 不匹配");
        goto fail;
    }
    if (c.r.off != c.r.len) {
        mp_err(&c, "material 末尾还有 %zu 字节无法识别", c.r.len - c.r.off);
        goto fail;
    }
    if (c.w) { if (mp_wu64(&c, MP_MAGIC) != 0) goto fail; }
    if (countsOut) *countsOut = counts;
    free(c.out_shaders);
    return 0;

fail:
    free(c.out_shaders);
    return -1;
}

static int mp_peek_header(const uint8_t *data, size_t len,
                          uint32_t *version, char *err, size_t errlen)
{
    if (len < 8 + 4 + 39 + 8 + 4) {
        if (err && errlen) snprintf(err, errlen, "material 文件过短");
        return -1;
    }
    uint64_t magic = 0;
    for (int i = 0; i < 8; i++) magic |= (uint64_t)data[i] << (8 * i);
    if (magic != MP_MAGIC) {
        if (err && errlen) snprintf(err, errlen, "不是 RenderDragon material（magic 不匹配）");
        return -1;
    }
    size_t off = 8;
    uint32_t def_len = (uint32_t)data[off] | ((uint32_t)data[off + 1] << 8) |
                       ((uint32_t)data[off + 2] << 16) | ((uint32_t)data[off + 3] << 24);
    off += 4;
    if (def_len != strlen(kDef) || off + def_len + 8 > len ||
        memcmp(data + off, kDef, def_len) != 0) {
        if (err && errlen) snprintf(err, errlen, "不是 RenderDragon CompiledMaterialDefinition");
        return -1;
    }
    off += def_len;
    uint64_t v = 0;
    for (int i = 0; i < 8; i++) v |= (uint64_t)data[off + i] << (8 * i);
    if (v < 22 || v > 28 || mp_max_iteration((uint32_t)v) < 0) {
        if (err && errlen) snprintf(err, errlen, "不支持的 material 版本 %llu",
                                    (unsigned long long)v);
        return -1;
    }
    *version = (uint32_t)v;
    return 0;
}

int op_material_detect_format(const uint8_t *data, size_t len,
                              OPMaterialFormatInfo *out,
                              char *err, size_t errlen)
{
    if (!data || !out) {
        if (err && errlen) snprintf(err, errlen, "material 参数无效");
        return -1;
    }
    uint32_t version = 0;
    if (mp_peek_header(data, len, &version, err, errlen) != 0) return -1;
    int max_it = mp_max_iteration(version);
    char last_err[256] = {0};
    for (int it = max_it; it >= 0; it--) {
        char e[256] = {0};
        if (mp_parse_layout(data, len, version, it, NULL, version, it, NULL,
                            e, sizeof(e)) == 0) {
            out->version = version;
            out->iteration = it;
            return 0;
        }
        snprintf(last_err, sizeof(last_err), "%s", e[0] ? e : "未知格式错误");
    }
    if (err && errlen) snprintf(err, errlen, "material 格式识别失败：%s", last_err);
    return -1;
}

int op_material_platform_counts(const uint8_t *data, size_t len,
                                OPMaterialPlatformCounts *out,
                                char *err, size_t errlen)
{
    if (!data || !out) {
        if (err && errlen) snprintf(err, errlen, "material 参数无效");
        return -1;
    }
    OPMaterialFormatInfo info;
    if (op_material_detect_format(data, len, &info, err, errlen) != 0) return -1;
    return mp_parse_layout(data, len, info.version, info.iteration,
                           NULL, info.version, info.iteration, out,
                           err, errlen);
}

int op_material_convert_to(const uint8_t *data, size_t len,
                           uint32_t target_version, int target_iteration,
                           uint8_t **out, size_t *outlen,
                           char *err, size_t errlen)
{
    if (!data || !out || !outlen) {
        if (err && errlen) snprintf(err, errlen, "material 参数无效");
        return -1;
    }
    *out = NULL;
    *outlen = 0;
    if (target_version != 26 && target_version != 28) {
        if (err && errlen) snprintf(err, errlen,
            "当前只支持转换为 material v26 或 v28（目标 v%u）", (unsigned)target_version);
        return -1;
    }
    int target_max = mp_max_iteration(target_version);
    if (target_iteration < 0 || target_iteration > target_max) {
        if (err && errlen) snprintf(err, errlen,
            "material v%u 格式迭代 %d 无效（0-%d）",
            (unsigned)target_version, target_iteration, target_max);
        return -1;
    }

    OPMaterialFormatInfo info;
    if (op_material_detect_format(data, len, &info, err, errlen) != 0) return -1;
    if (info.version >= 28 && target_version < 28) {
        if (err && errlen) snprintf(err, errlen,
            "暂不支持将 material v%u 转换到 v%u", (unsigned)info.version,
            (unsigned)target_version);
        return -1;
    }

    if (info.version == target_version && info.iteration == target_iteration) {
        uint8_t *copy = (uint8_t *)malloc(len ? len : 1);
        if (!copy) {
            if (err && errlen) snprintf(err, errlen, "out of memory");
            return -1;
        }
        if (len) memcpy(copy, data, len);
        *out = copy;
        *outlen = len;
        return 0;
    }

    MPWriter w;
    memset(&w, 0, sizeof(w));
    char local_err[256] = {0};
    if (mp_parse_layout(data, len, info.version, info.iteration,
                        &w, target_version, target_iteration, NULL,
                        local_err, sizeof(local_err)) != 0) {
        free(w.p);
        if (err && errlen) snprintf(err, errlen, "%s", local_err[0] ? local_err : "转换失败");
        return -1;
    }
    *out = w.p;
    *outlen = w.len;
    return 0;
}

void op_material_free(void *p)
{
    free(p);
}
