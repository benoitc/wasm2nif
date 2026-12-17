# Changelog

## 0.3.1

- **Single-slot guarded fiber stack reuse per instance.** Cached at most one
  idle `mmap` fiber stack and its `PROT_NONE` bottom guard page per instance in
  `priv/c_src/wasm2nif_fiber.h` and routed fiber completion, invalid callback
  return, and explicit drop paths through `w2n_fiber_recycle_one/2` in
  `src/wasm2nif_c.erl`. Every new call still initializes a fresh `w2n_fiber_t`,
  execution context, and monotonic fiber ID; parked fibers retain ownership of
  their stacks, `max_fibers` limits stay unchanged, excess mappings are
  unmapped promptly, AddressSanitizer shadow memory is unpoisoned before reuse,
  and instance destruction or GC releases all live and cached mappings.
- **Regression tests and paired benchmarks.** Added OS `mmap`/`mprotect`/
  `munmap` instrumentation and stack-pointer lifecycle checks plus a `+SDcpu
  1:1` storage lock-contention test in `test/wasm2nif_fiber_SUITE.erl`, added
  `bench/fiber_stack_bench.erl`, and recorded paired macOS ARM64 and Linux
  ARM64 latency, count, and idle-memory measurements (including regenerated
  `wasm_storage` `wasm_redb` runs) in [BENCHMARKS.md](BENCHMARKS.md) and
  `bench/results/20261216-fiber-stack-reuse.{md,csv}`.

## 0.3.0

- **Cross-platform cooperative stackful fibers and Erlang host callbacks.**
  Added optional `priv/c_src/wasm2nif_fiber.h` (`fibers => true` and
  `erlang_imports => none | all | [{ModBin, NameBin}]`), exporting
  `start_fiber/3,4`, `resume_fiber/3,4`, and `drop_fiber/2` on generated
  modules. Uses callee-saved register switching on `aarch64` (macOS, Linux,
  FreeBSD) and `x86_64` (Linux, macOS, FreeBSD) with a POSIX `ucontext`
  fallback, demand-paged `mmap` stacks with `PROT_NONE` guard pages, per-fiber
  `jmp_buf` trap frames, and AddressSanitizer fiber-switch hooks. Supports
  hybrid C `host_imports` alongside Erlang `imports` handlers and enforces
  `max_fibers` and `fiber_stack_bytes` limits.
- **Imported linear memories and module metadata exports.** Accepted non-shared
  32-bit imported memories (such as `env.memory`) with runtime `memory_pages`
  sizing in `new/1` and `restore/2`. Generated modules now export `sha256/0`,
  `imports/0`, and `custom_sections/0` (populated via `keep_custom_sections`).
- **Faster parallel C code generation for large modules.** Replaced byte-by-byte
  data formatting with a 256-entry hex lookup tuple, parallelized `.c` shard
  emission across `jobs` workers, and scaled `shards => auto` up to 32 shards.
- **FreeBSD and NetBSD WASI symlink compatibility.** Normalized `EMLINK`
  (FreeBSD/DragonFly) and `EFTYPE` (NetBSD) from `openat(..., O_NOFOLLOW)` to
  `W2N_WASI_ELOOP` in `priv/c_src/wasm2nif_wasi.h`.
- **Rebar3 cache keys, tests, CI, and docs.** Included `fibers`,
  `erlang_imports`, `keep_custom_sections`, and `wasm2nif_fiber.h` in
  `wasm2nif_rebar` SHA-256 stamps, added `test/wasm2nif_fiber_SUITE.erl`, wired
  it into Linux ASan + UBSan CI, and updated user and contributor docs.

## 0.2.0

- **Module-level pluggable C host lifecycle hooks.** Added optional
  `host_on_load`, `host_unload`, and `host_ctl` compile options wired into
  `w2n_on_load`, `ERL_NIF_INIT` unload, and `Mod:host_ctl/1` (returning
  `{error, #{class := link, kind := no_host_ctl}}` when unconfigured). Pluggable
  hosts can register shared `ErlNifResourceType` handles on NIF load, manage
  them from Erlang without holding a guest instance, and clean up module
  `priv_data` on unload. Included all three options in `wasm2nif_rebar`
  SHA-256 build cache keys.
- **Distinct host and WASI initialization errors.** Added `w2n_set_host_err/2`
  and `w2n_alloc_state_error/3` in `priv/c_src/wasm2nif_rt.h` so `wasi_init`
  and `host_init` failures return `{error, #{class := host, kind :=
  wasi_init_failed | host_init_failed, msg := ...}}` using `rt->host_err`
  instead of reporting `memory_limit`.
- **Safe early-failure cleanup and C identifier validation.** Zero-initialized
  `w2n_inst_t` at the start of `w2n_inst_alloc_state` so early allocation
  failures cannot free uninitialized pointers in `w2n_inst_dtor`, and validated
  C identifiers at compile time for `host_init`, `host_on_load`, `host_unload`,
  `host_ctl`, and `host_imports` (`{error, {invalid_c_ident, Key, Bad}}`).
- **User documentation, concrete examples, and ExDoc support.** Added
  `docs/getting-started.md`, `docs/host-bridges.md`, `docs/reference.md`, and
  concrete guides under `docs/examples/` (`c-or-rust-library.md`, `sqlite.md`,
  `javascript-and-python.md`), configured `rebar3_ex_doc` and `make doc`, and
  included `docs` in the Hex package file list.

## 0.1.0

Initial release of `wasm2nif`, a build-time WebAssembly 2.0 + SIMD128 to
portable C11 BEAM NIF compiler built as a companion to `erlang_wasm` for fixed
`.wasm` guests bundled inside Erlang applications.

- **Build-time decoding and validation with zero runtime dependency.**
  `wasm2nif:compile/2,3` and `wasm2nif:compile_file/2,3` decode and validate
  `.wasm` and `{wat, Binary}` inputs in pure Erlang via `erlang_wasm`
  (`wasm_decode` and `wasm_validate`), emitting a self-contained Erlang module
  and portable C11 `.so` NIF that require neither `erlang_wasm` nor `wasm2nif`
  at runtime.
- **Full WebAssembly 2.0 + SIMD128 C11 code generator.** Supports `i32`, `i64`,
  `f32`, `f64`, `v128` SIMD128, bulk memory, reference types and table
  operations, multi-value returns, and tail calls (`return_call` and
  `return_call_indirect`), passing all 129 upstream WebAssembly 2.0 + SIMD128
  specification `.wast` suites differentially against `erlang_wasm` (46,179
  assertions).
- **Portable, UB-free C11 runtime (`priv/c_src/`).** Compiles cleanly with
  `-std=c11 -O2 -Wall -Wextra -Werror` under Clang and GCC without JIT code
  generation, `PROT_EXEC` mappings, or `SIGSEGV` handlers. Verified under
  macOS UndefinedBehaviorSanitizer and Linux AddressSanitizer +
  UndefinedBehaviorSanitizer.
- **Non-blocking BEAM integration and resource limits.** Runs guest calls on
  dirty CPU schedulers (`ERL_NIF_DIRTY_JOB_CPU_BOUND`) with instant caller
  cancellation via `enif_monitor_process`, deterministic `fuel` and wall-clock
  `timeout` budgets, C call-depth and stack-pointer guards, `setjmp`/`longjmp`
  traps returned as structured error maps, and an atomic
  `IDLE`/`BUSY`/`DESTROYED` instance guard. Verified with a `+S 1:1`
  preemption gate and negative control.
- **Parallel sharded C compilation with bounded compiler timeouts.** Large
  modules partition into weight-balanced `.c` shards compiled in parallel with
  configurable `shards`, `jobs`, and `cc_timeout` (default 120,000 ms). On
  timeout or worker failure, compiler ports and OS processes are terminated,
  monitored workers are drained cleanly, temporary `.o` and `.so.tmp` files
  are removed, and no stale port or monitor messages remain in the caller
  mailbox.
- **Sparse 4 KiB snapshots and capability-scoped WASI Preview 1.** `snapshot/1`
  and `restore/2` skip zero 4 KiB memory chunks and verify the module SHA-256
  hash. Optional `priv/c_src/wasm2nif_wasi.h` enforces explicit directory
  preopens, NUL-byte path rejection, read-only `EROFS` checks, TOCTOU-safe
  `openat(..., O_NOFOLLOW | O_CLOEXEC)` walks with `(st_dev, st_ino)` root
  identity checks on `..`, and pre-validation of guest destination pointers
  before host-side effects so traps never leak descriptors or mutate host
  state.
- **Rebar3 plugin with SHA-256 build caching.** `rebar3 wasm2nif compile`
  (`wasm2nif_rebar`) caches compiled artifacts with `.w2n.stamp` SHA-256
  manifests covering `.wasm` bytes, options, runtime headers, host headers,
  ERTS version, and target architecture.
- **Pluggable C host shims and cross-platform benchmarks.** Supports custom
  `host_headers`, `host_imports`, `host_init`, and `host_call` bridges (tested
  with SQLite via `wasm_storage`, QuickJS CLI/reactor, and CPython 3.14
  reactor), documented with paired measurements in [BENCHMARKS.md](BENCHMARKS.md).
- **Governance, security, and CI workflows.** Includes `AGENTS.md`,
  `CONTRIBUTING.md`, `SECURITY.md`, `docs/security.md`,
  `docs/contributing/{nif,measuring}.md`, Elvis linting, typography and
  copyright checks, SHA-pinned GitHub Actions CI, Dependabot, and OSV/Hex
  locked dependency auditing.
