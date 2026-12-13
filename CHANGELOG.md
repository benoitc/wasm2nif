# Changelog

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
