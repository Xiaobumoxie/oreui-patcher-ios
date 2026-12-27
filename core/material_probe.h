#ifndef OREUI_MATERIAL_PROBE_H
#define OREUI_MATERIAL_PROBE_H

#include <stddef.h>
#include <stdint.h>

/* Result of a light-weight RenderDragon .material.bin inspection.
   The compiled shader bodies themselves are not parsed here; only the
   format header and the platform-name records are read. */
typedef struct {
    uint64_t version;
    int encrypted;
    unsigned metal_count;
    unsigned android_count;   /* ESSL_* / GLSL_* */
    unsigned other_count;     /* Direct3D / Vulkan / Nvn / PSSL */
    char name[128];
} OPMaterialProbeResult;

/* Returns 0 when the header is readable.  Platform counts are best-effort
   and may be zero if the caller only passed a short prefix of the file. */
int op_material_probe(const uint8_t *data, size_t len,
                      OPMaterialProbeResult *out, char *err, size_t errlen);

#endif
