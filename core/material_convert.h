#ifndef OREUI_MATERIAL_CONVERT_H
#define OREUI_MATERIAL_CONVERT_H

#include <stddef.h>
#include <stdint.h>

/* Full-format inspection of a RenderDragon .material.bin.
   Unlike material_probe.c (header + platform-name scan), this walks the
   complete material and reports the format sub-version (iteration). */
typedef struct {
    uint32_t version;
    int iteration;
} OPMaterialFormatInfo;

/* Returns 0 when the material has a supported layout.  Supported input
   formats are 22 (iterations 0-3), 23, 25 (0-1), 26 (0-2) and 28 (0). */
int op_material_detect_format(const uint8_t *data, size_t len,
                              OPMaterialFormatInfo *out,
                              char *err, size_t errlen);

/* Convert a complete material to target_version/target_iteration.
   Shader bytes are preserved; format-only fields (platform maps, flag
   domains, buffer fields, and the v28 global shader table) are rewritten.
   Target version 26 (any iteration) and 28.0 are supported.  Converting
   v28 back to an older target is not supported.
   On success the caller owns *out and releases it with op_material_free(). */
int op_material_convert_to(const uint8_t *data, size_t len,
                           uint32_t target_version, int target_iteration,
                           uint8_t **out, size_t *outlen,
                           char *err, size_t errlen);

/* Full-parse platform counts.  Used for v28 materials because their shader
   definitions store platform indexes instead of platform-name strings. */
typedef struct {
    unsigned metal;
    unsigned android;
    unsigned other;
} OPMaterialPlatformCounts;

int op_material_platform_counts(const uint8_t *data, size_t len,
                                OPMaterialPlatformCounts *out,
                                char *err, size_t errlen);

void op_material_free(void *p);

#endif
