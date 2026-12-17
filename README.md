# wasm2nif

Build-time WebAssembly to portable C11 BEAM NIF compiler.

`wasm2nif` is a companion tool to [`erlang_wasm`](https://github.com/benoitc/erlang_wasm) for **fixed, build-time `.wasm` guests** bundled inside Erlang applications (such as SQLite, QuickJS, Lua, CPython, or Rust/C/Zig/TinyGo codecs and parsers).

- **Build-time decoding & validation in pure Erlang:** uses `erlang_wasm` (`wasm_decode`, `wasm_validate`) at build time only.
- **Zero runtime dependency:** the emitted Erlang module and `.so` NIF have **zero runtime dependency on `erlang_wasm` or `wasm2nif`**.
- **Portable C11, no JIT, no `PROT_EXEC`, no `SIGSEGV` handlers:** compiles with standard `cc -std=c11 -O2 -Wall -Wextra -Werror` on macOS ARM64, Linux x86-64, Linux ARM64, BSD, and strict no-JIT containers.
- **Non-blocking BEAM integration:** every guest call runs on a dirty CPU scheduler (`ERL_NIF_DIRTY_JOB_CPU_BOUND`) with instant caller cancellation via `enif_monitor_process`, exact `fuel` and wall-clock `timeout` budgets, C call-depth and stack-pointer guards, `setjmp`/`longjmp` traps, and an atomic `IDLE`/`BUSY`/`DESTROYED` re-entry guard.
- **Full WebAssembly 2.0 + SIMD128:** `i32`/`i64`/`f32`/`f64`, bulk memory, imported non-shared 32-bit memories, reference types & table operations, multi-value returns, tail calls (`return_call` / `return_call_indirect`), full 128-bit SIMD128 (`v128`), and parallel multi-file C sharding (`shards => K`).
- **Sparse 4 KiB snapshots, WASI Preview 1 & cooperative fibers:** `snapshot/1` and `restore/2` skip zero 4 KiB chunks; optional `wasm2nif_wasi.h` implements TOCTOU-safe `openat(..., O_NOFOLLOW)` + `(st_dev, st_ino)` root checks; optional `wasm2nif_fiber.h` adds stackful cooperative fibers and Erlang import callbacks (`erlang_imports`).

Dynamic or untrusted `.wasm` bytes uploaded at runtime remain in `erlang_wasm`.

---

## Documentation

- [Getting started](docs/getting-started.md): compile your first module, wire
  the `rebar3` plugin, run WASI guests, use snapshots, and handle errors.
- Examples:
  - [Bundle a C or Rust library](docs/examples/c-or-rust-library.md): compile a
    C or Rust codec to `.wasm`, pass binaries through linear memory, and stop
    runaway calls.
  - [Run SQLite in a NIF](docs/examples/sqlite.md): compile upstream SQLite to
    WASI, bundle it as a NIF, and run SQL queries inside a sandboxed directory.
  - [Run JavaScript and Python](docs/examples/javascript-and-python.md): run
    QuickJS over WASI, use snapshots for microsecond reactor resets, and build
    a sharded CPython NIF.
- [Writing a pluggable C host](docs/host-bridges.md): connect custom host
  imports, share native resources across instances with `host_on_load`,
  `host_unload`, and `host_ctl/1`, and report `host_init_failed` errors.
- [Reference](docs/reference.md): complete tables of compile options, generated
  module functions, runtime options, value types, error maps, and C host
  helpers.
- [Security model](docs/security.md) and [SECURITY.md](SECURITY.md): threat
  model, production limits checklist, and private vulnerability reporting.
- [BENCHMARKS.md](BENCHMARKS.md): paired benchmark results across macOS ARM64
  and Linux x86-64.

Build local HTML docs with `rebar3 ex_doc` (or `make doc`), which outputs to
`doc/index.html`.

---

## Quick Start

### Programmatic API

```erlang
{ok, Info} = wasm2nif:compile_file("priv/guest.wasm", my_guest_nif, #{
    out_dir => "src",
    c_dir   => "_build/wasm2nif/my_guest_nif",
    so_dir  => "priv",
    shards  => auto,        %% splits large modules for parallel cc -c
    wasi    => auto         %% auto-enables wasm2nif_wasi.h if WASI is imported
}).
```

Using the generated self-contained module at runtime (no `erlang_wasm` needed):

```erlang
{ok, Inst} = my_guest_nif:new(#{
    max_memory_pages => 1024,
    max_call_depth   => 1024,
    args             => [<<"guest">>, <<"/work/input.txt">>],
    dirs             => [{<<"/work">>, "/path/to/sandbox", read}]
}),
{ok, [42]} = my_guest_nif:add(Inst, 20, 22),
{ok, [42]} = my_guest_nif:call(Inst, <<"add">>, [20, 22], #{fuel => 100_000, timeout => 100}),
{ok, Snap} = my_guest_nif:snapshot(Inst),
{ok, Inst2} = my_guest_nif:restore(Snap, #{}),
ok = my_guest_nif:destroy(Inst),
ok = my_guest_nif:destroy(Inst2).
```

### Rebar3 Plugin (`rebar3 wasm2nif compile`)

Add `wasm2nif` as a plugin in `rebar.config`. Builds are cached by SHA-256 of the `.wasm` bytes, compile options, runtime headers, host headers, ERTS version, and target architecture (`*.w2n.stamp`), so unchanged guests skip C compilation completely.

```erlang
{plugins, [
    {wasm2nif, "~> 0.3.1"}
]}.

{wasm2nif, [
    #{wasm    => "priv/sqlite_guest.wasm",
      module  => my_sqlite_nif,
      out_dir => "src",
      c_dir   => "_build/wasm2nif/sqlite",
      so_dir  => "priv",
      shards  => 8,
      wasi    => auto}
]}.

{provider_hooks, [
    {pre, [{compile, {wasm2nif, compile}}]}
]}.
```

---

## Generated Module API

Every compiled module exports:

| Function | Description |
| --- | --- |
| `new/0`, `new/1` | Instantiate the Wasm module (`max_memory_pages`, `memory_pages`, `max_call_depth`, `max_stack_bytes`, `max_fibers`, `fiber_stack_bytes`, `imports`, `fuel`, `timeout`, `args`, `env`, `stdin`, `stdout`, `stderr`, `dirs`, plus custom host options). |
| `destroy/1` | Atomically transition `IDLE -> DESTROYED` and release linear memory, tables, fibers, WASI descriptors, and host state. |
| `call/3`, `call/4` | Invoke an exported function by binary name (`call(Inst, <<"fn">>, Args, #{fuel => ..., timeout => ...})`). |
| `<export>/N`, `<export>/(N+1)` | Direct typed Erlang wrapper for every safe-identifier Wasm export (e.g., `Mod:fib(Inst, 27)` and `Mod:fib(Inst, 27, Opts)`). |
| `exports/0` | Map of exported function names to `{func, Params, Results}`. |
| `sha256/0`, `imports/0`, `custom_sections/0` | Module SHA-256 hash, declared import metadata, and custom sections retained by `keep_custom_sections`. |
| `start_fiber/3,4`, `resume_fiber/3,4`, `drop_fiber/2` | Cooperative stackful fiber control (exported when compiled with `fibers => true` or `erlang_imports`). |
| `get_global/2` | Read an exported global by binary name. |
| `read_memory/3,4`, `write_memory/3,4`, `memory_size/1,2` | Bounds-checked access to linear memory (default memory index `0`). |
| `snapshot/1` | Capture sparse 4 KiB snapshot binary (module SHA-256 header + globals + tables + dropped segment flags + non-zero 4 KiB memory chunks). |
| `restore/2` | `restore(Inst, Snap)` resets an existing instance in place; `restore(Snap, Opts)` creates a fresh instance from the snapshot. |
| `read_output/1` | Read captured WASI `{ok, #{stdout => Bin, stderr => Bin}}`. |
| `host_call/2` | Optional generic bridge into a pluggable C host (`rt->host_call`). |
| `host_ctl/1` | Optional module-level control bridge (`host_ctl`, paired with `host_on_load`/`host_unload`) for shared host resources without an instance. |

All guest failures return structured error maps `{error, #{class := ..., kind := ..., msg := ..., ctx := ...}}` (never raising on traps, fuel exhaustion, timeouts, or out-of-bounds accesses). WASI `proc_exit(0)` returns `{ok, []}` and non-zero `proc_exit(Code)` returns `{error, {exit, Code}}`.

---

## Safety & Scheduler Contract

1. **Dirty CPU scheduler:** guest invocations enter on `ERL_NIF_DIRTY_JOB_CPU_BOUND` threads so normal BEAM schedulers stay unblocked.
2. **Instant cancellation:** `enif_monitor_process` monitors the calling process for the duration of the call. Calling `exit(Pid, kill)` sets an atomic cancel flag sampled at every loop back-edge, function prologue, and every 4,096 straight-line statements, aborting infinite guest loops in microseconds without leaking dirty CPU threads.
3. **Deterministic budgets:** `fuel` decrements at the same checkpoints; `timeout` slices fuel into 4,096-tick windows checked against `enif_monotonic_time(ERL_NIF_USEC)`.
4. **C stack & recursion guard:** non-leaf prologues check both `depth_rem` and C stack pointer (`__builtin_frame_address(0)`) against `stack_budget`, trapping cleanly via `longjmp` without `SIGSEGV` handlers.
5. **Race-free unshared instances:** atomic `IDLE <-> BUSY` CAS refuses concurrent re-entry with `{error, #{class := trap, kind := busy}}`.
6. **WASI confinement:** no ambient filesystem access; every relative path is walked component-by-component with `openat(..., O_NOFOLLOW | O_CLOEXEC)` and `(st_dev, st_ino)` root checks on `..`.

---

## Architecture

| File | Role |
| --- | --- |
| `src/wasm2nif.erl` | Public API (`compile/2,3`, `compile_file/2,3`), runtime header copy, parallel sharded `cc` driver. |
| `src/wasm2nif_c.erl` | Pure-Erlang Wasm 2.0 + SIMD128 -> portable C11 transpiler with weight-balanced sharding. |
| `src/wasm2nif_erl.erl` | Self-contained Erlang NIF wrapper generator. |
| `src/wasm2nif_rebar.erl` | Rebar3 `wasm2nif compile` provider with SHA-256 build cache. |
| `priv/c_src/wasm2nif_rt.h` | Portable C11 runtime: bounds checks, UB-free arithmetic, IEEE-754 floats, `setjmp` traps, process monitor cancellation, stack guard, sparse 4 KiB snapshots. |
| `priv/c_src/wasm2nif_simd.h` | Portable C11 WebAssembly SIMD128 (`v128`) implementation. |
| `priv/c_src/wasm2nif_wasi.h` | Optional capability-scoped C11 WASI Preview 1 shim. |
| `priv/c_src/wasm2nif_fiber.h` | Optional portable cooperative stackful fiber runtime (`aarch64`, `x86_64`, POSIX `ucontext` fallback, ASan hooks). |

---

## Testing & Benchmarks

```bash
# Core functionality, traps, fuel, timeout, +S 1:1 preemption gate, sharded builds
rebar3 ct --suite=test/wasm2nif_core_SUITE

# WASI Preview 1 functional + security confinement, snapshots, rebar3 SHA-256 cache
rebar3 ct --suite=test/wasm2nif_wasi_rebar_SUITE

# Cooperative fibers, erlang_imports, imported memories, module metadata
rebar3 ct --suite=test/wasm2nif_fiber_SUITE

# Full WebAssembly 2.0 + SIMD128 differential spec suite (129 .wast suites vs erlang_wasm)
rebar3 ct --suite=test/wasm2nif_spec_SUITE

# Run under UBSan (or ASan on Linux)
WASM2NIF_SANITIZE=undefined UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1" \
  rebar3 ct --suite=test/wasm2nif_core_SUITE,test/wasm2nif_wasi_rebar_SUITE,test/wasm2nif_fiber_SUITE
```

See [BENCHMARKS.md](BENCHMARKS.md) for head-to-head paired benchmark results across macOS ARM64 (`mini01`) and Linux x86-64 (`lab01`) comparing `wasm2nif`, `erlang_wasm`, and `erlang-wasmtime`.

## Contributing

- [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md): contributor rules, typography and style checks, local verification commands, and pull request guidelines.
- [Changing the NIF runtime](docs/contributing/nif.md): C11 runtime layout, sanitizer runs (UBSan and Linux ASan), and the `+S 1:1` preemption gate.
- [Measuring](docs/contributing/measuring.md): paired interleaved benchmarking protocol.
- [CHANGELOG.md](CHANGELOG.md): release history.

## License

Copyright (c) 2026 Benoit Chesneau.

Licensed under the Apache License, Version 2.0. See [LICENSE](LICENSE).
