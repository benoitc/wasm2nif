/* Copyright (c) 2026 Benoit Chesneau.
 * SPDX-License-Identifier: Apache-2.0
 */
/* wasm2nif_fiber.h - Portable cooperative stackful fibers for wasm2nif.
 *
 * Included only in the NIF entry translation unit when compiled with
 * `fibers => true` (or `erlang_imports`). Zero overhead when unused.
 *
 * Context switch backends:
 *   - aarch64 (macOS, Linux, FreeBSD): callee-saved register swap
 *   - x86_64  (Linux, macOS, FreeBSD): SysV ABI callee-saved register swap
 *   - POSIX ucontext fallback on other architectures
 *
 * Safety invariants:
 *   - Demand-paged mmap stacks with a PROT_NONE bottom guard page.
 *   - At most one idle guarded stack mapping is cached per instance for reuse
 *     across successive calls; excess stacks and cached stacks are unmapped
 *     promptly on completion, drop, or instance destruction.
 *   - C stack limit (rt->stack_limit) points above a redzone inside the fiber
 *     stack so overflow traps cleanly via longjmp without SIGSEGV handlers.
 *   - Each fiber owns its own jmp_buf (linked via rt->jmp_ptr while active).
 *   - AddressSanitizer fiber switch hooks notify libasan on every switch.
 */
#ifndef WASM2NIF_FIBER_H
#define WASM2NIF_FIBER_H

#include "wasm2nif_rt.h"
#include <sys/mman.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>

#ifndef MAP_ANONYMOUS
#  ifdef MAP_ANON
#    define MAP_ANONYMOUS MAP_ANON
#  endif
#endif

#if defined(__SANITIZE_ADDRESS__)
#  define W2N_FIBER_ASAN 1
#elif defined(__has_feature)
#  if __has_feature(address_sanitizer)
#    define W2N_FIBER_ASAN 1
#  endif
#endif

#if defined(W2N_FIBER_ASAN)
extern void __sanitizer_start_switch_fiber(void **fake_stack_save,
                                           const void *bottom, size_t size);
extern void __sanitizer_finish_switch_fiber(void *fake_stack_save,
                                            const void **bottom_old,
                                            size_t *size_old);
extern void __asan_unpoison_memory_region(void const volatile *addr,
                                          size_t size);
#endif

#define W2N_FIBER_DEFAULT_STACK  (1024u * 1024u)
#define W2N_FIBER_MIN_STACK      (65536u)
#define W2N_FIBER_MAX_STACK      (16u * 1024u * 1024u)
#define W2N_FIBER_DEFAULT_MAX    256u
#define W2N_FIBER_REDZONE        32768u
#define W2N_FIBER_MAX_VALS       32u

#define W2N_FIBER_PARKED   1
#define W2N_FIBER_RUNNING  2
#define W2N_FIBER_FINISHED 3

#define W2N_FY_DONE       0
#define W2N_FY_HOST_CALL  1
#define W2N_FY_TRAP       2
#define W2N_FY_WASI_EXIT  3

typedef union {
    uint32_t i32;
    uint64_t i64;
    float f32;
    double f64;
    w2n_v128_t v128;
    w2n_ref_t ref;
} w2n_val_t;

/* ------------------------------------------- architecture context switch */

#if defined(__aarch64__)

typedef struct {
    uint64_t regs[22]; /* x19..x30 (12), sp (1), d8..d15 (8), pad (1) */
} w2n_ctx_t;

extern __attribute__((visibility("hidden"))) void
w2n_ctx_swap(w2n_ctx_t *from, const w2n_ctx_t *to);
extern __attribute__((visibility("hidden"))) void
w2n_ctx_trampoline(void);

#if defined(__APPLE__)
__asm__(
    ".text\n"
    ".p2align 4\n"
    ".private_extern _w2n_ctx_swap\n"
    "_w2n_ctx_swap:\n"
    "    stp x19, x20, [x0, #0]\n"
    "    stp x21, x22, [x0, #16]\n"
    "    stp x23, x24, [x0, #32]\n"
    "    stp x25, x26, [x0, #48]\n"
    "    stp x27, x28, [x0, #64]\n"
    "    stp x29, x30, [x0, #80]\n"
    "    mov x9, sp\n"
    "    str x9, [x0, #96]\n"
    "    stp d8,  d9,  [x0, #104]\n"
    "    stp d10, d11, [x0, #120]\n"
    "    stp d12, d13, [x0, #136]\n"
    "    stp d14, d15, [x0, #152]\n"
    "    ldp x19, x20, [x1, #0]\n"
    "    ldp x21, x22, [x1, #16]\n"
    "    ldp x23, x24, [x1, #32]\n"
    "    ldp x25, x26, [x1, #48]\n"
    "    ldp x27, x28, [x1, #64]\n"
    "    ldp x29, x30, [x1, #80]\n"
    "    ldr x9, [x1, #96]\n"
    "    mov sp, x9\n"
    "    ldp d8,  d9,  [x1, #104]\n"
    "    ldp d10, d11, [x1, #120]\n"
    "    ldp d12, d13, [x1, #136]\n"
    "    ldp d14, d15, [x1, #152]\n"
    "    ret\n"
    ".p2align 4\n"
    ".private_extern _w2n_ctx_trampoline\n"
    "_w2n_ctx_trampoline:\n"
    "    mov x0, x20\n"
    "    mov x29, #0\n"
    "    mov x30, #0\n"
    "    br  x19\n"
);
#else
__asm__(
    ".pushsection .text\n"
    ".p2align 4\n"
    ".globl w2n_ctx_swap\n"
    ".hidden w2n_ctx_swap\n"
    ".type w2n_ctx_swap, @function\n"
    "w2n_ctx_swap:\n"
    "    stp x19, x20, [x0, #0]\n"
    "    stp x21, x22, [x0, #16]\n"
    "    stp x23, x24, [x0, #32]\n"
    "    stp x25, x26, [x0, #48]\n"
    "    stp x27, x28, [x0, #64]\n"
    "    stp x29, x30, [x0, #80]\n"
    "    mov x9, sp\n"
    "    str x9, [x0, #96]\n"
    "    stp d8,  d9,  [x0, #104]\n"
    "    stp d10, d11, [x0, #120]\n"
    "    stp d12, d13, [x0, #136]\n"
    "    stp d14, d15, [x0, #152]\n"
    "    ldp x19, x20, [x1, #0]\n"
    "    ldp x21, x22, [x1, #16]\n"
    "    ldp x23, x24, [x1, #32]\n"
    "    ldp x25, x26, [x1, #48]\n"
    "    ldp x27, x28, [x1, #64]\n"
    "    ldp x29, x30, [x1, #80]\n"
    "    ldr x9, [x1, #96]\n"
    "    mov sp, x9\n"
    "    ldp d8,  d9,  [x1, #104]\n"
    "    ldp d10, d11, [x1, #120]\n"
    "    ldp d12, d13, [x1, #136]\n"
    "    ldp d14, d15, [x1, #152]\n"
    "    ret\n"
    ".size w2n_ctx_swap, .-w2n_ctx_swap\n"
    ".p2align 4\n"
    ".globl w2n_ctx_trampoline\n"
    ".hidden w2n_ctx_trampoline\n"
    ".type w2n_ctx_trampoline, @function\n"
    "w2n_ctx_trampoline:\n"
    "    mov x0, x20\n"
    "    mov x29, #0\n"
    "    mov x30, #0\n"
    "    br  x19\n"
    ".size w2n_ctx_trampoline, .-w2n_ctx_trampoline\n"
    ".popsection\n"
);
#endif

static inline void w2n_ctx_init(w2n_ctx_t *ctx, void *stack_top,
                                void (*entry)(void *), void *arg) {
    memset(ctx, 0, sizeof(*ctx));
    uintptr_t sp = (uintptr_t)stack_top & ~(uintptr_t)15u;
    ctx->regs[0]  = (uint64_t)(uintptr_t)entry;              /* x19 */
    ctx->regs[1]  = (uint64_t)(uintptr_t)arg;                /* x20 */
    ctx->regs[10] = 0u;                                      /* x29 (fp) */
    ctx->regs[11] = (uint64_t)(uintptr_t)w2n_ctx_trampoline; /* x30 (lr) */
    ctx->regs[12] = (uint64_t)sp;                            /* sp */
}

#elif defined(__x86_64__)

typedef struct {
    uint64_t regs[8]; /* rbx, rbp, r12, r13, r14, r15, rsp, pad */
} w2n_ctx_t;

extern __attribute__((visibility("hidden"))) void
w2n_ctx_swap(w2n_ctx_t *from, const w2n_ctx_t *to);
extern __attribute__((visibility("hidden"))) void
w2n_ctx_trampoline(void);

#if defined(__APPLE__)
__asm__(
    ".text\n"
    ".p2align 4\n"
    ".private_extern _w2n_ctx_swap\n"
    "_w2n_ctx_swap:\n"
    "    movq %rbx,  0(%rdi)\n"
    "    movq %rbp,  8(%rdi)\n"
    "    movq %r12, 16(%rdi)\n"
    "    movq %r13, 24(%rdi)\n"
    "    movq %r14, 32(%rdi)\n"
    "    movq %r15, 40(%rdi)\n"
    "    movq %rsp, 48(%rdi)\n"
    "    movq  0(%rsi), %rbx\n"
    "    movq  8(%rsi), %rbp\n"
    "    movq 16(%rsi), %r12\n"
    "    movq 24(%rsi), %r13\n"
    "    movq 32(%rsi), %r14\n"
    "    movq 40(%rsi), %r15\n"
    "    movq 48(%rsi), %rsp\n"
    "    ret\n"
    ".p2align 4\n"
    ".private_extern _w2n_ctx_trampoline\n"
    "_w2n_ctx_trampoline:\n"
    "    movq %r13, %rdi\n"
    "    xorq %rbp, %rbp\n"
    "    jmpq *%r12\n"
);
#else
__asm__(
    ".pushsection .text\n"
    ".p2align 4\n"
    ".globl w2n_ctx_swap\n"
    ".hidden w2n_ctx_swap\n"
    ".type w2n_ctx_swap, @function\n"
    "w2n_ctx_swap:\n"
    "    movq %rbx,  0(%rdi)\n"
    "    movq %rbp,  8(%rdi)\n"
    "    movq %r12, 16(%rdi)\n"
    "    movq %r13, 24(%rdi)\n"
    "    movq %r14, 32(%rdi)\n"
    "    movq %r15, 40(%rdi)\n"
    "    movq %rsp, 48(%rdi)\n"
    "    movq  0(%rsi), %rbx\n"
    "    movq  8(%rsi), %rbp\n"
    "    movq 16(%rsi), %r12\n"
    "    movq 24(%rsi), %r13\n"
    "    movq 32(%rsi), %r14\n"
    "    movq 40(%rsi), %r15\n"
    "    movq 48(%rsi), %rsp\n"
    "    ret\n"
    ".size w2n_ctx_swap, .-w2n_ctx_swap\n"
    ".p2align 4\n"
    ".globl w2n_ctx_trampoline\n"
    ".hidden w2n_ctx_trampoline\n"
    ".type w2n_ctx_trampoline, @function\n"
    "w2n_ctx_trampoline:\n"
    "    movq %r13, %rdi\n"
    "    xorq %rbp, %rbp\n"
    "    jmpq *%r12\n"
    ".size w2n_ctx_trampoline, .-w2n_ctx_trampoline\n"
    ".popsection\n"
);
#endif

static inline void w2n_ctx_init(w2n_ctx_t *ctx, void *stack_top,
                                void (*entry)(void *), void *arg) {
    memset(ctx, 0, sizeof(*ctx));
    uintptr_t sp = ((uintptr_t)stack_top & ~(uintptr_t)15u) - 16u;
    uint64_t *frame = (uint64_t *)sp;
    frame[0] = (uint64_t)(uintptr_t)w2n_ctx_trampoline; /* popped by swap ret */
    frame[1] = 0u; /* dummy return addr so entry sees rsp % 16 == 8 */
    ctx->regs[2] = (uint64_t)(uintptr_t)entry; /* r12 */
    ctx->regs[3] = (uint64_t)(uintptr_t)arg;   /* r13 */
    ctx->regs[6] = (uint64_t)sp;               /* rsp */
}

#else

/* Portable POSIX ucontext fallback for other architectures. */
#include <ucontext.h>

typedef struct {
    ucontext_t uc;
} w2n_ctx_t;

typedef struct {
    void (*entry)(void *);
    void *arg;
} w2n_uc_start_t;

static void w2n_uc_trampoline(uint32_t hi, uint32_t lo) {
    uint64_t p = (((uint64_t)hi) << 32) | (uint64_t)lo;
    w2n_uc_start_t *st = (w2n_uc_start_t *)(uintptr_t)p;
    st->entry(st->arg);
}

static inline void w2n_ctx_swap(w2n_ctx_t *from, const w2n_ctx_t *to) {
    swapcontext(&from->uc, &to->uc);
}

static inline void w2n_ctx_init(w2n_ctx_t *ctx, void *stack_bottom,
                                size_t stack_size,
                                void (*entry)(void *), void *arg) {
    getcontext(&ctx->uc);
    uintptr_t top = ((uintptr_t)stack_bottom + stack_size) & ~(uintptr_t)15u;
    w2n_uc_start_t *st = (w2n_uc_start_t *)(top - sizeof(w2n_uc_start_t));
    st->entry = entry;
    st->arg = arg;
    ctx->uc.uc_stack.ss_sp = stack_bottom;
    ctx->uc.uc_stack.ss_size = (size_t)((uintptr_t)st - (uintptr_t)stack_bottom);
    ctx->uc.uc_link = NULL;
    uintptr_t p = (uintptr_t)st;
    makecontext(&ctx->uc, (void (*)(void))w2n_uc_trampoline, 2,
                (uint32_t)((uint64_t)p >> 32), (uint32_t)p);
}

#endif

/* ---------------------------------------------------------- fiber runtime */

typedef struct w2n_fiber_s {
    uint64_t id;
    int state;
    w2n_rt_t *rt;
    void *inst;
    void (*entry_fn)(struct w2n_fiber_s *f);

    /* Demand-paged stack allocation (guard page at stack_alloc). */
    void *stack_alloc;
    size_t stack_alloc_size;
    void *stack_bottom;
    size_t stack_size;

    /* Saved contexts and per-fiber trap frame. */
    w2n_ctx_t fiber_ctx;
    w2n_ctx_t caller_ctx;
    jmp_buf jmp;

#if defined(W2N_FIBER_ASAN)
    const void *caller_stack_bottom;
    size_t caller_stack_size;
#endif

    /* Execution & yield state. */
    uint32_t export_idx;
    uint32_t yield_kind;
    uint32_t yield_imp_idx;
    uint32_t n_io;
    int resume_trap;
    uint32_t saved_depth_rem;
    w2n_val_t io_vals[W2N_FIBER_MAX_VALS];

    struct w2n_fiber_s *next;
} w2n_fiber_t;

typedef struct {
    void *alloc;
    size_t alloc_size;
    void *bottom;
    size_t size;
} w2n_fiber_stack_t;

typedef struct {
    w2n_fiber_t *head;
    uint64_t next_id;
    uint32_t live;
    uint32_t max_fibers;
    size_t stack_bytes;
    w2n_fiber_stack_t cached_stack;
} w2n_fiber_table_t;

static inline size_t w2n_os_page_size(void) {
    long ps = sysconf(_SC_PAGESIZE);
    return (ps > 0 && (ps & (ps - 1)) == 0) ? (size_t)ps : 4096u;
}

static inline void w2n_fiber_stack_unmap(void *alloc, size_t alloc_size) {
    if (alloc) {
        munmap(alloc, alloc_size);
    }
}

static W2N_UNUSED void w2n_fiber_free_one(w2n_fiber_t *f) {
    if (!f) return;
    w2n_fiber_stack_unmap(f->stack_alloc, f->stack_alloc_size);
    f->stack_alloc = NULL;
    f->stack_alloc_size = 0;
    f->stack_bottom = NULL;
    f->stack_size = 0;
    free(f);
}

static W2N_UNUSED void w2n_fiber_recycle_one(w2n_fiber_table_t *ft,
                                             w2n_fiber_t *f) {
    if (!f) return;
    if (ft && f->stack_alloc && ft->cached_stack.alloc == NULL) {
#if defined(W2N_FIBER_ASAN)
        __asan_unpoison_memory_region(f->stack_bottom, f->stack_size);
#endif
        ft->cached_stack.alloc = f->stack_alloc;
        ft->cached_stack.alloc_size = f->stack_alloc_size;
        ft->cached_stack.bottom = f->stack_bottom;
        ft->cached_stack.size = f->stack_size;
        f->stack_alloc = NULL;
        f->stack_alloc_size = 0;
        f->stack_bottom = NULL;
        f->stack_size = 0;
    }
    w2n_fiber_free_one(f);
}

static W2N_UNUSED void w2n_fiber_table_free(void *ptr) {
    w2n_fiber_table_t *ft = (w2n_fiber_table_t *)ptr;
    if (!ft) return;
    w2n_fiber_t *cur = ft->head;
    while (cur) {
        w2n_fiber_t *nxt = cur->next;
        w2n_fiber_free_one(cur);
        cur = nxt;
    }
    ft->head = NULL;
    ft->live = 0;
    w2n_fiber_stack_unmap(ft->cached_stack.alloc, ft->cached_stack.alloc_size);
    ft->cached_stack.alloc = NULL;
    ft->cached_stack.alloc_size = 0;
    ft->cached_stack.bottom = NULL;
    ft->cached_stack.size = 0;
    free(ft);
}

static W2N_UNUSED int w2n_fiber_table_init(w2n_rt_t *rt, ErlNifEnv *env,
                                           ERL_NIF_TERM opts) {
    w2n_fiber_table_t *ft =
        (w2n_fiber_table_t *)calloc(1, sizeof(w2n_fiber_table_t));
    if (!ft) return -1;
    ft->next_id = 1u;
    ft->max_fibers = W2N_FIBER_DEFAULT_MAX;
    ft->stack_bytes = W2N_FIBER_DEFAULT_STACK;

    ERL_NIF_TERM v;
    unsigned int u = 0;
    if (enif_get_map_value(env, opts, enif_make_atom(env, "max_fibers"), &v) &&
        enif_get_uint(env, v, &u) && u > 0u) {
        ft->max_fibers = u;
    }
    if (enif_get_map_value(env, opts, enif_make_atom(env, "fiber_stack_bytes"),
                           &v) &&
        enif_get_uint(env, v, &u)) {
        if (u < W2N_FIBER_MIN_STACK) u = W2N_FIBER_MIN_STACK;
        if (u > W2N_FIBER_MAX_STACK) u = W2N_FIBER_MAX_STACK;
        ft->stack_bytes = (size_t)u;
    }

    rt->fibers = ft;
    rt->fibers_dtor = w2n_fiber_table_free;
    return 0;
}

static W2N_UNUSED w2n_fiber_t *w2n_fiber_find(w2n_fiber_table_t *ft,
                                              uint64_t id) {
    for (w2n_fiber_t *cur = ft->head; cur; cur = cur->next) {
        if (cur->id == id) return cur;
    }
    return NULL;
}

static W2N_UNUSED void w2n_fiber_remove(w2n_fiber_table_t *ft,
                                        w2n_fiber_t *target) {
    w2n_fiber_t **pp = &ft->head;
    while (*pp) {
        if (*pp == target) {
            *pp = target->next;
            target->next = NULL;
            if (ft->live > 0u) ft->live--;
            return;
        }
        pp = &(*pp)->next;
    }
}

static W2N_NOINLINE void w2n_fiber_switch_to_caller(w2n_fiber_t *f, int exiting) {
#if defined(W2N_FIBER_ASAN)
    void *fake_stack_save = NULL;
    __sanitizer_start_switch_fiber(exiting ? NULL : &fake_stack_save,
                                   f->caller_stack_bottom,
                                   f->caller_stack_size);
    w2n_ctx_swap(&f->fiber_ctx, &f->caller_ctx);
    __sanitizer_finish_switch_fiber(fake_stack_save,
                                    &f->caller_stack_bottom,
                                    &f->caller_stack_size);
#else
    (void)exiting;
    w2n_ctx_swap(&f->fiber_ctx, &f->caller_ctx);
#endif
}

static W2N_NORETURN W2N_NOINLINE void w2n_fiber_entry(void *arg) {
    w2n_fiber_t * volatile f = (w2n_fiber_t *)arg;
#if defined(W2N_FIBER_ASAN)
    __sanitizer_finish_switch_fiber(NULL,
                                    &f->caller_stack_bottom,
                                    &f->caller_stack_size);
#endif
    int trapped = setjmp(f->jmp);
    if (trapped == 0) {
        f->entry_fn(f);
        f->yield_kind = W2N_FY_DONE;
    } else if (trapped == (int)W2N_TRAP_WASI_EXIT) {
        f->yield_kind = W2N_FY_WASI_EXIT;
    } else {
        f->yield_kind = W2N_FY_TRAP;
    }
    f->state = W2N_FIBER_FINISHED;
    w2n_fiber_switch_to_caller(f, 1);
    abort();
}

static W2N_UNUSED w2n_fiber_t *w2n_fiber_alloc(
    w2n_rt_t *rt, void *inst, uint32_t export_idx,
    void (*entry_fn)(w2n_fiber_t *))
{
    w2n_fiber_table_t *ft = (w2n_fiber_table_t *)rt->fibers;
    if (!ft || ft->live >= ft->max_fibers) return NULL;

    w2n_fiber_t *f = (w2n_fiber_t *)calloc(1, sizeof(w2n_fiber_t));
    if (!f) return NULL;

    if (ft->cached_stack.alloc != NULL) {
        f->stack_alloc = ft->cached_stack.alloc;
        f->stack_alloc_size = ft->cached_stack.alloc_size;
        f->stack_bottom = ft->cached_stack.bottom;
        f->stack_size = ft->cached_stack.size;
        ft->cached_stack.alloc = NULL;
        ft->cached_stack.alloc_size = 0;
        ft->cached_stack.bottom = NULL;
        ft->cached_stack.size = 0;
    } else {
        size_t ps = w2n_os_page_size();
        size_t stack_sz = (ft->stack_bytes + ps - 1u) & ~(ps - 1u);
        size_t total_sz = stack_sz + ps;
        void *mem = mmap(NULL, total_sz, PROT_READ | PROT_WRITE,
                         MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (mem == MAP_FAILED) {
            free(f);
            return NULL;
        }
        if (mprotect(mem, ps, PROT_NONE) != 0) {
            munmap(mem, total_sz);
            free(f);
            return NULL;
        }
        f->stack_alloc = mem;
        f->stack_alloc_size = total_sz;
        f->stack_bottom = (uint8_t *)mem + ps;
        f->stack_size = stack_sz;
    }

    f->id = ft->next_id++;
    f->state = W2N_FIBER_PARKED;
    f->rt = rt;
    f->inst = inst;
    f->entry_fn = entry_fn;
    f->export_idx = export_idx;
    f->saved_depth_rem = rt->max_depth + 1u;

#if defined(__aarch64__) || defined(__x86_64__)
    w2n_ctx_init(&f->fiber_ctx, (uint8_t *)f->stack_bottom + f->stack_size,
                 w2n_fiber_entry, f);
#else
    w2n_ctx_init(&f->fiber_ctx, f->stack_bottom, f->stack_size,
                 w2n_fiber_entry, f);
#endif

    f->next = ft->head;
    ft->head = f;
    ft->live++;
    return f;
}

static W2N_NOINLINE W2N_UNUSED void w2n_fiber_run_slice(
    ErlNifEnv *env, w2n_rt_t *rt, w2n_fiber_t *f,
    uint64_t fuel, int fuel_inf, int64_t timeout_us)
{
    ErlNifMonitor mon;
    int mon_ok = 0;
    size_t redzone = f->stack_size >= 131072u ? W2N_FIBER_REDZONE
                                              : (f->stack_size / 4u);

    w2n_begin_call(env, rt, fuel, fuel_inf, timeout_us, &mon, &mon_ok, 0u);
    /* Override stack_limit and depth_rem for this fiber stack. */
    rt->stack_limit = (uintptr_t)f->stack_bottom + redzone;
    rt->depth_rem = f->saved_depth_rem;
    rt->jmp_ptr = &f->jmp;
    rt->active_fiber = f;
    f->state = W2N_FIBER_RUNNING;

#if defined(W2N_FIBER_ASAN)
    void *fake_stack_save = NULL;
    __sanitizer_start_switch_fiber(&fake_stack_save,
                                   f->stack_bottom, f->stack_size);
    w2n_ctx_swap(&f->caller_ctx, &f->fiber_ctx);
    __sanitizer_finish_switch_fiber(fake_stack_save, NULL, NULL);
#else
    w2n_ctx_swap(&f->caller_ctx, &f->fiber_ctx);
#endif

    f->saved_depth_rem = rt->depth_rem;
    rt->active_fiber = NULL;
    rt->jmp_ptr = NULL;
    if (f->state == W2N_FIBER_RUNNING) {
        f->state = W2N_FIBER_PARKED;
    }
    w2n_end_call(env, rt, &mon, mon_ok);
}

static W2N_NOINLINE W2N_UNUSED w2n_fiber_t *w2n_fiber_current_or_trap(w2n_rt_t *rt) {
    w2n_fiber_t *f = (w2n_fiber_t *)rt->active_fiber;
    if (W2N_UNLIKELY(!f)) {
        w2n_set_host_err(rt, "erlang import called outside fiber");
        w2n_trap(rt, W2N_TRAP_HOST_ERROR);
    }
    return f;
}

static W2N_NOINLINE W2N_UNUSED void w2n_fiber_yield_host(
    w2n_rt_t *rt, uint32_t imp_idx, uint32_t n_args)
{
    w2n_fiber_t *f = w2n_fiber_current_or_trap(rt);
    f->yield_kind = W2N_FY_HOST_CALL;
    f->yield_imp_idx = imp_idx;
    f->n_io = n_args;
    f->resume_trap = 0;
    w2n_fiber_switch_to_caller(f, 0);
    if (W2N_UNLIKELY(f->resume_trap)) {
        w2n_trap(rt, W2N_TRAP_HOST_ERROR);
    }
}

#endif /* WASM2NIF_FIBER_H */
