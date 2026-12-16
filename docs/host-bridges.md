# Writing a pluggable C host

This guide shows you how to connect a compiled WebAssembly guest to custom C
functions, share native resources across multiple instances, and report clear
errors back to Erlang. Read this page when your `.wasm` module imports its own
host API (rather than only WASI Preview 1) or needs native state that outlives
a single guest instance.

## How a host plugs into a generated NIF

A compiled module runs through six lifecycle points. You only provide the hooks
you need; any hook you omit uses a safe default.

| Compile option | C signature | When it runs | Scheduler |
| --- | --- | --- | --- |
| `host_headers` | list of header paths | `#include`d after `wasm2nif_rt.h` | build time |
| `host_on_load` | `int fn(ErlNifEnv *env, void **priv, ERL_NIF_TERM info)` | once when the NIF loads | normal |
| `host_unload` | `void fn(ErlNifEnv *env, void *priv)` | when the NIF unloads | normal |
| `host_ctl` | `ERL_NIF_TERM fn(ErlNifEnv *env, void *priv, ERL_NIF_TERM arg)` | on `Mod:host_ctl(Arg)` (no instance needed) | normal |
| `host_init` | `int fn(w2n_rt_t *rt, ErlNifEnv *env, ERL_NIF_TERM opts)` | on `Mod:new(Opts)` and `Mod:restore(Snap, Opts)` | dirty CPU |
| `host_imports` | `#{{ModBin, NameBin} => CFuncName}` | whenever the guest calls an imported function | dirty CPU |

Inside `host_init`, you can also assign three fields on `rt`:

- `rt->host`: pointer to your per-instance C struct.
- `rt->host_dtor`: `void fn(void *ptr)` called automatically on `destroy/1` or
  garbage collection (and on partial init rollback if you already set it).
- `rt->host_call`:
  `ERL_NIF_TERM fn(w2n_rt_t *rt, ErlNifEnv *env, ERL_NIF_TERM arg)`,
  exposed as `Mod:host_call(Inst, Arg)` on a normal scheduler.

Every C identifier you pass in `host_init`, `host_on_load`, `host_unload`,
`host_ctl`, and `host_imports` is validated at compile time. Invalid names
return `{error, {invalid_c_ident, Key, Bad}}`.

## Wasm-to-C types for `host_imports`

Every host import receives `w2n_rt_t *rt` as its first argument, followed by
the WebAssembly parameters mapped to C11 types:

| Wasm type | C11 type |
| --- | --- |
| `i32` | `uint32_t` |
| `i64` | `uint64_t` |
| `f32` | `float` |
| `f64` | `double` |
| `v128` | `w2n_v128_t` |
| `funcref` / `externref` | `w2n_ref_t` |
| no result | `void` |

For example, `(import "counter" "add" (func (param i32) (result i32)))` maps to:

```c
static inline uint32_t counter_add(w2n_rt_t *rt, uint32_t delta);
```

## Concrete example: a shared counter across instances

Suppose you want two guest instances to share one atomic counter that survives
instance restarts and snapshots, while each instance also keeps its own last
log note in memory.

### Step 1: Write the C host header

Save the following header as `c_src/counter_host.h`. Notice two important
details:

- It uses an include guard (`#ifndef COUNTER_HOST_H`).
- Every helper is `static inline` or `static W2N_UNUSED`. When `shards > 1`,
  each `.c` shard includes the header, so plain `static` functions would fail
  `-Werror=unused-function`.

```c
#ifndef COUNTER_HOST_H
#define COUNTER_HOST_H

#include <stdlib.h>
#include <string.h>

typedef struct {
    int64_t value;
} counter_box_t;

typedef struct {
    ErlNifResourceType *box_res;
} counter_priv_t;

typedef struct {
    counter_box_t *box;
    char note[64];
    size_t note_len;
} counter_inst_t;

/* Runs once when the NIF loads. Creates our shared resource type. */
static W2N_UNUSED int counter_on_load(ErlNifEnv *env, void **priv,
                                      ERL_NIF_TERM info) {
    (void)info;
    counter_priv_t *p = (counter_priv_t *)calloc(1, sizeof(counter_priv_t));
    if (!p) return -1;
    p->box_res = enif_open_resource_type(
        env, NULL, "counter_box", NULL, ERL_NIF_RT_CREATE, NULL);
    if (!p->box_res) {
        free(p);
        return -1;
    }
    *priv = p;
    return 0;
}

/* Runs when the NIF unloads. Frees module-level priv_data. */
static W2N_UNUSED void counter_on_unload(ErlNifEnv *env, void *priv) {
    (void)env;
    free(priv);
}

/* Exposed as Mod:host_ctl/1. Works without creating a guest instance. */
static W2N_UNUSED ERL_NIF_TERM counter_host_ctl(ErlNifEnv *env, void *priv,
                                                ERL_NIF_TERM arg) {
    counter_priv_t *p = (counter_priv_t *)priv;
    int arity;
    const ERL_NIF_TERM *el;
    char cmd[32];

    if (!p || !enif_get_tuple(env, arg, &arity, &el) || arity != 2)
        return enif_make_badarg(env);
    if (!enif_get_atom(env, el[0], cmd, sizeof(cmd), ERL_NIF_LATIN1))
        return enif_make_badarg(env);

    if (strcmp(cmd, "new_counter") == 0) {
        ErlNifSInt64 init_val = 0;
        if (!enif_get_int64(env, el[1], &init_val))
            return enif_make_badarg(env);
        counter_box_t *box = (counter_box_t *)enif_alloc_resource(
            p->box_res, sizeof(counter_box_t));
        if (!box)
            return w2n_make_error_map(env, "exhaustion", "enomem",
                                      "out of memory");
        __atomic_store_n(&box->value, (int64_t)init_val, __ATOMIC_RELEASE);
        ERL_NIF_TERM ref = enif_make_resource(env, box);
        enif_release_resource(box);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), ref);
    }

    if (strcmp(cmd, "get_counter") == 0) {
        counter_box_t *box = NULL;
        if (!enif_get_resource(env, el[1], p->box_res, (void **)&box))
            return enif_make_badarg(env);
        int64_t cur = __atomic_load_n(&box->value, __ATOMIC_ACQUIRE);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"),
                                enif_make_int64(env, cur));
    }

    return enif_make_badarg(env);
}

static W2N_UNUSED void counter_host_free(void *ptr) {
    counter_inst_t *h = (counter_inst_t *)ptr;
    if (!h) return;
    if (h->box) enif_release_resource(h->box);
    free(h);
}

/* Exposed as Mod:host_call(Inst, last_note). */
static W2N_UNUSED ERL_NIF_TERM counter_host_call(w2n_rt_t *rt, ErlNifEnv *env,
                                                 ERL_NIF_TERM arg) {
    counter_inst_t *h = (counter_inst_t *)rt->host;
    char cmd[32];
    if (!h || !enif_get_atom(env, arg, cmd, sizeof(cmd), ERL_NIF_LATIN1))
        return enif_make_badarg(env);
    if (strcmp(cmd, "last_note") == 0) {
        ERL_NIF_TERM bin;
        unsigned char *dst = enif_make_new_binary(env, h->note_len, &bin);
        if (h->note_len > 0) memcpy(dst, h->note, h->note_len);
        return enif_make_tuple2(env, enif_make_atom(env, "ok"), bin);
    }
    return enif_make_badarg(env);
}

/* Runs during Mod:new(Opts) and Mod:restore(Snap, Opts). */
static W2N_UNUSED int counter_host_init(w2n_rt_t *rt, ErlNifEnv *env,
                                        ERL_NIF_TERM opts) {
    counter_priv_t *p = (counter_priv_t *)enif_priv_data(env);
    ERL_NIF_TERM val;
    counter_box_t *box = NULL;

    if (!p ||
        !enif_get_map_value(env, opts, enif_make_atom(env, "counter"), &val) ||
        !enif_get_resource(env, val, p->box_res, (void **)&box)) {
        w2n_set_host_err(rt, "missing counter option");
        return -1;
    }

    counter_inst_t *h = (counter_inst_t *)calloc(1, sizeof(counter_inst_t));
    if (!h) {
        w2n_set_host_err(rt, "out of memory");
        return -1;
    }

    enif_keep_resource(box);
    h->box = box;
    rt->host = h;
    rt->host_dtor = counter_host_free;
    rt->host_call = counter_host_call;
    return 0;
}

/* Host import: ("counter", "add") :: (i32) -> (i32) */
static inline uint32_t counter_add(w2n_rt_t *rt, uint32_t delta) {
    counter_inst_t *h = (counter_inst_t *)rt->host;
    int64_t next = __atomic_add_fetch(
        &h->box->value, (int64_t)(int32_t)delta, __ATOMIC_ACQ_REL);
    return (uint32_t)next;
}

/* Host import: ("counter", "set_note") :: (i32, i32) -> () */
static inline void counter_set_note(w2n_rt_t *rt, uint32_t ptr, uint32_t len) {
    if (rt->n_mems == 0) w2n_trap(rt, W2N_TRAP_OOB_MEM);
    /* Always validate guest memory pointers with w2n_mem_ptr first. */
    const uint8_t *src = w2n_mem_ptr(rt, &rt->mems[0], ptr, 0, len);
    counter_inst_t *h = (counter_inst_t *)rt->host;
    size_t n = len < sizeof(h->note) ? (size_t)len : sizeof(h->note);
    if (n > 0) memcpy(h->note, src, n);
    h->note_len = n;
}

#endif
```

### Step 2: Compile the guest with the host header

Here is a small `.wat` guest that calls both imports:

```erlang
Wat = <<
    "(module\n"
    "  (import \"counter\" \"add\" (func $add (param i32) (result i32)))\n"
    "  (import \"counter\" \"set_note\" (func $set_note (param i32 i32)))\n"
    "  (memory (export \"memory\") 1)\n"
    "  (func (export \"bump\") (param i32 i32 i32) (result i32)\n"
    "    (call $set_note (local.get 1) (local.get 2))\n"
    "    (call $add (local.get 0)))\n"
    ")\n"
>>,

{ok, _Info} = wasm2nif:compile({wat, Wat}, counter_nif, #{
    out_dir      => "_build/counter",
    load         => true,
    shards       => 2,
    host_headers => ["c_src/counter_host.h"],
    include_dirs => ["."],
    host_on_load => "counter_on_load",
    host_unload  => "counter_on_unload",
    host_ctl     => "counter_host_ctl",
    host_init    => "counter_host_init",
    host_imports => #{
        {<<"counter">>, <<"add">>}      => "counter_add",
        {<<"counter">>, <<"set_note">>} => "counter_set_note"
    }
}).
```

When using `rebar3`, put the same options in `rebar.config` under `{wasm2nif,
[...]}`. The SHA-256 build cache hashes your `host_headers` and all hook names,
so editing `c_src/counter_host.h` triggers a rebuild automatically.

### Step 3: Use the shared resource from Erlang

```erlang
%% 1. Allocate the shared counter before any guest instance exists.
{ok, Box} = counter_nif:host_ctl({new_counter, 10}),
{ok, 10}  = counter_nif:host_ctl({get_counter, Box}),

%% 2. Attach two separate instances to the same shared counter.
{ok, I1} = counter_nif:new(#{counter => Box}),
{ok, I2} = counter_nif:new(#{counter => Box}),

ok = counter_nif:write_memory(I1, 0, <<"from I1">>),
{ok, [15]} = counter_nif:bump(I1, 5, 0, 7),
{ok, <<"from I1">>} = counter_nif:host_call(I1, last_note),

ok = counter_nif:write_memory(I2, 0, <<"from I2">>),
{ok, [22]} = counter_nif:bump(I2, 7, 0, 7),

%% 3. Snapshot I1, destroy I1, and restore into a new instance on the same box.
{ok, Snap} = counter_nif:snapshot(I1),
ok = counter_nif:destroy(I1),
{ok, 22} = counter_nif:host_ctl({get_counter, Box}),

{ok, I3} = counter_nif:restore(Snap, #{counter => Box}),
{ok, [23]} = counter_nif:bump(I3, 1, 0, 0),

%% 4. Missing or invalid host options return a structured host_init_failed map.
{error, #{class := host, kind := host_init_failed,
          msg := <<"missing counter option">>}} = counter_nif:new(#{}),

ok = counter_nif:destroy(I2),
ok = counter_nif:destroy(I3).
```

## Erlang host callbacks and cooperative fibers

When you want to implement guest imports directly in Erlang instead of C, or
multiplex several suspended guest executions inside one instance (for example,
cooperative tasks or kernel-style context switching), compile with
`erlang_imports` and/or `fibers => true`.

`erlang_imports` accepts `none` (default), `all`, or a list of
`{ModBin, NameBin}` pairs. You can combine `host_imports` and `erlang_imports`
in the same module: any import mapped in `host_imports` runs in C on the dirty
CPU scheduler, while imports selected by `erlang_imports` yield back to Erlang.
When `erlang_imports` selects any import, `fibers` is enabled automatically.

Pass the Erlang handlers as `imports => #{{ModBin, NameBin} => Fun}` to
`new/1` or `restore/2`. Each handler is `fun(Inst, Args)` returning one of:

- `{ok, [Val, ...]}` to resume the fiber immediately with those return values.
- `{suspend, Payload}` to park the fiber and return `{suspended, Fid, Payload}`
  to the caller of `start_fiber/3,4` or `resume_fiber/3,4`.
- `{trap, Msg}` to abort the fiber with `{error, #{class := trap,
  kind := host_error, msg := Bin}}`.

```erlang
{ok, _} = wasm2nif:compile({wat, Wat}, task_nif, #{
    out_dir        => "_build/task",
    load           => true,
    erlang_imports => all
}),

{ok, Inst} = task_nif:new(#{
    max_fibers        => 32,
    fiber_stack_bytes => 262_144,
    imports => #{
        {<<"env">>, <<"yield">>} => fun(_Inst, [Tag]) ->
            {suspend, {yielded, Tag}}
        end
    }
}),

{suspended, F1, {yielded, 1}} = task_nif:start_fiber(Inst, <<"run">>, [1]),
{suspended, F2, {yielded, 2}} = task_nif:start_fiber(Inst, <<"run">>, [2]),
{ok, [101]} = task_nif:resume_fiber(Inst, F1, {ok, [100]}),
{ok, [202]} = task_nif:resume_fiber(Inst, F2, {ok, [200]}),
ok = task_nif:destroy(Inst).
```

While a fiber is parked (`{suspended, Fid, Payload}`), the instance returns to
`IDLE`, so the caller can read or write linear memory, inspect globals, or
start and resume other fibers on the same instance. Each instance caches at
most one idle guarded stack mapping across successive calls and unmaps excess
stacks promptly; call `drop_fiber(Inst, Fid)` to discard a parked fiber early,
and `destroy(Inst)` to release all remaining fibers and any cached stack.

## Rules for safe C host code

Your C host header runs with full native privileges inside the BEAM process.
Follow these six rules whenever you write one:

1. **Always validate guest pointers first.** Call `w2n_mem_ptr(rt,
   &rt->mems[0], addr, offset, len)` before reading or writing linear memory,
   and validate every guest destination pointer *before* performing host side
   effects (like opening files or writing to disk). `w2n_mem_ptr` traps cleanly
   via `longjmp` on any out-of-bounds access or integer overflow.
2. **Never assume guest strings end with `'\0'`.** Treat guest memory as a
   counted byte slice `(ptr, len)`. Reject embedded NUL bytes with `memchr` if
   you pass a path to a C system call.
3. **Never block in `host_call` or `host_ctl`.** Both run on normal BEAM
   schedulers. Keep them fast and non-blocking (atomic reads, short mutex
   sections, resource allocation). Put blocking I/O or heavy work inside guest
   imports (which run on dirty CPU schedulers).
4. **Never turn guest bytes into Erlang atoms.** Use `enif_make_new_binary` or
   `w2n_make_bin_str` for guest or dynamic strings. Calling `enif_make_atom` on
   guest input can exhaust the VM's atom table.
5. **Check cancellation in long host loops.** Inside a host import that loops
   or waits, sample `__atomic_load_n(&rt->cancel, __ATOMIC_RELAXED)` and call
   `w2n_trap(rt, W2N_TRAP_KILLED)` if it becomes non-zero so `exit(Pid, kill)`
   unblocks immediately.
6. **Test your host under UBSan and Linux ASan.** Set
   `WASM2NIF_SANITIZE=undefined` on macOS or `WASM2NIF_SANITIZE=address` on
   Linux (see [Changing the NIF runtime](contributing/nif.md)) and exercise
   error paths, concurrent calls, and process kills.

## Read next

- [Reference](reference.md): full list of compile options, runtime options,
  error maps, and C runtime helpers.
- [Security model](security.md): threat model and production checklist.
- [Getting started](getting-started.md): basic compilation, `rebar3`, WASI, and
  snapshots.
