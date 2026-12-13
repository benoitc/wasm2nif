/* Copyright (c) 2026 Benoit Chesneau.
 * SPDX-License-Identifier: Apache-2.0
 */
/* wasm2nif_simd.h - Portable C11 Wasm 2.0 SIMD128 helpers for wasm2nif.
 * Included only by modules that use v128 instructions. Zero UB under UBSan.
 */
#ifndef WASM2NIF_SIMD_H
#define WASM2NIF_SIMD_H

#include "wasm2nif_rt.h"

static inline w2n_v128_t w2n_v128_zero(void) {
    w2n_v128_t r;
    r.u64[0] = 0ULL;
    r.u64[1] = 0ULL;
    return r;
}

/* ----------------------------------------------------------- SIMD memory */

static inline w2n_v128_t w2n_v128_load8x8_s(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off) {
    const uint8_t *p = w2n_mem_ptr(rt, m, a, off, 8);
    w2n_v128_t r;
    for (int i = 0; i < 8; i++) r.i16[i] = (int16_t)(int8_t)p[i];
    return r;
}
static inline w2n_v128_t w2n_v128_load8x8_u(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off) {
    const uint8_t *p = w2n_mem_ptr(rt, m, a, off, 8);
    w2n_v128_t r;
    for (int i = 0; i < 8; i++) r.u16[i] = (uint16_t)p[i];
    return r;
}
static inline w2n_v128_t w2n_v128_load16x4_s(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off) {
    const uint8_t *p = w2n_mem_ptr(rt, m, a, off, 8);
    w2n_v128_t r;
    for (int i = 0; i < 4; i++) {
        uint16_t u; memcpy(&u, p + i * 2, 2);
        r.i32[i] = (int32_t)(int16_t)w2n_le16(u);
    }
    return r;
}
static inline w2n_v128_t w2n_v128_load16x4_u(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off) {
    const uint8_t *p = w2n_mem_ptr(rt, m, a, off, 8);
    w2n_v128_t r;
    for (int i = 0; i < 4; i++) {
        uint16_t u; memcpy(&u, p + i * 2, 2);
        r.u32[i] = (uint32_t)w2n_le16(u);
    }
    return r;
}
static inline w2n_v128_t w2n_v128_load32x2_s(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off) {
    const uint8_t *p = w2n_mem_ptr(rt, m, a, off, 8);
    w2n_v128_t r;
    for (int i = 0; i < 2; i++) {
        uint32_t u; memcpy(&u, p + i * 4, 4);
        r.i64[i] = (int64_t)(int32_t)w2n_le32(u);
    }
    return r;
}
static inline w2n_v128_t w2n_v128_load32x2_u(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off) {
    const uint8_t *p = w2n_mem_ptr(rt, m, a, off, 8);
    w2n_v128_t r;
    for (int i = 0; i < 2; i++) {
        uint32_t u; memcpy(&u, p + i * 4, 4);
        r.u64[i] = (uint64_t)w2n_le32(u);
    }
    return r;
}
static inline w2n_v128_t w2n_v128_load8_splat(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off) {
    uint8_t v = *w2n_mem_ptr(rt, m, a, off, 1);
    w2n_v128_t r; memset(r.u8, v, 16); return r;
}
static inline w2n_v128_t w2n_v128_load16_splat(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off) {
    uint16_t v = (uint16_t)w2n_load_u16(rt, m, a, off);
    w2n_v128_t r; for (int i = 0; i < 8; i++) r.u16[i] = v; return r;
}
static inline w2n_v128_t w2n_v128_load32_splat(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off) {
    uint32_t v = w2n_load_u32(rt, m, a, off);
    w2n_v128_t r; for (int i = 0; i < 4; i++) r.u32[i] = v; return r;
}
static inline w2n_v128_t w2n_v128_load64_splat(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off) {
    uint64_t v = w2n_load_u64(rt, m, a, off);
    w2n_v128_t r; r.u64[0] = v; r.u64[1] = v; return r;
}
static inline w2n_v128_t w2n_v128_load32_zero(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off) {
    w2n_v128_t r = w2n_v128_zero();
    r.u32[0] = w2n_load_u32(rt, m, a, off);
    return r;
}
static inline w2n_v128_t w2n_v128_load64_zero(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off) {
    w2n_v128_t r = w2n_v128_zero();
    r.u64[0] = w2n_load_u64(rt, m, a, off);
    return r;
}
static inline w2n_v128_t w2n_v128_load8_lane(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off, w2n_v128_t v, int lane) {
    v.u8[lane] = *w2n_mem_ptr(rt, m, a, off, 1); return v;
}
static inline w2n_v128_t w2n_v128_load16_lane(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off, w2n_v128_t v, int lane) {
    v.u16[lane] = (uint16_t)w2n_load_u16(rt, m, a, off); return v;
}
static inline w2n_v128_t w2n_v128_load32_lane(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off, w2n_v128_t v, int lane) {
    v.u32[lane] = w2n_load_u32(rt, m, a, off); return v;
}
static inline w2n_v128_t w2n_v128_load64_lane(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint64_t off, w2n_v128_t v, int lane) {
    v.u64[lane] = w2n_load_u64(rt, m, a, off); return v;
}
static inline void w2n_v128_store8_lane(w2n_rt_t *rt, w2n_mem_t *m, uint32_t a, uint64_t off, w2n_v128_t v, int lane) {
    w2n_store_u8(rt, m, a, off, v.u8[lane]);
}
static inline void w2n_v128_store16_lane(w2n_rt_t *rt, w2n_mem_t *m, uint32_t a, uint64_t off, w2n_v128_t v, int lane) {
    w2n_store_u16(rt, m, a, off, v.u16[lane]);
}
static inline void w2n_v128_store32_lane(w2n_rt_t *rt, w2n_mem_t *m, uint32_t a, uint64_t off, w2n_v128_t v, int lane) {
    w2n_store_u32(rt, m, a, off, v.u32[lane]);
}
static inline void w2n_v128_store64_lane(w2n_rt_t *rt, w2n_mem_t *m, uint32_t a, uint64_t off, w2n_v128_t v, int lane) {
    w2n_store_u64(rt, m, a, off, v.u64[lane]);
}

/* ------------------------------------------- shuffle, swizzle, splat, lane */

static inline w2n_v128_t w2n_i8x16_shuffle(w2n_v128_t a, w2n_v128_t b,
                                           uint8_t l0, uint8_t l1, uint8_t l2, uint8_t l3,
                                           uint8_t l4, uint8_t l5, uint8_t l6, uint8_t l7,
                                           uint8_t l8, uint8_t l9, uint8_t l10, uint8_t l11,
                                           uint8_t l12, uint8_t l13, uint8_t l14, uint8_t l15) {
    uint8_t idx[16] = {l0,l1,l2,l3,l4,l5,l6,l7,l8,l9,l10,l11,l12,l13,l14,l15};
    w2n_v128_t r;
    for (int i = 0; i < 16; i++) r.u8[i] = idx[i] < 16 ? a.u8[idx[i]] : b.u8[idx[i] - 16];
    return r;
}
static inline w2n_v128_t w2n_i8x16_swizzle(w2n_v128_t a, w2n_v128_t s) {
    w2n_v128_t r;
    for (int i = 0; i < 16; i++) r.u8[i] = s.u8[i] < 16 ? a.u8[s.u8[i]] : 0u;
    return r;
}
static inline w2n_v128_t w2n_i8x16_splat(uint32_t v) { w2n_v128_t r; memset(r.u8, (uint8_t)v, 16); return r; }
static inline w2n_v128_t w2n_i16x8_splat(uint32_t v) { w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i]=(uint16_t)v; return r; }
static inline w2n_v128_t w2n_i32x4_splat(uint32_t v) { w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i]=v; return r; }
static inline w2n_v128_t w2n_i64x2_splat(uint64_t v) { w2n_v128_t r; r.u64[0]=v; r.u64[1]=v; return r; }
static inline w2n_v128_t w2n_f32x4_splat(float v) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=v; return r; }
static inline w2n_v128_t w2n_f64x2_splat(double v) { w2n_v128_t r; r.f64[0]=v; r.f64[1]=v; return r; }

static inline w2n_v128_t w2n_i8x16_replace_lane(w2n_v128_t v, uint32_t x, int l) { v.u8[l]=(uint8_t)x; return v; }
static inline w2n_v128_t w2n_i16x8_replace_lane(w2n_v128_t v, uint32_t x, int l) { v.u16[l]=(uint16_t)x; return v; }
static inline w2n_v128_t w2n_i32x4_replace_lane(w2n_v128_t v, uint32_t x, int l) { v.u32[l]=x; return v; }
static inline w2n_v128_t w2n_i64x2_replace_lane(w2n_v128_t v, uint64_t x, int l) { v.u64[l]=x; return v; }
static inline w2n_v128_t w2n_f32x4_replace_lane(w2n_v128_t v, float x, int l) { v.f32[l]=x; return v; }
static inline w2n_v128_t w2n_f64x2_replace_lane(w2n_v128_t v, double x, int l) { v.f64[l]=x; return v; }

/* --------------------------------------------------------------- bitwise */

static inline w2n_v128_t w2n_v128_not(w2n_v128_t a) {
    w2n_v128_t r; r.u64[0] = ~a.u64[0]; r.u64[1] = ~a.u64[1]; return r;
}
static inline w2n_v128_t w2n_v128_and(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; r.u64[0] = a.u64[0] & b.u64[0]; r.u64[1] = a.u64[1] & b.u64[1]; return r;
}
static inline w2n_v128_t w2n_v128_andnot(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; r.u64[0] = a.u64[0] & ~b.u64[0]; r.u64[1] = a.u64[1] & ~b.u64[1]; return r;
}
static inline w2n_v128_t w2n_v128_or(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; r.u64[0] = a.u64[0] | b.u64[0]; r.u64[1] = a.u64[1] | b.u64[1]; return r;
}
static inline w2n_v128_t w2n_v128_xor(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; r.u64[0] = a.u64[0] ^ b.u64[0]; r.u64[1] = a.u64[1] ^ b.u64[1]; return r;
}
static inline w2n_v128_t w2n_v128_bitselect(w2n_v128_t v1, w2n_v128_t v2, w2n_v128_t c) {
    w2n_v128_t r;
    r.u64[0] = (v1.u64[0] & c.u64[0]) | (v2.u64[0] & ~c.u64[0]);
    r.u64[1] = (v1.u64[1] & c.u64[1]) | (v2.u64[1] & ~c.u64[1]);
    return r;
}
static inline uint32_t w2n_v128_any_true(w2n_v128_t a) {
    return (a.u64[0] | a.u64[1]) != 0ULL ? 1u : 0u;
}

/* ----------------------------------------------------------- comparisons */

#define W2N_SIMD_CMP(name, n, fld, maskt, all1, op) \
    static inline w2n_v128_t w2n_##name(w2n_v128_t a, w2n_v128_t b) { \
        w2n_v128_t r; \
        for (int i = 0; i < (n); i++) r.maskt[i] = (a.fld[i] op b.fld[i]) ? (all1) : 0; \
        return r; \
    }

W2N_SIMD_CMP(i8x16_eq,   16, u8,  u8,  0xFFu, ==) W2N_SIMD_CMP(i8x16_ne,   16, u8,  u8,  0xFFu, !=)
W2N_SIMD_CMP(i8x16_lt_s, 16, i8,  u8,  0xFFu, <)  W2N_SIMD_CMP(i8x16_lt_u, 16, u8,  u8,  0xFFu, <)
W2N_SIMD_CMP(i8x16_gt_s, 16, i8,  u8,  0xFFu, >)  W2N_SIMD_CMP(i8x16_gt_u, 16, u8,  u8,  0xFFu, >)
W2N_SIMD_CMP(i8x16_le_s, 16, i8,  u8,  0xFFu, <=) W2N_SIMD_CMP(i8x16_le_u, 16, u8,  u8,  0xFFu, <=)
W2N_SIMD_CMP(i8x16_ge_s, 16, i8,  u8,  0xFFu, >=) W2N_SIMD_CMP(i8x16_ge_u, 16, u8,  u8,  0xFFu, >=)

W2N_SIMD_CMP(i16x8_eq,   8,  u16, u16, 0xFFFFu, ==) W2N_SIMD_CMP(i16x8_ne,   8,  u16, u16, 0xFFFFu, !=)
W2N_SIMD_CMP(i16x8_lt_s, 8,  i16, u16, 0xFFFFu, <)  W2N_SIMD_CMP(i16x8_lt_u, 8,  u16, u16, 0xFFFFu, <)
W2N_SIMD_CMP(i16x8_gt_s, 8,  i16, u16, 0xFFFFu, >)  W2N_SIMD_CMP(i16x8_gt_u, 8,  u16, u16, 0xFFFFu, >)
W2N_SIMD_CMP(i16x8_le_s, 8,  i16, u16, 0xFFFFu, <=) W2N_SIMD_CMP(i16x8_le_u, 8,  u16, u16, 0xFFFFu, <=)
W2N_SIMD_CMP(i16x8_ge_s, 8,  i16, u16, 0xFFFFu, >=) W2N_SIMD_CMP(i16x8_ge_u, 8,  u16, u16, 0xFFFFu, >=)

W2N_SIMD_CMP(i32x4_eq,   4,  u32, u32, 0xFFFFFFFFu, ==) W2N_SIMD_CMP(i32x4_ne,   4,  u32, u32, 0xFFFFFFFFu, !=)
W2N_SIMD_CMP(i32x4_lt_s, 4,  i32, u32, 0xFFFFFFFFu, <)  W2N_SIMD_CMP(i32x4_lt_u, 4,  u32, u32, 0xFFFFFFFFu, <)
W2N_SIMD_CMP(i32x4_gt_s, 4,  i32, u32, 0xFFFFFFFFu, >)  W2N_SIMD_CMP(i32x4_gt_u, 4,  u32, u32, 0xFFFFFFFFu, >)
W2N_SIMD_CMP(i32x4_le_s, 4,  i32, u32, 0xFFFFFFFFu, <=) W2N_SIMD_CMP(i32x4_le_u, 4,  u32, u32, 0xFFFFFFFFu, <=)
W2N_SIMD_CMP(i32x4_ge_s, 4,  i32, u32, 0xFFFFFFFFu, >=) W2N_SIMD_CMP(i32x4_ge_u, 4,  u32, u32, 0xFFFFFFFFu, >=)

W2N_SIMD_CMP(i64x2_eq,   2,  u64, u64, 0xFFFFFFFFFFFFFFFFULL, ==) W2N_SIMD_CMP(i64x2_ne,   2,  u64, u64, 0xFFFFFFFFFFFFFFFFULL, !=)
W2N_SIMD_CMP(i64x2_lt_s, 2,  i64, u64, 0xFFFFFFFFFFFFFFFFULL, <)  W2N_SIMD_CMP(i64x2_gt_s, 2,  i64, u64, 0xFFFFFFFFFFFFFFFFULL, >)
W2N_SIMD_CMP(i64x2_le_s, 2,  i64, u64, 0xFFFFFFFFFFFFFFFFULL, <=) W2N_SIMD_CMP(i64x2_ge_s, 2,  i64, u64, 0xFFFFFFFFFFFFFFFFULL, >=)

W2N_SIMD_CMP(f32x4_eq,   4,  f32, u32, 0xFFFFFFFFu, ==) W2N_SIMD_CMP(f32x4_ne,   4,  f32, u32, 0xFFFFFFFFu, !=)
W2N_SIMD_CMP(f32x4_lt,   4,  f32, u32, 0xFFFFFFFFu, <)  W2N_SIMD_CMP(f32x4_gt,   4,  f32, u32, 0xFFFFFFFFu, >)
W2N_SIMD_CMP(f32x4_le,   4,  f32, u32, 0xFFFFFFFFu, <=) W2N_SIMD_CMP(f32x4_ge,   4,  f32, u32, 0xFFFFFFFFu, >=)

W2N_SIMD_CMP(f64x2_eq,   2,  f64, u64, 0xFFFFFFFFFFFFFFFFULL, ==) W2N_SIMD_CMP(f64x2_ne,   2,  f64, u64, 0xFFFFFFFFFFFFFFFFULL, !=)
W2N_SIMD_CMP(f64x2_lt,   2,  f64, u64, 0xFFFFFFFFFFFFFFFFULL, <)  W2N_SIMD_CMP(f64x2_gt,   2,  f64, u64, 0xFFFFFFFFFFFFFFFFULL, >)
W2N_SIMD_CMP(f64x2_le,   2,  f64, u64, 0xFFFFFFFFFFFFFFFFULL, <=) W2N_SIMD_CMP(f64x2_ge,   2,  f64, u64, 0xFFFFFFFFFFFFFFFFULL, >=)

/* ----------------------------------------------------- integer lane ops */

static inline int8_t w2n_sat_i8(int32_t v) { return v < -128 ? -128 : (v > 127 ? 127 : (int8_t)v); }
static inline uint8_t w2n_sat_u8(int32_t v) { return v < 0 ? 0u : (v > 255 ? 255u : (uint8_t)v); }
static inline int16_t w2n_sat_i16(int32_t v) { return v < -32768 ? -32768 : (v > 32767 ? 32767 : (int16_t)v); }
static inline uint16_t w2n_sat_u16(int32_t v) { return v < 0 ? 0u : (v > 65535 ? 65535u : (uint16_t)v); }

static inline uint8_t w2n_shr_s8(uint8_t a, uint32_t s) {
    s &= 7u; return s == 0 ? a : (uint8_t)((a >> s) | ((a & 0x80u) ? (0xFFu << (8u - s)) : 0u));
}
static inline uint16_t w2n_shr_s16(uint16_t a, uint32_t s) {
    s &= 15u; return s == 0 ? a : (uint16_t)((a >> s) | ((a & 0x8000u) ? (0xFFFFu << (16u - s)) : 0u));
}

/* i8x16 */
static inline w2n_v128_t w2n_i8x16_abs(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.u8[i] = a.i8[i] < 0 ? (uint8_t)(0u - a.u8[i]) : a.u8[i]; return r;
}
static inline w2n_v128_t w2n_i8x16_neg(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.u8[i] = (uint8_t)(0u - a.u8[i]); return r;
}
static inline w2n_v128_t w2n_i8x16_popcnt(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.u8[i] = (uint8_t)__builtin_popcount((unsigned int)a.u8[i]); return r;
}
static inline uint32_t w2n_i8x16_all_true(w2n_v128_t a) {
    for (int i = 0; i < 16; i++) {
        if (a.u8[i] == 0) return 0u;
    }
    return 1u;
}
static inline uint32_t w2n_i8x16_bitmask(w2n_v128_t a) {
    uint32_t m = 0; for (int i=0;i<16;i++) if (a.u8[i] & 0x80u) m |= (1u << i); return m;
}
static inline w2n_v128_t w2n_i8x16_narrow_i16x8_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r;
    for (int i=0;i<8;i++) { r.i8[i] = w2n_sat_i8(a.i16[i]); r.i8[i+8] = w2n_sat_i8(b.i16[i]); }
    return r;
}
static inline w2n_v128_t w2n_i8x16_narrow_i16x8_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r;
    for (int i=0;i<8;i++) { r.u8[i] = w2n_sat_u8(a.i16[i]); r.u8[i+8] = w2n_sat_u8(b.i16[i]); }
    return r;
}
static inline w2n_v128_t w2n_i8x16_shl(w2n_v128_t a, uint32_t s) {
    s &= 7u; w2n_v128_t r; for (int i=0;i<16;i++) r.u8[i] = (uint8_t)((uint32_t)a.u8[i] << s); return r;
}
static inline w2n_v128_t w2n_i8x16_shr_s(w2n_v128_t a, uint32_t s) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.u8[i] = w2n_shr_s8(a.u8[i], s); return r;
}
static inline w2n_v128_t w2n_i8x16_shr_u(w2n_v128_t a, uint32_t s) {
    s &= 7u; w2n_v128_t r; for (int i=0;i<16;i++) r.u8[i] = (uint8_t)(a.u8[i] >> s); return r;
}
static inline w2n_v128_t w2n_i8x16_add(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.u8[i] = (uint8_t)(a.u8[i] + b.u8[i]); return r;
}
static inline w2n_v128_t w2n_i8x16_add_sat_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.i8[i] = w2n_sat_i8((int32_t)a.i8[i] + (int32_t)b.i8[i]); return r;
}
static inline w2n_v128_t w2n_i8x16_add_sat_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.u8[i] = w2n_sat_u8((int32_t)a.u8[i] + (int32_t)b.u8[i]); return r;
}
static inline w2n_v128_t w2n_i8x16_sub(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.u8[i] = (uint8_t)(a.u8[i] - b.u8[i]); return r;
}
static inline w2n_v128_t w2n_i8x16_sub_sat_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.i8[i] = w2n_sat_i8((int32_t)a.i8[i] - (int32_t)b.i8[i]); return r;
}
static inline w2n_v128_t w2n_i8x16_sub_sat_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.u8[i] = w2n_sat_u8((int32_t)a.u8[i] - (int32_t)b.u8[i]); return r;
}
static inline w2n_v128_t w2n_i8x16_min_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.i8[i] = a.i8[i] < b.i8[i] ? a.i8[i] : b.i8[i]; return r;
}
static inline w2n_v128_t w2n_i8x16_min_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.u8[i] = a.u8[i] < b.u8[i] ? a.u8[i] : b.u8[i]; return r;
}
static inline w2n_v128_t w2n_i8x16_max_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.i8[i] = a.i8[i] > b.i8[i] ? a.i8[i] : b.i8[i]; return r;
}
static inline w2n_v128_t w2n_i8x16_max_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.u8[i] = a.u8[i] > b.u8[i] ? a.u8[i] : b.u8[i]; return r;
}
static inline w2n_v128_t w2n_i8x16_avgr_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<16;i++) r.u8[i] = (uint8_t)(((uint32_t)a.u8[i] + (uint32_t)b.u8[i] + 1u) >> 1); return r;
}

/* i16x8 */
static inline w2n_v128_t w2n_i16x8_extadd_pairwise_i8x16_s(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.i16[i] = (int16_t)((int32_t)a.i8[2*i] + (int32_t)a.i8[2*i+1]); return r;
}
static inline w2n_v128_t w2n_i16x8_extadd_pairwise_i8x16_u(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = (uint16_t)((uint32_t)a.u8[2*i] + (uint32_t)a.u8[2*i+1]); return r;
}
static inline w2n_v128_t w2n_i16x8_abs(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = a.i16[i] < 0 ? (uint16_t)(0u - a.u16[i]) : a.u16[i]; return r;
}
static inline w2n_v128_t w2n_i16x8_neg(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = (uint16_t)(0u - a.u16[i]); return r;
}
static inline w2n_v128_t w2n_i16x8_q15mulr_sat_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r;
    for (int i=0;i<8;i++) {
        uint32_t prod = (uint32_t)((int32_t)a.i16[i] * (int32_t)b.i16[i] + 0x4000);
        r.i16[i] = w2n_sat_i16((int32_t)w2n_i32_shr_s(prod, 15));
    }
    return r;
}
static inline uint32_t w2n_i16x8_all_true(w2n_v128_t a) {
    for (int i = 0; i < 8; i++) {
        if (a.u16[i] == 0) return 0u;
    }
    return 1u;
}
static inline uint32_t w2n_i16x8_bitmask(w2n_v128_t a) {
    uint32_t m = 0; for (int i=0;i<8;i++) if (a.u16[i] & 0x8000u) m |= (1u << i); return m;
}
static inline w2n_v128_t w2n_i16x8_narrow_i32x4_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r;
    for (int i=0;i<4;i++) { r.i16[i] = w2n_sat_i16(a.i32[i]); r.i16[i+4] = w2n_sat_i16(b.i32[i]); }
    return r;
}
static inline w2n_v128_t w2n_i16x8_narrow_i32x4_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r;
    for (int i=0;i<4;i++) { r.u16[i] = w2n_sat_u16(a.i32[i]); r.u16[i+4] = w2n_sat_u16(b.i32[i]); }
    return r;
}
static inline w2n_v128_t w2n_i16x8_extend_low_i8x16_s(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.i16[i] = (int16_t)a.i8[i]; return r;
}
static inline w2n_v128_t w2n_i16x8_extend_high_i8x16_s(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.i16[i] = (int16_t)a.i8[i+8]; return r;
}
static inline w2n_v128_t w2n_i16x8_extend_low_i8x16_u(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = (uint16_t)a.u8[i]; return r;
}
static inline w2n_v128_t w2n_i16x8_extend_high_i8x16_u(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = (uint16_t)a.u8[i+8]; return r;
}
static inline w2n_v128_t w2n_i16x8_shl(w2n_v128_t a, uint32_t s) {
    s &= 15u; w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = (uint16_t)((uint32_t)a.u16[i] << s); return r;
}
static inline w2n_v128_t w2n_i16x8_shr_s(w2n_v128_t a, uint32_t s) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = w2n_shr_s16(a.u16[i], s); return r;
}
static inline w2n_v128_t w2n_i16x8_shr_u(w2n_v128_t a, uint32_t s) {
    s &= 15u; w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = (uint16_t)(a.u16[i] >> s); return r;
}
static inline w2n_v128_t w2n_i16x8_add(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = (uint16_t)(a.u16[i] + b.u16[i]); return r;
}
static inline w2n_v128_t w2n_i16x8_add_sat_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.i16[i] = w2n_sat_i16((int32_t)a.i16[i] + (int32_t)b.i16[i]); return r;
}
static inline w2n_v128_t w2n_i16x8_add_sat_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = w2n_sat_u16((int32_t)a.u16[i] + (int32_t)b.u16[i]); return r;
}
static inline w2n_v128_t w2n_i16x8_sub(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = (uint16_t)(a.u16[i] - b.u16[i]); return r;
}
static inline w2n_v128_t w2n_i16x8_sub_sat_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.i16[i] = w2n_sat_i16((int32_t)a.i16[i] - (int32_t)b.i16[i]); return r;
}
static inline w2n_v128_t w2n_i16x8_sub_sat_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = w2n_sat_u16((int32_t)a.u16[i] - (int32_t)b.u16[i]); return r;
}
static inline w2n_v128_t w2n_i16x8_mul(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = (uint16_t)((uint32_t)a.u16[i] * (uint32_t)b.u16[i]); return r;
}
static inline w2n_v128_t w2n_i16x8_min_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.i16[i] = a.i16[i] < b.i16[i] ? a.i16[i] : b.i16[i]; return r;
}
static inline w2n_v128_t w2n_i16x8_min_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = a.u16[i] < b.u16[i] ? a.u16[i] : b.u16[i]; return r;
}
static inline w2n_v128_t w2n_i16x8_max_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.i16[i] = a.i16[i] > b.i16[i] ? a.i16[i] : b.i16[i]; return r;
}
static inline w2n_v128_t w2n_i16x8_max_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = a.u16[i] > b.u16[i] ? a.u16[i] : b.u16[i]; return r;
}
static inline w2n_v128_t w2n_i16x8_avgr_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = (uint16_t)(((uint32_t)a.u16[i] + (uint32_t)b.u16[i] + 1u) >> 1); return r;
}
static inline w2n_v128_t w2n_i16x8_extmul_low_i8x16_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.i16[i] = (int16_t)((int32_t)a.i8[i] * (int32_t)b.i8[i]); return r;
}
static inline w2n_v128_t w2n_i16x8_extmul_high_i8x16_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.i16[i] = (int16_t)((int32_t)a.i8[i+8] * (int32_t)b.i8[i+8]); return r;
}
static inline w2n_v128_t w2n_i16x8_extmul_low_i8x16_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = (uint16_t)((uint32_t)a.u8[i] * (uint32_t)b.u8[i]); return r;
}
static inline w2n_v128_t w2n_i16x8_extmul_high_i8x16_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<8;i++) r.u16[i] = (uint16_t)((uint32_t)a.u8[i+8] * (uint32_t)b.u8[i+8]); return r;
}

/* i32x4 */
static inline w2n_v128_t w2n_i32x4_extadd_pairwise_i16x8_s(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.i32[i] = (int32_t)a.i16[2*i] + (int32_t)a.i16[2*i+1]; return r;
}
static inline w2n_v128_t w2n_i32x4_extadd_pairwise_i16x8_u(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = (uint32_t)a.u16[2*i] + (uint32_t)a.u16[2*i+1]; return r;
}
static inline w2n_v128_t w2n_i32x4_abs(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = a.i32[i] < 0 ? (uint32_t)(0u - a.u32[i]) : a.u32[i]; return r;
}
static inline w2n_v128_t w2n_i32x4_neg(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = 0u - a.u32[i]; return r;
}
static inline uint32_t w2n_i32x4_all_true(w2n_v128_t a) {
    for (int i = 0; i < 4; i++) {
        if (a.u32[i] == 0) return 0u;
    }
    return 1u;
}
static inline uint32_t w2n_i32x4_bitmask(w2n_v128_t a) {
    uint32_t m = 0; for (int i=0;i<4;i++) if (a.u32[i] & 0x80000000u) m |= (1u << i); return m;
}
static inline w2n_v128_t w2n_i32x4_extend_low_i16x8_s(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.i32[i] = (int32_t)a.i16[i]; return r;
}
static inline w2n_v128_t w2n_i32x4_extend_high_i16x8_s(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.i32[i] = (int32_t)a.i16[i+4]; return r;
}
static inline w2n_v128_t w2n_i32x4_extend_low_i16x8_u(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = (uint32_t)a.u16[i]; return r;
}
static inline w2n_v128_t w2n_i32x4_extend_high_i16x8_u(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = (uint32_t)a.u16[i+4]; return r;
}
static inline w2n_v128_t w2n_i32x4_shl(w2n_v128_t a, uint32_t s) {
    s &= 31u; w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = a.u32[i] << s; return r;
}
static inline w2n_v128_t w2n_i32x4_shr_s(w2n_v128_t a, uint32_t s) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = w2n_i32_shr_s(a.u32[i], s); return r;
}
static inline w2n_v128_t w2n_i32x4_shr_u(w2n_v128_t a, uint32_t s) {
    s &= 31u; w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = a.u32[i] >> s; return r;
}
static inline w2n_v128_t w2n_i32x4_add(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = a.u32[i] + b.u32[i]; return r;
}
static inline w2n_v128_t w2n_i32x4_sub(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = a.u32[i] - b.u32[i]; return r;
}
static inline w2n_v128_t w2n_i32x4_mul(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = a.u32[i] * b.u32[i]; return r;
}
static inline w2n_v128_t w2n_i32x4_min_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.i32[i] = a.i32[i] < b.i32[i] ? a.i32[i] : b.i32[i]; return r;
}
static inline w2n_v128_t w2n_i32x4_min_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = a.u32[i] < b.u32[i] ? a.u32[i] : b.u32[i]; return r;
}
static inline w2n_v128_t w2n_i32x4_max_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.i32[i] = a.i32[i] > b.i32[i] ? a.i32[i] : b.i32[i]; return r;
}
static inline w2n_v128_t w2n_i32x4_max_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = a.u32[i] > b.u32[i] ? a.u32[i] : b.u32[i]; return r;
}
static inline w2n_v128_t w2n_i32x4_dot_i16x8_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r;
    for (int i=0;i<4;i++) {
        uint32_t p0 = (uint32_t)((int32_t)a.i16[2*i] * (int32_t)b.i16[2*i]);
        uint32_t p1 = (uint32_t)((int32_t)a.i16[2*i+1] * (int32_t)b.i16[2*i+1]);
        r.u32[i] = p0 + p1;
    }
    return r;
}
static inline w2n_v128_t w2n_i32x4_extmul_low_i16x8_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.i32[i] = (int32_t)a.i16[i] * (int32_t)b.i16[i]; return r;
}
static inline w2n_v128_t w2n_i32x4_extmul_high_i16x8_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.i32[i] = (int32_t)a.i16[i+4] * (int32_t)b.i16[i+4]; return r;
}
static inline w2n_v128_t w2n_i32x4_extmul_low_i16x8_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = (uint32_t)a.u16[i] * (uint32_t)b.u16[i]; return r;
}
static inline w2n_v128_t w2n_i32x4_extmul_high_i16x8_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = (uint32_t)a.u16[i+4] * (uint32_t)b.u16[i+4]; return r;
}

/* i64x2 */
static inline w2n_v128_t w2n_i64x2_abs(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<2;i++) r.u64[i] = a.i64[i] < 0 ? (0ULL - a.u64[i]) : a.u64[i]; return r;
}
static inline w2n_v128_t w2n_i64x2_neg(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<2;i++) r.u64[i] = 0ULL - a.u64[i]; return r;
}
static inline uint32_t w2n_i64x2_all_true(w2n_v128_t a) {
    return (a.u64[0] != 0ULL && a.u64[1] != 0ULL) ? 1u : 0u;
}
static inline uint32_t w2n_i64x2_bitmask(w2n_v128_t a) {
    return ((uint32_t)(a.u64[0] >> 63) & 1u) | (((uint32_t)(a.u64[1] >> 63) & 1u) << 1);
}
static inline w2n_v128_t w2n_i64x2_extend_low_i32x4_s(w2n_v128_t a) {
    w2n_v128_t r; r.i64[0] = (int64_t)a.i32[0]; r.i64[1] = (int64_t)a.i32[1]; return r;
}
static inline w2n_v128_t w2n_i64x2_extend_high_i32x4_s(w2n_v128_t a) {
    w2n_v128_t r; r.i64[0] = (int64_t)a.i32[2]; r.i64[1] = (int64_t)a.i32[3]; return r;
}
static inline w2n_v128_t w2n_i64x2_extend_low_i32x4_u(w2n_v128_t a) {
    w2n_v128_t r; r.u64[0] = (uint64_t)a.u32[0]; r.u64[1] = (uint64_t)a.u32[1]; return r;
}
static inline w2n_v128_t w2n_i64x2_extend_high_i32x4_u(w2n_v128_t a) {
    w2n_v128_t r; r.u64[0] = (uint64_t)a.u32[2]; r.u64[1] = (uint64_t)a.u32[3]; return r;
}
static inline w2n_v128_t w2n_i64x2_shl(w2n_v128_t a, uint32_t s) {
    s &= 63u; w2n_v128_t r; r.u64[0] = a.u64[0] << s; r.u64[1] = a.u64[1] << s; return r;
}
static inline w2n_v128_t w2n_i64x2_shr_s(w2n_v128_t a, uint32_t s) {
    w2n_v128_t r; r.u64[0] = w2n_i64_shr_s(a.u64[0], s); r.u64[1] = w2n_i64_shr_s(a.u64[1], s); return r;
}
static inline w2n_v128_t w2n_i64x2_shr_u(w2n_v128_t a, uint32_t s) {
    s &= 63u; w2n_v128_t r; r.u64[0] = a.u64[0] >> s; r.u64[1] = a.u64[1] >> s; return r;
}
static inline w2n_v128_t w2n_i64x2_add(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; r.u64[0] = a.u64[0] + b.u64[0]; r.u64[1] = a.u64[1] + b.u64[1]; return r;
}
static inline w2n_v128_t w2n_i64x2_sub(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; r.u64[0] = a.u64[0] - b.u64[0]; r.u64[1] = a.u64[1] - b.u64[1]; return r;
}
static inline w2n_v128_t w2n_i64x2_mul(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; r.u64[0] = a.u64[0] * b.u64[0]; r.u64[1] = a.u64[1] * b.u64[1]; return r;
}
static inline w2n_v128_t w2n_i64x2_extmul_low_i32x4_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; r.i64[0] = (int64_t)a.i32[0] * (int64_t)b.i32[0]; r.i64[1] = (int64_t)a.i32[1] * (int64_t)b.i32[1]; return r;
}
static inline w2n_v128_t w2n_i64x2_extmul_high_i32x4_s(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; r.i64[0] = (int64_t)a.i32[2] * (int64_t)b.i32[2]; r.i64[1] = (int64_t)a.i32[3] * (int64_t)b.i32[3]; return r;
}
static inline w2n_v128_t w2n_i64x2_extmul_low_i32x4_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; r.u64[0] = (uint64_t)a.u32[0] * (uint64_t)b.u32[0]; r.u64[1] = (uint64_t)a.u32[1] * (uint64_t)b.u32[1]; return r;
}
static inline w2n_v128_t w2n_i64x2_extmul_high_i32x4_u(w2n_v128_t a, w2n_v128_t b) {
    w2n_v128_t r; r.u64[0] = (uint64_t)a.u32[2] * (uint64_t)b.u32[2]; r.u64[1] = (uint64_t)a.u32[3] * (uint64_t)b.u32[3]; return r;
}

/* ----------------------------------------------------- float SIMD & conv */

static inline w2n_v128_t w2n_f32x4_abs(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=w2n_f32_abs(a.f32[i]); return r; }
static inline w2n_v128_t w2n_f32x4_neg(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=w2n_f32_neg(a.f32[i]); return r; }
static inline w2n_v128_t w2n_f32x4_ceil(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=ceilf(a.f32[i]); return r; }
static inline w2n_v128_t w2n_f32x4_floor(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=floorf(a.f32[i]); return r; }
static inline w2n_v128_t w2n_f32x4_trunc(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=truncf(a.f32[i]); return r; }
static inline w2n_v128_t w2n_f32x4_nearest(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=rintf(a.f32[i]); return r; }
static inline w2n_v128_t w2n_f32x4_sqrt(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=sqrtf(a.f32[i]); return r; }
static inline w2n_v128_t w2n_f32x4_add(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=a.f32[i]+b.f32[i]; return r; }
static inline w2n_v128_t w2n_f32x4_sub(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=a.f32[i]-b.f32[i]; return r; }
static inline w2n_v128_t w2n_f32x4_mul(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=a.f32[i]*b.f32[i]; return r; }
static inline w2n_v128_t w2n_f32x4_div(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=a.f32[i]/b.f32[i]; return r; }
static inline w2n_v128_t w2n_f32x4_min(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=w2n_f32_min(a.f32[i],b.f32[i]); return r; }
static inline w2n_v128_t w2n_f32x4_max(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=w2n_f32_max(a.f32[i],b.f32[i]); return r; }
static inline w2n_v128_t w2n_f32x4_pmin(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=(b.f32[i] < a.f32[i]) ? b.f32[i] : a.f32[i]; return r; }
static inline w2n_v128_t w2n_f32x4_pmax(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i]=(a.f32[i] < b.f32[i]) ? b.f32[i] : a.f32[i]; return r; }

static inline w2n_v128_t w2n_f64x2_abs(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=w2n_f64_abs(a.f64[i]); return r; }
static inline w2n_v128_t w2n_f64x2_neg(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=w2n_f64_neg(a.f64[i]); return r; }
static inline w2n_v128_t w2n_f64x2_ceil(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=ceil(a.f64[i]); return r; }
static inline w2n_v128_t w2n_f64x2_floor(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=floor(a.f64[i]); return r; }
static inline w2n_v128_t w2n_f64x2_trunc(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=trunc(a.f64[i]); return r; }
static inline w2n_v128_t w2n_f64x2_nearest(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=rint(a.f64[i]); return r; }
static inline w2n_v128_t w2n_f64x2_sqrt(w2n_v128_t a) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=sqrt(a.f64[i]); return r; }
static inline w2n_v128_t w2n_f64x2_add(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=a.f64[i]+b.f64[i]; return r; }
static inline w2n_v128_t w2n_f64x2_sub(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=a.f64[i]-b.f64[i]; return r; }
static inline w2n_v128_t w2n_f64x2_mul(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=a.f64[i]*b.f64[i]; return r; }
static inline w2n_v128_t w2n_f64x2_div(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=a.f64[i]/b.f64[i]; return r; }
static inline w2n_v128_t w2n_f64x2_min(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=w2n_f64_min(a.f64[i],b.f64[i]); return r; }
static inline w2n_v128_t w2n_f64x2_max(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=w2n_f64_max(a.f64[i],b.f64[i]); return r; }
static inline w2n_v128_t w2n_f64x2_pmin(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=(b.f64[i] < a.f64[i]) ? b.f64[i] : a.f64[i]; return r; }
static inline w2n_v128_t w2n_f64x2_pmax(w2n_v128_t a, w2n_v128_t b) { w2n_v128_t r; for (int i=0;i<2;i++) r.f64[i]=(a.f64[i] < b.f64[i]) ? b.f64[i] : a.f64[i]; return r; }

static inline w2n_v128_t w2n_f32x4_demote_f64x2_zero(w2n_v128_t a) {
    w2n_v128_t r = w2n_v128_zero();
    r.f32[0] = w2n_f32_norm((float)a.f64[0]);
    r.f32[1] = w2n_f32_norm((float)a.f64[1]);
    return r;
}
static inline w2n_v128_t w2n_f64x2_promote_low_f32x4(w2n_v128_t a) {
    w2n_v128_t r;
    r.f64[0] = w2n_f64_norm((double)a.f32[0]);
    r.f64[1] = w2n_f64_norm((double)a.f32[1]);
    return r;
}
static inline w2n_v128_t w2n_i32x4_trunc_sat_f32x4_s(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = w2n_i32_trunc_sat_f32_s(a.f32[i]); return r;
}
static inline w2n_v128_t w2n_i32x4_trunc_sat_f32x4_u(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.u32[i] = w2n_i32_trunc_sat_f32_u(a.f32[i]); return r;
}
static inline w2n_v128_t w2n_f32x4_convert_i32x4_s(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i] = (float)a.i32[i]; return r;
}
static inline w2n_v128_t w2n_f32x4_convert_i32x4_u(w2n_v128_t a) {
    w2n_v128_t r; for (int i=0;i<4;i++) r.f32[i] = (float)a.u32[i]; return r;
}
static inline w2n_v128_t w2n_i32x4_trunc_sat_f64x2_s_zero(w2n_v128_t a) {
    w2n_v128_t r = w2n_v128_zero();
    r.u32[0] = w2n_i32_trunc_sat_f64_s(a.f64[0]);
    r.u32[1] = w2n_i32_trunc_sat_f64_s(a.f64[1]);
    return r;
}
static inline w2n_v128_t w2n_i32x4_trunc_sat_f64x2_u_zero(w2n_v128_t a) {
    w2n_v128_t r = w2n_v128_zero();
    r.u32[0] = w2n_i32_trunc_sat_f64_u(a.f64[0]);
    r.u32[1] = w2n_i32_trunc_sat_f64_u(a.f64[1]);
    return r;
}
static inline w2n_v128_t w2n_f64x2_convert_low_i32x4_s(w2n_v128_t a) {
    w2n_v128_t r; r.f64[0] = (double)a.i32[0]; r.f64[1] = (double)a.i32[1]; return r;
}
static inline w2n_v128_t w2n_f64x2_convert_low_i32x4_u(w2n_v128_t a) {
    w2n_v128_t r; r.f64[0] = (double)a.u32[0]; r.f64[1] = (double)a.u32[1]; return r;
}

#endif /* WASM2NIF_SIMD_H */
