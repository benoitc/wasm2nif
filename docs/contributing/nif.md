# Changing the NIF runtime

All native C code in `wasm2nif` lives in four self-contained headers under
`priv/c_src/` and the C code emitted by `src/wasm2nif_c.erl`. A memory error
or undefined behaviour here crashes the BEAM node rather than raising in one
Erlang process. This page is for you if you are editing `priv/c_src/` or
`src/wasm2nif_c.erl`: it says which file holds what, how generated NIFs are
built, how to run them under sanitizers, and how to verify scheduler
preemption.

## Which file holds what

| file | what is in it |
| --- | --- |
| `priv/c_src/wasm2nif_rt.h` | core C11 runtime: linear memory (`w2n_mem_ptr`, `w2n_mem_grow`, bulk ops), tables, UB-free integer/float arithmetic, `setjmp`/`longjmp` trap frame, `enif_monitor_process` cancellation, sliced `fuel` and `timeout`, C call-depth and stack-pointer guard, atomic `IDLE`/`BUSY`/`DESTROYED` instance guard, sparse 4 KiB snapshot/restore |
| `priv/c_src/wasm2nif_simd.h` | portable C11 WebAssembly SIMD128 (`v128`) lane, shuffle, swizzle, integer, and IEEE-754 float helpers |
| `priv/c_src/wasm2nif_wasi.h` | optional capability-scoped WASI Preview 1 shim: preopened directories, component-by-component `openat(..., O_NOFOLLOW | O_CLOEXEC)` path walk with `(st_dev, st_ino)` root checks (normalizing FreeBSD `EMLINK` and NetBSD `EFTYPE` to `ELOOP`), NUL-byte rejection, read-only `EROFS` enforcement, stdio capture, clocks, CSPRNG, and capability-denied `sock_*` stubs |
| `priv/c_src/wasm2nif_fiber.h` | optional portable cooperative stackful fibers: `aarch64` and `x86_64` callee-saved register swap plus POSIX `ucontext` fallback, demand-paged `mmap` stacks with `PROT_NONE` guard pages and single-slot per-instance idle stack caching, per-fiber `jmp_buf`, and AddressSanitizer fiber-switch hooks |
| `src/wasm2nif_c.erl` | emits `<mod>.h`, `<mod>_sN.c` function shards, and `<mod>_nif.c` NIF entry points |

## How the C is built

Every generated NIF is compiled as strict C11 with all warnings turned into
errors:

```text
cc -std=c11 -O2 -Wall -Wextra -Werror -fPIC ...
```

No JIT, no `PROT_EXEC`, no `SIGSEGV` handlers, and no external C libraries
beyond libc and libm (`-lm`). When `shards` is greater than 1 (or `auto` for
large modules), `wasm2nif` partitions function bodies into weight-balanced
`.c` shards and compiles them in parallel across worker processes before
linking one shared library (`.so`).

The rebar3 provider (`src/wasm2nif_rebar.erl`) writes a `<module>.w2n.stamp`
file containing the SHA-256 of the `.wasm` bytes, compile options, runtime
headers, host headers, ERTS version, and target architecture. Any change to a
header in `priv/c_src/` invalidates the stamp and triggers a rebuild.

## Run under sanitizers

Set `WASM2NIF_SANITIZE` to instrument every `.so` that `wasm2nif` compiles
during a run.

### UndefinedBehaviorSanitizer (macOS and Linux)

UBSan needs no preloaded runtime on macOS and works directly:

```sh
WASM2NIF_SANITIZE=undefined \
  UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1" \
  rebar3 ct --suite=test/wasm2nif_core_SUITE,test/wasm2nif_wasi_rebar_SUITE,test/wasm2nif_fiber_SUITE
```

On Linux with GCC, preload `libubsan.so` so the runtime is present before the
NIF is loaded via `dlopen`:

```sh
WASM2NIF_SANITIZE=undefined \
  LD_PRELOAD="$(gcc -print-file-name=libubsan.so)" \
  UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1" \
  rebar3 ct --suite=test/wasm2nif_core_SUITE,test/wasm2nif_wasi_rebar_SUITE,test/wasm2nif_fiber_SUITE
```

### AddressSanitizer (Linux)

ASan must be loaded into the emulator before any instrumented `.so` is opened,
which works on Linux via `LD_PRELOAD`:

```sh
WASM2NIF_SANITIZE=address \
  LD_PRELOAD="$(gcc -print-file-name=libasan.so)" \
  ASAN_OPTIONS="detect_stack_use_after_return=1:detect_leaks=0:abort_on_error=1" \
  rebar3 ct --suite=test/wasm2nif_core_SUITE,test/wasm2nif_wasi_rebar_SUITE,test/wasm2nif_fiber_SUITE
```

Two notes on those settings:

- `detect_leaks=0`: the BEAM emulator keeps allocations for the lifetime of
  the OS process by design, so LeakSanitizer reports emulator allocations
  unrelated to the NIF.
- macOS strips `DYLD_INSERT_LIBRARIES` across the `erl` launcher exec, so ASan
  does not work natively on macOS. Run ASan on a Linux machine, a Linux
  container, or CI's `ASan + UBSan (Linux)` job.

## Verify the `+S 1:1` preemption gate

Every guest call runs on a dirty CPU scheduler (`ERL_NIF_DIRTY_JOB_CPU_BOUND`)
and monitors its caller with `enif_monitor_process`. A normal BEAM scheduler
must stay responsive even when a guest enters an infinite loop, and
`exit(Pid, kill)` must abort the dirty CPU call cleanly.

`wasm2nif_core_SUITE` verifies this inside a child BEAM node started with
`+S 1:1` (a single normal scheduler) and includes a **negative control**
(`cancel_disabled => true`) that proves the loop really runs until killed when
cancellation is turned off:

```sh
rebar3 ct --suite=test/wasm2nif_core_SUITE --case=preemption_and_instant_kill
```

Never weaken or remove the negative control.

## What to watch for when editing C

- **`setjmp`/`longjmp` and local variables:** any automatic local modified
  between `setjmp` and a trap that is read in the trap handler must be
  `volatile`. Keep resource cleanup state on `w2n_inst_t` / `w2n_rt_t` rather
  than in stack locals.
- **No signed integer overflow or UB shifts:** Wasm integer wraparound uses
  unsigned C types (`uint32_t`, `uint64_t`), shift amounts are masked
  (`& 31u`, `& 63u`), and division/remainder check zero and `INT_MIN / -1`
  before dividing.
- **64-bit bounds arithmetic:** `w2n_mem_ptr` widens `addr` and `offset` to
  `uint64_t` before adding so a 32-bit address near `2^32` plus a large offset
  cannot wrap around.
- **Path confinement:** `wasm2nif_wasi.h` must reject any NUL byte inside the
  guest-supplied byte length (`memchr(raw, '\0', len)`), open every component
  with `openat(..., O_NOFOLLOW | O_CLOEXEC)`, and verify `(st_dev, st_ino)`
  before traversing `..`.
- **Instance state transitions:** every NIF entry point that touches mutable
  instance state must claim `W2N_IDLE -> W2N_BUSY` atomically and release
  `W2N_BUSY -> W2N_IDLE` on all exit paths, including traps.

## Read this next

- [Security model](../security.md), for the full boundary invariants.
- [Contributing](../../CONTRIBUTING.md), for the complete local check list.
