// Minimal LC_LOAD_DYLIB injector (port of OreUI_Patcher injector.py).
// Writes the new load commands into the free space between the existing
// load commands and the first section's file offset — no segment shifting.

#include "inject.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define MH_MAGIC_64        0xFEEDFACFu
#define LC_SEGMENT_64      0x19u
#define LC_LOAD_DYLIB      0x0Cu
#define LC_LOAD_WEAK_DYLIB 0x18u

static void seterr(char *err, size_t cap, const char *msg)
{
    if (err && cap) snprintf(err, cap, "%s", msg);
}

static inline uint32_t r32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline void w32(uint8_t *p, uint32_t v)
{
    p[0] = v & 0xFF; p[1] = (v >> 8) & 0xFF; p[2] = (v >> 16) & 0xFF; p[3] = (v >> 24) & 0xFF;
}

/* Build one LC_LOAD_DYLIB, 8-byte aligned, returns bytes written into out. */
static uint32_t make_dylib_cmd(const char *name, uint8_t *out, uint32_t cap)
{
    size_t nb = strlen(name) + 1;
    uint32_t size = 24 + (uint32_t)nb;
    size = (size + 7u) & ~7u;
    if (size > cap) return 0;
    memset(out, 0, size);
    w32(out, LC_LOAD_DYLIB);
    w32(out + 4, size);
    w32(out + 8, 24);        /* name offset */
    w32(out + 12, 2);        /* timestamp */
    w32(out + 16, 0x10000);  /* current version 1.0.0 */
    w32(out + 20, 0x10000);  /* compat version 1.0.0 */
    memcpy(out + 24, name, nb);
    return size;
}

typedef struct {
    uint32_t ncmds;
    uint32_t sizeofcmds;
    uint64_t first_data;
    int      has_first_data;
    uint32_t ncrypto;        /* LC_ENCRYPTION_INFO_64 count (sanity) */
    /* existing LC_LOAD_DYLIB names, so we never add a duplicate */
    const char *dylibs[64];
    int      ndylibs;
} hdr_info;

static int scan_header(const uint8_t *mm, size_t len, hdr_info *hi, char *err, size_t errlen)
{
    if (len < 32) { seterr(err, errlen, "file too small"); return -1; }
    if (r32(mm) != MH_MAGIC_64) { seterr(err, errlen, "not a 64-bit little-endian Mach-O"); return -1; }

    hi->ncmds = r32(mm + 16);
    hi->sizeofcmds = r32(mm + 20);
    hi->has_first_data = 0;
    hi->first_data = 0;
    hi->ncrypto = 0;
    hi->ndylibs = 0;

    uint64_t end_cmds = (uint64_t)hi->sizeofcmds + 32;
    if (end_cmds > len) { seterr(err, errlen, "load commands out of range"); return -1; }

    uint64_t off = 32;
    for (uint32_t i = 0; i < hi->ncmds && off + 8 <= end_cmds; i++) {
        uint32_t cmd = r32(mm + off);
        uint32_t cmdsize = r32(mm + off + 4);
        if (cmdsize < 8 || off + cmdsize > end_cmds) break;

        if (cmd == LC_SEGMENT_64 && cmdsize >= 72) {
            uint32_t nsects = r32(mm + off + 64);
            uint64_t sec = off + 72;
            for (uint32_t k = 0; k < nsects && sec + 80 <= off + cmdsize; k++, sec += 80) {
                uint32_t foff = r32(mm + sec + 48);
                if (foff && (!hi->has_first_data || foff < hi->first_data)) {
                    hi->first_data = foff;
                    hi->has_first_data = 1;
                }
            }
        } else if (cmd == 0x21u) {          /* LC_ENCRYPTION_INFO_64 */
            hi->ncrypto++;
        } else if (cmd == LC_LOAD_DYLIB && cmdsize >= 24) {
            uint32_t nameoff = r32(mm + off + 8);
            if (nameoff < cmdsize && off + nameoff < off + cmdsize) {
                const char *nm = (const char *)(mm + off + nameoff);
                size_t maxlen = cmdsize - nameoff;
                if (memchr(nm, 0, maxlen) && hi->ndylibs < 64) {
                    hi->dylibs[hi->ndylibs++] = nm;
                }
            }
        }
        off += cmdsize;
    }
    if (!hi->has_first_data) { seterr(err, errlen, "cannot locate section data"); return -1; }
    return 0;
}

long inject_free_header_space(const char *path, char *err, size_t errlen)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0) { seterr(err, errlen, strerror(errno)); return -1; }
    struct stat st;
    if (fstat(fd, &st) != 0) { close(fd); seterr(err, errlen, "stat failed"); return -1; }
    size_t len = (size_t)st.st_size;
    void *map = mmap(NULL, len, PROT_READ, MAP_PRIVATE, fd, 0);
    if (map == MAP_FAILED) { close(fd); seterr(err, errlen, "mmap failed"); return -1; }
    hdr_info hi;
    int rc = scan_header(map, len, &hi, err, errlen);
    long free_space = rc == 0 ? (long)(hi.first_data - (hi.sizeofcmds + 32)) : -1;
    munmap(map, len);
    close(fd);
    return free_space;
}

int inject_add_dylibs(const char *path, const char *const *names, int count,
                      char *err, size_t errlen)
{
    if (count <= 0) return 0;

    int fd = open(path, O_RDWR);
    if (fd < 0) { seterr(err, errlen, strerror(errno)); return -1; }
    struct stat st;
    if (fstat(fd, &st) != 0) { close(fd); seterr(err, errlen, "stat failed"); return -1; }
    size_t len = (size_t)st.st_size;
    void *map = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) { close(fd); seterr(err, errlen, "mmap failed"); return -1; }
    uint8_t *mm = map;

    hdr_info hi;
    if (scan_header(mm, len, &hi, err, errlen) != 0) {
        munmap(map, len); close(fd);
        return -1;
    }

    uint8_t *payload = calloc(1, (size_t)count * 320 + 64);
    if (!payload) { munmap(map, len); close(fd); seterr(err, errlen, "out of memory"); return -1; }

    uint32_t used = 0;
    int added = 0;
    for (int i = 0; i < count; i++) {
        int dup = 0;
        for (int j = 0; j < hi.ndylibs; j++) {
            if (strcmp(hi.dylibs[j], names[i]) == 0) { dup = 1; break; }
        }
        if (dup) continue;          /* 已经注入过，不再重复添加 */

        uint32_t n = make_dylib_cmd(names[i], payload + used, 320);
        if (n == 0) { free(payload); munmap(map, len); close(fd); seterr(err, errlen, "dylib name too long"); return -1; }
        used += n;
        added++;
    }

    if (added == 0) {
        free(payload);
        munmap(map, len);
        close(fd);
        return 0;                   /* 全部已存在 */
    }

    long free_space = (long)(hi.first_data - (hi.sizeofcmds + 32));
    if (free_space < (long)used) {
        char msg[160];
        snprintf(msg, sizeof(msg), "load commands 只剩 %ld 字节，放不下 %u 字节（头部空间异常）",
                 free_space, used);
        free(payload);
        munmap(map, len);
        close(fd);
        seterr(err, errlen, msg);
        return -1;
    }

    memcpy(mm + 32 + hi.sizeofcmds, payload, used);
    w32(mm + 16, hi.ncmds + (uint32_t)added);
    w32(mm + 20, hi.sizeofcmds + used);

    free(payload);
    msync(map, len, MS_SYNC);
    munmap(map, len);
    close(fd);
    return 0;
}
