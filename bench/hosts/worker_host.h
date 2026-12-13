/* Copyright (c) 2026 Benoit Chesneau.
 * SPDX-License-Identifier: Apache-2.0
 */
/* worker_host.h - Pluggable C11 host for erlang_wasm worker reactors
 * (qjs_reactor.wasm, lua_reactor.wasm, py_reactor.wasm).
 *
 * Implements worker.result, worker.context_size, and worker.context, plus
 * host_call/2 operations:
 *   - get_result -> {ok, Binary} | undefined
 *   - clear_result -> ok
 *   - {set_context, Binary} -> ok
 */
#ifndef W2N_WORKER_HOST_H
#define W2N_WORKER_HOST_H

#include "wasm2nif_rt.h"

typedef struct {
    uint8_t *result;
    size_t result_len;
    int has_result;
    uint8_t *context;
    size_t context_len;
    int has_context;
} w2n_worker_host_t;

static inline void w2n_worker_host_free(void *ptr) {
    w2n_worker_host_t *h = (w2n_worker_host_t *)ptr;
    if (!h) return;
    free(h->result);
    free(h->context);
    free(h);
}

static inline ERL_NIF_TERM w2n_worker_host_call(w2n_rt_t *rt, ErlNifEnv *env, ERL_NIF_TERM arg) {
    w2n_worker_host_t *h = (w2n_worker_host_t *)rt->host;
    if (!h) return enif_make_atom(env, "undefined");
    char atom[32];
    if (enif_get_atom(env, arg, atom, sizeof(atom), ERL_NIF_LATIN1)) {
        if (strcmp(atom, "get_result") == 0) {
            if (!h->has_result) return enif_make_atom(env, "undefined");
            ERL_NIF_TERM bin;
            unsigned char *dst = enif_make_new_binary(env, h->result_len, &bin);
            if (h->result_len > 0) memcpy(dst, h->result, h->result_len);
            return enif_make_tuple2(env, enif_make_atom(env, "ok"), bin);
        }
        if (strcmp(atom, "clear_result") == 0) {
            free(h->result);
            h->result = NULL;
            h->result_len = 0;
            h->has_result = 0;
            return enif_make_atom(env, "ok");
        }
    }
    int arity;
    const ERL_NIF_TERM *el;
    if (enif_get_tuple(env, arg, &arity, &el) && arity == 2 &&
        enif_get_atom(env, el[0], atom, sizeof(atom), ERL_NIF_LATIN1) &&
        strcmp(atom, "set_context") == 0) {
        ErlNifBinary b;
        if (!enif_inspect_iolist_as_binary(env, el[1], &b)) return enif_make_badarg(env);
        uint8_t *p = NULL;
        if (b.size > 0) {
            p = (uint8_t *)malloc(b.size);
            if (!p) return w2n_make_error_map(env, "exhaustion", "enomem", "out of memory");
            memcpy(p, b.data, b.size);
        }
        free(h->context);
        h->context = p;
        h->context_len = b.size;
        h->has_context = 1;
        return enif_make_atom(env, "ok");
    }
    return enif_make_badarg(env);
}

static inline int w2n_worker_init(w2n_rt_t *rt, ErlNifEnv *env, ERL_NIF_TERM opts) {
    w2n_worker_host_t *h = (w2n_worker_host_t *)calloc(1, sizeof(w2n_worker_host_t));
    if (!h) return -1;
    ERL_NIF_TERM v;
    if (enif_get_map_value(env, opts, enif_make_atom(env, "context"), &v)) {
        ErlNifBinary b;
        if (enif_inspect_iolist_as_binary(env, v, &b)) {
            if (b.size > 0) {
                h->context = (uint8_t *)malloc(b.size);
                if (!h->context) { free(h); return -1; }
                memcpy(h->context, b.data, b.size);
            }
            h->context_len = b.size;
            h->has_context = 1;
        }
    }
    rt->host = h;
    rt->host_dtor = w2n_worker_host_free;
    rt->host_call = w2n_worker_host_call;
    return 0;
}

static inline void w2n_worker_result(w2n_rt_t *rt, uint32_t ptr, uint32_t len) {
    w2n_worker_host_t *h = (w2n_worker_host_t *)rt->host;
    if (!h) return;
    const uint8_t *src = w2n_mem_ptr(rt, &rt->mems[0], ptr, 0, len);
    uint8_t *p = NULL;
    if (len > 0) {
        p = (uint8_t *)malloc(len);
        if (!p) w2n_trap(rt, W2N_TRAP_HOST_ERROR);
        memcpy(p, src, len);
    }
    free(h->result);
    h->result = p;
    h->result_len = len;
    h->has_result = 1;
}

static inline uint32_t w2n_worker_context_size(w2n_rt_t *rt) {
    w2n_worker_host_t *h = (w2n_worker_host_t *)rt->host;
    if (!h || !h->has_context) return (uint32_t)-1;
    return (uint32_t)h->context_len;
}

static inline uint32_t w2n_worker_context(w2n_rt_t *rt, uint32_t ptr, uint32_t len) {
    w2n_worker_host_t *h = (w2n_worker_host_t *)rt->host;
    if (!h || !h->has_context) return (uint32_t)-1;
    uint8_t *dst = w2n_mem_ptr(rt, &rt->mems[0], ptr, 0, len);
    size_t cp = len < h->context_len ? len : h->context_len;
    if (cp > 0) memcpy(dst, h->context, cp);
    return (uint32_t)cp;
}

#endif /* W2N_WORKER_HOST_H */
