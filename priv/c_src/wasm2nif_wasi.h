/* Copyright (c) 2026 Benoit Chesneau.
 * SPDX-License-Identifier: Apache-2.0
 */
/* wasm2nif_wasi.h - Capability-scoped portable C11 WASI Preview 1 shim.
 *
 * Security invariants:
 * - No ambient filesystem access: only explicitly preopened directories
 *   configured in `new(#{dirs => [...]})` are reachable.
 * - TOCTOU-safe component-by-component path walk using openat(..., O_NOFOLLOW)
 *   plus (st_dev, st_ino) root identity check on `..` so symlinks and `..` can
 *   never escape a preopened directory.
 * - All guest linear-memory pointers are bounds-checked via w2n_mem_ptr.
 */
#ifndef WASM2NIF_WASI_H
#define WASM2NIF_WASI_H

#include "wasm2nif_rt.h"
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <dirent.h>
#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
#include <stdlib.h>
#define W2N_HAVE_ARC4RANDOM 1
#elif defined(__linux__)
#include <sys/random.h>
#define W2N_HAVE_GETRANDOM 1
#endif

#ifndef O_DIRECTORY
#define O_DIRECTORY 0
#endif
#ifndef O_NOFOLLOW
#define O_NOFOLLOW 0
#endif
#ifndef O_CLOEXEC
#define O_CLOEXEC 0
#endif

/* WASI Preview 1 errno values */
#define W2N_WASI_ESUCCESS    0u
#define W2N_WASI_EACCES      2u
#define W2N_WASI_EAGAIN      6u
#define W2N_WASI_EBADF       8u
#define W2N_WASI_EBUSY       10u
#define W2N_WASI_EEXIST      20u
#define W2N_WASI_EFAULT      21u
#define W2N_WASI_EFBIG       22u
#define W2N_WASI_EINVAL      28u
#define W2N_WASI_EIO         29u
#define W2N_WASI_EISDIR      31u
#define W2N_WASI_ELOOP       32u
#define W2N_WASI_EMFILE      33u
#define W2N_WASI_ENAMETOOLONG 37u
#define W2N_WASI_ENOENT      44u
#define W2N_WASI_ENOMEM      48u
#define W2N_WASI_ENOSPC      51u
#define W2N_WASI_ENOSYS      52u
#define W2N_WASI_ENOTDIR     54u
#define W2N_WASI_ENOTEMPTY   55u
#define W2N_WASI_ENOTSUP     58u
#define W2N_WASI_EPERM       63u
#define W2N_WASI_EPIPE       64u
#define W2N_WASI_EROFS       69u
#define W2N_WASI_ESPIPE      70u
#define W2N_WASI_EXDEV       75u
#define W2N_WASI_ENOTCAPABLE 76u

/* WASI filetypes */
#define W2N_WT_UNKNOWN 0u
#define W2N_WT_BLOCK   1u
#define W2N_WT_CHAR    2u
#define W2N_WT_DIR     3u
#define W2N_WT_REG     4u
#define W2N_WT_SYMLINK 7u

/* WASI oflags & fdflags */
#define W2N_O_CREAT     1u
#define W2N_O_DIRECTORY 2u
#define W2N_O_EXCL      4u
#define W2N_O_TRUNC     8u
#define W2N_FDFLAG_APPEND   1u
#define W2N_FDFLAG_NONBLOCK 4u

/* WASI Preview 1 rights masks */
#define W2N_RIGHT_FD_DATASYNC           (1ULL << 0)
#define W2N_RIGHT_READ                  (1ULL << 1)
#define W2N_RIGHT_FD_SEEK               (1ULL << 2)
#define W2N_RIGHT_FD_FDSTAT_SET_FLAGS   (1ULL << 3)
#define W2N_RIGHT_FD_SYNC               (1ULL << 4)
#define W2N_RIGHT_FD_TELL               (1ULL << 5)
#define W2N_RIGHT_WRITE                 (1ULL << 6)
#define W2N_RIGHT_FD_ADVISE             (1ULL << 7)
#define W2N_RIGHT_FD_ALLOCATE           (1ULL << 8)
#define W2N_RIGHT_PATH_CREATE_DIR       (1ULL << 9)
#define W2N_RIGHT_PATH_CREATE_FILE      (1ULL << 10)
#define W2N_RIGHT_PATH_LINK_SRC         (1ULL << 11)
#define W2N_RIGHT_PATH_LINK_DST         (1ULL << 12)
#define W2N_RIGHT_PATH_OPEN             (1ULL << 13)
#define W2N_RIGHT_FD_READDIR            (1ULL << 14)
#define W2N_RIGHT_PATH_READLINK         (1ULL << 15)
#define W2N_RIGHT_PATH_RENAME_SRC       (1ULL << 16)
#define W2N_RIGHT_PATH_RENAME_DST       (1ULL << 17)
#define W2N_RIGHT_PATH_FILESTAT_GET     (1ULL << 18)
#define W2N_RIGHT_PATH_FILESTAT_SIZE    (1ULL << 19)
#define W2N_RIGHT_PATH_FILESTAT_TIMES   (1ULL << 20)
#define W2N_RIGHT_FD_FILESTAT_GET       (1ULL << 21)
#define W2N_RIGHT_FD_FILESTAT_SIZE      (1ULL << 22)
#define W2N_RIGHT_FD_FILESTAT_TIMES     (1ULL << 23)
#define W2N_RIGHT_PATH_SYMLINK          (1ULL << 24)
#define W2N_RIGHT_PATH_REMOVE_DIR       (1ULL << 25)
#define W2N_RIGHT_PATH_UNLINK_FILE      (1ULL << 26)
#define W2N_RIGHT_POLL_FD_READWRITE     (1ULL << 27)
#define W2N_RIGHTS_RO ( \
    W2N_RIGHT_READ | W2N_RIGHT_FD_SEEK | W2N_RIGHT_FD_TELL | \
    W2N_RIGHT_FD_ADVISE | W2N_RIGHT_PATH_OPEN | W2N_RIGHT_FD_READDIR | \
    W2N_RIGHT_PATH_READLINK | W2N_RIGHT_PATH_FILESTAT_GET | \
    W2N_RIGHT_FD_FILESTAT_GET | W2N_RIGHT_POLL_FD_READWRITE)
#define W2N_RIGHTS_RW 0x000000001FFFFFFFULL

#define W2N_WASI_MAX_FDS 256
#define W2N_WASI_MAX_OUT (16u * 1024u * 1024u)

typedef struct {
    int in_use;
    int host_fd;
    int is_dir;
    int is_preopen;
    int writable;
    dev_t root_dev;
    ino_t root_ino;
    char *preopen_name;
    DIR *dirp;
} w2n_wasi_fd_t;

typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
    size_t limit;
} w2n_buf_t;

typedef struct {
    char **args;
    uint32_t argc;
    size_t args_buf_size;
    char **envs;
    uint32_t envc;
    size_t env_buf_size;
    uint8_t *stdin_data;
    size_t stdin_len;
    size_t stdin_pos;
    int capture_stdout;
    int capture_stderr;
    w2n_buf_t stdout_buf;
    w2n_buf_t stderr_buf;
    int allow_clocks;
    int allow_random;
    w2n_wasi_fd_t fds[W2N_WASI_MAX_FDS];
} w2n_wasi_t;

static inline uint32_t w2n_wasi_errno(int e) {
    switch (e) {
    case 0: return W2N_WASI_ESUCCESS;
    case EACCES: return W2N_WASI_EACCES;
    case EAGAIN: return W2N_WASI_EAGAIN;
    case EBADF: return W2N_WASI_EBADF;
    case EBUSY: return W2N_WASI_EBUSY;
    case EEXIST: return W2N_WASI_EEXIST;
    case EFAULT: return W2N_WASI_EFAULT;
    case EFBIG: return W2N_WASI_EFBIG;
    case EINVAL: return W2N_WASI_EINVAL;
    case EIO: return W2N_WASI_EIO;
    case EISDIR: return W2N_WASI_EISDIR;
    case ELOOP: return W2N_WASI_ELOOP;
    case EMFILE: return W2N_WASI_EMFILE;
    case ENAMETOOLONG: return W2N_WASI_ENAMETOOLONG;
    case ENOENT: return W2N_WASI_ENOENT;
    case ENOMEM: return W2N_WASI_ENOMEM;
    case ENOSPC: return W2N_WASI_ENOSPC;
    case ENOSYS: return W2N_WASI_ENOSYS;
    case ENOTDIR: return W2N_WASI_ENOTDIR;
    case ENOTEMPTY: return W2N_WASI_ENOTEMPTY;
    case ENOTSUP: return W2N_WASI_ENOTSUP;
    case EPERM: return W2N_WASI_EPERM;
    case EPIPE: return W2N_WASI_EPIPE;
    case EROFS: return W2N_WASI_EROFS;
    case ESPIPE: return W2N_WASI_ESPIPE;
    case EXDEV: return W2N_WASI_EXDEV;
    default: return W2N_WASI_EIO;
    }
}

static inline uint32_t w2n_wasi_open_errno(int e) {
#if defined(__FreeBSD__) || defined(__DragonFly__)
    if (e == EMLINK) return W2N_WASI_ELOOP;
#elif defined(__NetBSD__)
    if (e == EFTYPE) return W2N_WASI_ELOOP;
#endif
    return w2n_wasi_errno(e);
}

static inline uint8_t w2n_wasi_filetype(mode_t m) {
    if (S_ISREG(m)) return W2N_WT_REG;
    if (S_ISDIR(m)) return W2N_WT_DIR;
    if (S_ISLNK(m)) return W2N_WT_SYMLINK;
    if (S_ISCHR(m)) return W2N_WT_CHAR;
    if (S_ISBLK(m)) return W2N_WT_BLOCK;
    return W2N_WT_UNKNOWN;
}

static inline uint64_t w2n_stat_ns(const struct stat *st, int which) {
#if defined(__APPLE__)
    const struct timespec *ts = (which == 0) ? &st->st_atimespec
                              : (which == 1) ? &st->st_mtimespec
                              : &st->st_ctimespec;
#else
    const struct timespec *ts = (which == 0) ? &st->st_atim
                              : (which == 1) ? &st->st_mtim
                              : &st->st_ctim;
#endif
    return (uint64_t)ts->tv_sec * 1000000000ULL + (uint64_t)ts->tv_nsec;
}

static inline void w2n_write_filestat(uint8_t *dst, const struct stat *st) {
    uint64_t dev = w2n_le64((uint64_t)st->st_dev);
    uint64_t ino = w2n_le64((uint64_t)st->st_ino);
    uint8_t ft = w2n_wasi_filetype(st->st_mode);
    uint64_t nlink = w2n_le64((uint64_t)st->st_nlink);
    uint64_t sz = w2n_le64((uint64_t)st->st_size);
    uint64_t atim = w2n_le64(w2n_stat_ns(st, 0));
    uint64_t mtim = w2n_le64(w2n_stat_ns(st, 1));
    uint64_t ctim = w2n_le64(w2n_stat_ns(st, 2));
    memset(dst, 0, 64);
    memcpy(dst + 0, &dev, 8);
    memcpy(dst + 8, &ino, 8);
    dst[16] = ft;
    memcpy(dst + 24, &nlink, 8);
    memcpy(dst + 32, &sz, 8);
    memcpy(dst + 40, &atim, 8);
    memcpy(dst + 48, &mtim, 8);
    memcpy(dst + 56, &ctim, 8);
}

static inline void w2n_buf_append(w2n_buf_t *b, const uint8_t *src, size_t n) {
    if (n == 0) return;
    if (b->len >= b->limit) return;
    if (n > b->limit - b->len) n = b->limit - b->len;
    if (b->len + n > b->cap) {
        size_t ncap = b->cap ? b->cap * 2 : 4096;
        while (ncap < b->len + n) ncap *= 2;
        if (ncap > b->limit) ncap = b->limit;
        uint8_t *p = (uint8_t *)realloc(b->data, ncap);
        if (!p) return;
        b->data = p;
        b->cap = ncap;
    }
    memcpy(b->data + b->len, src, n);
    b->len += n;
}

static inline void w2n_wasi_free(void *ptr) {
    w2n_wasi_t *w = (w2n_wasi_t *)ptr;
    if (!w) return;
    for (uint32_t i = 0; i < w->argc; i++) free(w->args[i]);
    free(w->args);
    for (uint32_t i = 0; i < w->envc; i++) free(w->envs[i]);
    free(w->envs);
    free(w->stdin_data);
    free(w->stdout_buf.data);
    free(w->stderr_buf.data);
    for (int i = 0; i < W2N_WASI_MAX_FDS; i++) {
        if (w->fds[i].in_use) {
            if (w->fds[i].dirp) closedir(w->fds[i].dirp);
            if (w->fds[i].host_fd >= 0) close(w->fds[i].host_fd);
            free(w->fds[i].preopen_name);
        }
    }
    free(w);
}

static inline char *w2n_dup_bin(const ErlNifBinary *b) {
    char *s = (char *)malloc(b->size + 1);
    if (!s) return NULL;
    if (b->size > 0) memcpy(s, b->data, b->size);
    s[b->size] = '\0';
    return s;
}

static inline int w2n_wasi_init(w2n_rt_t *rt, ErlNifEnv *env, ERL_NIF_TERM opts) {
    w2n_wasi_t *w = (w2n_wasi_t *)calloc(1, sizeof(w2n_wasi_t));
    if (!w) return -1;
    w->allow_clocks = 1;
    w->allow_random = 1;
    w->capture_stdout = 1;
    w->capture_stderr = 1;
    w->stdout_buf.limit = W2N_WASI_MAX_OUT;
    w->stderr_buf.limit = W2N_WASI_MAX_OUT;

    /* Standard stdio slots 0, 1, 2 (virtual, no host fd). */
    for (int i = 0; i < 3; i++) {
        w->fds[i].in_use = 1;
        w->fds[i].host_fd = -1;
        w->fds[i].writable = (i != 0);
    }

    ERL_NIF_TERM v;
    /* args => [binary()] */
    if (enif_get_map_value(env, opts, enif_make_atom(env, "args"), &v)) {
        unsigned int len = 0;
        if (enif_get_list_length(env, v, &len) && len > 0) {
            w->args = (char **)calloc(len, sizeof(char *));
            if (!w->args) { w2n_wasi_free(w); return -1; }
            ERL_NIF_TERM cur = v, h;
            while (enif_get_list_cell(env, cur, &h, &cur)) {
                ErlNifBinary b;
                if (!enif_inspect_iolist_as_binary(env, h, &b)) { w2n_wasi_free(w); return -1; }
                char *s = w2n_dup_bin(&b);
                if (!s) { w2n_wasi_free(w); return -1; }
                w->args[w->argc++] = s;
                w->args_buf_size += b.size + 1;
            }
        }
    }

    /* env => #{binary() => binary()} | [<<"K=V">>] */
    if (enif_get_map_value(env, opts, enif_make_atom(env, "env"), &v)) {
        if (enif_is_map(env, v)) {
            size_t sz = 0;
            enif_get_map_size(env, v, &sz);
            if (sz > 0) {
                w->envs = (char **)calloc(sz, sizeof(char *));
                if (!w->envs) { w2n_wasi_free(w); return -1; }
                ErlNifMapIterator iter;
                enif_map_iterator_create(env, v, &iter, ERL_NIF_MAP_ITERATOR_FIRST);
                ERL_NIF_TERM mk, mv;
                while (enif_map_iterator_get_pair(env, &iter, &mk, &mv)) {
                    ErlNifBinary bk, bv;
                    if (enif_inspect_iolist_as_binary(env, mk, &bk) &&
                        enif_inspect_iolist_as_binary(env, mv, &bv)) {
                        size_t n = bk.size + 1 + bv.size;
                        char *s = (char *)malloc(n + 1);
                        if (!s) { enif_map_iterator_destroy(env, &iter); w2n_wasi_free(w); return -1; }
                        if (bk.size > 0) memcpy(s, bk.data, bk.size);
                        s[bk.size] = '=';
                        if (bv.size > 0) memcpy(s + bk.size + 1, bv.data, bv.size);
                        s[n] = '\0';
                        w->envs[w->envc++] = s;
                        w->env_buf_size += n + 1;
                    }
                    enif_map_iterator_next(env, &iter);
                }
                enif_map_iterator_destroy(env, &iter);
            }
        }
    }

    /* stdin => binary() */
    if (enif_get_map_value(env, opts, enif_make_atom(env, "stdin"), &v)) {
        ErlNifBinary b;
        if (enif_inspect_iolist_as_binary(env, v, &b) && b.size > 0) {
            w->stdin_data = (uint8_t *)malloc(b.size);
            if (!w->stdin_data) { w2n_wasi_free(w); return -1; }
            memcpy(w->stdin_data, b.data, b.size);
            w->stdin_len = b.size;
        }
    }

    /* stdout => discard | capture, stderr => discard | capture */
    if (enif_get_map_value(env, opts, enif_make_atom(env, "stdout"), &v)) {
        char atom[16];
        if (enif_get_atom(env, v, atom, sizeof(atom), ERL_NIF_LATIN1) && strcmp(atom, "discard") == 0)
            w->capture_stdout = 0;
    }
    if (enif_get_map_value(env, opts, enif_make_atom(env, "stderr"), &v)) {
        char atom[16];
        if (enif_get_atom(env, v, atom, sizeof(atom), ERL_NIF_LATIN1) && strcmp(atom, "discard") == 0)
            w->capture_stderr = 0;
    }

    /* dirs => [{GuestPath, HostPath} | {GuestPath, HostPath, read | read_write}] */
    if (enif_get_map_value(env, opts, enif_make_atom(env, "dirs"), &v)) {
        ERL_NIF_TERM cur = v, h;
        int next_fd = 3;
        while (enif_get_list_cell(env, cur, &h, &cur)) {
            int arity;
            const ERL_NIF_TERM *el;
            if (!enif_get_tuple(env, h, &arity, &el) || (arity != 2 && arity != 3)) {
                w2n_wasi_free(w); return -1;
            }
            ErlNifBinary gp, hp;
            if (!enif_inspect_iolist_as_binary(env, el[0], &gp) ||
                !enif_inspect_iolist_as_binary(env, el[1], &hp) ||
                next_fd >= W2N_WASI_MAX_FDS) {
                w2n_wasi_free(w); return -1;
            }
            int writable = 0;
            if (arity == 3) {
                char mode[16];
                if (enif_get_atom(env, el[2], mode, sizeof(mode), ERL_NIF_LATIN1) &&
                    (strcmp(mode, "read_write") == 0 || strcmp(mode, "rw") == 0)) {
                    writable = 1;
                }
            }
            char *hpath = w2n_dup_bin(&hp);
            char *gpath = w2n_dup_bin(&gp);
            if (!hpath || !gpath) { free(hpath); free(gpath); w2n_wasi_free(w); return -1; }
            int dfd = open(hpath, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
            free(hpath);
            if (dfd < 0) { free(gpath); w2n_wasi_free(w); return -1; }
            struct stat st;
            if (fstat(dfd, &st) != 0) { close(dfd); free(gpath); w2n_wasi_free(w); return -1; }
            w->fds[next_fd].in_use = 1;
            w->fds[next_fd].host_fd = dfd;
            w->fds[next_fd].is_dir = 1;
            w->fds[next_fd].is_preopen = 1;
            w->fds[next_fd].writable = writable;
            w->fds[next_fd].root_dev = st.st_dev;
            w->fds[next_fd].root_ino = st.st_ino;
            w->fds[next_fd].preopen_name = gpath;
            next_fd++;
        }
    }

    rt->wasi = w;
    rt->wasi_dtor = w2n_wasi_free;
    return 0;
}

static inline w2n_wasi_fd_t *w2n_wasi_get_fd(w2n_wasi_t *w, uint32_t fd) {
    if (fd >= W2N_WASI_MAX_FDS || !w->fds[fd].in_use) return NULL;
    return &w->fds[fd];
}

static inline int w2n_wasi_alloc_fd(w2n_wasi_t *w) {
    for (int i = 3; i < W2N_WASI_MAX_FDS; i++) {
        if (!w->fds[i].in_use) return i;
    }
    return -1;
}

/* Capability-safe path resolver: walks component-by-component with
 * openat(..., O_NOFOLLOW) and verifies (st_dev, st_ino) on `..` so the
 * walk can never escape the preopened root directory.
 * Returns a duplicated parent dirfd in *out_dirfd and leaf name in out_leaf.
 * If the path refers to the directory itself (e.g. "." or ""), *out_is_self = 1. */
static inline uint32_t w2n_wasi_walk_parent(const w2n_wasi_fd_t *base,
                                            const uint8_t *raw, uint32_t len,
                                            int *out_dirfd, char *out_leaf,
                                            size_t leaf_cap, int *out_is_self) {
    if (!base || !base->is_dir || base->host_fd < 0) return W2N_WASI_EBADF;
    if (len > 4096) return W2N_WASI_ENAMETOOLONG;
    if (len > 0 && memchr(raw, '\0', len) != NULL) return W2N_WASI_EINVAL;
    if (len > 0 && raw[0] == '/') return W2N_WASI_EPERM;

    int cur = dup(base->host_fd);
    if (cur < 0) return w2n_wasi_errno(errno);

    /* Strip trailing slashes */
    while (len > 0 && raw[len - 1] == '/') len--;
    if (len == 0) {
        *out_dirfd = cur;
        out_leaf[0] = '\0';
        *out_is_self = 1;
        return W2N_WASI_ESUCCESS;
    }

    uint32_t pos = 0;
    *out_is_self = 0;
    while (pos < len) {
        while (pos < len && raw[pos] == '/') pos++;
        if (pos >= len) break;
        uint32_t start = pos;
        while (pos < len && raw[pos] != '/') pos++;
        uint32_t clen = pos - start;
        int is_last = (pos >= len);
        if (clen >= leaf_cap) { close(cur); return W2N_WASI_ENAMETOOLONG; }
        char comp[512];
        if (clen >= sizeof(comp)) { close(cur); return W2N_WASI_ENAMETOOLONG; }
        memcpy(comp, raw + start, clen);
        comp[clen] = '\0';

        if (strcmp(comp, ".") == 0) {
            if (is_last) {
                *out_dirfd = cur;
                out_leaf[0] = '\0';
                *out_is_self = 1;
                return W2N_WASI_ESUCCESS;
            }
            continue;
        }
        if (strcmp(comp, "..") == 0) {
            struct stat st;
            if (fstat(cur, &st) != 0) { int e = errno; close(cur); return w2n_wasi_errno(e); }
            if (st.st_dev == base->root_dev && st.st_ino == base->root_ino) {
                close(cur);
                return W2N_WASI_EPERM;
            }
            int next = openat(cur, "..", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            int e = errno;
            close(cur);
            if (next < 0) return w2n_wasi_open_errno(e);
            cur = next;
            if (is_last) {
                *out_dirfd = cur;
                out_leaf[0] = '\0';
                *out_is_self = 1;
                return W2N_WASI_ESUCCESS;
            }
            continue;
        }
        if (is_last) {
            *out_dirfd = cur;
            memcpy(out_leaf, comp, clen + 1);
            return W2N_WASI_ESUCCESS;
        }
        int next = openat(cur, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        int e = errno;
        close(cur);
        if (next < 0) return w2n_wasi_open_errno(e);
        cur = next;
    }
    *out_dirfd = cur;
    out_leaf[0] = '\0';
    *out_is_self = 1;
    return W2N_WASI_ESUCCESS;
}

/* ------------------------------------------- WASI Preview 1 entrypoints */

static inline const w2n_mem_t *w2n_wasi_mem(w2n_rt_t *rt) {
    if (W2N_UNLIKELY(rt->n_mems == 0 || !rt->mems)) {
        w2n_trap(rt, W2N_TRAP_OOB_MEM);
    }
    return &rt->mems[0];
}

static inline void w2n_wasi_put_u32(uint8_t *dst, uint32_t v) {
    uint32_t le = w2n_le32(v);
    memcpy(dst, &le, 4);
}

static inline void w2n_wasi_put_u64(uint8_t *dst, uint64_t v) {
    uint64_t le = w2n_le64(v);
    memcpy(dst, &le, 8);
}

static inline uint32_t w2n_wasi_get_u32(const uint8_t *src) {
    uint32_t le;
    memcpy(&le, src, 4);
    return w2n_le32(le);
}

static inline const uint8_t *w2n_wasi_check_iovs(w2n_rt_t *rt,
                                                 const w2n_mem_t *m,
                                                 uint32_t iovs_p,
                                                 uint32_t iovs_len) {
    const uint8_t *iovs = w2n_mem_ptr(rt, m, iovs_p, 0,
                                      (uint64_t)iovs_len * 8ULL);
    for (uint32_t i = 0; i < iovs_len; i++) {
        uint32_t bp = w2n_wasi_get_u32(iovs + (size_t)i * 8u);
        uint32_t bl = w2n_wasi_get_u32(iovs + (size_t)i * 8u + 4u);
        (void)w2n_mem_ptr(rt, m, bp, 0, bl);
    }
    return iovs;
}

static inline uint32_t w2n_wasi_args_sizes_get(w2n_rt_t *rt, uint32_t argc_p, uint32_t buf_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    const w2n_mem_t *m = w2n_wasi_mem(rt);
    uint8_t *argc_dst = w2n_mem_ptr(rt, m, argc_p, 0, 4);
    uint8_t *buf_dst = w2n_mem_ptr(rt, m, buf_p, 0, 4);
    w2n_wasi_put_u32(argc_dst, w->argc);
    w2n_wasi_put_u32(buf_dst, (uint32_t)w->args_buf_size);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_args_get(w2n_rt_t *rt, uint32_t argv_p, uint32_t buf_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    const w2n_mem_t *m = w2n_wasi_mem(rt);
    uint8_t *argv_dst = w2n_mem_ptr(rt, m, argv_p, 0, (uint64_t)w->argc * 4ULL);
    uint8_t *buf_dst = w2n_mem_ptr(rt, m, buf_p, 0, w->args_buf_size);
    size_t off = 0;
    for (uint32_t i = 0; i < w->argc; i++) {
        size_t n = strlen(w->args[i]) + 1;
        w2n_wasi_put_u32(argv_dst + (size_t)i * 4u, buf_p + (uint32_t)off);
        memcpy(buf_dst + off, w->args[i], n);
        off += n;
    }
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_environ_sizes_get(w2n_rt_t *rt, uint32_t cnt_p, uint32_t buf_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    const w2n_mem_t *m = w2n_wasi_mem(rt);
    uint8_t *cnt_dst = w2n_mem_ptr(rt, m, cnt_p, 0, 4);
    uint8_t *buf_dst = w2n_mem_ptr(rt, m, buf_p, 0, 4);
    w2n_wasi_put_u32(cnt_dst, w->envc);
    w2n_wasi_put_u32(buf_dst, (uint32_t)w->env_buf_size);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_environ_get(w2n_rt_t *rt, uint32_t env_p, uint32_t buf_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    const w2n_mem_t *m = w2n_wasi_mem(rt);
    uint8_t *env_dst = w2n_mem_ptr(rt, m, env_p, 0, (uint64_t)w->envc * 4ULL);
    uint8_t *buf_dst = w2n_mem_ptr(rt, m, buf_p, 0, w->env_buf_size);
    size_t off = 0;
    for (uint32_t i = 0; i < w->envc; i++) {
        size_t n = strlen(w->envs[i]) + 1;
        w2n_wasi_put_u32(env_dst + (size_t)i * 4u, buf_p + (uint32_t)off);
        memcpy(buf_dst + off, w->envs[i], n);
        off += n;
    }
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_clock_res_get(w2n_rt_t *rt, uint32_t id, uint32_t out_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    if (!w->allow_clocks) return W2N_WASI_EPERM;
    if (id > 3u) return W2N_WASI_EINVAL;
    uint8_t *out_dst = w2n_mem_ptr(rt, w2n_wasi_mem(rt), out_p, 0, 8);
    w2n_wasi_put_u64(out_dst, 1000ULL);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_clock_time_get(w2n_rt_t *rt, uint32_t id, uint64_t prec, uint32_t out_p) {
    (void)prec;
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    if (!w->allow_clocks) return W2N_WASI_EPERM;
    struct timespec ts;
    clockid_t cid;
    switch (id) {
    case 0u: cid = CLOCK_REALTIME; break;
    case 1u: cid = CLOCK_MONOTONIC; break;
    case 2u: cid = CLOCK_PROCESS_CPUTIME_ID; break;
    case 3u: cid = CLOCK_THREAD_CPUTIME_ID; break;
    default: return W2N_WASI_EINVAL;
    }
    uint8_t *out_dst = w2n_mem_ptr(rt, w2n_wasi_mem(rt), out_p, 0, 8);
    if (clock_gettime(cid, &ts) != 0) return w2n_wasi_errno(errno);
    uint64_t ns = (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
    w2n_wasi_put_u64(out_dst, ns);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_random_get(w2n_rt_t *rt, uint32_t buf_p, uint32_t len) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    if (!w->allow_random) return W2N_WASI_EPERM;
    uint8_t *dst = w2n_mem_ptr(rt, w2n_wasi_mem(rt), buf_p, 0, len);
    if (len == 0) return W2N_WASI_ESUCCESS;
#if defined(W2N_HAVE_ARC4RANDOM)
    arc4random_buf(dst, len);
    return W2N_WASI_ESUCCESS;
#elif defined(W2N_HAVE_GETRANDOM)
    size_t done = 0;
    while (done < len) {
        ssize_t n = getrandom(dst + done, len - done, 0);
        if (n < 0) { if (errno == EINTR) continue; return w2n_wasi_errno(errno); }
        done += (size_t)n;
    }
    return W2N_WASI_ESUCCESS;
#else
    int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return w2n_wasi_errno(errno);
    size_t done = 0;
    while (done < len) {
        ssize_t n = read(fd, dst + done, len - done);
        if (n <= 0) { close(fd); return W2N_WASI_EIO; }
        done += (size_t)n;
    }
    close(fd);
    return W2N_WASI_ESUCCESS;
#endif
}

static inline void w2n_wasi_proc_exit(w2n_rt_t *rt, uint32_t code) {
    w2n_wasi_exit(rt, (int32_t)code);
}

static inline uint32_t w2n_wasi_sched_yield(w2n_rt_t *rt) {
    w2n_tick(rt);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_prestat_get(w2n_rt_t *rt, uint32_t fd, uint32_t out_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f || !f->is_preopen || !f->preopen_name) return W2N_WASI_EBADF;
    uint8_t *dst = w2n_mem_ptr(rt, w2n_wasi_mem(rt), out_p, 0, 8);
    w2n_wasi_put_u32(dst + 0, 0u); /* PREOPENTYPE_DIR */
    w2n_wasi_put_u32(dst + 4, (uint32_t)strlen(f->preopen_name));
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_prestat_dir_name(w2n_rt_t *rt, uint32_t fd, uint32_t path_p, uint32_t path_len) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f || !f->is_preopen || !f->preopen_name) return W2N_WASI_EBADF;
    size_t n = strlen(f->preopen_name);
    if (path_len < n) return W2N_WASI_ENAMETOOLONG;
    uint8_t *dst = w2n_mem_ptr(rt, w2n_wasi_mem(rt), path_p, 0, n);
    if (n > 0) memcpy(dst, f->preopen_name, n);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_fdstat_get(w2n_rt_t *rt, uint32_t fd, uint32_t out_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f) return W2N_WASI_EBADF;
    uint8_t *dst = w2n_mem_ptr(rt, w2n_wasi_mem(rt), out_p, 0, 24);
    memset(dst, 0, 24);
    if (fd < 3u) {
        dst[0] = W2N_WT_CHAR;
    } else if (f->is_dir) {
        dst[0] = W2N_WT_DIR;
    } else {
        struct stat st;
        dst[0] = (fstat(f->host_fd, &st) == 0) ? w2n_wasi_filetype(st.st_mode) : W2N_WT_REG;
    }
    uint64_t rights = f->writable ? W2N_RIGHTS_RW : W2N_RIGHTS_RO;
    w2n_wasi_put_u64(dst + 8, rights);
    w2n_wasi_put_u64(dst + 16, rights);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_fdstat_set_flags(w2n_rt_t *rt, uint32_t fd, uint32_t flags) {
    (void)flags;
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    if (!w2n_wasi_get_fd(w, fd)) return W2N_WASI_EBADF;
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_filestat_get(w2n_rt_t *rt, uint32_t fd, uint32_t out_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f) return W2N_WASI_EBADF;
    uint8_t *dst = w2n_mem_ptr(rt, w2n_wasi_mem(rt), out_p, 0, 64);
    if (f->host_fd < 0) {
        memset(dst, 0, 64);
        dst[16] = W2N_WT_CHAR;
        return W2N_WASI_ESUCCESS;
    }
    struct stat st;
    if (fstat(f->host_fd, &st) != 0) return w2n_wasi_errno(errno);
    w2n_write_filestat(dst, &st);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_filestat_set_size(w2n_rt_t *rt, uint32_t fd, uint64_t sz) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f || f->host_fd < 0) return W2N_WASI_EBADF;
    if (!f->writable) return W2N_WASI_EROFS;
    if (ftruncate(f->host_fd, (off_t)sz) != 0) return w2n_wasi_errno(errno);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_filestat_set_times(w2n_rt_t *rt, uint32_t fd, uint64_t at, uint64_t mt, uint32_t fst) {
    (void)at; (void)mt; (void)fst;
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f || f->host_fd < 0) return W2N_WASI_EBADF;
    if (!f->writable) return W2N_WASI_EROFS;
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_read(w2n_rt_t *rt, uint32_t fd, uint32_t iovs_p, uint32_t iovs_len, uint32_t nread_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f) return W2N_WASI_EBADF;
    const w2n_mem_t *m = w2n_wasi_mem(rt);
    uint8_t *nread_dst = w2n_mem_ptr(rt, m, nread_p, 0, 4);
    const uint8_t *iovs = w2n_wasi_check_iovs(rt, m, iovs_p, iovs_len);
    uint32_t total = 0;
    for (uint32_t i = 0; i < iovs_len; i++) {
        uint32_t bp = w2n_wasi_get_u32(iovs + (size_t)i * 8u);
        uint32_t bl = w2n_wasi_get_u32(iovs + (size_t)i * 8u + 4u);
        if (bl == 0) continue;
        uint8_t *dst = m->data + bp;
        if (fd == 0u) {
            size_t avail = w->stdin_len - w->stdin_pos;
            size_t take = bl < avail ? bl : avail;
            if (take > 0) {
                memcpy(dst, w->stdin_data + w->stdin_pos, take);
                w->stdin_pos += take;
                total += (uint32_t)take;
            }
            if (take < bl) break;
        } else if (f->host_fd < 0) {
            return W2N_WASI_EBADF;
        } else {
            ssize_t n = read(f->host_fd, dst, bl);
            if (n < 0) return w2n_wasi_errno(errno);
            total += (uint32_t)n;
            if ((uint32_t)n < bl) break;
        }
    }
    w2n_wasi_put_u32(nread_dst, total);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_pread(w2n_rt_t *rt, uint32_t fd, uint32_t iovs_p, uint32_t iovs_len, uint64_t off, uint32_t nread_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f || f->host_fd < 0) return W2N_WASI_EBADF;
    const w2n_mem_t *m = w2n_wasi_mem(rt);
    uint8_t *nread_dst = w2n_mem_ptr(rt, m, nread_p, 0, 4);
    const uint8_t *iovs = w2n_wasi_check_iovs(rt, m, iovs_p, iovs_len);
    uint32_t total = 0;
    for (uint32_t i = 0; i < iovs_len; i++) {
        uint32_t bp = w2n_wasi_get_u32(iovs + (size_t)i * 8u);
        uint32_t bl = w2n_wasi_get_u32(iovs + (size_t)i * 8u + 4u);
        if (bl == 0) continue;
        uint8_t *dst = m->data + bp;
        ssize_t n = pread(f->host_fd, dst, bl, (off_t)(off + total));
        if (n < 0) return w2n_wasi_errno(errno);
        total += (uint32_t)n;
        if ((uint32_t)n < bl) break;
    }
    w2n_wasi_put_u32(nread_dst, total);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_write(w2n_rt_t *rt, uint32_t fd, uint32_t iovs_p, uint32_t iovs_len, uint32_t nwritten_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f) return W2N_WASI_EBADF;
    if (!f->writable) return W2N_WASI_EBADF;
    const w2n_mem_t *m = w2n_wasi_mem(rt);
    uint8_t *nwritten_dst = w2n_mem_ptr(rt, m, nwritten_p, 0, 4);
    const uint8_t *iovs = w2n_wasi_check_iovs(rt, m, iovs_p, iovs_len);
    uint32_t total = 0;
    for (uint32_t i = 0; i < iovs_len; i++) {
        uint32_t bp = w2n_wasi_get_u32(iovs + (size_t)i * 8u);
        uint32_t bl = w2n_wasi_get_u32(iovs + (size_t)i * 8u + 4u);
        if (bl == 0) continue;
        const uint8_t *src = m->data + bp;
        if (fd == 1u) {
            if (w->capture_stdout) w2n_buf_append(&w->stdout_buf, src, bl);
            total += bl;
        } else if (fd == 2u) {
            if (w->capture_stderr) w2n_buf_append(&w->stderr_buf, src, bl);
            total += bl;
        } else if (f->host_fd < 0) {
            return W2N_WASI_EBADF;
        } else {
            ssize_t n = write(f->host_fd, src, bl);
            if (n < 0) return w2n_wasi_errno(errno);
            total += (uint32_t)n;
            if ((uint32_t)n < bl) break;
        }
    }
    w2n_wasi_put_u32(nwritten_dst, total);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_pwrite(w2n_rt_t *rt, uint32_t fd, uint32_t iovs_p, uint32_t iovs_len, uint64_t off, uint32_t nwritten_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f || f->host_fd < 0) return W2N_WASI_EBADF;
    if (!f->writable) return W2N_WASI_EROFS;
    const w2n_mem_t *m = w2n_wasi_mem(rt);
    uint8_t *nwritten_dst = w2n_mem_ptr(rt, m, nwritten_p, 0, 4);
    const uint8_t *iovs = w2n_wasi_check_iovs(rt, m, iovs_p, iovs_len);
    uint32_t total = 0;
    for (uint32_t i = 0; i < iovs_len; i++) {
        uint32_t bp = w2n_wasi_get_u32(iovs + (size_t)i * 8u);
        uint32_t bl = w2n_wasi_get_u32(iovs + (size_t)i * 8u + 4u);
        if (bl == 0) continue;
        const uint8_t *src = m->data + bp;
        ssize_t n = pwrite(f->host_fd, src, bl, (off_t)(off + total));
        if (n < 0) return w2n_wasi_errno(errno);
        total += (uint32_t)n;
        if ((uint32_t)n < bl) break;
    }
    w2n_wasi_put_u32(nwritten_dst, total);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_seek(w2n_rt_t *rt, uint32_t fd, uint64_t delta, uint32_t whence, uint32_t out_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f) return W2N_WASI_EBADF;
    if (f->host_fd < 0) return W2N_WASI_ESPIPE;
    int w_posix = (whence == 0u) ? SEEK_SET : (whence == 1u) ? SEEK_CUR : (whence == 2u) ? SEEK_END : -1;
    if (w_posix < 0) return W2N_WASI_EINVAL;
    uint8_t *out_dst = w2n_mem_ptr(rt, w2n_wasi_mem(rt), out_p, 0, 8);
    off_t r = lseek(f->host_fd, (off_t)(int64_t)delta, w_posix);
    if (r < 0) return w2n_wasi_errno(errno);
    w2n_wasi_put_u64(out_dst, (uint64_t)r);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_tell(w2n_rt_t *rt, uint32_t fd, uint32_t out_p) {
    return w2n_wasi_fd_seek(rt, fd, 0ULL, 1u, out_p);
}

static inline uint32_t w2n_wasi_fd_close(w2n_rt_t *rt, uint32_t fd) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f) return W2N_WASI_EBADF;
    if (f->dirp) { closedir(f->dirp); f->dirp = NULL; }
    if (f->host_fd >= 0) { close(f->host_fd); f->host_fd = -1; }
    free(f->preopen_name);
    f->preopen_name = NULL;
    f->in_use = 0;
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_sync(w2n_rt_t *rt, uint32_t fd) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f || f->host_fd < 0) return W2N_WASI_EBADF;
    return fsync(f->host_fd) == 0 ? W2N_WASI_ESUCCESS : w2n_wasi_errno(errno);
}

static inline uint32_t w2n_wasi_fd_datasync(w2n_rt_t *rt, uint32_t fd) {
    return w2n_wasi_fd_sync(rt, fd);
}

static inline uint32_t w2n_wasi_fd_advise(w2n_rt_t *rt, uint32_t fd, uint64_t off, uint64_t len, uint32_t adv) {
    (void)off; (void)len; (void)adv;
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    return w2n_wasi_get_fd(w, fd) ? W2N_WASI_ESUCCESS : W2N_WASI_EBADF;
}

static inline uint32_t w2n_wasi_fd_renumber(w2n_rt_t *rt, uint32_t from, uint32_t to) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *ff = w2n_wasi_get_fd(w, from);
    w2n_wasi_fd_t *ft = w2n_wasi_get_fd(w, to);
    if (!ff || !ft) return W2N_WASI_EBADF;
    if (from == to) return W2N_WASI_ESUCCESS;
    w2n_wasi_fd_close(rt, to);
    *ft = *ff;
    memset(ff, 0, sizeof(*ff));
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_fd_readdir(w2n_rt_t *rt, uint32_t fd, uint32_t buf_p, uint32_t buf_len, uint64_t cookie, uint32_t used_p) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *f = w2n_wasi_get_fd(w, fd);
    if (!f || !f->is_dir || f->host_fd < 0) return W2N_WASI_EBADF;
    const w2n_mem_t *m = w2n_wasi_mem(rt);
    uint8_t *dst = w2n_mem_ptr(rt, m, buf_p, 0, buf_len);
    uint8_t *used_dst = w2n_mem_ptr(rt, m, used_p, 0, 4);
    int dfd = dup(f->host_fd);
    if (dfd < 0) return w2n_wasi_errno(errno);
    DIR *dp = fdopendir(dfd);
    if (!dp) { close(dfd); return w2n_wasi_errno(errno); }
    rewinddir(dp);
    uint64_t idx = 0;
    uint32_t used = 0;
    struct dirent *de;
    while ((de = readdir(dp)) != NULL) {
        idx++;
        if (idx <= cookie) continue;
        size_t nlen = strlen(de->d_name);
        uint8_t hdr[24];
        uint64_t next_c = w2n_le64(idx);
        uint64_t ino = w2n_le64((uint64_t)de->d_ino);
        uint32_t nl = w2n_le32((uint32_t)nlen);
        uint8_t dt = W2N_WT_UNKNOWN;
#ifdef DT_REG
        if (de->d_type == DT_REG) dt = W2N_WT_REG;
        else if (de->d_type == DT_DIR) dt = W2N_WT_DIR;
        else if (de->d_type == DT_LNK) dt = W2N_WT_SYMLINK;
#endif
        memset(hdr, 0, 24);
        memcpy(hdr + 0, &next_c, 8);
        memcpy(hdr + 8, &ino, 8);
        memcpy(hdr + 16, &nl, 4);
        hdr[20] = dt;
        size_t rem = buf_len - used;
        if (rem < 24) {
            if (rem > 0) memcpy(dst + used, hdr, rem);
            used = buf_len;
            break;
        }
        memcpy(dst + used, hdr, 24);
        used += 24;
        rem = buf_len - used;
        size_t cp = nlen < rem ? nlen : rem;
        if (cp > 0) memcpy(dst + used, de->d_name, cp);
        used += (uint32_t)cp;
        if (cp < nlen) break;
    }
    closedir(dp);
    w2n_wasi_put_u32(used_dst, used);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_path_open(w2n_rt_t *rt, uint32_t dirfd, uint32_t dirflags,
                                          uint32_t path_p, uint32_t path_len, uint32_t oflags,
                                          uint64_t rights_base, uint64_t rights_inh,
                                          uint32_t fdflags, uint32_t out_fd_p) {
    (void)dirflags; (void)rights_inh;
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *base = w2n_wasi_get_fd(w, dirfd);
    if (!base || !base->is_dir) return W2N_WASI_EBADF;

    /* Validate all guest-memory pointers before performing any host-side
     * filesystem or FD-table effects so a trap can never leak an open FD. */
    const w2n_mem_t *m = w2n_wasi_mem(rt);
    const uint8_t *raw = w2n_mem_ptr(rt, m, path_p, 0, path_len);
    uint8_t *out_fd_dst = w2n_mem_ptr(rt, m, out_fd_p, 0, 4);

    int want_write = ((oflags & (W2N_O_CREAT | W2N_O_TRUNC)) != 0) ||
                     ((rights_base & W2N_RIGHT_WRITE) != 0);
    if (want_write && !base->writable) return W2N_WASI_EROFS;

    int slot = w2n_wasi_alloc_fd(w);
    if (slot < 0) return W2N_WASI_EMFILE;

    int pfd = -1, is_self = 0;
    char leaf[512];
    uint32_t rc = w2n_wasi_walk_parent(base, raw, path_len, &pfd, leaf, sizeof(leaf), &is_self);
    if (rc != W2N_WASI_ESUCCESS) return rc;

    int nfd = -1;
    if (is_self) {
        nfd = pfd;
        pfd = -1;
    } else {
        int fl = O_NOFOLLOW | O_CLOEXEC;
        if (oflags & W2N_O_DIRECTORY) {
            fl |= O_RDONLY | O_DIRECTORY;
        } else if (want_write && base->writable) {
            fl |= ((rights_base & W2N_RIGHT_READ) ? O_RDWR : O_WRONLY);
        } else {
            fl |= O_RDONLY;
        }
        if (oflags & W2N_O_CREAT) fl |= O_CREAT;
        if (oflags & W2N_O_EXCL) fl |= O_EXCL;
        if (oflags & W2N_O_TRUNC) fl |= O_TRUNC;
        if (fdflags & W2N_FDFLAG_APPEND) fl |= O_APPEND;
        nfd = openat(pfd, leaf, fl, 0666);
        int e = errno;
        if (nfd < 0 && e == EISDIR &&
            !(oflags & (W2N_O_CREAT | W2N_O_TRUNC | W2N_O_DIRECTORY))) {
            /* wasi-libc may pass inheriting write rights when opening a subdir. */
            nfd = openat(pfd, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            e = errno;
        }
        close(pfd);
        pfd = -1;
        if (nfd < 0) return w2n_wasi_open_errno(e);
    }

    struct stat st;
    if (fstat(nfd, &st) != 0) {
        int e = errno;
        close(nfd);
        return w2n_wasi_errno(e);
    }
    w->fds[slot].in_use = 1;
    w->fds[slot].host_fd = nfd;
    w->fds[slot].is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
    w->fds[slot].is_preopen = 0;
    w->fds[slot].writable = base->writable && want_write;
    w->fds[slot].root_dev = base->root_dev;
    w->fds[slot].root_ino = base->root_ino;
    w->fds[slot].preopen_name = NULL;
    w->fds[slot].dirp = NULL;
    w2n_wasi_put_u32(out_fd_dst, (uint32_t)slot);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_path_filestat_get(w2n_rt_t *rt, uint32_t dirfd, uint32_t flags,
                                                  uint32_t path_p, uint32_t path_len, uint32_t out_p) {
    (void)flags;
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *base = w2n_wasi_get_fd(w, dirfd);
    if (!base || !base->is_dir) return W2N_WASI_EBADF;
    const w2n_mem_t *m = w2n_wasi_mem(rt);
    const uint8_t *raw = w2n_mem_ptr(rt, m, path_p, 0, path_len);
    uint8_t *dst = w2n_mem_ptr(rt, m, out_p, 0, 64);
    int pfd = -1, is_self = 0;
    char leaf[512];
    uint32_t rc = w2n_wasi_walk_parent(base, raw, path_len, &pfd, leaf, sizeof(leaf), &is_self);
    if (rc != W2N_WASI_ESUCCESS) return rc;
    struct stat st;
    int sr = is_self ? fstat(pfd, &st) : fstatat(pfd, leaf, &st, AT_SYMLINK_NOFOLLOW);
    int e = errno;
    close(pfd);
    if (sr != 0) return w2n_wasi_errno(e);
    w2n_write_filestat(dst, &st);
    return W2N_WASI_ESUCCESS;
}

static inline uint32_t w2n_wasi_path_create_directory(w2n_rt_t *rt, uint32_t dirfd, uint32_t path_p, uint32_t path_len) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *base = w2n_wasi_get_fd(w, dirfd);
    if (!base || !base->is_dir) return W2N_WASI_EBADF;
    if (!base->writable) return W2N_WASI_EROFS;
    const uint8_t *raw = w2n_mem_ptr(rt, w2n_wasi_mem(rt), path_p, 0, path_len);
    int pfd = -1, is_self = 0; char leaf[512];
    uint32_t rc = w2n_wasi_walk_parent(base, raw, path_len, &pfd, leaf, sizeof(leaf), &is_self);
    if (rc != W2N_WASI_ESUCCESS) return rc;
    if (is_self) { close(pfd); return W2N_WASI_EEXIST; }
    int r = mkdirat(pfd, leaf, 0777); int e = errno; close(pfd);
    return r == 0 ? W2N_WASI_ESUCCESS : w2n_wasi_errno(e);
}

static inline uint32_t w2n_wasi_path_unlink_file(w2n_rt_t *rt, uint32_t dirfd, uint32_t path_p, uint32_t path_len) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *base = w2n_wasi_get_fd(w, dirfd);
    if (!base || !base->is_dir) return W2N_WASI_EBADF;
    if (!base->writable) return W2N_WASI_EROFS;
    const uint8_t *raw = w2n_mem_ptr(rt, w2n_wasi_mem(rt), path_p, 0, path_len);
    int pfd = -1, is_self = 0; char leaf[512];
    uint32_t rc = w2n_wasi_walk_parent(base, raw, path_len, &pfd, leaf, sizeof(leaf), &is_self);
    if (rc != W2N_WASI_ESUCCESS) return rc;
    if (is_self) { close(pfd); return W2N_WASI_EISDIR; }
    int r = unlinkat(pfd, leaf, 0); int e = errno; close(pfd);
    return r == 0 ? W2N_WASI_ESUCCESS : w2n_wasi_errno(e);
}

static inline uint32_t w2n_wasi_path_remove_directory(w2n_rt_t *rt, uint32_t dirfd, uint32_t path_p, uint32_t path_len) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *base = w2n_wasi_get_fd(w, dirfd);
    if (!base || !base->is_dir) return W2N_WASI_EBADF;
    if (!base->writable) return W2N_WASI_EROFS;
    const uint8_t *raw = w2n_mem_ptr(rt, w2n_wasi_mem(rt), path_p, 0, path_len);
    int pfd = -1, is_self = 0; char leaf[512];
    uint32_t rc = w2n_wasi_walk_parent(base, raw, path_len, &pfd, leaf, sizeof(leaf), &is_self);
    if (rc != W2N_WASI_ESUCCESS) return rc;
    if (is_self) { close(pfd); return W2N_WASI_EBUSY; }
    int r = unlinkat(pfd, leaf, AT_REMOVEDIR); int e = errno; close(pfd);
    return r == 0 ? W2N_WASI_ESUCCESS : w2n_wasi_errno(e);
}

static inline uint32_t w2n_wasi_path_rename(w2n_rt_t *rt, uint32_t fd1, uint32_t p1, uint32_t l1,
                                            uint32_t fd2, uint32_t p2, uint32_t l2) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    w2n_wasi_fd_t *b1 = w2n_wasi_get_fd(w, fd1);
    w2n_wasi_fd_t *b2 = w2n_wasi_get_fd(w, fd2);
    if (!b1 || !b1->is_dir || !b2 || !b2->is_dir) return W2N_WASI_EBADF;
    if (!b1->writable || !b2->writable) return W2N_WASI_EROFS;
    const w2n_mem_t *m = w2n_wasi_mem(rt);
    const uint8_t *r1 = w2n_mem_ptr(rt, m, p1, 0, l1);
    const uint8_t *r2 = w2n_mem_ptr(rt, m, p2, 0, l2);
    int d1 = -1, s1 = 0, d2 = -1, s2 = 0; char leaf1[512], leaf2[512];
    uint32_t rc = w2n_wasi_walk_parent(b1, r1, l1, &d1, leaf1, sizeof(leaf1), &s1);
    if (rc != W2N_WASI_ESUCCESS) return rc;
    rc = w2n_wasi_walk_parent(b2, r2, l2, &d2, leaf2, sizeof(leaf2), &s2);
    if (rc != W2N_WASI_ESUCCESS) { close(d1); return rc; }
    if (s1 || s2) { close(d1); close(d2); return W2N_WASI_EBUSY; }
    int r = renameat(d1, leaf1, d2, leaf2); int e = errno;
    close(d1); close(d2);
    return r == 0 ? W2N_WASI_ESUCCESS : w2n_wasi_errno(e);
}

static inline uint32_t w2n_wasi_path_filestat_set_times(w2n_rt_t *rt, uint32_t d, uint32_t fl, uint32_t p, uint32_t l, uint64_t a, uint64_t m, uint32_t f) {
    (void)rt; (void)d; (void)fl; (void)p; (void)l; (void)a; (void)m; (void)f;
    return W2N_WASI_ENOSYS;
}
static inline uint32_t w2n_wasi_path_readlink(w2n_rt_t *rt, uint32_t d, uint32_t p, uint32_t l, uint32_t b, uint32_t bl, uint32_t u) {
    (void)rt; (void)d; (void)p; (void)l; (void)b; (void)bl; (void)u;
    return W2N_WASI_ENOSYS;
}
static inline uint32_t w2n_wasi_path_link(w2n_rt_t *rt, uint32_t d1, uint32_t fl, uint32_t p1, uint32_t l1, uint32_t d2, uint32_t p2, uint32_t l2) {
    (void)rt; (void)d1; (void)fl; (void)p1; (void)l1; (void)d2; (void)p2; (void)l2;
    return W2N_WASI_ENOSYS;
}
static inline uint32_t w2n_wasi_path_symlink(w2n_rt_t *rt, uint32_t p1, uint32_t l1, uint32_t d, uint32_t p2, uint32_t l2) {
    (void)rt; (void)p1; (void)l1; (void)d; (void)p2; (void)l2;
    return W2N_WASI_ENOSYS;
}

static inline uint32_t w2n_wasi_poll_oneoff(w2n_rt_t *rt, uint32_t in_p, uint32_t out_p, uint32_t nsubs, uint32_t nev_p) {
    if (nsubs == 0) return W2N_WASI_EINVAL;
    const w2n_mem_t *m = w2n_wasi_mem(rt);
    const uint8_t *subs = w2n_mem_ptr(rt, m, in_p, 0, (uint64_t)nsubs * 48ULL);
    uint8_t *evs = w2n_mem_ptr(rt, m, out_p, 0, (uint64_t)nsubs * 32ULL);
    uint8_t *nev_dst = w2n_mem_ptr(rt, m, nev_p, 0, 4);
    memset(evs, 0, (size_t)nsubs * 32u);
    for (uint32_t i = 0; i < nsubs; i++) {
        memcpy(evs + (size_t)i * 32u, subs + (size_t)i * 48u, 8); /* userdata */
        evs[(size_t)i * 32u + 10u] = subs[(size_t)i * 48u + 8u];  /* type */
    }
    w2n_wasi_put_u32(nev_dst, nsubs);
    return W2N_WASI_ESUCCESS;
}

/* Capability-denied socket stubs (so WasmEdge/CPython link cleanly). */
static inline uint32_t w2n_wasi_sock_accept(w2n_rt_t *rt, uint32_t a, uint32_t b, uint32_t c) { (void)rt;(void)a;(void)b;(void)c; return W2N_WASI_ENOSYS; }
static inline uint32_t w2n_wasi_sock_accept2(w2n_rt_t *rt, uint32_t a, uint32_t b) { (void)rt;(void)a;(void)b; return W2N_WASI_ENOSYS; }
static inline uint32_t w2n_wasi_sock_bind(w2n_rt_t *rt, uint32_t a, uint32_t b, uint32_t c) { (void)rt;(void)a;(void)b;(void)c; return W2N_WASI_ENOSYS; }
static inline uint32_t w2n_wasi_sock_connect(w2n_rt_t *rt, uint32_t a, uint32_t b, uint32_t c) { (void)rt;(void)a;(void)b;(void)c; return W2N_WASI_ENOSYS; }
static inline uint32_t w2n_wasi_sock_getaddrinfo(w2n_rt_t *rt, uint32_t a, uint32_t b, uint32_t c, uint32_t d, uint32_t e, uint32_t f, uint32_t g, uint32_t h) { (void)rt;(void)a;(void)b;(void)c;(void)d;(void)e;(void)f;(void)g;(void)h; return W2N_WASI_ENOSYS; }
static inline uint32_t w2n_wasi_sock_getlocaladdr(w2n_rt_t *rt, uint32_t a, uint32_t b, uint32_t c, uint32_t d) { (void)rt;(void)a;(void)b;(void)c;(void)d; return W2N_WASI_ENOSYS; }
static inline uint32_t w2n_wasi_sock_getpeeraddr(w2n_rt_t *rt, uint32_t a, uint32_t b, uint32_t c, uint32_t d) { (void)rt;(void)a;(void)b;(void)c;(void)d; return W2N_WASI_ENOSYS; }
static inline uint32_t w2n_wasi_sock_listen(w2n_rt_t *rt, uint32_t a, uint32_t b) { (void)rt;(void)a;(void)b; return W2N_WASI_ENOSYS; }
static inline uint32_t w2n_wasi_sock_open(w2n_rt_t *rt, uint32_t a, uint32_t b, uint32_t c) { (void)rt;(void)a;(void)b;(void)c; return W2N_WASI_ENOSYS; }
static inline uint32_t w2n_wasi_sock_recv(w2n_rt_t *rt, uint32_t a, uint32_t b, uint32_t c, uint32_t d, uint32_t e, uint32_t f) { (void)rt;(void)a;(void)b;(void)c;(void)d;(void)e;(void)f; return W2N_WASI_ENOSYS; }
static inline uint32_t w2n_wasi_sock_send(w2n_rt_t *rt, uint32_t a, uint32_t b, uint32_t c, uint32_t d, uint32_t e) { (void)rt;(void)a;(void)b;(void)c;(void)d;(void)e; return W2N_WASI_ENOSYS; }
static inline uint32_t w2n_wasi_sock_setsockopt(w2n_rt_t *rt, uint32_t a, uint32_t b, uint32_t c, uint32_t d, uint32_t e) { (void)rt;(void)a;(void)b;(void)c;(void)d;(void)e; return W2N_WASI_ENOSYS; }
static inline uint32_t w2n_wasi_sock_shutdown(w2n_rt_t *rt, uint32_t a, uint32_t b) { (void)rt;(void)a;(void)b; return W2N_WASI_ENOSYS; }

static inline ERL_NIF_TERM w2n_wasi_read_output(w2n_rt_t *rt, ErlNifEnv *env) {
    w2n_wasi_t *w = (w2n_wasi_t *)rt->wasi;
    ERL_NIF_TERM out_bin, err_bin;
    if (!w) {
        enif_make_new_binary(env, 0, &out_bin);
        enif_make_new_binary(env, 0, &err_bin);
    } else {
        unsigned char *po = enif_make_new_binary(env, w->stdout_buf.len, &out_bin);
        if (w->stdout_buf.len > 0) memcpy(po, w->stdout_buf.data, w->stdout_buf.len);
        unsigned char *pe = enif_make_new_binary(env, w->stderr_buf.len, &err_bin);
        if (w->stderr_buf.len > 0) memcpy(pe, w->stderr_buf.data, w->stderr_buf.len);
    }
    ERL_NIF_TERM keys[2] = { enif_make_atom(env, "stdout"), enif_make_atom(env, "stderr") };
    ERL_NIF_TERM vals[2] = { out_bin, err_bin };
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 2, &map);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), map);
}

#endif /* WASM2NIF_WASI_H */
