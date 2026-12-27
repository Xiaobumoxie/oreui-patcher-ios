#include "material_probe.h"

#include <stdio.h>
#include <string.h>

#define OP_MATERIAL_MAGIC 0x0A11DA1AULL
#define OP_MATERIAL_ENCRYPTION_NONE 0x4E4F4E45u /* "ENON" */

typedef struct {
    const char *name;
    int kind; /* 0 = Metal, 1 = Android ESSL/GLSL, 2 = other */
} OPPlatformName;

static const OPPlatformName kPlatforms[] = {
    {"Direct3D_SM40", 2},
    {"Direct3D_SM50", 2},
    {"Direct3D_SM60", 2},
    {"Direct3D_SM65", 2},
    {"Direct3D_XB1", 2},
    {"Direct3D_XBX", 2},
    {"GLSL_120", 1},
    {"GLSL_430", 1},
    {"ESSL_100", 1},
    {"ESSL_300", 1},
    {"ESSL_310", 1},
    {"ESSL_320", 1},
    {"Metal", 0},
    {"Vulkan", 2},
    {"Nvn", 2},
    {"PSSL", 2},
};

static void seterr(char *err, size_t cap, const char *msg)
{
    if (err && cap) snprintf(err, cap, "%s", msg);
}

static int read_u32(const uint8_t *p, size_t len, size_t off, uint32_t *v)
{
    if (off > len || len - off < 4) return -1;
    *v = (uint32_t)p[off] | ((uint32_t)p[off + 1] << 8) |
         ((uint32_t)p[off + 2] << 16) | ((uint32_t)p[off + 3] << 24);
    return 0;
}

static int read_u64(const uint8_t *p, size_t len, size_t off, uint64_t *v)
{
    uint32_t lo, hi;
    if (read_u32(p, len, off, &lo) != 0 ||
        read_u32(p, len, off + 4, &hi) != 0) return -1;
    *v = (uint64_t)lo | ((uint64_t)hi << 32);
    return 0;
}

static int read_string(const uint8_t *p, size_t len, size_t *off,
                       const uint8_t **s, uint32_t *slen)
{
    uint32_t n;
    if (read_u32(p, len, *off, &n) != 0) return -1;
    *off += 4;
    if (n > 65536u || *off > len || (size_t)n > len - *off) return -1;
    *s = p + *off;
    *slen = n;
    *off += n;
    return 0;
}

int op_material_probe(const uint8_t *data, size_t len,
                      OPMaterialProbeResult *out, char *err, size_t errlen)
{
    if (!out) {
        seterr(err, errlen, "null result");
        return -1;
    }
    memset(out, 0, sizeof(*out));
    if (!data) {
        seterr(err, errlen, "null data");
        return -1;
    }

    uint64_t magic;
    if (read_u64(data, len, 0, &magic) != 0 || magic != OP_MATERIAL_MAGIC) {
        seterr(err, errlen, "not a RenderDragon material.bin (bad magic)");
        return -1;
    }

    size_t off = 8;
    const uint8_t *def = NULL;
    uint32_t deflen = 0;
    if (read_string(data, len, &off, &def, &deflen) != 0 ||
        deflen != sizeof("RenderDragon.CompiledMaterialDefinition") - 1 ||
        memcmp(def, "RenderDragon.CompiledMaterialDefinition", deflen) != 0) {
        seterr(err, errlen, "not a RenderDragon CompiledMaterialDefinition");
        return -1;
    }

    if (read_u64(data, len, off, &out->version) != 0) {
        seterr(err, errlen, "truncated material version");
        return -1;
    }
    off += 8;

    uint32_t encryption = 0;
    if (read_u32(data, len, off, &encryption) != 0) {
        seterr(err, errlen, "truncated encryption variant");
        return -1;
    }
    out->encrypted = (encryption != OP_MATERIAL_ENCRYPTION_NONE);
    off += 4;

    const uint8_t *name = NULL;
    uint32_t namelen = 0;
    if (read_string(data, len, &off, &name, &namelen) != 0) {
        seterr(err, errlen, "truncated material name");
        return -1;
    }
    size_t copy = namelen < sizeof(out->name) - 1 ? namelen : sizeof(out->name) - 1;
    if (copy) memcpy(out->name, name, copy);
    out->name[copy] = '\0';

    /* The platform-name strings are length-prefixed, followed by a stage
       byte (0..3) and a platform enum.  We deliberately do not validate
       the enum because its numbering changes between material versions. */
    if (len >= 6) {
        for (size_t i = 4; i + 6 <= len; i++) {
            uint32_t n;
            n = (uint32_t)data[i - 4] | ((uint32_t)data[i - 3] << 8) |
                ((uint32_t)data[i - 2] << 16) | ((uint32_t)data[i - 1] << 24);
            if (n < 3 || n > 32 || (size_t)n > len - i - 2) continue;
            for (size_t k = 0; k < sizeof(kPlatforms) / sizeof(kPlatforms[0]); k++) {
                const OPPlatformName *p = &kPlatforms[k];
                if (strlen(p->name) != n) continue;
                if (memcmp(data + i, p->name, n) != 0) continue;
                unsigned stage = data[i + n];
                if (stage > 3) continue;
                if (p->kind == 0) out->metal_count++;
                else if (p->kind == 1) out->android_count++;
                else out->other_count++;
                i += n + 1; /* skip name and stage */
                break;
            }
        }
    }
    return 0;
}
