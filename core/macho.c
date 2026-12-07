// Mach-O (arm64, little endian) reader + OreUI tech-stack locator.
// Ported 1:1 from OreUI_Patcher main.py (named-registration / structural strategies).

#include "macho.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define LC_SEGMENT_64          0x19
#define LC_FUNCTION_STARTS     0x26
#define CPU_TYPE_ARM64         0x0100000C

#define MAX_FUNCTION_BYTES     0x500
#define NEAR_XREF_BEFORE       0x100
#define NEAR_XREF_AFTER        0x180
#define NAMED_MIN_SCORE        58
#define STRUCT_MIN_SCORE       92
#define STRUCT_MIN_MARGIN      16

static const uint8_t PATCH[8] = {0x00, 0x00, 0x80, 0x52, 0xC0, 0x03, 0x5F, 0xD6};
static const uint8_t PROLOGUE16[16] = {
    0xF6, 0x57, 0xBD, 0xA9, 0xF4, 0x4F, 0x01, 0xA9,
    0xFD, 0x7B, 0x02, 0xA9, 0xFD, 0x83, 0x00, 0x91
};
static const char *NAME_ANCHORS[2] = {
    "getTechStackForScreen",
    "vanilla.screenTechStack"
};
static const char SEG_TEXT_NAME[16]  = "__TEXT";
static const char SECT_TEXT_NAME[16] = "__text";

typedef struct {
    mo_cand *v;
    size_t   n, cap;
} candvec;

typedef struct {
    uint64_t *v;
    size_t    n, cap;
} u64vec;

static void seterr(char *err, size_t cap, const char *msg)
{
    if (err && cap) snprintf(err, cap, "%s", msg);
}

static inline int64_t sx(uint64_t value, int bits)
{
    uint64_t sign = 1ULL << (bits - 1);
    return (int64_t)((value ^ sign) - sign);
}

static inline uint32_t rd32(const mo_t *mo, uint64_t off)
{
    if (off + 4 > mo->len) return 0;
    uint32_t v;
    memcpy(&v, mo->mm + off, 4);
    return v;
}

static inline uint64_t rd64(const mo_t *mo, uint64_t off)
{
    if (off + 8 > mo->len) return 0;
    uint64_t v;
    memcpy(&v, mo->mm + off, 8);
    return v;
}

/* ---------------- instruction decoders ---------------- */

static int dec_adrp(uint32_t w, uint64_t pc, uint64_t *target, int *reg)
{
    if ((w & 0x9F000000u) != 0x90000000u) return 0;
    uint64_t immlo = (w >> 29) & 0x3;
    uint64_t immhi = (w >> 5) & 0x7FFFF;
    int64_t imm21 = sx((immhi << 2) | immlo, 21);
    *target = (pc & ~0xFFFULL) + ((uint64_t)imm21 << 12);
    *reg = w & 0x1F;
    return 1;
}

static int dec_adr(uint32_t w, uint64_t pc, uint64_t *target, int *reg)
{
    if ((w & 0x9F000000u) != 0x10000000u) return 0;
    uint64_t immlo = (w >> 29) & 0x3;
    uint64_t immhi = (w >> 5) & 0x7FFFF;
    int64_t imm21 = sx((immhi << 2) | immlo, 21);
    *target = (uint64_t)((int64_t)pc + imm21);
    *reg = w & 0x1F;
    return 1;
}

static int dec_add_x_imm(uint32_t w, int *rd, int *rn, uint32_t *imm)
{
    if ((w & 0xFF000000u) != 0x91000000u) return 0;
    *rd = w & 0x1F;
    *rn = (w >> 5) & 0x1F;
    uint32_t i = (w >> 10) & 0xFFF;
    uint32_t sh = (w >> 22) & 1;
    *imm = i << (sh ? 12 : 0);
    return 1;
}

static int dec_b(uint32_t w, uint64_t pc, uint64_t *target)
{
    if ((w & 0xFC000000u) != 0x14000000u) return 0;
    *target = (uint64_t)((int64_t)pc + (sx(w & 0x03FFFFFFu, 26) << 2));
    return 1;
}

static int dec_bl(uint32_t w, uint64_t pc, uint64_t *target)
{
    if ((w & 0xFC000000u) != 0x94000000u) return 0;
    *target = (uint64_t)((int64_t)pc + (sx(w & 0x03FFFFFFu, 26) << 2));
    return 1;
}

static int dec_ldr_x_literal(uint32_t w, uint64_t pc, uint64_t *target, int *rt)
{
    if ((w & 0xFF000000u) != 0x58000000u) return 0;
    int64_t disp = sx((w >> 5) & 0x7FFFF, 19) << 2;
    *target = (uint64_t)((int64_t)pc + disp);
    *rt = w & 0x1F;
    return 1;
}

static int dec_br_reg(uint32_t w, int *rn)
{
    if ((w & 0xFFFFFC1Fu) != 0xD61F0000u) return 0;
    *rn = (w >> 5) & 0x1F;
    return 1;
}

static inline int is_ret(uint32_t w)            { return w == 0xD65F03C0u; }
static inline int is_cbz_cbnz(uint32_t w)       { return (w & 0x7E000000u) == 0x34000000u; }
static inline int is_cmp_w_imm1(uint32_t w)     { return (w & 0xFFFFFC1Fu) == 0x7100041Fu; }
static inline int is_movz_w_imm1(uint32_t w)    { return (w & 0xFFFFFFE0u) == 0x52800020u; }
static inline int is_movz_w_imm0(uint32_t w)    { return (w & 0xFFFFFFE0u) == 0x52800000u; }
static inline int is_csel_to_w0(uint32_t w)     { return (w & 0x7E00001Fu) == 0x1A000000u; }
static inline int is_ldr_x_x0_30(uint32_t w)    { return (w & 0xFFFFFFE0u) == 0xF9401800u; }
static inline int is_ldr_w_off_18(uint32_t w)   { return (w & 0xFFFFFC00u) == 0xB9401800u; }

/* ---------------- address mapping ---------------- */

static int file_to_va(const mo_t *mo, uint64_t off, uint64_t *va)
{
    for (int i = 0; i < mo->nsegs; i++) {
        const mo_seg *s = &mo->segs[i];
        if (off >= s->fileoff && off < s->fileoff + s->filesize) {
            *va = s->vmaddr + (off - s->fileoff);
            return 1;
        }
    }
    return 0;
}

static int va_to_file(const mo_t *mo, uint64_t va, uint64_t *off)
{
    for (int i = 0; i < mo->nsegs; i++) {
        const mo_seg *s = &mo->segs[i];
        if (va >= s->vmaddr && va < s->vmaddr + s->filesize) {
            uint64_t o = s->fileoff + (va - s->vmaddr);
            if (o < mo->len) { *off = o; return 1; }
            return 0;
        }
    }
    return 0;
}

static inline int in_text_va(const mo_t *mo, uint64_t va)
{
    return va >= mo->text_va && va < mo->text_va + mo->text_size;
}

static inline int in_text_file(const mo_t *mo, uint64_t off)
{
    return off >= mo->text_off && off < mo->text_off + mo->text_size;
}

static size_t lower_bound_starts(const mo_t *mo, uint64_t off)
{
    size_t lo = 0, hi = mo->nstarts;
    while (lo < hi) {
        size_t mid = (lo + hi) / 2;
        if (mo->starts[mid] < off) lo = mid + 1; else hi = mid;
    }
    return lo;
}

static uint64_t func_bounds(const mo_t *mo, uint64_t start, uint64_t *adj_start)
{
    uint64_t end;
    uint64_t s = start;
    if (mo->nstarts == 0) {
        end = s + MAX_FUNCTION_BYTES;
    } else {
        size_t i = lower_bound_starts(mo, s);
        if (i >= mo->nstarts || mo->starts[i] != s) {
            if (i == 0) {
                end = s + MAX_FUNCTION_BYTES;
                goto clamp;
            }
            s = mo->starts[i - 1];
            end = (i < mo->nstarts) ? mo->starts[i] : s + MAX_FUNCTION_BYTES;
            goto clamp;
        }
        end = (i + 1 < mo->nstarts) ? mo->starts[i + 1] : s + MAX_FUNCTION_BYTES;
    }
clamp:
    if (end > s + MAX_FUNCTION_BYTES) end = s + MAX_FUNCTION_BYTES;
    if (end > mo->len) end = mo->len;
    *adj_start = s;
    return end;
}

static int start_containing(const mo_t *mo, uint64_t off, uint64_t *out)
{
    if (mo->nstarts == 0) { *out = off; return 1; }
    size_t i = lower_bound_starts(mo, off + 1);
    if (i == 0) return 0;
    *out = mo->starts[i - 1];
    return 1;
}

/* ---------------- scoring ---------------- */

static void app_why(char *buf, size_t cap, const char *tok)
{
    size_t n = strlen(buf);
    if (n + strlen(tok) + 2 >= cap) return;
    if (n) { buf[n++] = ','; }
    strcpy(buf + n, tok);
}

static int score_at(mo_t *mo, uint64_t start, mo_cand *out)
{
    uint64_t adj = start;
    uint64_t end = func_bounds(mo, start, &adj);
    start = adj;
    if (end <= start || start >= mo->len) return 0;
    size_t n = (size_t)(end - start);
    if (n > mo->len - start) n = (size_t)(mo->len - start);
    if (n == 0) return 0;

    const uint8_t *body = mo->mm + start;
    memset(out, 0, sizeof(*out));
    out->off = start;
    out->end = end;
    out->patched = (n >= 8 && memcmp(body, PATCH, 8) == 0);

    int score = 0;
    if (out->patched) { score += 8; app_why(out->why, sizeof(out->why), "already-patched"); }
    if (n >= 16 && memcmp(body, PROLOGUE16, 16) == 0) {
        score += 18;
        app_why(out->why, sizeof(out->why), "known-prologue");
    }

    int has_ret = 0, has_cb = 0, has_cmp = 0, has_mov1 = 0, has_mov0 = 0;
    int has_sel = 0, has_x0_30 = 0, has_w18 = 0, bl_count = 0;
    uint64_t base_va = 0;
    int have_va = file_to_va(mo, start, &base_va);

    size_t words = n / 4;
    for (size_t i = 0; i < words; i++) {
        uint32_t w = body[i * 4] | (body[i * 4 + 1] << 8) | (body[i * 4 + 2] << 16) | ((uint32_t)body[i * 4 + 3] << 24);
        if (is_ret(w)) has_ret = 1;
        if (is_cbz_cbnz(w)) has_cb = 1;
        if (is_cmp_w_imm1(w)) has_cmp = 1;
        if (is_movz_w_imm1(w)) has_mov1 = 1;
        if (is_movz_w_imm0(w)) has_mov0 = 1;
        if (is_csel_to_w0(w)) has_sel = 1;
        if (is_ldr_x_x0_30(w)) has_x0_30 = 1;
        if (is_ldr_w_off_18(w)) has_w18 = 1;
        if (have_va) {
            uint64_t dummy;
            if (dec_bl(w, base_va + i * 4, &dummy)) bl_count++;
        }
    }

    if (has_ret)  { score += 8;  app_why(out->why, sizeof(out->why), "RET"); }
    if (has_cb)   { score += 7;  app_why(out->why, sizeof(out->why), "CBZ/CBNZ"); }
    if (bl_count) {
        score += (3 + bl_count > 9) ? 9 : (3 + bl_count);
        char tmp[32];
        snprintf(tmp, sizeof(tmp), "BLx%d", bl_count);
        app_why(out->why, sizeof(out->why), tmp);
    }
    if (has_x0_30) { score += 22; app_why(out->why, sizeof(out->why), "LDR-X0+30"); }
    if (has_w18)   { score += 7;  app_why(out->why, sizeof(out->why), "LDR-W+18"); }
    if (has_cmp)   { score += 14; app_why(out->why, sizeof(out->why), "CMP-#1"); }
    if (has_mov1)  { score += 10; app_why(out->why, sizeof(out->why), "MOV-#1"); }
    if (has_mov0)  { score += 3;  app_why(out->why, sizeof(out->why), "MOV-#0"); }
    if (has_sel)   { score += 17; app_why(out->why, sizeof(out->why), "CONDSEL->W0"); }
    if (has_cmp && has_mov1 && has_sel) { score += 22; app_why(out->why, sizeof(out->why), "TechStack-return-shape"); }
    if (has_cmp && has_mov1 && has_ret && has_cb) { score += 10; app_why(out->why, sizeof(out->why), "branched-TechStack-shape"); }
    if (has_cmp && has_mov0 && has_ret && has_cb) { score += 16; app_why(out->why, sizeof(out->why), "legacy-direct-JsonUI-shape"); }

    uint64_t size = end - start;
    if (size >= 0x30 && size <= 0x280) {
        score += 5;
        char tmp[32];
        snprintf(tmp, sizeof(tmp), "size=0x%llX", (unsigned long long)size);
        app_why(out->why, sizeof(out->why), tmp);
    } else if (size > 0x480) {
        score -= 8;
        app_why(out->why, sizeof(out->why), "large");
    }

    out->score = score;
    out->base_score = score;
    return 1;
}

/* ---------------- candidate vectors ---------------- */

static int cv_push(candvec *cv, const mo_cand *c)
{
    if (cv->n == cv->cap) {
        size_t cap = cv->cap ? cv->cap * 2 : 64;
        mo_cand *v = realloc(cv->v, cap * sizeof(*v));
        if (!v) return 0;
        cv->v = v;
        cv->cap = cap;
    }
    cv->v[cv->n++] = *c;
    return 1;
}

static int cv_find(candvec *cv, uint64_t off)
{
    for (size_t i = 0; i < cv->n; i++) if (cv->v[i].off == off) return (int)i;
    return -1;
}

static int uv_push(u64vec *uv, uint64_t v)
{
    for (size_t i = 0; i < uv->n; i++) if (uv->v[i] == v) return 1;
    if (uv->n == uv->cap) {
        size_t cap = uv->cap ? uv->cap * 2 : 64;
        uint64_t *p = realloc(uv->v, cap * sizeof(*p));
        if (!p) return 0;
        uv->v = p;
        uv->cap = cap;
    }
    uv->v[uv->n++] = v;
    return 1;
}

static int cmp_cand(const void *a, const void *b)
{
    const mo_cand *x = a, *y = b;
    if (x->score != y->score) return (x->score < y->score) ? 1 : -1;
    if (x->off < y->off) return -1;
    if (x->off > y->off) return 1;
    return 0;
}

static int cmp_u64(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x < y) ? -1 : (x > y) ? 1 : 0;
}

/* ---------------- string xrefs ---------------- */

static int find_string_xrefs(mo_t *mo, uint64_t string_off, u64vec *out)
{
    uint64_t string_va;
    if (!file_to_va(mo, string_off, &string_va)) return 0;

    uint64_t page = string_va & ~0xFFFULL;
    uint32_t pageoff = (uint32_t)(string_va & 0xFFF);
    uint64_t start = mo->text_off;
    uint64_t end = mo->text_off + mo->text_size;
    if (end > mo->len) end = mo->len;

    /* single pass: every "add xR, xR, #pageoff" that is preceded by a matching adrp */
    for (uint64_t off = start & ~3ULL; off + 4 <= end; off += 4) {
        uint32_t w = rd32(mo, off);
        if ((w & 0xFF800000u) != 0x91000000u) continue;   /* ADD 64-bit imm, no shift marked here */
        int rd = w & 0x1F, rn = (w >> 5) & 0x1F;
        if (rd != rn) continue;
        uint32_t imm = (w >> 10) & 0xFFF;
        uint32_t sh = (w >> 22) & 1;
        if (sh) continue;                                  /* page offsets are < 4096 */
        if (imm != pageoff) continue;
        for (int step = 1; step <= 5; step++) {
            if (off < (uint64_t)step * 4) break;
            uint64_t adrp_off = off - (uint64_t)step * 4;
            if (adrp_off < start) break;
            uint64_t pc;
            if (!file_to_va(mo, adrp_off, &pc)) continue;
            uint64_t tgt; int reg;
            if (dec_adrp(rd32(mo, adrp_off), pc, &tgt, &reg) && reg == rn && tgt == page) {
                uv_push(out, adrp_off);
                break;
            }
        }
    }

    if (out->n == 0) {
        for (uint64_t off = start; off + 4 <= end; off += 4) {
            uint64_t pc;
            if (!file_to_va(mo, off, &pc)) continue;
            uint64_t tgt; int reg;
            if (dec_adr(rd32(mo, off), pc, &tgt, &reg) && tgt == string_va) uv_push(out, off);
        }
    }
    return 1;
}

static void collect_code_targets_near(mo_t *mo, uint64_t center, u64vec *out)
{
    uint64_t a = (center > NEAR_XREF_BEFORE) ? center - NEAR_XREF_BEFORE : 0;
    if (a < mo->text_off) a = mo->text_off;
    uint64_t b = center + NEAR_XREF_AFTER;
    if (b > mo->text_off + mo->text_size) b = mo->text_off + mo->text_size;
    if (b > mo->len) b = mo->len;

    for (uint64_t off = a & ~3ULL; off + 4 <= b; off += 4) {
        uint64_t pc;
        if (!file_to_va(mo, off, &pc)) continue;
        uint32_t w = rd32(mo, off);

        uint64_t tgt; int reg;
        if (dec_adr(w, pc, &tgt, &reg) && in_text_va(mo, tgt)) {
            uint64_t fo;
            if (va_to_file(mo, tgt, &fo)) uv_push(out, fo);
        }
        if (dec_adrp(w, pc, &tgt, &reg)) {
            uint64_t page = tgt;
            for (int step = 1; step < 5; step++) {
                uint64_t noff = off + (uint64_t)step * 4;
                if (noff + 4 > b) break;
                int rd2, rn2; uint32_t imm2;
                if (!dec_add_x_imm(rd32(mo, noff), &rd2, &rn2, &imm2)) continue;
                if (rn2 != reg) continue;
                uint64_t va = page + imm2;
                if (in_text_va(mo, va)) {
                    uint64_t fo;
                    if (va_to_file(mo, va, &fo)) uv_push(out, fo);
                }
            }
        }
        uint64_t bt;
        if (dec_b(w, pc, &bt) && in_text_va(mo, bt)) {
            uint64_t fo;
            if (va_to_file(mo, bt, &fo)) uv_push(out, fo);
        }
        if (dec_bl(w, pc, &bt) && in_text_va(mo, bt)) {
            uint64_t fo;
            if (va_to_file(mo, bt, &fo)) uv_push(out, fo);
        }
    }
}

static uint64_t follow_thunk(mo_t *mo, uint64_t target, int max_depth)
{
    uint64_t seen[8];
    int nseen = 0;
    uint64_t cur = target;

    for (int d = 0; d < max_depth; d++) {
        int dup = 0;
        for (int i = 0; i < nseen; i++) if (seen[i] == cur) dup = 1;
        if (dup) break;
        if (nseen < 8) seen[nseen++] = cur;

        uint64_t pc;
        if (!file_to_va(mo, cur, &pc)) break;
        uint32_t w0 = rd32(mo, cur);

        uint64_t bt;
        if (dec_b(w0, pc, &bt) && in_text_va(mo, bt)) {
            uint64_t nxt;
            if (va_to_file(mo, bt, &nxt)) { cur = nxt; continue; }
        }

        uint64_t page; int base_reg;
        if (dec_adrp(w0, pc, &page, &base_reg)) {
            int moved = 0;
            for (int ai = 1; ai <= 2; ai++) {
                int rd, rn; uint32_t imm;
                if (!dec_add_x_imm(rd32(mo, cur + (uint64_t)ai * 4), &rd, &rn, &imm)) continue;
                if (rn != base_reg) continue;
                int lim = ai + 3; if (lim > 4) lim = 4;
                for (int bi = ai + 1; bi <= lim; bi++) {
                    int br;
                    if (dec_br_reg(rd32(mo, cur + (uint64_t)bi * 4), &br) && br == rd) {
                        uint64_t va = page + imm;
                        if (in_text_va(mo, va)) {
                            uint64_t nxt;
                            if (va_to_file(mo, va, &nxt)) { cur = nxt; moved = 1; }
                        }
                        break;
                    }
                }
                if (moved) break;
            }
            if (moved) continue;
            break;
        }

        uint64_t lit_va; int rt;
        if (dec_ldr_x_literal(w0, pc, &lit_va, &rt)) {
            uint64_t lit_off;
            if (va_to_file(mo, lit_va, &lit_off)) {
                uint64_t ptr = rd64(mo, lit_off);
                int br;
                if (in_text_va(mo, ptr) && dec_br_reg(rd32(mo, cur + 4), &br) && br == rt) {
                    uint64_t nxt;
                    if (va_to_file(mo, ptr, &nxt)) { cur = nxt; continue; }
                }
            }
        }
        break;
    }
    return cur;
}

static void expand_branch_targets(mo_t *mo, uint64_t target, u64vec *out)
{
    uint64_t first = follow_thunk(mo, target, 5);
    uv_push(out, first);

    uint64_t fstart = first;
    if (mo->nstarts) {
        uint64_t s;
        if (start_containing(mo, first, &s)) fstart = s;
    }
    uint64_t adj = fstart;
    uint64_t end = func_bounds(mo, fstart, &adj);
    fstart = adj;
    if (end > fstart + 0x80) end = fstart + 0x80;

    for (uint64_t off = fstart; off + 4 <= end; off += 4) {
        uint64_t pc;
        if (!file_to_va(mo, off, &pc)) break;
        uint32_t w = rd32(mo, off);
        uint64_t va;
        if (dec_b(w, pc, &va) && in_text_va(mo, va)) {
            uint64_t fo;
            if (va_to_file(mo, va, &fo)) uv_push(out, follow_thunk(mo, fo, 5));
        }
        if (dec_bl(w, pc, &va) && in_text_va(mo, va)) {
            uint64_t fo;
            if (va_to_file(mo, va, &fo)) uv_push(out, follow_thunk(mo, fo, 5));
        }
    }
}

/* ---------------- strategies ---------------- */

static void named_candidates(mo_t *mo, candvec *out)
{
    for (int a = 0; a < 2; a++) {
        const char *anchor = NAME_ANCHORS[a];
        size_t alen = strlen(anchor) + 1;   /* include trailing NUL like python */
        const uint8_t *p = mo->mm;
        size_t remain = mo->len;

        while (remain >= alen) {
            const uint8_t *hit = memmem(p, remain, anchor, alen);
            if (!hit) break;
            uint64_t string_off = (uint64_t)(hit - mo->mm);

            u64vec xrefs = {0};
            find_string_xrefs(mo, string_off, &xrefs);
            for (size_t i = 0; i < xrefs.n; i++) {
                u64vec raw = {0};
                collect_code_targets_near(mo, xrefs.v[i], &raw);
                for (size_t j = 0; j < raw.n; j++) {
                    u64vec targets = {0};
                    expand_branch_targets(mo, raw.v[j], &targets);
                    for (size_t k = 0; k < targets.n; k++) {
                        uint64_t fs;
                        if (mo->nstarts) {
                            if (!start_containing(mo, targets.v[k], &fs)) continue;
                        } else {
                            fs = targets.v[k];
                        }
                        mo_cand c;
                        if (!score_at(mo, fs, &c)) continue;
                        c.base_score = c.score;
                        c.score += 42;
                        char tmp[64];
                        snprintf(tmp, sizeof(tmp), "named-registration:%s", anchor);
                        app_why(c.why, sizeof(c.why), tmp);
                        int idx = cv_find(out, c.off);
                        if (idx < 0) cv_push(out, &c);
                        else if (c.score > out->v[idx].score) out->v[idx] = c;
                    }
                    free(targets.v);
                }
                free(raw.v);
            }
            free(xrefs.v);

            p = hit + 1;
            remain = mo->len - (size_t)(p - mo->mm);
        }
    }
    qsort(out->v, out->n, sizeof(*out->v), cmp_cand);
}

static void structural_candidates(mo_t *mo, candvec *out)
{
    for (size_t i = 0; i < mo->nstarts; i++) {
        mo_cand c;
        if (!score_at(mo, mo->starts[i], &c)) continue;
        int strong = 0;
        if (strstr(c.why, "TechStack-return-shape")) strong = 1;
        if (!strong && strstr(c.why, "branched-TechStack-shape") && strstr(c.why, "LDR-X0+30")) strong = 1;
        if (!strong && strstr(c.why, "legacy-direct-JsonUI-shape") && strstr(c.why, "known-prologue")) strong = 1;
        if (!strong) continue;
        if (!cv_push(out, &c)) return;
    }
    qsort(out->v, out->n, sizeof(*out->v), cmp_cand);
}

/* ---------------- public API ---------------- */

static int parse_slice(mo_t *mo, const uint8_t *base, size_t len)
{
    if (len < 32) return -1;
    uint32_t magic;
    memcpy(&magic, base, 4);
    if (magic != 0xFEEDFACFu) return -2;

    mo->mm = base;
    mo->len = len;

    uint32_t ncmds, sizeofcmds;
    memcpy(&ncmds, base + 16, 4);
    memcpy(&sizeofcmds, base + 20, 4);

    uint64_t off = 32;
    uint64_t end_cmds = 32 + (uint64_t)sizeofcmds;
    if (end_cmds > len) end_cmds = len;

    int have_text_seg = 0;
    for (uint32_t i = 0; i < ncmds; i++) {
        if (off + 8 > end_cmds) break;
        uint32_t cmd, cmdsize;
        memcpy(&cmd, base + off, 4);
        memcpy(&cmdsize, base + off + 4, 4);
        if (cmdsize < 8 || off + cmdsize > len) break;

        if (cmd == LC_SEGMENT_64 && cmdsize >= 72 && mo->nsegs < MO_MAX_SEGS) {
            mo_seg *s = &mo->segs[mo->nsegs++];
            memcpy(s->name, base + off + 8, 16);
            s->name[16] = 0;
            if (memcmp(s->name, SEG_TEXT_NAME, 16) == 0) { /* handled below */ }
            memcpy(&s->vmaddr,   base + off + 24, 8);
            memcpy(&s->vmsize,   base + off + 32, 8);
            memcpy(&s->fileoff,  base + off + 40, 8);
            memcpy(&s->filesize, base + off + 48, 8);
            memcpy(&s->maxprot,  base + off + 56, 4);
            memcpy(&s->initprot, base + off + 60, 4);
            if (memcmp(s->name, SEG_TEXT_NAME, 16) == 0) {
                mo->image_base = s->vmaddr;
                have_text_seg = 1;
            }

            uint32_t nsects;
            memcpy(&nsects, base + off + 64, 4);
            uint64_t sec_off = off + 72;
            for (uint32_t k = 0; k < nsects && sec_off + 80 <= off + cmdsize; k++, sec_off += 80) {
                char sect[17], seg[17];
                memcpy(sect, base + sec_off, 16); sect[16] = 0;
                memcpy(seg, base + sec_off + 16, 16); seg[16] = 0;
                uint64_t addr, size;
                uint32_t foff;
                memcpy(&addr, base + sec_off + 32, 8);
                memcpy(&size, base + sec_off + 40, 8);
                memcpy(&foff, base + sec_off + 48, 4);
                if (memcmp(seg, SEG_TEXT_NAME, 16) == 0 && memcmp(sect, SECT_TEXT_NAME, 16) == 0) {
                    mo->text_va = addr;
                    mo->text_off = foff;
                    mo->text_size = size;
                }
            }
        } else if (cmd == LC_FUNCTION_STARTS && cmdsize >= 16) {
            memcpy(&mo->fs_off, base + off + 8, 4);
            memcpy(&mo->fs_size, base + off + 12, 4);
            mo->has_fs = 1;
        }
        off += cmdsize;
    }

    if (mo->nsegs == 0) return -3;
    if (!have_text_seg) {
        uint64_t best = 0; int found = 0;
        for (int i = 0; i < mo->nsegs; i++) {
            if (!found || mo->segs[i].vmaddr < best) { best = mo->segs[i].vmaddr; found = 1; }
        }
        mo->image_base = best;
    }
    if (mo->text_size == 0) {
        for (int i = 0; i < mo->nsegs; i++) {
            if ((mo->segs[i].initprot & 0x4) && mo->segs[i].filesize) {
                mo->text_va = mo->segs[i].vmaddr;
                mo->text_off = mo->segs[i].fileoff;
                mo->text_size = mo->segs[i].filesize;
                break;
            }
        }
        if (mo->text_size == 0) return -4;
    }
    return 0;
}

static void parse_function_starts(mo_t *mo)
{
    if (!mo->has_fs || mo->fs_size == 0) return;
    uint64_t pos = mo->fs_off;
    uint64_t end = pos + mo->fs_size;
    if (end > mo->len) end = mo->len;
    uint64_t current = mo->image_base;

    size_t cap = 1024, n = 0;
    uint64_t *arr = malloc(cap * sizeof(uint64_t));
    if (!arr) return;

    while (pos < end) {
        uint64_t value = 0;
        int shift = 0;
        while (pos < end) {
            uint8_t b = mo->mm[pos++];
            value |= (uint64_t)(b & 0x7F) << shift;
            if (!(b & 0x80)) break;
            shift += 7;
            if (shift > 63) { free(arr); return; }
        }
        if (value == 0) break;
        current += value;
        uint64_t foff;
        if (va_to_file(mo, current, &foff) && in_text_file(mo, foff)) {
            if (n == cap) {
                cap *= 2;
                uint64_t *p = realloc(arr, cap * sizeof(uint64_t));
                if (!p) { free(arr); return; }
                arr = p;
            }
            arr[n++] = foff;
        }
    }

    /* sort + dedupe */
    qsort(arr, n, sizeof(uint64_t), cmp_u64);
    size_t m = 0;
    for (size_t i = 0; i < n; i++) {
        if (m == 0 || arr[m - 1] != arr[i]) arr[m++] = arr[i];
    }
    mo->starts = arr;
    mo->nstarts = m;
}

int mo_open(mo_t *mo, const char *path, int *fd_out, char *err, size_t errlen)
{
    memset(mo, 0, sizeof(*mo));
    int fd = open(path, O_RDWR);
    if (fd < 0) { seterr(err, errlen, strerror(errno)); return -1; }

    struct stat st;
    if (fstat(fd, &st) != 0) { close(fd); seterr(err, errlen, "fstat failed"); return -1; }
    size_t len = (size_t)st.st_size;
    if (len < 32) { close(fd); seterr(err, errlen, "file too small"); return -1; }

    void *map = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) { close(fd); seterr(err, errlen, "mmap failed"); return -1; }

    const uint8_t *base = map;
    size_t slice_len = len;

    uint32_t magic;
    memcpy(&magic, base, 4);
    if (magic == 0xCAFEBABEu) {          /* fat, big endian */
        uint32_t nfat;
        nfat = (base[4] << 24) | (base[5] << 16) | (base[6] << 8) | base[7];
        int chosen = -1;
        for (uint32_t i = 0; i < nfat; i++) {
            const uint8_t *e = base + 8 + i * 20;
            uint32_t cputype = (e[0] << 24) | (e[1] << 16) | (e[2] << 8) | e[3];
            uint32_t offset  = (e[8] << 24) | (e[9] << 16) | (e[10] << 8) | e[11];
            uint32_t size    = (e[12] << 24) | (e[13] << 16) | (e[14] << 8) | e[15];
            if (cputype == CPU_TYPE_ARM64 && (uint64_t)offset + size <= len) { chosen = (int)i; break; }
        }
        if (chosen < 0) { munmap(map, len); close(fd); seterr(err, errlen, "no arm64 slice in fat binary"); return -1; }
        const uint8_t *e = base + 8 + chosen * 20;
        uint32_t offset = (e[8] << 24) | (e[9] << 16) | (e[10] << 8) | e[11];
        uint32_t size   = (e[12] << 24) | (e[13] << 16) | (e[14] << 8) | e[15];
        base = map + offset;
        slice_len = size;
    }

    int rc = parse_slice(mo, base, slice_len);
    mo->map_base = map;
    mo->map_len = len;
    if (rc != 0) {
        munmap(map, len);
        close(fd);
        if (rc == -2) seterr(err, errlen, "not an arm64 Mach-O (magic mismatch)");
        else if (rc == -4) seterr(err, errlen, "no executable segment");
        else seterr(err, errlen, "malformed Mach-O");
        return -1;
    }
    parse_function_starts(mo);
    *fd_out = fd;
    return 0;
}

void mo_close(mo_t *mo, int fd)
{
    if (mo->map_base) munmap(mo->map_base, mo->map_len);
    free(mo->starts);
    mo->starts = NULL;
    mo->nstarts = 0;
    if (fd >= 0) close(fd);
    memset(mo, 0, sizeof(*mo));
}

int mo_locate(mo_t *mo, mo_cand *out, char *err, size_t errlen)
{
    candvec named = {0}, structural = {0};
    named_candidates(mo, &named);

    candvec good_named = {0};
    for (size_t i = 0; i < named.n; i++) {
        if (named.v[i].base_score >= NAMED_MIN_SCORE) cv_push(&good_named, &named.v[i]);
    }

    if (good_named.n > 0) {
        if (good_named.n == 1 || good_named.v[0].score - good_named.v[1].score >= 10) {
            *out = good_named.v[0];
            snprintf(out->method, sizeof(out->method), "named-registration");
            free(good_named.v); free(named.v);
            return 0;
        }
    }

    structural_candidates(mo, &structural);
    if (structural.n > 0) {
        if (structural.n == 1 || structural.v[0].score - structural.v[1].score >= STRUCT_MIN_MARGIN) {
            if (structural.v[0].score >= STRUCT_MIN_SCORE) {
                *out = structural.v[0];
                snprintf(out->method, sizeof(out->method), "LC_FUNCTION_STARTS-structural");
                free(structural.v); free(good_named.v); free(named.v);
                return 0;
            }
        }
    }

    seterr(err, errlen, "ambiguous-or-unsupported: function not identified");
    free(structural.v); free(good_named.v); free(named.v);
    return -1;
}

int mo_locate_and_patch(mo_t *mo, mo_cand *out, char *err, size_t errlen)
{
    if (mo_locate(mo, out, err, errlen) != 0) return -1;
    if (out->off + 8 > mo->len) { seterr(err, errlen, "patch offset out of range"); return -1; }
    memcpy((void *)(mo->mm + out->off), PATCH, 8);
    return 0;
}
