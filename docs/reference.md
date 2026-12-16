# Reference

This page lists every compile option, generated module function, runtime option,
value type, error map, and C host helper in `wasm2nif`. Use it as a quick lookup
once you have read [Getting started](getting-started.md).

## Compile options

Pass these options to `wasm2nif:compile/3`, `wasm2nif:compile_file/3`, or inside
each map under `{wasm2nif, [...]}` in `rebar.config`.

| Option | Type | Default | Meaning |
| --- | --- | --- | --- |
| `out_dir` | path | `"."` | Directory for the generated `<Mod>.erl` (and `.beam` when `build_beam => true`). |
| `c_dir` | path | `out_dir` | Directory for generated `.c` and `.h` files. |
| `so_dir` | path | `out_dir` | Directory for the compiled `<so_name>.so`. |
| `so_name` | string | module name | Basename of the `.so` without extension. |
| `nif_load_path` | `auto` or path | `auto` | Path passed to `erlang:load_nif/2`. With `auto`, loads `<so_name>` from `code:priv_dir/1` (or `so_dir` when `load => true`). |
| `build_so` | boolean | `true` | Compile the generated C files into a `.so`. Set `false` to emit C and Erlang only. |
| `build_beam` | boolean | `false` | Compile the generated `.erl` into a `.beam` file. |
| `load` | boolean | `false` | Compile `.so` and `.beam`, then load the module into the current VM. |
| `emit_headers` | boolean | `true` | Copy required runtime headers (`wasm2nif_rt.h`, `wasm2nif_simd.h`, `wasm2nif_wasi.h`, `wasm2nif_fiber.h`) into `c_dir`. |
| `shards` | `auto` or pos_integer | `auto` | Number of `.c` function shards for parallel compilation. |
| `jobs` | pos_integer | online schedulers | Maximum parallel `cc -c` workers for sharded builds. |
| `cc` | string | `$CC` or `"cc"` | C11 compiler executable. |
| `cc_timeout` | pos_integer (ms) or `infinity` | `120000` | Total timeout for C compilation and linking. Hanging compilers are killed and temporary `.o`/`.so.tmp` files are removed. |
| `opt_level` | string | `"-O2"` | Optimization flag passed to `cc`. |
| `cflags` | list of strings | `[]` | Extra flags passed to `cc`. |
| `include_dirs` | list of paths | `[]` | Extra `-I` include directories passed to `cc`. |
| `wasi` | `auto`, `true`, `false` | `auto` | Enable `wasm2nif_wasi.h`. `auto` enables it when the module imports `wasi_snapshot_preview1`, unless `erlang_imports => all`. |
| `fibers` | boolean | `false` | Enable `wasm2nif_fiber.h` and export `start_fiber/3,4`, `resume_fiber/3,4`, and `drop_fiber/2`. Automatically enabled when `erlang_imports` selects any import. |
| `erlang_imports` | `none`, `all`, or `[{ModBin, NameBin}]` | `none` | Delegate imported functions to Erlang callbacks passed via `imports` in `new/1` or `restore/2`. C `host_imports` entries take precedence. Automatically enables `fibers`. |
| `keep_custom_sections` | `[binary()]` | `[]` | Retain named WebAssembly custom sections in `custom_sections/0`. |
| `host_headers` | list of paths | `[]` | Extra C headers `#include`d after `wasm2nif_rt.h`. |
| `host_imports` | map | `#{}` | Map `#{{ModBin, NameBin} => CFuncName}` for custom imported functions. |
| `host_init` | C identifier | `undefined` | Per-instance init hook `int fn(w2n_rt_t *, ErlNifEnv *, ERL_NIF_TERM)`. |
| `host_on_load` | C identifier | `undefined` | Module load hook `int fn(ErlNifEnv *, void **, ERL_NIF_TERM)`. |
| `host_unload` | C identifier | `undefined` | Module unload hook `void fn(ErlNifEnv *, void *)`. |
| `host_ctl` | C identifier | `undefined` | Module control hook `ERL_NIF_TERM fn(ErlNifEnv *, void *, ERL_NIF_TERM)` exposed as `Mod:host_ctl/1`. |

### Compile-time errors

`wasm2nif:compile/3` and `wasm2nif:compile_file/3` return `{ok, Info}` or
`{error, Reason}`:

| Reason | Meaning |
| --- | --- |
| `{read_failed, Path, Posix}` | Could not read the `.wasm` file. |
| `{invalid_option, Key, Bad}` | A compile option (`cc_timeout`, `fibers`, `erlang_imports`, `keep_custom_sections`) has an invalid value. |
| `{invalid_c_ident, Key, Bad}` | A C function name in `host_init`, `host_on_load`, `host_unload`, `host_ctl`, or `{host_import, {Mod, Name}}` is not a valid C identifier. |
| `{unsupported, Reason}` | The `.wasm` module uses a feature outside WebAssembly 2.0 + SIMD128 or an unmapped import. |
| `{cc_spawn_failed, CC, Reason}` | Could not execute the C compiler `CC`. |
| `{cc_failed, ExitCode, Output}` | `cc` exited with a non-zero status. |
| `{cc_timeout, TimeoutMs, Output}` | `cc` exceeded `cc_timeout` and was terminated. |
| `{compile_shard_failed, CFile, Reason}` | One shard worker failed during parallel `cc -c`. |
| `{erl_compile_failed, Errors}` | Compiling the generated `.erl` failed when `build_beam => true`. |
| `{load_failed, Mod, Reason}` | Loading the compiled module failed when `load => true`. |

## Generated module API

Every generated module exports the following functions:

| Function | Returns | Description |
| --- | --- | --- |
| `new/0`, `new/1` | `{ok, Inst}` or `{error, Err}` | Create a new instance and run any Wasm `start` function. |
| `destroy/1` | `ok` or `{error, Err}` | Release linear memory, tables, WASI state, and `rt->host` immediately. |
| `call/3`, `call/4` | `{ok, [Val]}` or `{error, Err}` | Call an exported function by binary name (`call(Inst, Name, Args, Opts)`). |
| `<export>/N`, `<export>/(N+1)` | `{ok, [Val]}` or `{error, Err}` | Direct typed wrapper for each safe-identifier export. The `(N+1)` arity takes `Opts`. |
| `exports/0` | `#{binary() => {func, [Type], [Type]}}` | Metadata map of all exported functions. |
| `sha256/0` | `<<_:256>>` | 32-byte SHA-256 hash of the compiled `.wasm` binary. |
| `imports/0` | `[#{module := Bin, name := Bin, kind := Kind, ...}]` | Declared module imports (functions and imported linear memories). |
| `custom_sections/0` | `[{NameBin, DataBin}]` | Custom sections retained by `keep_custom_sections`. |
| `start_fiber/3`, `start_fiber/4` | `{ok, [Val]}`, `{suspended, Fid, Payload}`, or `{error, Err}` | Start a cooperative fiber on an export (`fibers => true` or `erlang_imports`). |
| `resume_fiber/3`, `resume_fiber/4` | `{ok, [Val]}`, `{suspended, Fid, Payload}`, or `{error, Err}` | Resume a suspended fiber with `{ok, [Val]}` or `{trap, Msg}` (`fibers => true` or `erlang_imports`). |
| `drop_fiber/2` | `ok` or `{error, Err}` | Discard a parked fiber, recycling its stack into the instance's single-slot idle stack cache or unmapping it if one is already cached (`fibers => true` or `erlang_imports`). |
| `get_global/2` | `{ok, Val}` or `{error, Err}` | Read an exported global by binary name. |
| `read_memory/3`, `read_memory/4` | `{ok, binary()}` or `{error, Err}` | Read `Len` bytes at `Offset` from memory `0` (3-arity) or `MemIdx` (4-arity). |
| `write_memory/3`, `write_memory/4` | `ok` or `{error, Err}` | Write iodata at `Offset` into memory `0` (3-arity) or `MemIdx` (4-arity). |
| `memory_size/1`, `memory_size/2` | `{ok, Pages}` or `{error, Err}` | Current memory size in 64 KiB pages. |
| `snapshot/1` | `{ok, binary()}` or `{error, Err}` | Capture a sparse 4 KiB snapshot binary tagged with the module's SHA-256 hash. |
| `restore/2` | `ok` or `{ok, Inst}` or `{error, Err}` | `restore(Inst, Snap)` resets `Inst` in place (`ok`). `restore(Snap, Opts)` creates a fresh instance (`{ok, Inst}`). |
| `read_output/1` | `{ok, #{stdout => Bin, stderr => Bin}}` or `{error, Err}` | Read captured WASI stdout and stderr buffers. |
| `host_call/2` | custom term or `{error, Err}` | Call `rt->host_call` on an instance. Runs on a normal scheduler. |
| `host_ctl/1` | custom term or `{error, Err}` | Call module-level `host_ctl` without an instance. Runs on a normal scheduler. |

## Runtime options

### Instance options (`new/1` and `restore/2`)

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `max_memory_pages` | non_neg_integer | `65536` | Hard cap on linear memory in 64 KiB pages (cannot exceed module max). |
| `memory_pages` | non_neg_integer or `#{MemIdx => non_neg_integer}` | module min | Initial size in 64 KiB pages for imported linear memories (must satisfy module min/max and `max_memory_pages`). |
| `imports` | `#{{ModBin, NameBin} => fun((Inst, Args) -> Res)}` | `#{}` | Required Erlang import callbacks when compiled with `erlang_imports`. Each callback returns `{ok, [Val]}`, `{suspend, Payload}`, or `{trap, Msg}`. |
| `max_fibers` | pos_integer | `256` | Maximum concurrently live cooperative fibers per instance (when `fibers` is enabled). |
| `fiber_stack_bytes` | pos_integer | `1048576` | Per-fiber demand-paged stack size in bytes (1 MiB default, clamped to 64 KiB..16 MiB). |
| `max_call_depth` | non_neg_integer | `1024` | Maximum WebAssembly call nesting depth. |
| `max_stack_bytes` | non_neg_integer | `262144` | C stack budget in bytes (256 KiB). |
| `fuel` | non_neg_integer | unlimited | Fuel budget for the module's `start` function during `new/1`. |
| `timeout` | non_neg_integer (ms) | unlimited | Wall-clock timeout in milliseconds for the module's `start` function. |
| `args` | `[iodata()]` | `[]` | WASI command-line arguments. |
| `env` | `#{iodata() => iodata()}` | `#{}` | WASI environment variables. |
| `stdin` | iodata | `<<>>` | WASI standard input buffer. |
| `stdout` | `capture` or `discard` | `capture` | Whether WASI stdout is buffered for `read_output/1`. |
| `stderr` | `capture` or `discard` | `capture` | Whether WASI stderr is buffered for `read_output/1`. |
| `dirs` | list of tuples | `[]` | WASI preopened directories: `{GuestPath, HostPath}` (read-only) or `{GuestPath, HostPath, read | read_write}`. |

Any extra keys you put in `Opts` are forwarded untouched to your `host_init`
callback.

### Per-call options (`call/4` and `<export>/(N+1)`)

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `fuel` | non_neg_integer or `infinity` | `infinity` | Deterministic work units allowed for this call. |
| `timeout` | non_neg_integer (ms) or `infinity` | `infinity` | Wall-clock limit in milliseconds for this call. |

## Erlang value representation

| Wasm type | Erlang term |
| --- | --- |
| `i32` | integer (returned signed 32-bit; accepts signed or unsigned 32-bit on input) |
| `i64` | integer (returned signed 64-bit; accepts signed or unsigned 64-bit on input) |
| `f32`, `f64` | float, `infinity`, `neg_infinity`, or `{nan, Sign, Payload}` |
| `v128` | 16-byte binary (little-endian lane order) |
| `funcref` | `null` or `{funcref, FuncIndex}` |
| `externref` | `null` or `{externref, Id}` |

## Structured runtime errors

Runtime failures return `{error, #{class := Class, kind := Kind, msg := Bin,
ctx := #{}}}` (except WASI non-zero `proc_exit(Code)`, which returns
`{error, {exit, Code}}`, and `proc_exit(0)`, which returns `{ok, []}`):

| `class` | `kind` | When it happens |
| --- | --- | --- |
| `trap` | `unreachable` | Guest ran `unreachable`. |
| `trap` | `integer_divide_by_zero` | Integer division or remainder by zero. |
| `trap` | `integer_overflow` | Signed `INT_MIN / -1` or float-to-int overflow. |
| `trap` | `invalid_conversion_to_integer` | `NaN` passed to truncating float-to-int. |
| `trap` | `out_of_bounds_memory_access` | Linear memory load, store, copy, fill, or `read_memory`/`write_memory` out of range. |
| `trap` | `out_of_bounds_table_access` | Table index out of range. |
| `trap` | `undefined_element` | Indirect call index out of table range. |
| `trap` | `uninitialized_element` | Indirect call through a null table entry. |
| `trap` | `indirect_call_type_mismatch` | Indirect call signature does not match target function. |
| `trap` | `null_reference` | Null function reference dereference. |
| `trap` | `killed` | Calling Erlang process exited while the guest was running. |
| `trap` | `busy` | Concurrent call or `destroy/1` while the instance is already executing. |
| `trap` | `destroyed` | Call on an instance after `destroy/1`. |
| `trap` | `unknown_memory` | Memory index does not exist in this module. |
| `trap` | `host_error` | Host import trapped with `W2N_TRAP_HOST_ERROR` (message from `w2n_set_host_err`) or an Erlang import returned `{trap, Msg}`. |
| `trap` | `unexpected_suspend` | An Erlang import returned `{suspend, _}` during a plain `call/3,4` instead of `start_fiber/3,4`. |
| `exhaustion` | `out_of_fuel` | Per-call or `start` fuel budget reached zero. |
| `exhaustion` | `timeout` | Per-call or `start` wall-clock timeout expired. |
| `exhaustion` | `call_stack_exhausted` | `max_call_depth` or `max_stack_bytes` exceeded. |
| `exhaustion` | `memory_limit` | Initial memory, `memory_pages`, or restored snapshot exceeds bounds or `max_memory_pages`. |
| `exhaustion` | `max_fibers` | `start_fiber` reached `max_fibers` or failed to allocate a fiber stack. |
| `exhaustion` | `enomem` | Native memory allocation failed. |
| `host` | `host_init_failed` | `host_init` returned non-zero (message from `w2n_set_host_err`). |
| `host` | `wasi_init_failed` | WASI initialization failed (for example, missing preopen directory). |
| `link` | `unknown_export` | Function name not exported by this module. |
| `link` | `unknown_global` | Global name not exported by this module. |
| `link` | `invalid_imports` | `imports` option passed to `new/1` or `restore/2` is not a map. |
| `link` | `missing_import` | A required Erlang import callback is missing or is not a 2-arity function. |
| `link` | `no_host_call` | `host_call/2` called without `rt->host_call` set. |
| `link` | `no_host_ctl` | `host_ctl/1` called when `host_ctl` option was not configured. |
| `invalid` | `unknown_fiber` | `resume_fiber` or `drop_fiber` passed an unknown or already completed fiber ID. |
| `invalid` | `snapshot_module_mismatch` | Snapshot SHA-256 hash does not match this module. |
| `malformed` | `invalid_snapshot` | Snapshot binary is truncated or malformed. |

## C runtime helpers for host headers

Headers included via `host_headers` have direct access to `wasm2nif_rt.h`:

| Helper or field | Purpose |
| --- | --- |
| `w2n_mem_ptr(rt, &rt->mems[i], addr, off, len)` | Bounds-check a linear memory slice in 64-bit arithmetic and return `uint8_t *` (traps with `W2N_TRAP_OOB_MEM` on failure). |
| `w2n_set_host_err(rt, msg)` | Store a truncated NUL-terminated error message (up to 127 bytes) used by `host_init_failed`, `wasi_init_failed`, and `W2N_TRAP_HOST_ERROR`. |
| `w2n_trap(rt, code)` | Abort the active guest call via `longjmp` and return a structured error map (use `W2N_TRAP_HOST_ERROR`, `W2N_TRAP_OOB_MEM`, or `W2N_TRAP_KILLED`). |
| `w2n_make_error_map(env, cls, kind, msg)` | Build `{error, #{class => cls, kind => kind, msg => <<msg>>, ctx => #{}}}`. Pass static string literals for `cls` and `kind`. |
| `w2n_make_bin_str(env, s)` | Convert a C string to an Erlang binary without creating an atom. |
| `rt->host`, `rt->host_dtor`, `rt->host_call` | Per-instance host pointer, destructor, and `host_call/2` callback. |
| `rt->mems`, `rt->n_mems` | Linear memory descriptors for the instance. |
| `rt->cancel` | Atomic cancellation flag (read with `__atomic_load_n(&rt->cancel, __ATOMIC_RELAXED)`). |
| `rt->env` | Current `ErlNifEnv *` during an active guest call. |
| `W2N_UNUSED` | Marks static helper functions in headers so sharded builds compile cleanly under `-Werror=unused-function`. |
