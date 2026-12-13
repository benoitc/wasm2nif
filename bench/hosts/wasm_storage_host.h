/* Copyright (c) 2026 Benoit Chesneau.
 * SPDX-License-Identifier: Apache-2.0
 */
/* wasm_storage_host.h - Portable POSIX C11 host for wasm_storage SQLite guest.
 *
 * Implements the 11 wasm_storage.* and wsg.* imports directly over POSIX
 * openat/pread/pwrite/fstat/ftruncate/fsync/unlinkat inside a capability-scoped
 * root directory (with O_NOFOLLOW and path traversal rejection).
 */
#ifndef W2N_WASM_STORAGE_HOST_H
#define W2N_WASM_STORAGE_HOST_H

#include "wasm2nif_rt.h"
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <sys/stat.h>
#include <time.h>

#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
#include <stdlib.h>
#define W2N_WS_ARC4RANDOM 1
#elif defined(__linux__)
#include <sys/random.h>
#define W2N_WS_GETRANDOM 1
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

#define WS_EIO      (-1)
#define WS_ENOSPC   (-2)
#define WS_EBADF    (-3)
#define WS_EINVAL   (-4)
#define WS_ENOENT   (-5)
#define WS_EEXIST   (-6)
#define WS_EACCES   (-7)
#define WS_ENOTSUP  (-8)
#define WS_EBUSY    (-9)
#define WS_ECLOSED  (-10)
#define WS_EROFS    (-11)
#define WS_EFBIG    (-12)
#define WS_EISDIR   (-13)
#define WS_ENOTDIR  (-14)
#define WS_ELOOP    (-15)

#define WS_OPEN_CREATE          1
#define WS_OPEN_EXCLUSIVE       2
#define WS_OPEN_READONLY        4
#define WS_OPEN_DELETE_ON_CLOSE 8

#define WS_MAX_DEVS 64

typedef struct {
    int in_use;
    int is_mem;
    int fd;
    int readonly;
    int delete_on_close;
    char *rel_name;
    uint8_t *mem;
    size_t mem_len;
    size_t mem_cap;
} w2n_ws_dev_t;

typedef struct {
    int root_fd;
    int readonly;
    int do_sync;
    w2n_ws_dev_t devs[WS_MAX_DEVS];
} w2n_ws_host_t;

static inline int32_t w2n_ws_errno(int e) {
    switch (e) {
    case ENOSPC: return WS_ENOSPC;
    case EBADF: return WS_EBADF;
    case EINVAL: return WS_EINVAL;
    case ENOENT: return WS_ENOENT;
    case EEXIST: return WS_EEXIST;
    case EACCES:
    case EPERM: return WS_EACCES;
    case ENOTSUP: return WS_ENOTSUP;
    case EBUSY: return WS_EBUSY;
    case EROFS: return WS_EROFS;
    case EFBIG: return WS_EFBIG;
    case EISDIR: return WS_EISDIR;
    case ENOTDIR: return WS_ENOTDIR;
    case ELOOP: return WS_ELOOP;
    default: return WS_EIO;
    }
}

static inline void w2n_ws_host_free(void *ptr) {
    w2n_ws_host_t *h = (w2n_ws_host_t *)ptr;
    if (!h) return;
    for (int i = 0; i < WS_MAX_DEVS; i++) {
        if (h->devs[i].in_use) {
            if (h->devs[i].is_mem) {
                free(h->devs[i].mem);
            } else if (h->devs[i].fd >= 0) {
                close(h->devs[i].fd);
                if (h->devs[i].delete_on_close && h->devs[i].rel_name && h->root_fd >= 0)
                    unlinkat(h->root_fd, h->devs[i].rel_name, 0);
            }
            free(h->devs[i].rel_name);
        }
    }
    if (h->root_fd >= 0) close(h->root_fd);
    free(h);
}

static inline int w2n_ws_init(w2n_rt_t *rt, ErlNifEnv *env, ERL_NIF_TERM opts) {
    w2n_ws_host_t *h = (w2n_ws_host_t *)calloc(1, sizeof(w2n_ws_host_t));
    if (!h) return -1;
    h->root_fd = -1;
    h->do_sync = 1;

    ERL_NIF_TERM v;
    if (enif_get_map_value(env, opts, enif_make_atom(env, "sync"), &v)) {
        char a[16];
        if (enif_get_atom(env, v, a, sizeof(a), ERL_NIF_LATIN1) && strcmp(a, "false") == 0)
            h->do_sync = 0;
    }
    if (enif_get_map_value(env, opts, enif_make_atom(env, "read_only"), &v)) {
        char a[16];
        if (enif_get_atom(env, v, a, sizeof(a), ERL_NIF_LATIN1) && strcmp(a, "true") == 0)
            h->readonly = 1;
    }
    if (enif_get_map_value(env, opts, enif_make_atom(env, "dir"), &v)) {
        ErlNifBinary b;
        if (!enif_inspect_iolist_as_binary(env, v, &b) || b.size == 0) {
            free(h);
            return -1;
        }
        char *path = (char *)malloc(b.size + 1);
        if (!path) { free(h); return -1; }
        memcpy(path, b.data, b.size);
        path[b.size] = '\0';
        int dfd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        free(path);
        if (dfd < 0) { free(h); return -1; }
        h->root_fd = dfd;
    } else {
        free(h);
        return -1;
    }

    rt->host = h;
    rt->host_dtor = w2n_ws_host_free;
    return 0;
}

static inline int w2n_ws_validate_relpath(const uint8_t *p, uint32_t len, char *out, size_t cap) {
    if (len == 0 || len >= cap) return WS_EINVAL;
    if (p[0] == '/') return WS_EACCES;
    if (memchr(p, '\0', len) != NULL) return WS_EINVAL;
    /* Reject any '/' or '..': SQLite namespace uses flat filenames in dir. */
    for (uint32_t i = 0; i < len; i++) {
        if (p[i] == '/') return WS_EACCES;
    }
    if ((len == 1 && p[0] == '.') || (len == 2 && p[0] == '.' && p[1] == '.'))
        return WS_EACCES;
    memcpy(out, p, len);
    out[len] = '\0';
    return 0;
}

static inline uint32_t w2n_ws_open(w2n_rt_t *rt, uint32_t path_p, uint32_t path_len, uint32_t flags) {
    w2n_ws_host_t *h = (w2n_ws_host_t *)rt->host;
    int slot = -1;
    for (int i = 0; i < WS_MAX_DEVS; i++) {
        if (!h->devs[i].in_use) { slot = i; break; }
    }
    if (slot < 0) return (uint32_t)WS_ENOSPC;

    if (path_len == 0) {
        /* Anonymous temporary file -> in-memory device. */
        memset(&h->devs[slot], 0, sizeof(w2n_ws_dev_t));
        h->devs[slot].in_use = 1;
        h->devs[slot].is_mem = 1;
        h->devs[slot].fd = -1;
        return (uint32_t)slot;
    }

    const uint8_t *raw = w2n_mem_ptr(rt, &rt->mems[0], path_p, 0, path_len);
    char name[256];
    int vrc = w2n_ws_validate_relpath(raw, path_len, name, sizeof(name));
    if (vrc != 0) return (uint32_t)vrc;

    int ro = (flags & WS_OPEN_READONLY) != 0;
    if (!ro && h->readonly) return (uint32_t)WS_EACCES;

    int fl = O_NOFOLLOW | O_CLOEXEC | (ro ? O_RDONLY : O_RDWR);
    if (flags & WS_OPEN_CREATE) fl |= O_CREAT;
    if (flags & WS_OPEN_EXCLUSIVE) fl |= O_EXCL;

    int fd = openat(h->root_fd, name, fl, 0644);
    if (fd < 0) return (uint32_t)w2n_ws_errno(errno);

    memset(&h->devs[slot], 0, sizeof(w2n_ws_dev_t));
    h->devs[slot].in_use = 1;
    h->devs[slot].is_mem = 0;
    h->devs[slot].fd = fd;
    h->devs[slot].readonly = ro;
    if (flags & WS_OPEN_DELETE_ON_CLOSE) {
        h->devs[slot].delete_on_close = 1;
        h->devs[slot].rel_name = (char *)malloc(path_len + 1);
        if (h->devs[slot].rel_name) memcpy(h->devs[slot].rel_name, name, path_len + 1);
    }
    return (uint32_t)slot;
}

static inline uint32_t w2n_ws_close(w2n_rt_t *rt, uint32_t dev_u) {
    w2n_ws_host_t *h = (w2n_ws_host_t *)rt->host;
    int32_t dev = (int32_t)dev_u;
    if (dev < 0 || dev >= WS_MAX_DEVS || !h->devs[dev].in_use) return (uint32_t)WS_EBADF;
    w2n_ws_dev_t *d = &h->devs[dev];
    if (d->is_mem) {
        free(d->mem);
        d->mem = NULL;
    } else if (d->fd >= 0) {
        close(d->fd);
        d->fd = -1;
        if (d->delete_on_close && d->rel_name)
            unlinkat(h->root_fd, d->rel_name, 0);
    }
    free(d->rel_name);
    d->rel_name = NULL;
    d->in_use = 0;
    return 0u;
}

static inline uint32_t w2n_ws_pread(w2n_rt_t *rt, uint32_t dev_u, uint64_t off_u, uint32_t buf_p, uint32_t len_u) {
    w2n_ws_host_t *h = (w2n_ws_host_t *)rt->host;
    int32_t dev = (int32_t)dev_u;
    int64_t off = (int64_t)off_u;
    int32_t len = (int32_t)len_u;
    if (dev < 0 || dev >= WS_MAX_DEVS || !h->devs[dev].in_use) return (uint32_t)WS_EBADF;
    if (off < 0 || len < 0) return (uint32_t)WS_EINVAL;
    uint8_t *dst = w2n_mem_ptr(rt, &rt->mems[0], buf_p, 0, (uint64_t)(uint32_t)len);
    if (len == 0) return 0u;
    w2n_ws_dev_t *d = &h->devs[dev];
    if (d->is_mem) {
        if ((uint64_t)off >= d->mem_len) return 0u;
        size_t avail = d->mem_len - (size_t)off;
        size_t take = (size_t)len < avail ? (size_t)len : avail;
        memcpy(dst, d->mem + off, take);
        return (uint32_t)take;
    }
    size_t done = 0;
    while (done < (size_t)len) {
        ssize_t n = pread(d->fd, dst + done, (size_t)len - done, (off_t)(off + (int64_t)done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return (uint32_t)w2n_ws_errno(errno);
        }
        if (n == 0) break;
        done += (size_t)n;
    }
    return (uint32_t)done;
}

static inline uint32_t w2n_ws_pwrite(w2n_rt_t *rt, uint32_t dev_u, uint64_t off_u, uint32_t buf_p, uint32_t len_u) {
    w2n_ws_host_t *h = (w2n_ws_host_t *)rt->host;
    int32_t dev = (int32_t)dev_u;
    int64_t off = (int64_t)off_u;
    int32_t len = (int32_t)len_u;
    if (dev < 0 || dev >= WS_MAX_DEVS || !h->devs[dev].in_use) return (uint32_t)WS_EBADF;
    if (off < 0 || len < 0) return (uint32_t)WS_EINVAL;
    w2n_ws_dev_t *d = &h->devs[dev];
    if (d->readonly) return (uint32_t)WS_EBADF;
    const uint8_t *src = w2n_mem_ptr(rt, &rt->mems[0], buf_p, 0, (uint64_t)(uint32_t)len);
    if (len == 0) return 0u;
    if (d->is_mem) {
        size_t end = (size_t)off + (size_t)len;
        if (end > d->mem_cap) {
            size_t ncap = d->mem_cap ? d->mem_cap * 2 : 4096;
            while (ncap < end) ncap *= 2;
            uint8_t *p = (uint8_t *)realloc(d->mem, ncap);
            if (!p) return (uint32_t)WS_ENOSPC;
            if (ncap > d->mem_cap) memset(p + d->mem_cap, 0, ncap - d->mem_cap);
            d->mem = p;
            d->mem_cap = ncap;
        }
        if ((size_t)off > d->mem_len)
            memset(d->mem + d->mem_len, 0, (size_t)off - d->mem_len);
        memcpy(d->mem + off, src, (size_t)len);
        if (end > d->mem_len) d->mem_len = end;
        return 0u;
    }
    size_t done = 0;
    while (done < (size_t)len) {
        ssize_t n = pwrite(d->fd, src + done, (size_t)len - done, (off_t)(off + (int64_t)done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return (uint32_t)w2n_ws_errno(errno);
        }
        done += (size_t)n;
    }
    return 0u;
}

static inline uint64_t w2n_ws_size(w2n_rt_t *rt, uint32_t dev_u) {
    w2n_ws_host_t *h = (w2n_ws_host_t *)rt->host;
    int32_t dev = (int32_t)dev_u;
    if (dev < 0 || dev >= WS_MAX_DEVS || !h->devs[dev].in_use) return (uint64_t)(int64_t)WS_EBADF;
    w2n_ws_dev_t *d = &h->devs[dev];
    if (d->is_mem) return (uint64_t)d->mem_len;
    struct stat st;
    if (fstat(d->fd, &st) != 0) return (uint64_t)(int64_t)w2n_ws_errno(errno);
    return (uint64_t)(int64_t)st.st_size;
}

static inline uint32_t w2n_ws_resize(w2n_rt_t *rt, uint32_t dev_u, uint64_t sz_u) {
    w2n_ws_host_t *h = (w2n_ws_host_t *)rt->host;
    int32_t dev = (int32_t)dev_u;
    int64_t sz = (int64_t)sz_u;
    if (dev < 0 || dev >= WS_MAX_DEVS || !h->devs[dev].in_use) return (uint32_t)WS_EBADF;
    if (sz < 0) return (uint32_t)WS_EINVAL;
    w2n_ws_dev_t *d = &h->devs[dev];
    if (d->readonly) return (uint32_t)WS_EBADF;
    if (d->is_mem) {
        if ((size_t)sz > d->mem_cap) {
            uint8_t *p = (uint8_t *)realloc(d->mem, (size_t)sz);
            if (!p) return (uint32_t)WS_ENOSPC;
            memset(p + d->mem_cap, 0, (size_t)sz - d->mem_cap);
            d->mem = p;
            d->mem_cap = (size_t)sz;
        }
        d->mem_len = (size_t)sz;
        return 0u;
    }
    return ftruncate(d->fd, (off_t)sz) == 0 ? 0u : (uint32_t)w2n_ws_errno(errno);
}

static inline uint32_t w2n_ws_sync(w2n_rt_t *rt, uint32_t dev_u, uint32_t mode) {
    (void)mode;
    w2n_ws_host_t *h = (w2n_ws_host_t *)rt->host;
    int32_t dev = (int32_t)dev_u;
    if (dev < 0 || dev >= WS_MAX_DEVS || !h->devs[dev].in_use) return (uint32_t)WS_EBADF;
    w2n_ws_dev_t *d = &h->devs[dev];
    if (d->readonly) return (uint32_t)WS_EBADF;
    if (d->is_mem || !h->do_sync) return 0u;
#if defined(__linux__)
    int rc = (mode == 0u) ? fdatasync(d->fd) : fsync(d->fd);
#else
    int rc = fsync(d->fd);
#endif
    return rc == 0 ? 0u : (uint32_t)w2n_ws_errno(errno);
}

static inline uint32_t w2n_ws_delete(w2n_rt_t *rt, uint32_t path_p, uint32_t path_len, uint32_t sync_dir) {
    (void)sync_dir;
    w2n_ws_host_t *h = (w2n_ws_host_t *)rt->host;
    if (h->readonly) return (uint32_t)WS_EACCES;
    const uint8_t *raw = w2n_mem_ptr(rt, &rt->mems[0], path_p, 0, path_len);
    char name[256];
    int vrc = w2n_ws_validate_relpath(raw, path_len, name, sizeof(name));
    if (vrc != 0) return (uint32_t)vrc;
    if (unlinkat(h->root_fd, name, 0) != 0) return (uint32_t)w2n_ws_errno(errno);
    return 0u;
}

static inline uint32_t w2n_ws_exists(w2n_rt_t *rt, uint32_t path_p, uint32_t path_len) {
    w2n_ws_host_t *h = (w2n_ws_host_t *)rt->host;
    const uint8_t *raw = w2n_mem_ptr(rt, &rt->mems[0], path_p, 0, path_len);
    char name[256];
    int vrc = w2n_ws_validate_relpath(raw, path_len, name, sizeof(name));
    if (vrc != 0) return (uint32_t)vrc;
    struct stat st;
    if (fstatat(h->root_fd, name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
        if (errno == ENOENT) return 0u;
        return (uint32_t)w2n_ws_errno(errno);
    }
    return 1u;
}

static inline uint64_t w2n_wsg_now(w2n_rt_t *rt) {
    (void)rt;
    struct timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) != 0) return 0ULL;
    return (uint64_t)((int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L));
}

static inline void w2n_wsg_random(w2n_rt_t *rt, uint32_t buf_p, uint32_t len) {
    uint8_t *dst = w2n_mem_ptr(rt, &rt->mems[0], buf_p, 0, len);
    if (len == 0) return;
#if defined(W2N_WS_ARC4RANDOM)
    arc4random_buf(dst, len);
#elif defined(W2N_WS_GETRANDOM)
    size_t done = 0;
    while (done < len) {
        ssize_t n = getrandom(dst + done, len - done, 0);
        if (n < 0) { if (errno == EINTR) continue; break; }
        done += (size_t)n;
    }
#else
    int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        size_t done = 0;
        while (done < len) {
            ssize_t n = read(fd, dst + done, len - done);
            if (n <= 0) break;
            done += (size_t)n;
        }
        close(fd);
    }
#endif
}

#endif /* W2N_WASM_STORAGE_HOST_H */
