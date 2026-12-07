#ifndef OREUI_MACHO_H
#define OREUI_MACHO_H

#include <stdint.h>
#include <stddef.h>

#define MO_MAX_SEGS 24
#define MO_MAX_WHY  256

typedef struct {
    char     name[17];
    uint64_t vmaddr, vmsize, fileoff, filesize;
    int32_t  maxprot, initprot;
} mo_seg;

typedef struct {
    void          *map_base;      /* start of the mmap (whole file) */
    size_t         map_len;
    const uint8_t *mm;            /* arm64 slice */
    size_t         len;
    mo_seg         segs[MO_MAX_SEGS];
    int            nsegs;
    uint64_t       image_base;
    uint64_t       text_va, text_off, text_size;
    uint32_t       fs_off, fs_size;
    int            has_fs;
    uint64_t      *starts;
    size_t         nstarts;
} mo_t;

typedef struct {
    uint64_t off, end;
    int      score;
    int      base_score;
    int      patched;
    char     why[MO_MAX_WHY];
    char     method[40];
} mo_cand;

/* Open an (optionally fat) Mach-O and keep it mapped read/write.
   Returns 0 on success, negative on error; err string filled on failure. */
int  mo_open(mo_t *mo, const char *path, int *fd_out, char *err, size_t errlen);
void mo_close(mo_t *mo, int fd);

/* Locate the tech-stack function and patch its first 8 bytes.
   method receives the strategy name on success. */
int  mo_locate_and_patch(mo_t *mo, mo_cand *out, char *err, size_t errlen);

/* Locate only (no write). */
int  mo_locate(mo_t *mo, mo_cand *out, char *err, size_t errlen);

#endif
