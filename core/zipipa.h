#ifndef OREUI_ZIPIPA_H
#define OREUI_ZIPIPA_H

#include <stdint.h>
#include <stddef.h>
#include <stdio.h>

typedef struct {
    char    *name;
    uint8_t *extra;
    uint16_t extralen;
    char    *comment;
    uint16_t commentlen;
    uint16_t vmade, vneed, flags, method, mtime, mdate;
    uint32_t crc, csize, usize;
    uint32_t intattr, extattr;
    uint64_t lho;
} zip_entry;

typedef struct {
    FILE      *f;
    zip_entry *ents;
    size_t     n;
    uint64_t   size;
} zip_reader;

typedef struct {
    FILE    *f;
    uint64_t pos;
    uint32_t count;
    uint8_t *cd;
    size_t   cd_len, cd_cap;
    int      failed;
    int  (*progress)(void *ctx, uint64_t done, uint64_t total);
    void *progress_ctx;
    int  (*copy_progress)(void *ctx, uint64_t done, uint64_t total);
    void *copy_progress_ctx;
    uint64_t copy_done, copy_total;
    int   level;
    uint8_t *copybuf;
} zip_writer;

typedef int (*zip_progress_fn)(void *ctx, uint64_t done, uint64_t total);

int  zip_open(zip_reader *zr, const char *path, char *err, size_t errlen);
void zip_close(zip_reader *zr);
long zip_find(zip_reader *zr, const char *name);
long zip_find_suffix(zip_reader *zr, const char *suffix);

/* Extract one entry to a file (inflate or copy). */
int  zip_extract(zip_reader *zr, size_t idx, const char *outpath, char *err, size_t errlen);
int  zip_extract_ex(zip_reader *zr, size_t idx, const char *outpath,
                    zip_progress_fn progress, void *progress_ctx,
                    char *err, size_t errlen);

/* Read `len` bytes of the uncompressed entry starting at `off` (for verification). */
int  zip_peek(zip_reader *zr, size_t idx, uint64_t off, void *buf, size_t len,
              char *err, size_t errlen);

int  zw_open(zip_writer *zw, const char *path, char *err, size_t errlen);
int  zw_copy_entry(zip_writer *zw, zip_reader *zr, size_t idx, char *err, size_t errlen);
int  zw_replace_entry(zip_writer *zw, zip_reader *zr, size_t idx, const char *srcpath,
                      char *err, size_t errlen);

/* Append a brand-new entry from a file on disk with the given unix mode. */
int  zw_add_file(zip_writer *zw, const char *zipname, const char *srcpath, unsigned mode,
                 char *err, size_t errlen);
int  zw_finish(zip_writer *zw, char *err, size_t errlen);
void zw_abort(zip_writer *zw);
void zw_set_progress(zip_writer *zw, zip_progress_fn progress, void *ctx);
void zw_set_copy_progress(zip_writer *zw, zip_progress_fn progress, void *ctx,
                          uint64_t done, uint64_t total);
void zw_set_compression(zip_writer *zw, int level);
void zw_reserve_central(zip_writer *zw, size_t capacity);

#endif
