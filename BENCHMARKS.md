# wasm2nif Benchmarks & Verification Report

All numbers below were measured on quiet dedicated hardware with guest outputs asserted on every timed run. Paired comparisons use 6 interleaved pairs in A-B order plus 6 interleaved pairs in B-A order (12 pairs total), with A-vs-A and B-vs-B null controls verified inside `[0.95, 1.05]`.

---

## Test Machines

| Host | Hardware | OS / Compiler | Erlang/OTP | Role |
| --- | --- | --- | --- | --- |
| `mini01` | Apple M5 Pro (15 cores, 24 GiB RAM) | macOS Darwin 27.0.0 (`arm64`), Apple clang 21.0.0 | OTP 29 | Primary paired benchmarks (`wasm2nif` vs `erlang_wasm` vs `erlang-wasmtime`), full 129-suite Wasm 2.0 + SIMD128 spec run, UBSan |
| `lab01` | Intel Xeon D-2141I @ 2.20 GHz (16 threads, 125 GiB RAM) | Debian 13 Linux 6.12 (`x86_64`), GCC 14.2.0 | OTP 27 | Standalone zero-dep Linux x86-64 verification (no `erlang_wasm`), `+S 1:1` preemption gate, idle benchmarks, GCC 14 ASan & UBSan |

---

## 1. Conformance, Safety & Preemption Gates

### WebAssembly 2.0 + SIMD128 Spec Suite (`mini01`, differential vs `erlang_wasm`)

| Suite Group | `.wast` Suites | Compiled C11 NIFs | Assertions Passed | Failed |
| --- | ---: | ---: | ---: | ---: |
| `core_numeric_and_control` | 44 | 585 | 15,295 | 0 |
| `core_memory_and_tables` | 28 | 317 | 6,549 | 0 |
| `core_simd128` | 57 | 471 | 24,335 | 0 |
| **Total** | **129** | **1,373** | **46,179** | **0** |

### `+S 1:1` Preemption & Dirty-Thread Cancellation Gate

Measures normal-scheduler ping-pong p99 beside a spinning `while(true)` guest, true dirty-thread release latency (`exit(Pid, kill)` until `BUSY` clears), and negative control (`check_cancel => false`, bounded by fuel/timeout):

| Machine | Ticker p99 (target < 500 us) | Kill Latency (target < 500 us) | Negative Control (`check_cancel => false`, must be > 5,000 us) |
| --- | ---: | ---: | ---: |
| macOS ARM64 (`+S 1:1`, OTP 29) | 43 us | 86 us | 353,684 us |
| macOS ARM64 UBSan (`+S 1:1`, OTP 29) | 40 us | 77 us | 249,712 us |
| `lab01` Linux x86-64 (`+S 1:1`, OTP 27, GCC 14) | 8 us | 28 us | 198,167 us |

### Sanitizers & Static Analysis

- `rebar3 compile` (`warnings_as_errors`), `rebar3 xref`, `rebar3 dialyzer`: **0 warnings**.
- `mini01` macOS ARM64 Clang 21 UBSan (`WASM2NIF_SANITIZE=undefined`): **16/16 passed** (`wasm2nif_core_SUITE` + `wasm2nif_wasi_rebar_SUITE`).
- `lab01` Linux x86-64 GCC 14.2.0 `-std=c11 -O2 -Wall -Wextra -Werror`: all generated C11 NIFs (including SQLite, QuickJS, QuickJS reactor, and 30.9 MB CPython) compiled with **0 warnings** and **0 runtime dependency on `erlang_wasm`**.
- `lab01` Linux x86-64 GCC 14 AddressSanitizer (`LD_PRELOAD=libasan.so`, `ASAN_OPTIONS=detect_leaks=0:abort_on_error=1:check_initialization_order=1`): **ALL_VERIFY_PASSED** (0 errors across gap, safety, sharded, SIMD128, WASI security, SQLite, QuickJS CLI, and QuickJS reactor + snapshot).
- `lab01` Linux x86-64 GCC 14 UndefinedBehaviorSanitizer (`LD_PRELOAD=libubsan.so`, `UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1`): **ALL_VERIFY_PASSED** (0 errors across gap, safety, sharded, SIMD128, WASI security, SQLite, QuickJS CLI, and QuickJS reactor + snapshot).

---

## 2. Micro-Kernels (`gap.erl` on `mini01`, Apple M5 Pro, load 1.40)

All 9 kernels verified bit-for-bit across all 4 engines (minimum of 5 runs after warm-up, ns per unit):

| Kernel | `wasm2nif` | `erlang-wasmtime` (Wasmtime 51) | `erlang_wasm` (`execution => native`) | `erlang_wasm` (`wasm_core` compiled) | `wasm2nif` / Wasmtime | Speedup vs `ew_compiled` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `loop` | 0.71 ns | 0.71 ns | 3.85 ns | 1.44 ns | 1.00x | 2.0x |
| `fib` | 1.24 ns | 1.46 ns | 6.53 ns | 1.05 ns | **0.85x** | 0.8x |
| `sieve` | 2.40 ns | 1.97 ns | 11.55 ns | 39.98 ns | 1.22x | 16.6x |
| `rmw` | 0.37 ns | 0.48 ns | 5.15 ns | 47.66 ns | **0.77x** | 128.8x |
| `mandel` | 1.55 ns | 1.69 ns | 24.84 ns | 61.19 ns | **0.92x** | 39.5x |
| `fnv` | 0.94 ns | 0.96 ns | 4.13 ns | 46.94 ns | **0.98x** | 49.9x |
| `xorshift` | 1.40 ns | 1.42 ns | 5.93 ns | 113.27 ns | **0.99x** | 80.7x |
| `indirect` | 1.94 ns | 1.36 ns | 9.65 ns | 3.19 ns | 1.42x | 1.6x |
| `brtable` | 0.95 ns | 0.60 ns | 4.24 ns | 1.02 ns | 1.59x | 1.1x |

---

## 3. Real Bundled Guests (`mini01`, Apple M5 Pro, load 1.49-1.93)

### Head-to-Head Summary

| Guest & Workload | Target | `wasm2nif` | `erlang-wasmtime` (Wasmtime 51) | `erlang_wasm` (interp) | `wasm2nif` vs Wasmtime | Null Ratios (A / B) |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| **SQLite** (`wasm_sqlite.wasm`) point select (500 ops) | < 10 us | **9.11 us** (paired: **9.29 us**) | 9.51 us | 3,487.3 us *(74 us compiled)* | **1.02x faster** | 1.009 / 0.984 |
| **QuickJS CLI** (`qjs.wasm`) `realbench` 30k JS iters `_start` | < 2 ms | **0.80 ms** (paired: **0.92 ms**) | 1.29 ms | 1,362.5 ms *(41 ms compiled)* | **1.40x faster** | 1.014 / 1.000 |
| **QuickJS Reactor** (`qjs_reactor.wasm`) `restore_new + handle` | -- | **83.0 us** (paired: **98.7 us**) | 233.5 us | -- | **2.37x faster** | 0.977 / 0.976 |
| **QuickJS Reactor** (`qjs_reactor.wasm`) `restore_into + handle` | -- | **69.3 us** | -- | -- | -- | 0.997 |
| **CPython 3.14** (`py_reactor.wasm`) warm fixed-entry `call()` | < 0.5 ms | **10.5 us** (paired: **10.4 us**) | 15.7 us | -- | **1.52x faster** | 1.027 / 0.982 |
| **CPython 3.14** (`py_reactor.wasm`) sparse `restore + call()` | -- | **0.30 ms** (paired: **0.31 ms**) | 1.41 ms | -- | **4.50x faster** | 0.992 / 0.993 |

### Build Times & Sparse 4 KiB Snapshot Metrics (`mini01`, parallel `cc -O2`)

| Guest (`.wasm` size) | Shards / Jobs | Parallel C Build Time | Linear Memory | Sparse 4 KiB Snapshot Size | Capture Time | `restore_into` Time |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| `wasm_sqlite.wasm` (1.25 MB) | 8 / 15 | 10.09 s | -- | -- | -- | -- |
| `qjs.wasm` (1.84 MB) | 8 / 15 | 10.28 s | -- | -- | -- | -- |
| `qjs_reactor.wasm` (1.35 MB) | 8 / 15 | 7.72 s | 384 KiB | 277 KiB | 0.03 ms | -- |
| `py_reactor.wasm` (30.9 MB) | 16 / 15 | 30.50 s | 40,960 KiB | 7,906 KiB (5.2x smaller) | 2.55 ms | 0.29 ms |

Additional `wasm_sqlite.wasm` metrics on `mini01`:
- Bulk insert 5,000 rows in 1 transaction: **87.04 ms (17.4 us/row)**, `PRAGMA integrity_check = ok`.
- `scan_aggregate` (5,000 rows): **0.29 ms**.
- `index_range_100`: **14.6 us/op**.

---

## 4. Standalone Linux x86-64 Results (`lab01`, Intel Xeon D-2141I @ 2.20 GHz, GCC 14.2.0 `-O2`, OTP 27)

Compiled from the self-contained C11 + Erlang output with **zero `erlang_wasm` dependency** (load 0.58-1.04):

| Workload | Result | Null Ratio | GCC 14 `-O2` Build Time (16 jobs) |
| --- | ---: | ---: | ---: |
| `loop` (10M iters) | 2.59 ns/iter | 0.981 | < 1 s |
| `fib` (32) | 6.53 ns/call | 1.000 | < 1 s |
| `sieve` (100k) | 12.52 ns/elem | 0.997 | < 1 s |
| `rmw` (10M) | 2.91 ns/iter | 1.001 | < 1 s |
| `fnv` (10M) | 3.05 ns/iter | 1.000 | < 1 s |
| `xorshift` (10M) | 3.40 ns/iter | 0.991 | < 1 s |
| `indirect` (5M) | 5.39 ns/iter | 1.000 | < 1 s |
| `brtable` (10M) | 2.58 ns/iter | 1.000 | < 1 s |
| **SQLite** `point_select` (500 ops) | **47.92 us/op** | 0.989 | 54.38 s (8 shards) |
| **SQLite** `insert` 5,000 rows / `scan_aggregate` | 265.61 ms (53.1 us/row) / 2.19 ms | -- | 54.38 s (8 shards) |
| **QuickJS CLI** `qjs.wasm` `_start` (30k iters) | **5.63 ms** | 1.000 | 45.76 s (8 shards) |
| **QuickJS Reactor** `restore_into + handle` | **400.1 us/req** (snap 277 KiB) | 0.999 | 29.02 s (8 shards) |
| **CPython 3.14** warm fixed-entry `call()` | **55.2 us (0.055 ms)** | 1.004 | 109.56 s (16 shards) |
| **CPython 3.14** sparse `restore_into` / `restore + call` | **4.04 ms / 4.15 ms** (snap 7,934 KiB) | 0.996 / 1.000 | 109.56 s (16 shards) |

---

## 5. Guarded Fiber Stack Reuse (`0.3.0` vs Single-Slot Per-Instance Cache)

Caches at most one idle guarded `mmap` fiber stack per instance (keeping
scheduler selection, callback routing, compiler flags, and request/response ABI
fixed). Full report, pre-declared gates, memory breakdown, and all 1,680 raw
paired samples live in
[bench/results/20261216-fiber-stack-reuse.md](https://github.com/benoitc/wasm2nif/blob/main/bench/results/20261216-fiber-stack-reuse.md)
and
[bench/results/20261216-fiber-stack-reuse.csv](https://github.com/benoitc/wasm2nif/blob/main/bench/results/20261216-fiber-stack-reuse.csv).

### Paired Latency Summary (6 AB + 6 BA = 12 pairs, fresh VM per arm)

| Platform & Workload | Baseline (`0.3.0`) | Patch | Paired Ratio (AB / BA / ALL) | Map / Unmap (1,024 calls + close) |
| --- | ---: | ---: | --- | --- |
| macOS ARM64 (`M4 Pro`, load 16.4-17.5) `empty` warmed | 10.75 us | **7.48 us** | 0.796 / 0.671 / **0.708** | 1,024/1,024 -> **1/1** |
| macOS ARM64 `callback` (1 Erlang import) warmed | 18.56 us | **12.97 us** | 0.656 / 0.702 / **0.672** | 1,024/1,024 -> **1/1** |
| macOS ARM64 `wasm_redb` 1,024 gets (`reads_1024`) | 16.33 us/op | **12.96 us/op** | 0.807 / 0.755 / **0.795** | 1,025/1,025 -> **0/0** (1 on open, 1 on close) |
| macOS ARM64 `wasm_redb` cached gets (`warm_1024`) | 16.20 us/op | **13.50 us/op** | 0.810 / 0.867 / **0.831** | 1,025/1,025 -> **0/0** |
| Linux ARM64 (`M4 Pro` VM, load 1.08-1.34) `empty` warmed | 8.08 us | **3.95 us** | 0.500 / 0.538 / **0.513** | 1,024/1,024 -> **1/1** |
| Linux ARM64 `callback` (1 Erlang import) warmed | 13.10 us | **8.82 us** | 0.680 / 0.597 / **0.658** | 1,024/1,024 -> **1/1** |
| Linux ARM64 `wasm_redb` cached gets (`warm_1024`) | 12.56 us/op | **9.83 us/op** | 0.816 / 0.738 / **0.783** | -- |

- **`wasm_redb` gap recovered (macOS ARM64 vs compiled `erlang_wasm` 0.24):**
  recovered **46%-56%** of the `reads_1024` gap (`16.27 -> 12.44-12.96 us/op`
  vs `8.93-9.17 us/op` compiled Erlang) and **33%-41%** of the steady-state
  `warm_1024` gap (`16.48 -> 13.12-13.50 us/op` vs `8.30-8.33 us/op`).
- **Idle instance memory (default 1 MiB stack, 200 idle instances):**
  `+1,040 KiB` reserved / `+16.0 KiB` resident per idle instance on macOS ARM64
  (`+1,028 KiB` reserved / `+7.1 KiB` resident on Linux ARM64); `+0 B` before
  first call; exact `0 B` delta and `0` active stack mappings after `destroy/1`
  or `wasm_redb:close/1`.
- **Verification:** `27/27` tests pass on macOS ARM64 (default + Clang 21 UBSan)
  and Linux ARM64 (GCC 14 ASan + UBSan), `46,179` Wasm 2.0 + SIMD128 spec
  assertions pass with 0 skips, and `112/112` `wasm_storage` `wasm_redb` +
  `wasm_sqlite` native tests pass under `+SDcpu 1:1`.
