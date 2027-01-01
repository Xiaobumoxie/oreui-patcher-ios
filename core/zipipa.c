// Streaming zip reader/writer (enough of ZIP to rewrite an IPA without unpacking it).

#include "zipipa.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

#define SIG_LOCAL    0x04034b50u
#define SIG_CENTRAL  0x02014b50u
#define SIG_EOCD     0x06054b50u
#define SIG_EOCD64   0x06064b50u
#define SIG_LOC64    0x07064b50u

#define IOBUF (1u << 20)

static void seterr(char *err, size_t cap, const char *msg)
{
    if (err && cap) snprintf(err, cap, "%s", msg);
}

static uint16_t r16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static uint32_t r32(const uint8_t *p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }
static uint64_t r64(const uint8_t *p) { return (uint64_t)r32(p) | ((uint64_t)r32(p + 4) << 32); }

static void w16(uint8_t *p, uint16_t v) { p[0] = v & 0xFF; p[1] = v >> 8; }
static void w32(uint8_t *p, uint32_t v) { p[0] = v & 0xFF; p[1] = (v >> 8) & 0xFF; p[2] = (v >> 16) & 0xFF; p[3] = v >> 24; }

static int read_at(FILE *f, uint64_t off, void *buf, size_t len)
{
    if (fseeko(f, (off_t)off, SEEK_SET) != 0) return -1;
    return fread(buf, 1, len, f) == len ? 0 : -1;
}

/* ---------------- reader ---------------- */

static int parse_extra_zip64(const uint8_t *extra, uint16_t extralen,
                             uint64_t *usize, uint64_t *csize, uint64_t *lho)
{
    uint16_t i = 0;
    while (i + 4 <= extralen) {
        uint16_t id = r16(extra + i);
        uint16_t len = r16(extra + i + 2);
        if (i + 4 + len > extralen) break;
        if (id == 0x0001) {
            const uint8_t *p = extra + i + 4;
            uint16_t remain = len;
            if (*usize == 0xFFFFFFFFULL && remain >= 8) { *usize = r64(p); p += 8; remain -= 8; }
            if (*csize == 0xFFFFFFFFULL && remain >= 8) { *csize = r64(p); p += 8; remain -= 8; }
            if (*lho   == 0xFFFFFFFFULL && remain >= 8) { *lho   = r64(p); p += 8; remain -= 8; }
            return 0;
        }
        i = (uint16_t)(i + 4 + len);
    }
    return -1;
}

int zip_open(zip_reader *zr, const char *path, char *err, size_t errlen)
{
    memset(zr, 0, sizeof(*zr));
    FILE *f = fopen(path, "rb");
    if (!f) { seterr(err, errlen, "cannot open ipa"); return -1; }

    struct stat st;
    if (fstat(fileno(f), &st) != 0) { fclose(f); seterr(err, errlen, "stat failed"); return -1; }
    uint64_t size = (uint64_t)st.st_size;
    zr->f = f;
    zr->size = size;

    if (size < 22) { fclose(f); seterr(err, errlen, "file too small to be a zip"); return -1; }

    uint64_t tail_len = size < (22 + 65535 + 64) ? size : (22 + 65535 + 64);
    uint8_t *tail = malloc((size_t)tail_len);
    if (!tail) { fclose(f); seterr(err, errlen, "out of memory"); return -1; }
    if (read_at(f, size - tail_len, tail, (size_t)tail_len) != 0) {
        free(tail); fclose(f); seterr(err, errlen, "read failed"); return -1;
    }

    long eocd = -1;
    for (long i = (long)tail_len - 22; i >= 0; i--) {
        if (r32(tail + i) == SIG_EOCD) { eocd = i; break; }
    }
    if (eocd < 0) { free(tail); fclose(f); seterr(err, errlen, "no EOCD: not a zip"); return -1; }

    uint64_t eocd_abs = size - tail_len + (uint64_t)eocd;
    uint64_t n_total = r16(tail + eocd + 10);
    uint64_t cd_size = r32(tail + eocd + 12);
    uint64_t cd_off  = r32(tail + eocd + 16);

    if (n_total == 0xFFFF || cd_size == 0xFFFFFFFFULL || cd_off == 0xFFFFFFFFULL) {
        uint8_t loc[20];
        if (eocd_abs >= 20 && read_at(f, eocd_abs - 20, loc, 20) == 0 && r32(loc) == SIG_LOC64) {
            uint64_t z64 = r64(loc + 8);
            uint8_t rec[56];
            if (read_at(f, z64, rec, 56) == 0 && r32(rec) == SIG_EOCD64) {
                n_total = r64(rec + 32);
                cd_size = r64(rec + 40);
                cd_off  = r64(rec + 48);
            }
        }
    }
    free(tail);

    if (cd_off + cd_size > size) { fclose(f); seterr(err, errlen, "central directory out of range"); return -1; }

    uint8_t *cd = malloc((size_t)cd_size);
    if (!cd) { fclose(f); seterr(err, errlen, "out of memory"); return -1; }
    if (read_at(f, cd_off, cd, (size_t)cd_size) != 0) {
        free(cd); fclose(f); seterr(err, errlen, "cannot read central directory"); return -1;
    }

    zr->ents = calloc((size_t)n_total ? (size_t)n_total : 1, sizeof(zip_entry));
    if (!zr->ents) { free(cd); fclose(f); seterr(err, errlen, "out of memory"); return -1; }

    size_t pos = 0;
    for (uint64_t i = 0; i < n_total; i++) {
        if (pos + 46 > cd_size || r32(cd + pos) != SIG_CENTRAL) break;
        const uint8_t *p = cd + pos;
        zip_entry *e = &zr->ents[zr->n++];
        e->vmade  = r16(p + 4);
        e->vneed  = r16(p + 6);
        e->flags  = r16(p + 8);
        e->method = r16(p + 10);
        e->mtime  = r16(p + 12);
        e->mdate  = r16(p + 14);
        e->crc    = r32(p + 16);
        e->csize  = r32(p + 20);
        e->usize  = r32(p + 24);
        uint16_t nlen = r16(p + 28), elen = r16(p + 30), clen = r16(p + 32);
        e->intattr = r16(p + 36);
        e->extattr = r32(p + 38);
        e->lho     = r32(p + 42);

        if (pos + 46 + (size_t)nlen + elen + clen > cd_size) { zr->n--; break; }

        e->name = malloc(nlen + 1);
        if (!e->name) { free(cd); fclose(f); seterr(err, errlen, "out of memory"); return -1; }
        memcpy(e->name, p + 46, nlen);
        e->name[nlen] = 0;

        if (elen) {
            e->extra = malloc(elen);
            if (e->extra) { memcpy(e->extra, p + 46 + nlen, elen); e->extralen = elen; }
        }
        if (clen) {
            e->comment = malloc(clen + 1);
            if (e->comment) { memcpy(e->comment, p + 46 + nlen + elen, clen); e->comment[clen] = 0; e->commentlen = clen; }
        }

        uint64_t us = e->usize, cs = e->csize, lo = e->lho;
        if (us == 0xFFFFFFFFULL || cs == 0xFFFFFFFFULL || lo == 0xFFFFFFFFULL) {
            if (e->extra) parse_extra_zip64(e->extra, e->extralen, &us, &cs, &lo);
            e->usize = (uint32_t)(us & 0xFFFFFFFFu);
            e->csize = (uint32_t)(cs & 0xFFFFFFFFu);
            e->lho   = lo;
            if (us > 0xFFFFFFFFULL || cs > 0xFFFFFFFFULL) {
                free(cd); zip_close(zr); seterr(err, errlen, "zip64 entries larger than 4 GB are unsupported"); return -1;
            }
        }
        pos += 46u + nlen + elen + clen;
    }
    free(cd);
    return 0;
}

void zip_close(zip_reader *zr)
{
    if (zr->ents) {
        for (size_t i = 0; i < zr->n; i++) {
            free(zr->ents[i].name);
            free(zr->ents[i].extra);
            free(zr->ents[i].comment);
        }
        free(zr->ents);
    }
    if (zr->f) fclose(zr->f);
    memset(zr, 0, sizeof(*zr));
}

long zip_find(zip_reader *zr, const char *name)
{
    for (size_t i = 0; i < zr->n; i++) if (strcmp(zr->ents[i].name, name) == 0) return (long)i;
    return -1;
}

long zip_find_suffix(zip_reader *zr, const char *suffix)
{
    size_t sl = strlen(suffix);
    for (size_t i = 0; i < zr->n; i++) {
        const char *n = zr->ents[i].name;
        size_t nl = strlen(n);
        if (nl >= sl && strcmp(n + nl - sl, suffix) == 0) return (long)i;
    }
    return -1;
}

static int entry_data_offset(zip_reader *zr, zip_entry *e, uint64_t *out, uint16_t *nlen,
                             uint16_t *elen, char *err, size_t errlen)
{
    uint8_t lh[30];
    if (read_at(zr->f, e->lho, lh, 30) != 0 || r32(lh) != SIG_LOCAL) {
        seterr(err, errlen, "bad local header");
        return -1;
    }
    uint16_t nl = r16(lh + 26), el = r16(lh + 28);
    *out = e->lho + 30 + nl + el;
    if (nlen) *nlen = nl;
    if (elen) *elen = el;
    return 0;
}

int zip_extract_ex(zip_reader *zr, size_t idx, const char *outpath,
                   zip_progress_fn progress, void *progress_ctx,
                   char *err, size_t errlen)
{
    if (idx >= zr->n) { seterr(err, errlen, "entry index out of range"); return -1; }
    zip_entry *e = &zr->ents[idx];

    uint64_t data_off;
    if (entry_data_offset(zr, e, &data_off, NULL, NULL, err, errlen) != 0) return -1;

    FILE *out = fopen(outpath, "wb");
    if (!out) { seterr(err, errlen, "cannot create temp file"); return -1; }

    int rc = -1;
    if (e->method == 0) {
        fseeko(zr->f, (off_t)data_off, SEEK_SET);
        uint8_t *buf = malloc(IOBUF);
        uint64_t left = e->csize;
        int cancelled = 0;
        if (!buf) { fclose(out); seterr(err, errlen, "out of memory"); return -1; }
        while (left) {
            size_t want = left > IOBUF ? IOBUF : (size_t)left;
            size_t got = fread(buf, 1, want, zr->f);
            if (got != want) break;
            if (fwrite(buf, 1, got, out) != got) break;
            left -= got;
            if (progress && progress(progress_ctx, e->csize - left, e->csize)) {
                cancelled = 1;
                break;
            }
        }
        rc = cancelled ? -2 : (left == 0 ? 0 : -1);
        free(buf);
    } else if (e->method == 8) {
        z_stream zs;
        memset(&zs, 0, sizeof(zs));
        if (inflateInit2(&zs, -15) != Z_OK) { fclose(out); seterr(err, errlen, "inflate init failed"); return -1; }
        uint8_t *ibuf = malloc(IOBUF), *obuf = malloc(IOBUF);
        if (!ibuf || !obuf) { inflateEnd(&zs); free(ibuf); free(obuf); fclose(out); seterr(err, errlen, "out of memory"); return -1; }
        fseeko(zr->f, (off_t)data_off, SEEK_SET);

        uint64_t left = e->csize;
        int done = 0;
        rc = 0;
        while (left > 0 && !done) {
            size_t want = left > IOBUF ? IOBUF : (size_t)left;
            size_t got = fread(ibuf, 1, want, zr->f);
            if (got == 0) { rc = -1; break; }
            left -= got;
            if (progress && progress(progress_ctx, e->csize - left, e->csize)) {
                rc = -2;
                break;
            }
            zs.next_in = ibuf;
            zs.avail_in = (uInt)got;
            do {
                zs.next_out = obuf;
                zs.avail_out = IOBUF;
                int zrc = inflate(&zs, Z_NO_FLUSH);
                if (zrc != Z_OK && zrc != Z_STREAM_END && zrc != Z_BUF_ERROR) { rc = -1; break; }
                size_t have = IOBUF - zs.avail_out;
                if (have && fwrite(obuf, 1, have, out) != have) { rc = -1; break; }
                if (zrc == Z_STREAM_END) { done = 1; break; }
                if (zrc == Z_BUF_ERROR && zs.avail_in == 0) break;
            } while (zs.avail_in > 0);
            if (rc != 0) break;
        }
        inflateEnd(&zs);
        free(ibuf);
        free(obuf);
    } else {
        seterr(err, errlen, "unsupported compression method");
        fclose(out);
        return -1;
    }

    if (rc == 0 && progress && e->csize > 0)
        (void)progress(progress_ctx, e->csize, e->csize);
    fclose(out);
    if (rc != 0) { seterr(err, errlen, rc == -2 ? "cancelled" : "extract failed"); remove(outpath); return -1; }
    return 0;
}

int zip_extract(zip_reader *zr, size_t idx, const char *outpath, char *err, size_t errlen)
{
    return zip_extract_ex(zr, idx, outpath, NULL, NULL, err, errlen);
}

int zip_peek(zip_reader *zr, size_t idx, uint64_t off, void *buf, size_t len, char *err, size_t errlen)
{
    if (idx >= zr->n) { seterr(err, errlen, "entry index out of range"); return -1; }
    zip_entry *e = &zr->ents[idx];
    uint64_t data_off;
    if (entry_data_offset(zr, e, &data_off, NULL, NULL, err, errlen) != 0) return -1;

    z_stream zs;
    memset(&zs, 0, sizeof(zs));
    if (inflateInit2(&zs, -15) != Z_OK) { seterr(err, errlen, "inflate init failed"); return -1; }
    uint8_t *ibuf = malloc(IOBUF);
    if (!ibuf) { inflateEnd(&zs); seterr(err, errlen, "out of memory"); return -1; }
    fseeko(zr->f, (off_t)data_off, SEEK_SET);

    uint64_t skip = off, need = len;
    uint8_t *dst = buf;
    int rc = -1;
    uint64_t left = e->csize;
    int finished = 0;

    while (!finished && left > 0) {
        size_t want = left > IOBUF ? IOBUF : (size_t)left;
        size_t got = fread(ibuf, 1, want, zr->f);
        if (got == 0) break;
        left -= got;
        zs.next_in = ibuf;
        zs.avail_in = (uInt)got;
        while (zs.avail_in > 0) {
            uint8_t tmp[8192];
            zs.next_out = tmp;
            zs.avail_out = sizeof(tmp);
            int zrc = inflate(&zs, Z_NO_FLUSH);
            if (zrc != Z_OK && zrc != Z_STREAM_END && zrc != Z_BUF_ERROR) { goto done; }
            size_t have = sizeof(tmp) - zs.avail_out;
            size_t i = 0;
            while (i < have) {
                if (skip > 0) {
                    size_t take = (skip < (have - i)) ? (size_t)skip : (have - i);
                    skip -= take; i += take;
                    continue;
                }
                size_t take = (need < (have - i)) ? (size_t)need : (have - i);
                memcpy(dst, tmp + i, take);
                dst += take; need -= take; i += take;
                if (need == 0) { rc = 0; goto done; }
            }
            if (zrc == Z_STREAM_END) { finished = 1; break; }
            if (zrc == Z_BUF_ERROR && zs.avail_in == 0) break;
        }
    }
done:
    inflateEnd(&zs);
    free(ibuf);
    if (rc != 0) seterr(err, errlen, "peek failed");
    return rc;
}

/* ---------------- writer ---------------- */

static int wr_all(FILE *f, const void *p, size_t n)
{
    return fwrite(p, 1, n, f) == n ? 0 : -1;
}

static int cd_append(zip_writer *zw, const void *p, size_t n)
{
    if (zw->cd_len + n > zw->cd_cap) {
        size_t cap = zw->cd_cap ? zw->cd_cap : 65536;
        while (cap < zw->cd_len + n) cap *= 2;
        uint8_t *np = realloc(zw->cd, cap);
        if (!np) return -1;
        zw->cd = np;
        zw->cd_cap = cap;
    }
    memcpy(zw->cd + zw->cd_len, p, n);
    zw->cd_len += n;
    return 0;
}

int zw_open(zip_writer *zw, const char *path, char *err, size_t errlen)
{
    memset(zw, 0, sizeof(*zw));
    zw->level = 6;
    zw->f = fopen(path, "wb");
    if (!zw->f) { seterr(err, errlen, "cannot create output ipa"); return -1; }
    (void)setvbuf(zw->f, NULL, _IOFBF, 1u << 20);
    return 0;
}

void zw_abort(zip_writer *zw)
{
    if (zw->f) fclose(zw->f);
    free(zw->cd);
    free(zw->copybuf);
    memset(zw, 0, sizeof(*zw));
}

void zw_set_progress(zip_writer *zw, zip_progress_fn progress, void *ctx)
{
    if (!zw) return;
    zw->progress = progress;
    zw->progress_ctx = ctx;
}

void zw_set_copy_progress(zip_writer *zw, zip_progress_fn progress, void *ctx,
                          uint64_t done, uint64_t total)
{
    if (!zw) return;
    zw->copy_progress = progress;
    zw->copy_progress_ctx = ctx;
    zw->copy_done = done;
    zw->copy_total = total;
}

void zw_set_compression(zip_writer *zw, int level)
{
    if (!zw) return;
    if (level < 1 || level > 9) level = 6;
    zw->level = level;
}

void zw_reserve_central(zip_writer *zw, size_t capacity)
{
    if (!zw || capacity <= zw->cd_cap) return;
    uint8_t *next = realloc(zw->cd, capacity);
    if (!next) return;
    zw->cd = next;
    zw->cd_cap = capacity;
}

/* extra bytes without the zip64 (0x0001) field */
static uint16_t clean_extra(const uint8_t *extra, uint16_t len, uint8_t *out, uint16_t outcap)
{
    uint16_t i = 0, o = 0;
    while (i + 4 <= len) {
        uint16_t id = r16(extra + i), fl = r16(extra + i + 2);
        if (i + 4 + fl > len) break;
        if (id != 0x0001 && o + 4 + fl <= outcap) {
            memcpy(out + o, extra + i, 4 + fl);
            o = (uint16_t)(o + 4 + fl);
        }
        i = (uint16_t)(i + 4 + fl);
    }
    return o;
}

static int append_central(zip_writer *zw, zip_entry *e, uint16_t method, uint64_t lho, uint32_t crc,
                          uint32_t csize, uint32_t usize, const uint8_t *name, uint16_t nlen,
                          const uint8_t *extra, uint16_t elen)
{
    uint8_t h[46];
    memset(h, 0, sizeof(h));
    w32(h, SIG_CENTRAL);
    w16(h + 4, e->vmade);
    w16(h + 6, e->vneed ? e->vneed : 20);
    w16(h + 8, e->flags & 0xF7FF);
    w16(h + 10, method);
    w16(h + 12, e->mtime);
    w16(h + 14, e->mdate);
    w32(h + 16, crc);
    w32(h + 20, csize);
    w32(h + 24, usize);
    w16(h + 28, nlen);
    w16(h + 30, elen);
    w16(h + 32, 0);
    w16(h + 34, 0);
    w16(h + 36, e->intattr);
    w32(h + 38, e->extattr);
    w32(h + 42, (uint32_t)lho);

    if (cd_append(zw, h, 46) != 0) return -1;
    if (nlen && cd_append(zw, name, nlen) != 0) return -1;
    if (elen && cd_append(zw, extra, elen) != 0) return -1;
    return 0;
}

int zw_copy_entry(zip_writer *zw, zip_reader *zr, size_t idx, char *err, size_t errlen)
{
    if (idx >= zr->n) { seterr(err, errlen, "entry index out of range"); return -1; }
    zip_entry *e = &zr->ents[idx];
    if (e->csize >= 0xFFFFFFFFu || e->usize >= 0xFFFFFFFFu) {
        seterr(err, errlen, "entry too large for 32-bit zip");
        return -1;
    }

    uint64_t data_off;
    uint16_t lnlen = 0, lelen = 0;
    if (entry_data_offset(zr, e, &data_off, &lnlen, &lelen, err, errlen) != 0) return -1;

    uint8_t *lname = malloc(lnlen + 1);
    uint8_t *lextra = malloc(lelen + 2);
    if (!lname || !lextra) { free(lname); free(lextra); seterr(err, errlen, "out of memory"); return -1; }
    if (lnlen && read_at(zr->f, e->lho + 30, lname, lnlen) != 0) {
        free(lname); free(lextra); seterr(err, errlen, "read local name failed"); return -1;
    }
    if (lelen && read_at(zr->f, e->lho + 30 + lnlen, lextra, lelen) != 0) {
        free(lname); free(lextra); seterr(err, errlen, "read local extra failed"); return -1;
    }
    uint8_t cleanbuf[4096];
    uint16_t clen = clean_extra(lextra, lelen, cleanbuf, sizeof(cleanbuf));

    uint64_t lho = zw->pos;
    uint8_t h[30];
    memset(h, 0, sizeof(h));
    w32(h, SIG_LOCAL);
    w16(h + 4, e->vneed ? e->vneed : 20);
    w16(h + 6, e->flags & 0xF7FF);
    w16(h + 8, e->method);
    w16(h + 10, e->mtime);
    w16(h + 12, e->mdate);
    w32(h + 14, e->crc);
    w32(h + 18, e->csize);
    w32(h + 22, e->usize);
    w16(h + 26, lnlen);
    w16(h + 28, clen);

    if (wr_all(zw->f, h, 30) != 0 || (lnlen && wr_all(zw->f, lname, lnlen) != 0) ||
        (clen && wr_all(zw->f, cleanbuf, clen) != 0)) {
        free(lname); free(lextra); seterr(err, errlen, "write failed"); return -1;
    }
    zw->pos += 30 + lnlen + clen;

    fseeko(zr->f, (off_t)data_off, SEEK_SET);
    if (!zw->copybuf) {
        zw->copybuf = malloc(IOBUF);
        if (!zw->copybuf) { free(lname); free(lextra); seterr(err, errlen, "out of memory"); return -1; }
    }
    uint8_t *buf = zw->copybuf;
    uint64_t left = e->csize;
    while (left) {
        size_t want = left > IOBUF ? IOBUF : (size_t)left;
        size_t got = fread(buf, 1, want, zr->f);
        if (got != want || wr_all(zw->f, buf, got) != 0) {
            free(lname); free(lextra); seterr(err, errlen, "copy failed"); return -1;
        }
        zw->pos += got;
        left -= got;
        if (zw->copy_total) {
            zw->copy_done += got;
            if (zw->copy_progress &&
                zw->copy_progress(zw->copy_progress_ctx, zw->copy_done, zw->copy_total)) {
                free(lname);
                free(lextra);
                seterr(err, errlen, "cancelled");
                return -2;
            }
        }
    }

    int rc = append_central(zw, e, e->method, lho, e->crc, e->csize, e->usize, lname, lnlen, cleanbuf, clen);
    free(lname);
    free(lextra);
    if (rc != 0) { seterr(err, errlen, "out of memory"); return -1; }
    zw->count++;
    return 0;
}

int zw_replace_entry(zip_writer *zw, zip_reader *zr, size_t idx, const char *srcpath,
                     char *err, size_t errlen)
{
    if (idx >= zr->n) { seterr(err, errlen, "entry index out of range"); return -1; }
    zip_entry *e = &zr->ents[idx];

    uint64_t data_off;
    uint16_t lnlen = 0, lelen = 0;
    if (entry_data_offset(zr, e, &data_off, &lnlen, &lelen, err, errlen) != 0) return -1;

    uint8_t *lname = malloc(lnlen + 1);
    uint8_t *lextra = malloc(lelen + 2);
    if (!lname || !lextra) { free(lname); free(lextra); seterr(err, errlen, "out of memory"); return -1; }
    if (lnlen && read_at(zr->f, e->lho + 30, lname, lnlen) != 0) {
        free(lname); free(lextra); seterr(err, errlen, "read local name failed"); return -1;
    }
    if (lelen && read_at(zr->f, e->lho + 30 + lnlen, lextra, lelen) != 0) {
        free(lname); free(lextra); seterr(err, errlen, "read local extra failed"); return -1;
    }
    uint8_t cleanbuf[4096];
    uint16_t clen = clean_extra(lextra, lelen, cleanbuf, sizeof(cleanbuf));

    FILE *src = fopen(srcpath, "rb");
    if (!src) { free(lname); free(lextra); seterr(err, errlen, "cannot open patched binary"); return -1; }
    uint64_t srcTotal = 0;
    struct stat st;
    if (fstat(fileno(src), &st) == 0 && st.st_size > 0) srcTotal = (uint64_t)st.st_size;

    uint64_t lho = zw->pos;
    uint64_t header_pos = zw->pos;
    uint8_t h[30];
    memset(h, 0, sizeof(h));
    w32(h, SIG_LOCAL);
    w16(h + 4, 20);
    w16(h + 6, 0);
    w16(h + 8, Z_DEFLATED);
    w16(h + 10, e->mtime);
    w16(h + 12, e->mdate);
    w16(h + 26, lnlen);
    w16(h + 28, clen);
    if (wr_all(zw->f, h, 30) != 0 || (lnlen && wr_all(zw->f, lname, lnlen) != 0) ||
        (clen && wr_all(zw->f, cleanbuf, clen) != 0)) {
        fclose(src); free(lname); free(lextra); seterr(err, errlen, "write failed"); return -1;
    }
    zw->pos += 30 + lnlen + clen;
    uint64_t data_start = zw->pos;

    z_stream zs;
    memset(&zs, 0, sizeof(zs));
    if (deflateInit2(&zs, zw->level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY) != Z_OK) {
        fclose(src); free(lname); free(lextra); seterr(err, errlen, "deflate init failed"); return -1;
    }
    uint8_t *ibuf = malloc(IOBUF), *obuf = malloc(IOBUF);
    if (!ibuf || !obuf) {
        deflateEnd(&zs); free(ibuf); free(obuf); fclose(src); free(lname); free(lextra);
        seterr(err, errlen, "out of memory");
        return -1;
    }

    uLong crc = crc32(0L, Z_NULL, 0);
    uint64_t usize = 0;
    int rc = 0;
    for (;;) {
        size_t got = fread(ibuf, 1, IOBUF, src);
        if (got == 0) break;
        crc = crc32(crc, ibuf, (uInt)got);
        usize += got;
        if (zw->progress && srcTotal &&
            zw->progress(zw->progress_ctx, usize, srcTotal)) { rc = -2; break; }
        zs.next_in = ibuf;
        zs.avail_in = (uInt)got;
        while (zs.avail_in > 0) {
            zs.next_out = obuf;
            zs.avail_out = IOBUF;
            if (deflate(&zs, Z_NO_FLUSH) != Z_OK) { rc = -1; break; }
            size_t have = IOBUF - zs.avail_out;
            if (have && wr_all(zw->f, obuf, have) != 0) { rc = -1; break; }
            zw->pos += have;
        }
        if (rc != 0) break;
    }
    while (rc == 0) {
        zs.next_out = obuf;
        zs.avail_out = IOBUF;
        int zrc = deflate(&zs, Z_FINISH);
        size_t have = IOBUF - zs.avail_out;
        if (have && wr_all(zw->f, obuf, have) != 0) { rc = -1; break; }
        zw->pos += have;
        if (zrc == Z_STREAM_END) break;
        if (zrc != Z_OK) { rc = -1; break; }
    }
    deflateEnd(&zs);
    free(ibuf);
    free(obuf);
    fclose(src);
    if (rc == 0 && zw->progress && srcTotal)
        (void)zw->progress(zw->progress_ctx, srcTotal, srcTotal);

    if (rc != 0) { free(lname); free(lextra); seterr(err, errlen, rc == -2 ? "cancelled" : "compress failed"); return -1; }
    if (usize >= 0xFFFFFFFFULL) { free(lname); free(lextra); seterr(err, errlen, "binary too large"); return -1; }

    uint32_t csize = (uint32_t)(zw->pos - data_start);
    uint64_t save = zw->pos;
    fseeko(zw->f, (off_t)header_pos, SEEK_SET);
    w16(h + 6, 0);
    w32(h + 14, (uint32_t)crc);
    w32(h + 18, csize);
    w32(h + 22, (uint32_t)usize);
    int ok = wr_all(zw->f, h, 30) == 0;
    fseeko(zw->f, (off_t)save, SEEK_SET);
    if (!ok) { free(lname); free(lextra); seterr(err, errlen, "rewrite header failed"); return -1; }

    int rc2 = append_central(zw, e, Z_DEFLATED, lho, (uint32_t)crc, csize, (uint32_t)usize, lname, lnlen, cleanbuf, clen);
    free(lname);
    free(lextra);
    if (rc2 != 0) { seterr(err, errlen, "out of memory"); return -1; }
    zw->count++;
    return 0;
}

static int deflate_file_into(zip_writer *zw, FILE *src, uint8_t *hdr30,
                             uint64_t *out_crc, uint64_t *out_usize, uint64_t *out_csize,
                             char *err, size_t errlen)
{
    z_stream zs;
    memset(&zs, 0, sizeof(zs));
    if (deflateInit2(&zs, zw->level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY) != Z_OK) {
        seterr(err, errlen, "deflate init failed");
        return -1;
    }
    uint8_t *ibuf = malloc(IOBUF), *obuf = malloc(IOBUF);
    if (!ibuf || !obuf) {
        deflateEnd(&zs); free(ibuf); free(obuf);
        seterr(err, errlen, "out of memory");
        return -1;
    }
    uint64_t data_start = zw->pos;
    uLong crc = crc32(0L, Z_NULL, 0);
    uint64_t usize = 0;
    int rc = 0;

    for (;;) {
        size_t got = fread(ibuf, 1, IOBUF, src);
        if (got == 0) break;
        crc = crc32(crc, ibuf, (uInt)got);
        usize += got;
        zs.next_in = ibuf;
        zs.avail_in = (uInt)got;
        while (zs.avail_in > 0) {
            zs.next_out = obuf;
            zs.avail_out = IOBUF;
            if (deflate(&zs, Z_NO_FLUSH) != Z_OK) { rc = -1; break; }
            size_t have = IOBUF - zs.avail_out;
            if (have && wr_all(zw->f, obuf, have) != 0) { rc = -1; break; }
            zw->pos += have;
        }
        if (rc != 0) break;
    }
    while (rc == 0) {
        zs.next_out = obuf;
        zs.avail_out = IOBUF;
        int zrc = deflate(&zs, Z_FINISH);
        size_t have = IOBUF - zs.avail_out;
        if (have && wr_all(zw->f, obuf, have) != 0) { rc = -1; break; }
        zw->pos += have;
        if (zrc == Z_STREAM_END) break;
        if (zrc != Z_OK) { rc = -1; break; }
    }
    deflateEnd(&zs);
    free(ibuf);
    free(obuf);

    if (rc != 0) { seterr(err, errlen, "compress failed"); return -1; }
    (void)hdr30;
    *out_crc = (uint64_t)crc;
    *out_usize = usize;
    *out_csize = zw->pos - data_start;
    return 0;
}

int zw_add_file(zip_writer *zw, const char *zipname, const char *srcpath, unsigned mode,
                char *err, size_t errlen)
{
    size_t nlen = strlen(zipname);
    if (nlen == 0 || nlen > 0xFFF0) { seterr(err, errlen, "bad entry name"); return -1; }

    FILE *src = fopen(srcpath, "rb");
    if (!src) { seterr(err, errlen, "cannot open file to add"); return -1; }

    uint64_t lho = zw->pos;
    uint64_t header_pos = lho;
    uint8_t h[30];
    memset(h, 0, sizeof(h));
    w32(h, SIG_LOCAL);
    w16(h + 4, 20);
    w16(h + 6, 0);
    w16(h + 8, 8);           /* deflate */
    w16(h + 10, 0);          /* time */
    w16(h + 12, 0x21);       /* date: 1980-01-01 */
    w16(h + 26, (uint16_t)nlen);
    w16(h + 28, 0);
    if (wr_all(zw->f, h, 30) != 0 || wr_all(zw->f, zipname, nlen) != 0) {
        fclose(src); seterr(err, errlen, "write failed"); return -1;
    }
    zw->pos += 30 + nlen;

    uint64_t crc = 0, usize = 0, csize = 0;
    int rc = deflate_file_into(zw, src, h, &crc, &usize, &csize, err, errlen);
    fclose(src);
    if (rc != 0) return -1;

    if (usize >= 0xFFFFFFFFULL || csize >= 0xFFFFFFFFULL) {
        seterr(err, errlen, "file too large for 32-bit zip");
        return -1;
    }

    uint64_t save = zw->pos;
    fseeko(zw->f, (off_t)header_pos, SEEK_SET);
    w32(h + 14, (uint32_t)crc);
    w32(h + 18, (uint32_t)csize);
    w32(h + 22, (uint32_t)usize);
    int ok = wr_all(zw->f, h, 30) == 0;
    fseeko(zw->f, (off_t)save, SEEK_SET);
    if (!ok) { seterr(err, errlen, "rewrite header failed"); return -1; }

    uint8_t ch[46];
    memset(ch, 0, sizeof(ch));
    w32(ch, SIG_CENTRAL);
    w16(ch + 4, 0x031Eu);         /* made by: unix */
    w16(ch + 6, 20);
    w16(ch + 8, 0);
    w16(ch + 10, 8);
    w16(ch + 12, 0);
    w16(ch + 14, 0x21);
    w32(ch + 16, (uint32_t)crc);
    w32(ch + 20, (uint32_t)csize);
    w32(ch + 24, (uint32_t)usize);
    w16(ch + 28, (uint16_t)nlen);
    w32(ch + 38, (mode & 0xFFFFu) << 16);
    w32(ch + 42, (uint32_t)lho);

    if (cd_append(zw, ch, 46) != 0 || cd_append(zw, zipname, nlen) != 0) {
        seterr(err, errlen, "out of memory");
        return -1;
    }
    zw->count++;
    return 0;
}

int zw_finish(zip_writer *zw, char *err, size_t errlen)
{
    if (zw->count > 0xFFFEu) {
        seterr(err, errlen, "too many entries for a non-zip64 archive");
        return -1;
    }
    uint64_t cd_off = zw->pos;
    if (zw->cd_len && wr_all(zw->f, zw->cd, zw->cd_len) != 0) {
        seterr(err, errlen, "write central directory failed");
        return -1;
    }
    uint8_t e[22];
    memset(e, 0, sizeof(e));
    w32(e, SIG_EOCD);
    w16(e + 8, (uint16_t)zw->count);
    w16(e + 10, (uint16_t)zw->count);
    w32(e + 12, (uint32_t)zw->cd_len);
    w32(e + 16, (uint32_t)cd_off);
    if (wr_all(zw->f, e, 22) != 0) { seterr(err, errlen, "write EOCD failed"); return -1; }
    if (fflush(zw->f) != 0) { seterr(err, errlen, "flush failed"); return -1; }
    return 0;
}
