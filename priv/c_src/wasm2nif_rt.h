/* Copyright (c) 2026 Benoit Chesneau.
 * SPDX-License-Identifier: Apache-2.0
 */
/* wasm2nif_rt.h - Portable C11 runtime header for wasm2nif generated NIFs.
 *
 * Zero runtime dependency on erlang_wasm. Designed for -std=c11 -O2 -Wall
 * -Wextra -Werror, ASan/UBSan/TSan clean, with dirty-CPU execution,
 * enif_monitor_process instant cancellation, exact fuel/deadline accounting,
 * C stack guard, setjmp traps, and sparse 4 KiB snapshot/restore.
 */
#ifndef WASM2NIF_RT_H
#define WASM2NIF_RT_H

#if defined(__linux__) && !defined(_GNU_SOURCE) && !defined(_DEFAULT_SOURCE)
#define _DEFAULT_SOURCE 1
#endif
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#define _DARWIN_C_SOURCE 1
#endif

#include <erl_nif.h>
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <setjmp.h>
#include <limits.h>

#if defined(__GNUC__) || defined(__clang__)
#define W2N_LIKELY(x)   __builtin_expect(!!(x), 1)
#define W2N_UNLIKELY(x) __builtin_expect(!!(x), 0)
#define W2N_NORETURN    __attribute__((noreturn))
#define W2N_NOINLINE    __attribute__((noinline))
#define W2N_UNUSED      __attribute__((unused))
#else
#define W2N_LIKELY(x)   (x)
#define W2N_UNLIKELY(x) (x)
#define W2N_NORETURN    _Noreturn
#define W2N_NOINLINE
#define W2N_UNUSED
#endif

#define W2N_PAGE_SIZE      65536u
#define W2N_MAX_PAGES_32   65536u
#define W2N_SNAP_CHUNK     4096u
#define W2N_FUEL_SLICE     4096u
#define W2N_NULL_REF       ((w2n_ref_t)-1)
#define W2N_DEFAULT_DEPTH  1024u
#define W2N_DEFAULT_STACK  (256u * 1024u)

typedef int64_t w2n_ref_t;

typedef union {
    uint8_t  u8[16];
    int8_t   i8[16];
    uint16_t u16[8];
    int16_t  i16[8];
    uint32_t u32[4];
    int32_t  i32[4];
    uint64_t u64[2];
    int64_t  i64[2];
    float    f32[4];
    double   f64[2];
} w2n_v128_t;

typedef enum {
    W2N_OK = 0,
    W2N_TRAP_UNREACHABLE = 1,
    W2N_TRAP_DIV_BY_ZERO,
    W2N_TRAP_INT_OVERFLOW,
    W2N_TRAP_INVALID_CONV,
    W2N_TRAP_OOB_MEM,
    W2N_TRAP_OOB_TABLE,
    W2N_TRAP_UNDEF_ELEM,
    W2N_TRAP_UNINIT_ELEM,
    W2N_TRAP_INDIRECT_TYPE,
    W2N_TRAP_STACK_EXHAUSTED,
    W2N_TRAP_OUT_OF_FUEL,
    W2N_TRAP_TIMEOUT,
    W2N_TRAP_KILLED,
    W2N_TRAP_MEMORY_LIMIT,
    W2N_TRAP_WASI_EXIT,
    W2N_TRAP_HOST_ERROR,
    W2N_TRAP_NULL_REF
} w2n_trap_t;

enum { W2N_IDLE = 0, W2N_BUSY = 1, W2N_DESTROYED = 2 };

typedef struct {
    uint8_t *data;
    uint64_t byte_len;
    uint32_t pages;
    uint32_t max_pages;
    uint32_t cap_pages;
    uint32_t hard_max_pages;
} w2n_mem_t;

typedef struct {
    w2n_ref_t *elems;
    uint32_t len;
    uint32_t max_len;
    uint32_t cap;
} w2n_table_t;

typedef struct w2n_rt_s {
    /* Cache line 0: hot execution counters */
    uint64_t fuel;
    int cancel;
    uint32_t depth_rem;
    uint32_t max_depth;
    uintptr_t stack_limit;
    uintptr_t stack_budget;
    uint64_t fuel_rem;
    int64_t deadline_us;
    int has_deadline;
    int fuel_unlimited;
    int cancel_disabled;

    /* Trap and exit state */
    jmp_buf jmp;
    jmp_buf *jmp_ptr;
    w2n_trap_t trap;
    int32_t exit_code;
    char host_err[128];

    /* Tail-call trampoline scratch (only used when module has cross-fn tail calls) */
    int has_tail;
    uint32_t tail_fn;
    uint64_t tail_buf[64];

    /* Concurrency & caller process monitor */
    int state;
    ErlNifMutex *mon_lock;
    ErlNifPid active_pid;
    int mon_active;

    /* Linear memories & tables owned by the enclosing generated inst struct */
    w2n_mem_t *mems;
    uint32_t n_mems;
    w2n_table_t *tables;
    uint32_t n_tables;

    /* Optional WASI / custom host / cooperative fiber state */
    void *wasi;
    void (*wasi_dtor)(void *);
    void *host;
    void (*host_dtor)(void *);
    ERL_NIF_TERM (*host_call)(struct w2n_rt_s *rt, ErlNifEnv *env, ERL_NIF_TERM arg);
    void *fibers;
    void (*fibers_dtor)(void *);
    void *active_fiber;

    /* Valid only during an active NIF invocation */
    ErlNifEnv *env;
} w2n_rt_t;

/* ------------------------------------------------------ traps & checkpoints */

static W2N_UNUSED void w2n_set_host_err(w2n_rt_t *rt, const char *msg) {
    if (!rt) return;
    if (!msg || !msg[0]) {
        rt->host_err[0] = '\0';
        return;
    }
    size_t n = strlen(msg);
    if (n >= sizeof(rt->host_err)) n = sizeof(rt->host_err) - 1;
    memcpy(rt->host_err, msg, n);
    rt->host_err[n] = '\0';
}

static W2N_NORETURN W2N_NOINLINE W2N_UNUSED void w2n_trap(w2n_rt_t *rt, w2n_trap_t code) {
    rt->trap = code;
    longjmp(rt->jmp_ptr ? *rt->jmp_ptr : rt->jmp, (int)code);
}

static W2N_NORETURN W2N_NOINLINE W2N_UNUSED void w2n_wasi_exit(w2n_rt_t *rt, int32_t code) {
    rt->exit_code = code;
    rt->trap = W2N_TRAP_WASI_EXIT;
    longjmp(rt->jmp_ptr ? *rt->jmp_ptr : rt->jmp, (int)W2N_TRAP_WASI_EXIT);
}

static W2N_NOINLINE W2N_UNUSED void w2n_on_fuel_zero(w2n_rt_t *rt) {
    if (W2N_UNLIKELY(__atomic_load_n(&rt->cancel, __ATOMIC_RELAXED))) {
        w2n_trap(rt, W2N_TRAP_KILLED);
    }
    if (rt->has_deadline) {
        if (enif_monotonic_time(ERL_NIF_USEC) >= rt->deadline_us) {
            w2n_trap(rt, W2N_TRAP_TIMEOUT);
        }
    }
    if (rt->fuel_unlimited) {
        rt->fuel = W2N_FUEL_SLICE;
        return;
    }
    if (rt->fuel_rem == 0) {
        w2n_trap(rt, W2N_TRAP_OUT_OF_FUEL);
    }
    uint64_t next = rt->fuel_rem > W2N_FUEL_SLICE ? W2N_FUEL_SLICE : rt->fuel_rem;
    rt->fuel_rem -= next;
    rt->fuel = next;
}

static inline void w2n_tick(w2n_rt_t *rt) {
    if (W2N_UNLIKELY(--rt->fuel == 0)) {
        w2n_on_fuel_zero(rt);
    }
}

static inline uint32_t w2n_enter(w2n_rt_t *rt) {
#if defined(__GNUC__) || defined(__clang__)
    uintptr_t sp = (uintptr_t)__builtin_frame_address(0);
#else
    uint8_t sp_marker;
    uintptr_t sp = (uintptr_t)&sp_marker;
#endif
    uint32_t d = rt->depth_rem;
    if (W2N_UNLIKELY(d <= 1u || sp < rt->stack_limit)) {
        w2n_trap(rt, W2N_TRAP_STACK_EXHAUSTED);
    }
    rt->depth_rem = d - 1u;
    w2n_tick(rt);
    return d;
}

static inline void w2n_enter_leaf(w2n_rt_t *rt) {
    if (W2N_UNLIKELY(rt->depth_rem <= 1u)) {
        w2n_trap(rt, W2N_TRAP_STACK_EXHAUSTED);
    }
    w2n_tick(rt);
}

static inline void w2n_leave(w2n_rt_t *rt, uint32_t saved_d) {
    rt->depth_rem = saved_d;
}

/* ----------------------------------------------------- lifecycle & monitors */

static inline int w2n_rt_init(w2n_rt_t *rt) {
    memset(rt, 0, sizeof(*rt));
    rt->max_depth = W2N_DEFAULT_DEPTH;
    rt->stack_budget = W2N_DEFAULT_STACK;
    rt->mon_lock = enif_mutex_create("w2n_mon");
    if (!rt->mon_lock) return -1;
    __atomic_store_n(&rt->state, W2N_IDLE, __ATOMIC_RELEASE);
    return 0;
}

static inline void w2n_rt_down(ErlNifEnv *env, void *obj, ErlNifPid *pid,
                               ErlNifMonitor *mon) {
    w2n_rt_t *rt = (w2n_rt_t *)obj;
    (void)env;
    (void)mon;
    if (!rt->mon_lock) return;
    enif_mutex_lock(rt->mon_lock);
    if (rt->mon_active && enif_compare_pids(pid, &rt->active_pid) == 0) {
        __atomic_store_n(&rt->cancel, 1, __ATOMIC_RELEASE);
    }
    enif_mutex_unlock(rt->mon_lock);
}

static inline int w2n_acquire(w2n_rt_t *rt) {
    int expected = W2N_IDLE;
    if (__atomic_compare_exchange_n(&rt->state, &expected, W2N_BUSY, 0,
                                    __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) {
        return W2N_IDLE;
    }
    return expected; /* W2N_BUSY or W2N_DESTROYED */
}

static inline void w2n_release(w2n_rt_t *rt) {
    __atomic_store_n(&rt->state, W2N_IDLE, __ATOMIC_RELEASE);
}

static inline void w2n_begin_call(ErlNifEnv *env, w2n_rt_t *rt,
                                  uint64_t fuel, int fuel_unlimited,
                                  int64_t timeout_us, ErlNifMonitor *mon,
                                  int *mon_ok, uintptr_t sp_base) {
    ErlNifPid caller;
    rt->env = env;
    rt->depth_rem = rt->max_depth + 1u;
    rt->trap = W2N_OK;
    rt->exit_code = 0;
    rt->has_tail = 0;
    rt->stack_limit = (rt->stack_budget > 0 && sp_base > rt->stack_budget)
                          ? (sp_base - rt->stack_budget) : 0u;
    rt->fuel_unlimited = fuel_unlimited;
    if (timeout_us > 0) {
        rt->has_deadline = 1;
        rt->deadline_us = enif_monotonic_time(ERL_NIF_USEC) + timeout_us;
    } else {
        rt->has_deadline = 0;
        rt->deadline_us = 0;
    }
    if (fuel_unlimited) {
        rt->fuel = W2N_FUEL_SLICE;
        rt->fuel_rem = 0;
    } else if (fuel == 0) {
        rt->fuel = 1;
        rt->fuel_rem = 0;
    } else {
        uint64_t first = fuel > W2N_FUEL_SLICE ? W2N_FUEL_SLICE : fuel;
        rt->fuel = first;
        rt->fuel_rem = fuel - first;
    }

    *mon_ok = 0;
    if (rt->cancel_disabled) {
        __atomic_store_n(&rt->cancel, 0, __ATOMIC_RELEASE);
        return;
    }
    if (enif_self(env, &caller)) {
        enif_mutex_lock(rt->mon_lock);
        rt->active_pid = caller;
        rt->mon_active = 1;
        __atomic_store_n(&rt->cancel, 0, __ATOMIC_RELEASE);
        enif_mutex_unlock(rt->mon_lock);

        if (enif_monitor_process(env, rt, &caller, mon) == 0) {
            *mon_ok = 1;
        } else {
            __atomic_store_n(&rt->cancel, 1, __ATOMIC_RELEASE);
        }
    } else {
        __atomic_store_n(&rt->cancel, 0, __ATOMIC_RELEASE);
    }
}

static inline void w2n_end_call(ErlNifEnv *env, w2n_rt_t *rt,
                                ErlNifMonitor *mon, int mon_ok) {
    if (mon_ok) {
        enif_demonitor_process(env, rt, mon);
    }
    if (!rt->cancel_disabled && rt->mon_lock) {
        enif_mutex_lock(rt->mon_lock);
        rt->mon_active = 0;
        enif_mutex_unlock(rt->mon_lock);
    }
    rt->env = NULL;
    rt->depth_rem = rt->max_depth + 1u;
}

/* ----------------------------------------------------------- linear memory */

static inline int w2n_mem_init(w2n_mem_t *m, uint32_t init_pages,
                               uint32_t max_pages, uint32_t hard_max) {
    memset(m, 0, sizeof(*m));
    if (max_pages == 0 || max_pages > W2N_MAX_PAGES_32) {
        max_pages = W2N_MAX_PAGES_32;
    }
    if (hard_max == 0 || hard_max > W2N_MAX_PAGES_32) {
        hard_max = W2N_MAX_PAGES_32;
    }
    m->max_pages = max_pages;
    m->hard_max_pages = hard_max;
    if (init_pages > hard_max || init_pages > max_pages) {
        return -1;
    }
    if (init_pages > 0) {
        m->data = (uint8_t *)calloc((size_t)init_pages, W2N_PAGE_SIZE);
        if (!m->data) return -1;
    }
    m->pages = init_pages;
    m->cap_pages = init_pages;
    m->byte_len = (uint64_t)init_pages * W2N_PAGE_SIZE;
    return 0;
}

static W2N_UNUSED int w2n_resolve_mem_pages(
    ErlNifEnv *env, ERL_NIF_TERM opts, uint32_t idx,
    uint32_t min_p, uint32_t max_p, uint32_t hard_max, uint32_t *out_init)
{
    uint32_t req = min_p;
    ERL_NIF_TERM v;
    if (enif_get_map_value(env, opts, enif_make_atom(env, "memory_pages"), &v)) {
        unsigned int u = 0;
        if (enif_get_uint(env, v, &u)) {
            if (idx == 0) req = (uint32_t)u;
        } else if (enif_is_map(env, v)) {
            ERL_NIF_TERM mv;
            if (enif_get_map_value(env, v, enif_make_uint(env, idx), &mv)) {
                if (!enif_get_uint(env, mv, &u)) return -1;
                req = (uint32_t)u;
            }
        } else {
            return -1;
        }
    }
    if (max_p > W2N_MAX_PAGES_32) max_p = W2N_MAX_PAGES_32;
    if (hard_max == 0 || hard_max > W2N_MAX_PAGES_32) hard_max = W2N_MAX_PAGES_32;
    if (req < min_p || req > max_p || req > hard_max) return -1;
    *out_init = req;
    return 0;
}

static inline void w2n_mem_free(w2n_mem_t *m) {
    free(m->data);
    m->data = NULL;
    m->byte_len = 0;
    m->pages = 0;
    m->cap_pages = 0;
}

static inline uint32_t w2n_mem_grow(w2n_mem_t *m, uint32_t delta) {
    uint32_t old = m->pages;
    uint32_t lim = m->max_pages < m->hard_max_pages ? m->max_pages : m->hard_max_pages;
    if (delta == 0) return old;
    if (delta > lim || old > lim - delta) return UINT32_MAX;
    uint32_t next = old + delta;
    if (next > m->cap_pages) {
        uint32_t cap = m->cap_pages ? m->cap_pages : 1u;
        while (cap < next) {
            if (cap > lim / 2u) { cap = lim; break; }
            cap *= 2u;
        }
        if (cap > lim) cap = lim;
        uint8_t *p = (uint8_t *)realloc(m->data, (size_t)cap * W2N_PAGE_SIZE);
        if (!p) {
            /* Fall back to exact allocation if geometric over-alloc failed. */
            cap = next;
            p = (uint8_t *)realloc(m->data, (size_t)cap * W2N_PAGE_SIZE);
            if (!p) return UINT32_MAX;
        }
        m->data = p;
        m->cap_pages = cap;
    }
    memset(m->data + (size_t)old * W2N_PAGE_SIZE, 0, (size_t)delta * W2N_PAGE_SIZE);
    m->pages = next;
    m->byte_len = (uint64_t)next * W2N_PAGE_SIZE;
    return old;
}

static inline uint8_t *w2n_mem_ptr(w2n_rt_t *rt, const w2n_mem_t *m,
                                   uint64_t addr, uint64_t offset,
                                   uint64_t size) {
    if (W2N_UNLIKELY(offset > UINT64_MAX - addr)) w2n_trap(rt, W2N_TRAP_OOB_MEM);
    uint64_t ea = addr + offset;
    if (W2N_UNLIKELY(ea > m->byte_len || size > m->byte_len - ea)) {
        w2n_trap(rt, W2N_TRAP_OOB_MEM);
    }
    return m->data + ea;
}

#if defined(__BYTE_ORDER__) && (__BYTE_ORDER__ == __ORDER_BIG_ENDIAN__)
static inline uint16_t w2n_le16(uint16_t v) { return __builtin_bswap16(v); }
static inline uint32_t w2n_le32(uint32_t v) { return __builtin_bswap32(v); }
static inline uint64_t w2n_le64(uint64_t v) { return __builtin_bswap64(v); }
#else
static inline uint16_t w2n_le16(uint16_t v) { return v; }
static inline uint32_t w2n_le32(uint32_t v) { return v; }
static inline uint64_t w2n_le64(uint64_t v) { return v; }
#endif

static inline uint8_t *w2n_mem_ptr32(w2n_rt_t *rt, const w2n_mem_t *m,
                                     uint32_t addr, uint32_t offset,
                                     uint64_t size) {
    uint64_t ea = (uint64_t)addr + (uint64_t)offset;
    if (W2N_UNLIKELY(ea + size > m->byte_len)) {
        w2n_trap(rt, W2N_TRAP_OOB_MEM);
    }
    return m->data + ea;
}

static inline uint32_t w2n_load_u8(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint32_t off) {
    return *w2n_mem_ptr32(rt, m, a, off, 1);
}
static inline uint32_t w2n_load_s8_32(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint32_t off) {
    int8_t v; memcpy(&v, w2n_mem_ptr32(rt, m, a, off, 1), 1); return (uint32_t)(int32_t)v;
}
static inline uint64_t w2n_load_s8_64(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint32_t off) {
    int8_t v; memcpy(&v, w2n_mem_ptr32(rt, m, a, off, 1), 1); return (uint64_t)(int64_t)v;
}
static inline uint32_t w2n_load_u16(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint32_t off) {
    uint16_t v; memcpy(&v, w2n_mem_ptr32(rt, m, a, off, 2), 2); return w2n_le16(v);
}
static inline uint32_t w2n_load_s16_32(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint32_t off) {
    uint16_t u; memcpy(&u, w2n_mem_ptr32(rt, m, a, off, 2), 2);
    return (uint32_t)(int32_t)(int16_t)w2n_le16(u);
}
static inline uint64_t w2n_load_s16_64(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint32_t off) {
    uint16_t u; memcpy(&u, w2n_mem_ptr32(rt, m, a, off, 2), 2);
    return (uint64_t)(int64_t)(int16_t)w2n_le16(u);
}
static inline uint32_t w2n_load_u32(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint32_t off) {
    uint32_t v; memcpy(&v, w2n_mem_ptr32(rt, m, a, off, 4), 4); return w2n_le32(v);
}
static inline uint64_t w2n_load_s32_64(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint32_t off) {
    uint32_t u; memcpy(&u, w2n_mem_ptr32(rt, m, a, off, 4), 4);
    return (uint64_t)(int64_t)(int32_t)w2n_le32(u);
}
static inline uint64_t w2n_load_u64(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint32_t off) {
    uint64_t v; memcpy(&v, w2n_mem_ptr32(rt, m, a, off, 8), 8); return w2n_le64(v);
}
static inline float w2n_load_f32(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint32_t off) {
    uint32_t u = w2n_load_u32(rt, m, a, off); float f; memcpy(&f, &u, 4); return f;
}
static inline double w2n_load_f64(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint32_t off) {
    uint64_t u = w2n_load_u64(rt, m, a, off); double d; memcpy(&d, &u, 8); return d;
}
static inline w2n_v128_t w2n_load_v128(w2n_rt_t *rt, const w2n_mem_t *m, uint32_t a, uint32_t off) {
    w2n_v128_t v; memcpy(v.u8, w2n_mem_ptr32(rt, m, a, off, 16), 16); return v;
}

static inline void w2n_store_u8(w2n_rt_t *rt, w2n_mem_t *m, uint32_t a, uint32_t off, uint32_t v) {
    uint8_t b = (uint8_t)v;
    *w2n_mem_ptr32(rt, m, a, off, 1) = b;
}
static inline void w2n_store_u16(w2n_rt_t *rt, w2n_mem_t *m, uint32_t a, uint32_t off, uint32_t v) {
    uint16_t b = w2n_le16((uint16_t)v);
    memcpy(w2n_mem_ptr32(rt, m, a, off, 2), &b, 2);
}
static inline void w2n_store_u32(w2n_rt_t *rt, w2n_mem_t *m, uint32_t a, uint32_t off, uint32_t v) {
    uint32_t b = w2n_le32(v);
    memcpy(w2n_mem_ptr32(rt, m, a, off, 4), &b, 4);
}
static inline void w2n_store_u64(w2n_rt_t *rt, w2n_mem_t *m, uint32_t a, uint32_t off, uint64_t v) {
    uint64_t b = w2n_le64(v);
    memcpy(w2n_mem_ptr32(rt, m, a, off, 8), &b, 8);
}
static inline void w2n_store_f32(w2n_rt_t *rt, w2n_mem_t *m, uint32_t a, uint32_t off, float v) {
    uint32_t u; memcpy(&u, &v, 4); w2n_store_u32(rt, m, a, off, u);
}
static inline void w2n_store_f64(w2n_rt_t *rt, w2n_mem_t *m, uint32_t a, uint32_t off, double v) {
    uint64_t u; memcpy(&u, &v, 8); w2n_store_u64(rt, m, a, off, u);
}
static inline void w2n_store_v128(w2n_rt_t *rt, w2n_mem_t *m, uint32_t a, uint32_t off, w2n_v128_t v) {
    memcpy(w2n_mem_ptr32(rt, m, a, off, 16), v.u8, 16);
}

static inline void w2n_mem_copy(w2n_rt_t *rt, w2n_mem_t *dm, const w2n_mem_t *sm,
                                uint32_t dst, uint32_t src, uint32_t len) {
    if (W2N_UNLIKELY((uint64_t)dst + len > dm->byte_len ||
                     (uint64_t)src + len > sm->byte_len)) {
        w2n_trap(rt, W2N_TRAP_OOB_MEM);
    }
    if (len > 0) {
        memmove(dm->data + dst, sm->data + src, len);
    }
}

static inline void w2n_mem_fill(w2n_rt_t *rt, w2n_mem_t *m,
                                uint32_t dst, uint32_t val, uint32_t len) {
    if (W2N_UNLIKELY((uint64_t)dst + len > m->byte_len)) {
        w2n_trap(rt, W2N_TRAP_OOB_MEM);
    }
    if (len > 0) {
        memset(m->data + dst, (int)(val & 0xFFu), len);
    }
}

static inline void w2n_mem_init_seg(w2n_rt_t *rt, w2n_mem_t *m,
                                    const uint8_t *seg, uint32_t seg_len,
                                    uint8_t dropped, uint32_t dst,
                                    uint32_t src, uint32_t len) {
    uint32_t avail = dropped ? 0u : seg_len;
    if (W2N_UNLIKELY((uint64_t)dst + len > m->byte_len ||
                     (uint64_t)src + len > (uint64_t)avail)) {
        w2n_trap(rt, W2N_TRAP_OOB_MEM);
    }
    if (len > 0) {
        memcpy(m->data + dst, seg + src, len);
    }
}

/* ------------------------------------------------------------------ tables */

static inline int w2n_table_init(w2n_table_t *t, uint32_t init_len,
                                 uint32_t max_len, w2n_ref_t def_val) {
    memset(t, 0, sizeof(*t));
    t->max_len = max_len;
    if (init_len > 0) {
        t->elems = (w2n_ref_t *)malloc((size_t)init_len * sizeof(w2n_ref_t));
        if (!t->elems) return -1;
        for (uint32_t i = 0; i < init_len; i++) t->elems[i] = def_val;
    }
    t->len = init_len;
    t->cap = init_len;
    return 0;
}

static inline void w2n_table_free(w2n_table_t *t) {
    free(t->elems);
    t->elems = NULL;
    t->len = 0;
    t->cap = 0;
}

static inline uint32_t w2n_table_grow(w2n_table_t *t, w2n_ref_t val, uint32_t delta) {
    uint32_t old = t->len;
    if (delta == 0) return old;
    if (delta > t->max_len || old > t->max_len - delta) return UINT32_MAX;
    uint32_t next = old + delta;
    if (next > t->cap) {
        uint32_t cap = t->cap ? t->cap : 8u;
        while (cap < next) {
            if (cap > t->max_len / 2u) { cap = t->max_len; break; }
            cap *= 2u;
        }
        if (cap > t->max_len) cap = t->max_len;
        w2n_ref_t *p = (w2n_ref_t *)realloc(t->elems, (size_t)cap * sizeof(w2n_ref_t));
        if (!p) {
            cap = next;
            p = (w2n_ref_t *)realloc(t->elems, (size_t)cap * sizeof(w2n_ref_t));
            if (!p) return UINT32_MAX;
        }
        t->elems = p;
        t->cap = cap;
    }
    for (uint32_t i = old; i < next; i++) t->elems[i] = val;
    t->len = next;
    return old;
}

static inline w2n_ref_t w2n_table_get(w2n_rt_t *rt, const w2n_table_t *t, uint32_t idx) {
    if (W2N_UNLIKELY(idx >= t->len)) w2n_trap(rt, W2N_TRAP_OOB_TABLE);
    return t->elems[idx];
}

static inline void w2n_table_set(w2n_rt_t *rt, w2n_table_t *t, uint32_t idx, w2n_ref_t val) {
    if (W2N_UNLIKELY(idx >= t->len)) w2n_trap(rt, W2N_TRAP_OOB_TABLE);
    t->elems[idx] = val;
}

static inline void w2n_table_fill(w2n_rt_t *rt, w2n_table_t *t,
                                  uint32_t dst, w2n_ref_t val, uint32_t len) {
    if (W2N_UNLIKELY((uint64_t)dst + len > t->len)) w2n_trap(rt, W2N_TRAP_OOB_TABLE);
    for (uint32_t i = 0; i < len; i++) t->elems[dst + i] = val;
}

static inline void w2n_table_copy(w2n_rt_t *rt, w2n_table_t *dt, const w2n_table_t *st,
                                  uint32_t dst, uint32_t src, uint32_t len) {
    if (W2N_UNLIKELY((uint64_t)dst + len > dt->len || (uint64_t)src + len > st->len)) {
        w2n_trap(rt, W2N_TRAP_OOB_TABLE);
    }
    if (len > 0) {
        memmove(dt->elems + dst, st->elems + src, (size_t)len * sizeof(w2n_ref_t));
    }
}

static inline void w2n_table_init_seg(w2n_rt_t *rt, w2n_table_t *t,
                                      const w2n_ref_t *seg, uint32_t seg_len,
                                      uint8_t dropped, uint32_t dst,
                                      uint32_t src, uint32_t len) {
    uint32_t avail = dropped ? 0u : seg_len;
    if (W2N_UNLIKELY((uint64_t)dst + len > t->len || (uint64_t)src + len > avail)) {
        w2n_trap(rt, W2N_TRAP_OOB_TABLE);
    }
    if (len > 0) {
        memcpy(t->elems + dst, seg + src, (size_t)len * sizeof(w2n_ref_t));
    }
}

/* ----------------------------------------------------- UB-free integer ops */

static inline uint32_t w2n_i32_div_s(w2n_rt_t *rt, uint32_t a, uint32_t b) {
    if (W2N_UNLIKELY(b == 0)) w2n_trap(rt, W2N_TRAP_DIV_BY_ZERO);
    if (W2N_UNLIKELY(a == 0x80000000u && b == 0xFFFFFFFFu)) w2n_trap(rt, W2N_TRAP_INT_OVERFLOW);
    return (uint32_t)((int32_t)a / (int32_t)b);
}
static inline uint32_t w2n_i32_div_u(w2n_rt_t *rt, uint32_t a, uint32_t b) {
    if (W2N_UNLIKELY(b == 0)) w2n_trap(rt, W2N_TRAP_DIV_BY_ZERO);
    return a / b;
}
static inline uint32_t w2n_i32_rem_s(w2n_rt_t *rt, uint32_t a, uint32_t b) {
    if (W2N_UNLIKELY(b == 0)) w2n_trap(rt, W2N_TRAP_DIV_BY_ZERO);
    if (W2N_UNLIKELY(a == 0x80000000u && b == 0xFFFFFFFFu)) return 0u;
    return (uint32_t)((int32_t)a % (int32_t)b);
}
static inline uint32_t w2n_i32_rem_u(w2n_rt_t *rt, uint32_t a, uint32_t b) {
    if (W2N_UNLIKELY(b == 0)) w2n_trap(rt, W2N_TRAP_DIV_BY_ZERO);
    return a % b;
}
static inline uint64_t w2n_i64_div_s(w2n_rt_t *rt, uint64_t a, uint64_t b) {
    if (W2N_UNLIKELY(b == 0)) w2n_trap(rt, W2N_TRAP_DIV_BY_ZERO);
    if (W2N_UNLIKELY(a == 0x8000000000000000ULL && b == 0xFFFFFFFFFFFFFFFFULL))
        w2n_trap(rt, W2N_TRAP_INT_OVERFLOW);
    return (uint64_t)((int64_t)a / (int64_t)b);
}
static inline uint64_t w2n_i64_div_u(w2n_rt_t *rt, uint64_t a, uint64_t b) {
    if (W2N_UNLIKELY(b == 0)) w2n_trap(rt, W2N_TRAP_DIV_BY_ZERO);
    return a / b;
}
static inline uint64_t w2n_i64_rem_s(w2n_rt_t *rt, uint64_t a, uint64_t b) {
    if (W2N_UNLIKELY(b == 0)) w2n_trap(rt, W2N_TRAP_DIV_BY_ZERO);
    if (W2N_UNLIKELY(a == 0x8000000000000000ULL && b == 0xFFFFFFFFFFFFFFFFULL)) return 0ULL;
    return (uint64_t)((int64_t)a % (int64_t)b);
}
static inline uint64_t w2n_i64_rem_u(w2n_rt_t *rt, uint64_t a, uint64_t b) {
    if (W2N_UNLIKELY(b == 0)) w2n_trap(rt, W2N_TRAP_DIV_BY_ZERO);
    return a % b;
}

static inline uint32_t w2n_i32_shr_s(uint32_t a, uint32_t b) {
    uint32_t s = b & 31u;
    if (s == 0) return a;
    return (a >> s) | ((a & 0x80000000u) ? (~0u << (32u - s)) : 0u);
}
static inline uint64_t w2n_i64_shr_s(uint64_t a, uint64_t b) {
    uint32_t s = (uint32_t)(b & 63u);
    if (s == 0) return a;
    return (a >> s) | ((a & 0x8000000000000000ULL) ? (~0ULL << (64u - s)) : 0ULL);
}
static inline uint32_t w2n_i32_rotl(uint32_t a, uint32_t b) {
    uint32_t s = b & 31u;
    return (a << s) | (a >> ((-s) & 31u));
}
static inline uint32_t w2n_i32_rotr(uint32_t a, uint32_t b) {
    uint32_t s = b & 31u;
    return (a >> s) | (a << ((-s) & 31u));
}
static inline uint64_t w2n_i64_rotl(uint64_t a, uint64_t b) {
    uint32_t s = (uint32_t)(b & 63u);
    return (a << s) | (a >> ((-s) & 63u));
}
static inline uint64_t w2n_i64_rotr(uint64_t a, uint64_t b) {
    uint32_t s = (uint32_t)(b & 63u);
    return (a >> s) | (a << ((-s) & 63u));
}

static inline uint32_t w2n_i32_clz(uint32_t a) {
    return a == 0 ? 32u : (uint32_t)__builtin_clz(a);
}
static inline uint32_t w2n_i32_ctz(uint32_t a) {
    return a == 0 ? 32u : (uint32_t)__builtin_ctz(a);
}
static inline uint32_t w2n_i32_popcnt(uint32_t a) {
    return (uint32_t)__builtin_popcount(a);
}
static inline uint64_t w2n_i64_clz(uint64_t a) {
    return a == 0 ? 64ULL : (uint64_t)__builtin_clzll(a);
}
static inline uint64_t w2n_i64_ctz(uint64_t a) {
    return a == 0 ? 64ULL : (uint64_t)__builtin_ctzll(a);
}
static inline uint64_t w2n_i64_popcnt(uint64_t a) {
    return (uint64_t)__builtin_popcountll(a);
}

/* ----------------------------------------------------- IEEE-754 float ops */

static inline uint32_t w2n_f32_to_bits(float f) {
    uint32_t u; memcpy(&u, &f, 4); return u;
}
static inline float w2n_f32_from_bits(uint32_t u) {
    float f; memcpy(&f, &u, 4); return f;
}
static inline uint64_t w2n_f64_to_bits(double d) {
    uint64_t u; memcpy(&u, &d, 8); return u;
}
static inline double w2n_f64_from_bits(uint64_t u) {
    double d; memcpy(&d, &u, 8); return d;
}

static inline float w2n_f32_canon_nan(void) { return w2n_f32_from_bits(0x7FC00000u); }
static inline double w2n_f64_canon_nan(void) { return w2n_f64_from_bits(0x7FF8000000000000ULL); }
static inline float w2n_f32_norm(float f) { return isnan(f) ? w2n_f32_canon_nan() : f; }
static inline double w2n_f64_norm(double d) { return isnan(d) ? w2n_f64_canon_nan() : d; }

static inline float w2n_f32_abs(float a) {
    return w2n_f32_from_bits(w2n_f32_to_bits(a) & 0x7FFFFFFFu);
}
static inline float w2n_f32_neg(float a) {
    return w2n_f32_from_bits(w2n_f32_to_bits(a) ^ 0x80000000u);
}
static inline float w2n_f32_copysign(float a, float b) {
    return w2n_f32_from_bits((w2n_f32_to_bits(a) & 0x7FFFFFFFu) |
                             (w2n_f32_to_bits(b) & 0x80000000u));
}
static inline double w2n_f64_abs(double a) {
    return w2n_f64_from_bits(w2n_f64_to_bits(a) & 0x7FFFFFFFFFFFFFFFULL);
}
static inline double w2n_f64_neg(double a) {
    return w2n_f64_from_bits(w2n_f64_to_bits(a) ^ 0x8000000000000000ULL);
}
static inline double w2n_f64_copysign(double a, double b) {
    return w2n_f64_from_bits((w2n_f64_to_bits(a) & 0x7FFFFFFFFFFFFFFFULL) |
                             (w2n_f64_to_bits(b) & 0x8000000000000000ULL));
}

static inline float w2n_f32_min(float a, float b) {
    if (isnan(a) || isnan(b)) return w2n_f32_canon_nan();
    if (a == 0.0f && b == 0.0f) return signbit(a) ? a : b;
    return a < b ? a : b;
}
static inline float w2n_f32_max(float a, float b) {
    if (isnan(a) || isnan(b)) return w2n_f32_canon_nan();
    if (a == 0.0f && b == 0.0f) return signbit(a) ? b : a;
    return a > b ? a : b;
}
static inline double w2n_f64_min(double a, double b) {
    if (isnan(a) || isnan(b)) return w2n_f64_canon_nan();
    if (a == 0.0 && b == 0.0) return signbit(a) ? a : b;
    return a < b ? a : b;
}
static inline double w2n_f64_max(double a, double b) {
    if (isnan(a) || isnan(b)) return w2n_f64_canon_nan();
    if (a == 0.0 && b == 0.0) return signbit(a) ? b : a;
    return a > b ? a : b;
}

static inline uint32_t w2n_i32_trunc_f32_s(w2n_rt_t *rt, float a) {
    if (W2N_UNLIKELY(isnan(a))) w2n_trap(rt, W2N_TRAP_INVALID_CONV);
    if (W2N_UNLIKELY(a < -2147483648.0f || a >= 2147483648.0f)) w2n_trap(rt, W2N_TRAP_INT_OVERFLOW);
    return (uint32_t)(int32_t)a;
}
static inline uint32_t w2n_i32_trunc_f32_u(w2n_rt_t *rt, float a) {
    if (W2N_UNLIKELY(isnan(a))) w2n_trap(rt, W2N_TRAP_INVALID_CONV);
    if (W2N_UNLIKELY(a <= -1.0f || a >= 4294967296.0f)) w2n_trap(rt, W2N_TRAP_INT_OVERFLOW);
    return (uint32_t)a;
}
static inline uint32_t w2n_i32_trunc_f64_s(w2n_rt_t *rt, double a) {
    if (W2N_UNLIKELY(isnan(a))) w2n_trap(rt, W2N_TRAP_INVALID_CONV);
    if (W2N_UNLIKELY(a <= -2147483649.0 || a >= 2147483648.0)) w2n_trap(rt, W2N_TRAP_INT_OVERFLOW);
    return (uint32_t)(int32_t)a;
}
static inline uint32_t w2n_i32_trunc_f64_u(w2n_rt_t *rt, double a) {
    if (W2N_UNLIKELY(isnan(a))) w2n_trap(rt, W2N_TRAP_INVALID_CONV);
    if (W2N_UNLIKELY(a <= -1.0 || a >= 4294967296.0)) w2n_trap(rt, W2N_TRAP_INT_OVERFLOW);
    return (uint32_t)a;
}
static inline uint64_t w2n_i64_trunc_f32_s(w2n_rt_t *rt, float a) {
    if (W2N_UNLIKELY(isnan(a))) w2n_trap(rt, W2N_TRAP_INVALID_CONV);
    if (W2N_UNLIKELY(a < -9223372036854775808.0f || a >= 9223372036854775808.0f))
        w2n_trap(rt, W2N_TRAP_INT_OVERFLOW);
    return (uint64_t)(int64_t)a;
}
static inline uint64_t w2n_i64_trunc_f32_u(w2n_rt_t *rt, float a) {
    if (W2N_UNLIKELY(isnan(a))) w2n_trap(rt, W2N_TRAP_INVALID_CONV);
    if (W2N_UNLIKELY(a <= -1.0f || a >= 18446744073709551616.0f))
        w2n_trap(rt, W2N_TRAP_INT_OVERFLOW);
    return (uint64_t)a;
}
static inline uint64_t w2n_i64_trunc_f64_s(w2n_rt_t *rt, double a) {
    if (W2N_UNLIKELY(isnan(a))) w2n_trap(rt, W2N_TRAP_INVALID_CONV);
    if (W2N_UNLIKELY(a < -9223372036854775808.0 || a >= 9223372036854775808.0))
        w2n_trap(rt, W2N_TRAP_INT_OVERFLOW);
    return (uint64_t)(int64_t)a;
}
static inline uint64_t w2n_i64_trunc_f64_u(w2n_rt_t *rt, double a) {
    if (W2N_UNLIKELY(isnan(a))) w2n_trap(rt, W2N_TRAP_INVALID_CONV);
    if (W2N_UNLIKELY(a <= -1.0 || a >= 18446744073709551616.0))
        w2n_trap(rt, W2N_TRAP_INT_OVERFLOW);
    return (uint64_t)a;
}

static inline uint32_t w2n_i32_trunc_sat_f32_s(float a) {
    if (isnan(a)) return 0u;
    if (a <= -2147483648.0f) return 0x80000000u;
    if (a >= 2147483648.0f) return 0x7FFFFFFFu;
    return (uint32_t)(int32_t)a;
}
static inline uint32_t w2n_i32_trunc_sat_f32_u(float a) {
    if (isnan(a) || a <= 0.0f) return 0u;
    if (a >= 4294967296.0f) return 0xFFFFFFFFu;
    return (uint32_t)a;
}
static inline uint32_t w2n_i32_trunc_sat_f64_s(double a) {
    if (isnan(a)) return 0u;
    if (a <= -2147483648.0) return 0x80000000u;
    if (a >= 2147483648.0) return 0x7FFFFFFFu;
    return (uint32_t)(int32_t)a;
}
static inline uint32_t w2n_i32_trunc_sat_f64_u(double a) {
    if (isnan(a) || a <= 0.0) return 0u;
    if (a >= 4294967296.0) return 0xFFFFFFFFu;
    return (uint32_t)a;
}
static inline uint64_t w2n_i64_trunc_sat_f32_s(float a) {
    if (isnan(a)) return 0ULL;
    if (a <= -9223372036854775808.0f) return 0x8000000000000000ULL;
    if (a >= 9223372036854775808.0f) return 0x7FFFFFFFFFFFFFFFULL;
    return (uint64_t)(int64_t)a;
}
static inline uint64_t w2n_i64_trunc_sat_f32_u(float a) {
    if (isnan(a) || a <= 0.0f) return 0ULL;
    if (a >= 18446744073709551616.0f) return 0xFFFFFFFFFFFFFFFFULL;
    return (uint64_t)a;
}
static inline uint64_t w2n_i64_trunc_sat_f64_s(double a) {
    if (isnan(a)) return 0ULL;
    if (a <= -9223372036854775808.0) return 0x8000000000000000ULL;
    if (a >= 9223372036854775808.0) return 0x7FFFFFFFFFFFFFFFULL;
    return (uint64_t)(int64_t)a;
}
static inline uint64_t w2n_i64_trunc_sat_f64_u(double a) {
    if (isnan(a) || a <= 0.0) return 0ULL;
    if (a >= 18446744073709551616.0) return 0xFFFFFFFFFFFFFFFFULL;
    return (uint64_t)a;
}

/* --------------------------------------------------- Erlang term marshaling */

static inline int w2n_get_i32(ErlNifEnv *env, ERL_NIF_TERM t, uint32_t *out) {
    ErlNifSInt64 s;
    ErlNifUInt64 u;
    if (enif_get_int64(env, t, &s)) { *out = (uint32_t)s; return 1; }
    if (enif_get_uint64(env, t, &u)) { *out = (uint32_t)u; return 1; }
    return 0;
}

static inline int w2n_get_i64(ErlNifEnv *env, ERL_NIF_TERM t, uint64_t *out) {
    ErlNifSInt64 s;
    ErlNifUInt64 u;
    if (enif_get_int64(env, t, &s)) { *out = (uint64_t)s; return 1; }
    if (enif_get_uint64(env, t, &u)) { *out = (uint64_t)u; return 1; }
    return 0;
}

static inline ERL_NIF_TERM w2n_make_i32(ErlNifEnv *env, uint32_t v) {
    return enif_make_int(env, (int32_t)v);
}

static inline ERL_NIF_TERM w2n_make_i64(ErlNifEnv *env, uint64_t v) {
    return enif_make_int64(env, (ErlNifSInt64)(int64_t)v);
}

static inline int w2n_get_f32(ErlNifEnv *env, ERL_NIF_TERM t, float *out) {
    double d;
    ErlNifSInt64 i;
    if (enif_get_double(env, t, &d)) { *out = (float)d; return 1; }
    if (enif_get_int64(env, t, &i)) { *out = (float)i; return 1; }
    char atom[32];
    if (enif_get_atom(env, t, atom, sizeof(atom), ERL_NIF_LATIN1)) {
        if (strcmp(atom, "infinity") == 0) { *out = w2n_f32_from_bits(0x7F800000u); return 1; }
        if (strcmp(atom, "neg_infinity") == 0) { *out = w2n_f32_from_bits(0xFF800000u); return 1; }
    }
    int arity;
    const ERL_NIF_TERM *elems;
    if (enif_get_tuple(env, t, &arity, &elems) && arity == 3 &&
        enif_get_atom(env, elems[0], atom, sizeof(atom), ERL_NIF_LATIN1) &&
        strcmp(atom, "nan") == 0) {
        unsigned int sign = 0, payload = 0;
        if (enif_get_uint(env, elems[1], &sign) &&
            enif_get_uint(env, elems[2], &payload)) {
            uint32_t bits = ((sign & 1u) << 31) | 0x7F800000u | (payload & 0x007FFFFFu);
            if ((bits & 0x007FFFFFu) == 0) bits |= 0x00400000u;
            *out = w2n_f32_from_bits(bits);
            return 1;
        }
    }
    return 0;
}

static inline int w2n_get_f64(ErlNifEnv *env, ERL_NIF_TERM t, double *out) {
    double d;
    ErlNifSInt64 i;
    if (enif_get_double(env, t, &d)) { *out = d; return 1; }
    if (enif_get_int64(env, t, &i)) { *out = (double)i; return 1; }
    char atom[32];
    if (enif_get_atom(env, t, atom, sizeof(atom), ERL_NIF_LATIN1)) {
        if (strcmp(atom, "infinity") == 0) { *out = w2n_f64_from_bits(0x7FF0000000000000ULL); return 1; }
        if (strcmp(atom, "neg_infinity") == 0) { *out = w2n_f64_from_bits(0xFFF0000000000000ULL); return 1; }
    }
    int arity;
    const ERL_NIF_TERM *elems;
    if (enif_get_tuple(env, t, &arity, &elems) && arity == 3 &&
        enif_get_atom(env, elems[0], atom, sizeof(atom), ERL_NIF_LATIN1) &&
        strcmp(atom, "nan") == 0) {
        unsigned int sign = 0;
        ErlNifUInt64 payload = 0;
        if (enif_get_uint(env, elems[1], &sign) &&
            enif_get_uint64(env, elems[2], &payload)) {
            uint64_t bits = ((uint64_t)(sign & 1u) << 63) | 0x7FF0000000000000ULL |
                            ((uint64_t)payload & 0x000FFFFFFFFFFFFFULL);
            if ((bits & 0x000FFFFFFFFFFFFFULL) == 0) bits |= 0x0008000000000000ULL;
            *out = w2n_f64_from_bits(bits);
            return 1;
        }
    }
    return 0;
}

static inline ERL_NIF_TERM w2n_make_f32(ErlNifEnv *env, float f) {
    uint32_t bits = w2n_f32_to_bits(f);
    if ((bits & 0x7F800000u) == 0x7F800000u) {
        uint32_t mant = bits & 0x007FFFFFu;
        uint32_t sign = bits >> 31;
        if (mant == 0) {
            return enif_make_atom(env, sign ? "neg_infinity" : "infinity");
        }
        return enif_make_tuple3(env, enif_make_atom(env, "nan"),
                                enif_make_uint(env, sign),
                                enif_make_uint(env, mant));
    }
    return enif_make_double(env, (double)f);
}

static inline ERL_NIF_TERM w2n_make_f64(ErlNifEnv *env, double d) {
    uint64_t bits = w2n_f64_to_bits(d);
    if ((bits & 0x7FF0000000000000ULL) == 0x7FF0000000000000ULL) {
        uint64_t mant = bits & 0x000FFFFFFFFFFFFFULL;
        uint32_t sign = (uint32_t)(bits >> 63);
        if (mant == 0) {
            return enif_make_atom(env, sign ? "neg_infinity" : "infinity");
        }
        return enif_make_tuple3(env, enif_make_atom(env, "nan"),
                                enif_make_uint(env, sign),
                                enif_make_uint64(env, mant));
    }
    return enif_make_double(env, d);
}

static inline int w2n_get_v128(ErlNifEnv *env, ERL_NIF_TERM t, w2n_v128_t *out) {
    ErlNifBinary bin;
    if (!enif_inspect_binary(env, t, &bin) || bin.size != 16) return 0;
    memcpy(out->u8, bin.data, 16);
    return 1;
}

static inline ERL_NIF_TERM w2n_make_v128(ErlNifEnv *env, w2n_v128_t v) {
    ERL_NIF_TERM term;
    unsigned char *dst = enif_make_new_binary(env, 16, &term);
    memcpy(dst, v.u8, 16);
    return term;
}

static inline int w2n_get_ref(ErlNifEnv *env, ERL_NIF_TERM t, w2n_ref_t *out) {
    char atom[16];
    if (enif_get_atom(env, t, atom, sizeof(atom), ERL_NIF_LATIN1) &&
        strcmp(atom, "null") == 0) {
        *out = W2N_NULL_REF;
        return 1;
    }
    int arity;
    const ERL_NIF_TERM *elems;
    ErlNifSInt64 v;
    if (enif_get_tuple(env, t, &arity, &elems) && arity == 2 &&
        enif_get_int64(env, elems[1], &v)) {
        *out = (w2n_ref_t)v;
        return 1;
    }
    if (enif_get_int64(env, t, &v)) { *out = (w2n_ref_t)v; return 1; }
    return 0;
}

static inline ERL_NIF_TERM w2n_make_funcref(ErlNifEnv *env, w2n_ref_t r) {
    if (r < 0) return enif_make_atom(env, "null");
    return enif_make_tuple2(env, enif_make_atom(env, "funcref"), enif_make_int64(env, r));
}

static inline ERL_NIF_TERM w2n_make_externref(ErlNifEnv *env, w2n_ref_t r) {
    if (r < 0) return enif_make_atom(env, "null");
    return enif_make_tuple2(env, enif_make_atom(env, "externref"), enif_make_int64(env, r));
}

static inline ERL_NIF_TERM w2n_make_bin_str(ErlNifEnv *env, const char *s) {
    size_t n = strlen(s);
    ERL_NIF_TERM term;
    unsigned char *p = enif_make_new_binary(env, n, &term);
    if (n > 0) memcpy(p, s, n);
    return term;
}

static inline ERL_NIF_TERM w2n_make_error_map(ErlNifEnv *env, const char *cls,
                                              const char *kind, const char *msg) {
    ERL_NIF_TERM keys[4] = {
        enif_make_atom(env, "class"),
        enif_make_atom(env, "kind"),
        enif_make_atom(env, "msg"),
        enif_make_atom(env, "ctx")
    };
    ERL_NIF_TERM vals[4] = {
        enif_make_atom(env, cls),
        enif_make_atom(env, kind),
        w2n_make_bin_str(env, msg),
        enif_make_new_map(env)
    };
    ERL_NIF_TERM m;
    enif_make_map_from_arrays(env, keys, vals, 4, &m);
    return enif_make_tuple2(env, enif_make_atom(env, "error"), m);
}

static inline ERL_NIF_TERM w2n_make_trap_error(ErlNifEnv *env, const w2n_rt_t *rt) {
    switch (rt->trap) {
    case W2N_TRAP_UNREACHABLE:
        return w2n_make_error_map(env, "trap", "unreachable", "unreachable");
    case W2N_TRAP_DIV_BY_ZERO:
        return w2n_make_error_map(env, "trap", "integer_divide_by_zero", "integer divide by zero");
    case W2N_TRAP_INT_OVERFLOW:
        return w2n_make_error_map(env, "trap", "integer_overflow", "integer overflow");
    case W2N_TRAP_INVALID_CONV:
        return w2n_make_error_map(env, "trap", "invalid_conversion_to_integer",
                                  "invalid conversion to integer");
    case W2N_TRAP_OOB_MEM:
        return w2n_make_error_map(env, "trap", "out_of_bounds_memory_access",
                                  "out of bounds memory access");
    case W2N_TRAP_OOB_TABLE:
        return w2n_make_error_map(env, "trap", "out_of_bounds_table_access",
                                  "out of bounds table access");
    case W2N_TRAP_UNDEF_ELEM:
        return w2n_make_error_map(env, "trap", "undefined_element", "undefined element");
    case W2N_TRAP_UNINIT_ELEM:
        return w2n_make_error_map(env, "trap", "uninitialized_element", "uninitialized element");
    case W2N_TRAP_INDIRECT_TYPE:
        return w2n_make_error_map(env, "trap", "indirect_call_type_mismatch",
                                  "indirect call type mismatch");
    case W2N_TRAP_STACK_EXHAUSTED:
        return w2n_make_error_map(env, "exhaustion", "call_stack_exhausted",
                                  "call stack exhausted");
    case W2N_TRAP_OUT_OF_FUEL:
        return w2n_make_error_map(env, "exhaustion", "out_of_fuel", "out of fuel");
    case W2N_TRAP_TIMEOUT:
        return w2n_make_error_map(env, "exhaustion", "timeout", "execution timed out");
    case W2N_TRAP_KILLED:
        return w2n_make_error_map(env, "trap", "killed", "caller process killed");
    case W2N_TRAP_MEMORY_LIMIT:
        return w2n_make_error_map(env, "exhaustion", "memory_limit", "memory limit exceeded");
    case W2N_TRAP_NULL_REF:
        return w2n_make_error_map(env, "trap", "null_reference", "null function reference");
    case W2N_TRAP_HOST_ERROR:
        return w2n_make_error_map(env, "trap", "host_error",
                                  rt->host_err[0] ? rt->host_err : "host error");
    default:
        return w2n_make_error_map(env, "trap", "trap", "trap");
    }
}

static W2N_UNUSED ERL_NIF_TERM w2n_alloc_state_error(
    ErlNifEnv *env, const w2n_rt_t *rt, int rc)
{
    if (rc == -2) {
        return w2n_make_error_map(
            env, "host", "wasi_init_failed",
            (rt && rt->host_err[0]) ? rt->host_err
                                    : "wasi initialization failed");
    }
    if (rc == -3) {
        return w2n_make_error_map(
            env, "host", "host_init_failed",
            (rt && rt->host_err[0]) ? rt->host_err
                                    : "host initialization failed");
    }
    return w2n_make_error_map(env, "exhaustion", "memory_limit",
                              "memory limit exceeded");
}

/* ------------------------------------------- sparse 4 KiB snapshot/restore */

static inline int w2n_chunk_nonzero(const uint8_t *p) {
    uint64_t acc = 0;
    for (size_t i = 0; i < W2N_SNAP_CHUNK; i += 8) {
        uint64_t w;
        memcpy(&w, p + i, 8);
        acc |= w;
    }
    return acc != 0;
}

static inline ERL_NIF_TERM w2n_snapshot_encode(
    ErlNifEnv *env, const w2n_rt_t *rt, const uint8_t mod_hash[32],
    const void *globals_ptr, uint32_t globals_bytes,
    const uint8_t *dropped_datas, uint32_t n_datas,
    const uint8_t *dropped_elems, uint32_t n_elems)
{
    /* Compute exact size in two fast passes. */
    size_t total = 4 + 4 + 32 + 5 * 4 + globals_bytes + n_datas + n_elems;
    for (uint32_t i = 0; i < rt->n_tables; i++) {
        total += 4 + (size_t)rt->tables[i].len * sizeof(w2n_ref_t);
    }
    for (uint32_t i = 0; i < rt->n_mems; i++) {
        const w2n_mem_t *m = &rt->mems[i];
        uint32_t nchunks = (uint32_t)(m->byte_len / W2N_SNAP_CHUNK);
        total += 8;
        for (uint32_t c = 0; c < nchunks; c++) {
            if (w2n_chunk_nonzero(m->data + (size_t)c * W2N_SNAP_CHUNK)) {
                total += 4 + W2N_SNAP_CHUNK;
            }
        }
    }

    ERL_NIF_TERM bin_term;
    uint8_t *buf = (uint8_t *)enif_make_new_binary(env, total, &bin_term);
    if (!buf) return w2n_make_error_map(env, "exhaustion", "enomem", "out of memory");

    uint8_t *p = buf;
    memcpy(p, "W2NS", 4); p += 4;
    uint32_t hdr[6] = {1u, rt->n_mems, rt->n_tables, globals_bytes, n_datas, n_elems};
    memcpy(p, &hdr[0], 4); p += 4;
    memcpy(p, mod_hash, 32); p += 32;
    memcpy(p, &hdr[1], 5 * 4); p += 5 * 4;
    if (globals_bytes > 0) { memcpy(p, globals_ptr, globals_bytes); p += globals_bytes; }
    if (n_datas > 0) { memcpy(p, dropped_datas, n_datas); p += n_datas; }
    if (n_elems > 0) { memcpy(p, dropped_elems, n_elems); p += n_elems; }

    for (uint32_t i = 0; i < rt->n_tables; i++) {
        uint32_t len = rt->tables[i].len;
        memcpy(p, &len, 4); p += 4;
        if (len > 0) {
            size_t n = (size_t)len * sizeof(w2n_ref_t);
            memcpy(p, rt->tables[i].elems, n);
            p += n;
        }
    }
    for (uint32_t i = 0; i < rt->n_mems; i++) {
        const w2n_mem_t *m = &rt->mems[i];
        uint32_t nchunks = (uint32_t)(m->byte_len / W2N_SNAP_CHUNK);
        memcpy(p, &m->pages, 4); p += 4;
        uint8_t *cnt_pos = p;
        p += 4;
        uint32_t nz = 0;
        for (uint32_t c = 0; c < nchunks; c++) {
            const uint8_t *src = m->data + (size_t)c * W2N_SNAP_CHUNK;
            if (w2n_chunk_nonzero(src)) {
                memcpy(p, &c, 4); p += 4;
                memcpy(p, src, W2N_SNAP_CHUNK); p += W2N_SNAP_CHUNK;
                nz++;
            }
        }
        memcpy(cnt_pos, &nz, 4);
    }
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), bin_term);
}

static inline int w2n_snapshot_decode(
    const uint8_t *data, size_t size, w2n_rt_t *rt, const uint8_t mod_hash[32],
    void *globals_ptr, uint32_t globals_bytes,
    uint8_t *dropped_datas, uint32_t n_datas,
    uint8_t *dropped_elems, uint32_t n_elems)
{
    size_t min_hdr = 4 + 4 + 32 + 5 * 4;
    if (size < min_hdr) return -1;
    const uint8_t *p = data;
    const uint8_t *end = data + size;
    if (memcmp(p, "W2NS", 4) != 0) return -1;
    p += 4;
    uint32_t ver = 0;
    memcpy(&ver, p, 4); p += 4;
    if (ver != 1u) return -1;
    if (memcmp(p, mod_hash, 32) != 0) return -2; /* module mismatch */
    p += 32;
    uint32_t nm, nt, gb, nd, ne;
    memcpy(&nm, p, 4); p += 4;
    memcpy(&nt, p, 4); p += 4;
    memcpy(&gb, p, 4); p += 4;
    memcpy(&nd, p, 4); p += 4;
    memcpy(&ne, p, 4); p += 4;
    if (nm != rt->n_mems || nt != rt->n_tables || gb != globals_bytes ||
        nd != n_datas || ne != n_elems) return -2;

    if ((size_t)(end - p) < (size_t)gb + nd + ne) return -1;
    /* Validate full snapshot layout before mutating instance state. */
    const uint8_t *q = p + gb + nd + ne;
    for (uint32_t i = 0; i < nt; i++) {
        if ((size_t)(end - q) < 4) return -1;
        uint32_t tlen; memcpy(&tlen, q, 4); q += 4;
        if (tlen > rt->tables[i].max_len) return -1;
        size_t bytes = (size_t)tlen * sizeof(w2n_ref_t);
        if ((size_t)(end - q) < bytes) return -1;
        q += bytes;
    }
    for (uint32_t i = 0; i < nm; i++) {
        if ((size_t)(end - q) < 8) return -1;
        uint32_t pages, nz;
        memcpy(&pages, q, 4); q += 4;
        memcpy(&nz, q, 4); q += 4;
        uint32_t lim = rt->mems[i].max_pages < rt->mems[i].hard_max_pages
                           ? rt->mems[i].max_pages : rt->mems[i].hard_max_pages;
        if (pages > lim) return -3;
        uint32_t nchunks = pages * (W2N_PAGE_SIZE / W2N_SNAP_CHUNK);
        if ((size_t)nz > (size_t)(end - q) / (4 + W2N_SNAP_CHUNK)) return -1;
        for (uint32_t k = 0; k < nz; k++) {
            uint32_t cidx; memcpy(&cidx, q, 4);
            if (cidx >= nchunks) return -1;
            q += 4 + W2N_SNAP_CHUNK;
        }
    }
    if (q != end) return -1;

    /* Apply validated snapshot. */
    if (gb > 0) { memcpy(globals_ptr, p, gb); p += gb; }
    if (nd > 0) { memcpy(dropped_datas, p, nd); p += nd; }
    if (ne > 0) { memcpy(dropped_elems, p, ne); p += ne; }

    for (uint32_t i = 0; i < nt; i++) {
        uint32_t tlen; memcpy(&tlen, p, 4); p += 4;
        w2n_table_t *t = &rt->tables[i];
        if (tlen > t->cap) {
            w2n_ref_t *np = (w2n_ref_t *)realloc(t->elems, (size_t)tlen * sizeof(w2n_ref_t));
            if (!np) return -4;
            t->elems = np;
            t->cap = tlen;
        }
        t->len = tlen;
        if (tlen > 0) {
            size_t bytes = (size_t)tlen * sizeof(w2n_ref_t);
            memcpy(t->elems, p, bytes);
            p += bytes;
        }
    }
    for (uint32_t i = 0; i < nm; i++) {
        uint32_t pages, nz;
        memcpy(&pages, p, 4); p += 4;
        memcpy(&nz, p, 4); p += 4;
        w2n_mem_t *m = &rt->mems[i];
        if (pages > m->cap_pages) {
            uint8_t *np = (uint8_t *)calloc((size_t)pages, W2N_PAGE_SIZE);
            if (!np) return -4;
            free(m->data);
            m->data = np;
            m->cap_pages = pages;
        } else if (pages > 0 && m->data) {
            memset(m->data, 0, (size_t)pages * W2N_PAGE_SIZE);
        }
        m->pages = pages;
        m->byte_len = (uint64_t)pages * W2N_PAGE_SIZE;
        for (uint32_t k = 0; k < nz; k++) {
            uint32_t cidx; memcpy(&cidx, p, 4); p += 4;
            memcpy(m->data + (size_t)cidx * W2N_SNAP_CHUNK, p, W2N_SNAP_CHUNK);
            p += W2N_SNAP_CHUNK;
        }
    }
    return 0;
}

#endif /* WASM2NIF_RT_H */
