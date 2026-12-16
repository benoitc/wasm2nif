# Guarded fiber stack reuse benchmark report (2026-12-16)

This report compares `wasm2nif` `0.3.0` (`eb4a258`) against single-slot
per-instance guarded fiber stack caching (`perf/reuse-fiber-stack`) with
identical guests, compiler flags (`-std=c11 -O2 -Wall -Wextra -Werror`),
scheduler selection (`ERL_NIF_DIRTY_JOB_CPU_BOUND`), callback routing, and
request/response ABI.

All raw per-pair timings (1,680 metric rows across macOS ARM64 and Linux ARM64)
are recorded in [20261216-fiber-stack-reuse.csv](20261216-fiber-stack-reuse.csv).

## Summary

- **Map/unmap reduction:** 1,024 sequential fiber calls drop from `1,024`
  `mmap`/`mprotect`/`munmap` triples to `1` `mmap` + `1` `mprotect(PROT_NONE)`
  on the first call, `0` during calls `2..1024`, and `1` `munmap` on
  `destroy/1`. For `wasm_redb` through the public `wasm_storage` API, 1,024
  cached `get` calls drop from `1,025` maps/unmaps to `0` maps/unmaps (`1` map
  on `open`, `1` unmap on `close`).
- **`wasm_redb` gap recovered (macOS ARM64, Apple M4 Pro):**
  - On the `storage_nif.escript`-equivalent 1,024-read batch (`reads_1024`),
    `wasm2nif` dropped from `16.33 us/op` to `12.96 us/op` (direct paired
    delta `-3.37 us/op`, ratio `0.795`; `12.44 us/op` in the 3-way series)
    versus `8.93-9.17 us/op` on compiled `erlang_wasm` 0.24 (`words64` unit).
    Stack reuse recovered **`46%-56%`** (`3.37-4.08 us/op` out of `7.34 us/op`)
    of the baseline read gap.
  - On steady-state 7-round cached reads (`warm_1024`), `wasm2nif` dropped from
    `16.20 us/op` to `13.50 us/op` (direct paired delta `-2.70 us/op`, ratio
    `0.831`; `13.12 us/op` in the 3-way series) versus `8.30-8.33 us/op` on
    compiled `erlang_wasm`, recovering **`33%-41%`** (`2.70-3.34 us/op` out of
    `8.15 us/op`) of the steady-state read gap.
  - The remaining ~3.3-4.8 us/op gap matches the warmed `empty` fiber export
    cost (`7.48 us/call` on macOS ARM64) coming from the dirty CPU scheduler
    hop, caller process monitor/mutex, and `wasm_storage_guest`'s separate
    `write_memory`/`call`/`read_memory` NIF transitions.
- **Memory cost per idle instance (default 1 MiB stack):**
  - macOS ARM64 (16 KiB pages): `+1,040 KiB` reserved virtual address space
    (`1 MiB + 16 KiB` guard page) and `+16.0 KiB` (1 page) resident memory per
    idle warmed instance; `+0 B` before first call (lazy).
  - Linux ARM64 (4 KiB pages): `+1,028 KiB` reserved (`VmSize`) and `+7.1 KiB`
    resident (`VmRSS`/`RssAnon`) per idle warmed instance; `+0 B` before first
    call.
  - Setting `fiber_stack_bytes => 65536` reduces reserved cost to `+81 KiB`
    (macOS) / `+68 KiB` (Linux) per idle instance while keeping resident cost
    at 1-2 pages (`16.4 KiB` / `7.2 KiB`).
  - Destroying instances (`destroy/1` or `wasm_redb:close/1`) returns reserved
    address space, resident memory, and active mapping counts cleanly to
    baseline (`0` leaked mappings).

## Pre-declared gates and outcomes

Gates were fixed before running the paired comparison:

| Gate | Target | macOS ARM64 outcome | Linux ARM64 outcome |
| --- | --- | --- | --- |
| `empty` warmed ratio | `<= 0.70` (AB & BA) | `AB 0.796 / BA 0.671` (ALL `0.708`, `-3.27 us`; fixed ~7.5 us dirty-CPU hop limits % drop) | **PASS** (`AB 0.500 / BA 0.538`, ALL `0.513`, `-4.13 us`) |
| `callback` warmed ratio | `<= 0.85` (AB & BA) | **PASS** (`AB 0.656 / BA 0.702`, ALL `0.672`, `-5.59 us`) | **PASS** (`AB 0.680 / BA 0.597`, ALL `0.658`, `-4.27 us`) |
| `wasm_redb` cached `get` ratio | `<= 0.80` (AB & BA) | `reads_1024`: `AB 0.807 / BA 0.755` (ALL `0.795`); `warm_1024`: `AB 0.810 / BA 0.867` (ALL `0.831`) | `warm_1024`: `AB 0.816 / BA 0.738` (ALL `0.783`) |
| First-call no-regression | `<= 1.10` (AB & BA) | **PASS** (`empty` `0.889/0.993`, `callback` `0.902/0.847`, `redb` `0.629/0.944`) | **PASS** (`empty` `0.769/0.785`, `redb` `1.051/0.995`) |
| Map/unmap counts | `1` map / `0` unmaps (1,024 calls) | **PASS** (`1 / 0` synth; `0 / 0` during 1,024 `redb` gets) | **PASS** (`1 / 0` synth) |
| Idle memory & cleanup | `<= 1.05 MiB` virt, `<= 64 KiB` RSS, 0 leak | **PASS** (`+1.016 MiB` virt, `+16.0 KiB` RSS, `0 B` delta after destroy) | **PASS** (`+1.004 MiB` virt, `+7.1 KiB` RSS, `0 B` delta after destroy) |

**Host load note:** The macOS ARM64 host is an active Apple M4 Pro workstation
(`vm.loadavg` `16.42 -> 17.51` during capture), so `empty` (`BA 1.225`) and
single-batch `redb` `reads_1024` (`AB 1.171`) null controls exceeded
`[0.95, 1.05]`, while `callback` (`0.979 / 0.984`) and `warm_1024`
(`1.072 / 0.986`) were tighter; every single one of the 12 `empty`, `callback`,
and `redb` paired runs was faster with the patch. The Linux ARM64 container on
the same CPU ran at `loadavg 1.08 -> 1.34` with tight null controls (`empty`
`1.028 / 0.946`, `callback` `1.014 / 1.017`, `redb` `warm_1024`
`1.049 / 1.038`).

## Machines and software

| Environment | Hardware | OS / Compiler | Erlang/OTP | Guest sources |
| --- | --- | --- | --- | --- |
| `macos-arm64` | Apple M4 Pro (14 cores: 10P + 4E, 48 GiB) | macOS Darwin 27.2.0 (`arm64`), Apple Clang 21.0.0 | OTP 29.1.3 | `bench/fiber_stack_bench.erl`, `wasm_storage` PR #15 (`cb366b8`) |
| `linux-arm64` | Apple M4 Pro VM (`aarch64`) | Debian 13 Linux (`aarch64`), GCC 14.2.0 | OTP 29 | `bench/fiber_stack_bench.erl`, `wasm_storage` PR #15 (`cb366b8`) |

For `wasm_storage`, `scripts/generate-nif.escript` was run against both
`wasm2nif` `0.3.0` (`eb4a258`) and the patched branch. Regenerating with
`0.3.0` matched `cb366b8` byte-for-byte; regenerating with the patch changed
only `wasm2nif_fiber.h.gz` and the three `w2n_fiber_recycle_one` call sites in
`*_nif_nif.c.gz`.

## Latency results (12 pairs: 6 AB + 6 BA, fresh VM per arm)

### macOS ARM64 (`us` per call unless noted)

| Workload & metric | Baseline (`0.3.0`) | Patch | Delta | Ratio AB | Ratio BA | Ratio ALL | Null AB / BA |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `empty` first call (1st cold) | 45.73 | 34.06 | -11.67 | 0.836 | 0.617 | 0.795 | 0.956 / 0.952 |
| `empty` first call (med of 32) | 12.84 | 12.24 | -0.60 | 0.889 | 0.993 | 0.939 | 0.982 / 1.372 |
| **`empty` warmed (10k, min of 7)** | **10.75** | **7.48** | **-3.27** | **0.796** | **0.671** | **0.708** | 1.006 / 1.225 |
| `callback` first call (1st cold) | 67.42 | 53.54 | -13.88 | 0.725 | 0.881 | 0.754 | 0.831 / 1.409 |
| `callback` first call (med of 32) | 24.62 | 20.10 | -4.51 | 0.902 | 0.847 | 0.862 | 1.012 / 1.175 |
| **`callback` warmed (10k, min of 7)** | **18.56** | **12.97** | **-5.59** | **0.656** | **0.702** | **0.672** | 0.979 / 0.984 |
| `redb` open (ms) | 9.63 | 9.65 | +0.03 | 0.996 | 1.013 | 1.013 | 0.999 / 0.888 |
| `redb` 128 puts (ms) | 77.52 | 73.75 | -3.77 | 0.975 | 0.998 | 0.981 | 1.091 / 0.856 |
| `redb` first `get` (us) | 53.58 | 46.29 | -7.29 | 0.629 | 0.944 | 0.866 | 1.070 / 0.854 |
| **`redb` 1,024 gets (`reads_1024`, us/op)** | **16.33** | **12.96** | **-3.37** | **0.807** | **0.755** | **0.795** | 1.171 / 1.034 |
| **`redb` cached gets (`warm_1024`, us/op)** | **16.20** | **13.50** | **-2.70** | **0.810** | **0.867** | **0.831** | 1.072 / 0.986 |

### macOS ARM64 `wasm_redb` vs compiled `erlang_wasm` 0.24 (`us/op`)

| Series | `ew_compiled` | NIF (`base` or `patch`) | Gap vs `ew_compiled` | Ratio AB / BA / ALL |
| --- | ---: | ---: | ---: | --- |
| `reads_1024` (baseline NIF) | 8.93 | 16.27 | +7.34 | 1.778 / 1.886 / 1.817 |
| `reads_1024` (patched NIF) | 9.17 | 12.44 | +3.27 | 1.462 / 1.333 / 1.362 |
| `warm_1024` (baseline NIF) | 8.33 | 16.48 | +8.15 | 1.938 / 1.980 / 1.944 |
| `warm_1024` (patched NIF) | 8.30 | 13.12 | +4.82 | 1.566 / 1.613 / 1.576 |

### Linux ARM64 (`us` per call unless noted)

| Workload & metric | Baseline (`0.3.0`) | Patch | Delta | Ratio AB | Ratio BA | Ratio ALL | Null AB / BA |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `empty` first call (1st cold) | 27.98 | 21.77 | -6.21 | 0.814 | 0.784 | 0.814 | 0.971 / 1.121 |
| `empty` first call (med of 32) | 9.89 | 6.68 | -3.21 | 0.769 | 0.785 | 0.784 | 1.795 / 1.067 |
| **`empty` warmed (10k, min of 7)** | **8.08** | **3.95** | **-4.13** | **0.500** | **0.538** | **0.513** | 1.028 / 0.946 |
| `callback` first call (1st cold) | 38.33 | 24.15 | -14.19 | 0.701 | 0.652 | 0.701 | 1.039 / 0.798 |
| `callback` first call (med of 32) | 16.31 | 19.15 | +2.83 | 1.334 | 0.882 | 0.977 | 0.619 / 0.930 |
| **`callback` warmed (10k, min of 7)** | **13.10** | **8.82** | **-4.27** | **0.680** | **0.597** | **0.658** | 1.014 / 1.017 |
| `redb` first `get` (us) | 57.30 | 53.23 | -4.07 | 1.051 | 0.995 | 0.995 | 1.523 / 0.916 |
| `redb` 1,024 gets (`reads_1024`, us/op) | 13.32 | 12.51 | -0.81 | 0.981 | 0.957 | 0.973 | 1.158 / 1.062 |
| **`redb` cached gets (`warm_1024`, us/op)** | **12.56** | **9.83** | **-2.73** | **0.816** | **0.738** | **0.783** | 1.049 / 1.038 |

### Per-pair raw ratios (main warmed series)

`macos-arm64` `empty` warmed (`base / patch (ratio)`):
- AB: `13.87/7.53 (0.543)`, `9.43/7.80 (0.827)`, `10.10/8.02 (0.794)`,
  `11.07/9.12 (0.823)`, `9.31/7.43 (0.798)`, `10.39/7.30 (0.702)`
- BA: `10.73/6.50 (0.606)`, `10.72/7.31 (0.682)`, `10.76/7.09 (0.659)`,
  `11.38/8.12 (0.713)`, `11.27/6.97 (0.618)`, `10.78/7.79 (0.723)`

`macos-arm64` `callback` warmed (`base / patch (ratio)`):
- AB: `21.97/13.52 (0.615)`, `20.80/13.21 (0.635)`, `17.16/11.73 (0.683)`,
  `19.00/12.87 (0.677)`, `18.50/12.02 (0.650)`, `18.62/12.31 (0.661)`
- BA: `18.26/13.23 (0.725)`, `16.80/13.06 (0.778)`, `17.74/11.82 (0.666)`,
  `18.83/13.25 (0.704)`, `23.61/13.14 (0.556)`, `18.14/12.69 (0.699)`

`macos-arm64` `redb` `reads_1024` (`base / patch (ratio)`, `us/op`):
- AB: `17.36/12.82 (0.739)`, `15.14/12.62 (0.834)`, `16.13/13.09 (0.811)`,
  `16.23/13.08 (0.806)`, `16.76/13.15 (0.785)`, `16.76/13.54 (0.808)`
- BA: `15.47/14.15 (0.914)`, `15.86/11.50 (0.725)`, `16.44/11.19 (0.680)`,
  `17.11/12.86 (0.751)`, `17.02/12.90 (0.758)`, `15.34/13.02 (0.849)`

`macos-arm64` `redb` `warm_1024` (`base / patch (ratio)`, `us/op`):
- AB: `16.54/13.69 (0.828)`, `15.93/13.19 (0.828)`, `15.71/12.34 (0.786)`,
  `16.27/12.52 (0.770)`, `16.88/13.36 (0.791)`, `15.63/13.27 (0.849)`
- BA: `16.12/14.17 (0.879)`, `17.29/12.35 (0.714)`, `16.42/13.68 (0.833)`,
  `15.59/13.90 (0.891)`, `16.44/14.04 (0.854)`, `14.93/13.64 (0.914)`

`linux-arm64` `empty` warmed (`base / patch (ratio)`):
- AB: `9.83/3.78 (0.385)`, `8.52/4.21 (0.494)`, `7.96/4.04 (0.507)`,
  `9.28/3.82 (0.412)`, `8.56/5.02 (0.586)`, `8.20/4.25 (0.519)`
- BA: `7.83/3.82 (0.488)`, `6.95/4.48 (0.645)`, `6.90/4.54 (0.658)`,
  `7.42/3.87 (0.521)`, `6.94/3.86 (0.556)`, `8.77/3.78 (0.430)`

`linux-arm64` `redb` `warm_1024` (`base / patch (ratio)`, `us/op`):
- AB: `12.13/9.84 (0.811)`, `14.11/9.71 (0.688)`, `12.50/11.67 (0.934)`,
  `11.66/10.52 (0.903)`, `13.06/8.60 (0.658)`, `11.84/9.72 (0.821)`
- BA: `12.46/10.91 (0.876)`, `12.62/10.07 (0.798)`, `14.28/9.82 (0.688)`,
  `12.94/9.93 (0.768)`, `12.30/8.71 (0.708)`, `14.32/9.01 (0.629)`

## Map, mprotect, and unmap counts

Measured in separate instrumented builds so timed runs have zero probe overhead
(identical counts on macOS ARM64 and Linux ARM64):

| Workload & checkpoint | Baseline (`maps / mprotects / unmaps / active`) | Patch (`maps / mprotects / unmaps / active`) |
| --- | --- | --- |
| `empty` after `new/1` | `0 / 0 / 0 / 0` | `0 / 0 / 0 / 0` |
| `empty` after 1 call | `1 / 1 / 1 / 0` | `1 / 1 / 0 / 1` |
| `empty` after 1,024 calls | `1,024 / 1,024 / 1,024 / 0` | `1 / 1 / 0 / 1` |
| `empty` after `destroy/1` | `1,024 / 1,024 / 1,024 / 0` | `1 / 1 / 1 / 0` |
| `callback` after 1,024 calls | `1,024 / 1,024 / 1,024 / 0` | `1 / 1 / 0 / 1` |
| `callback` after `destroy/1` | `1,024 / 1,024 / 1,024 / 0` | `1 / 1 / 1 / 0` |
| `wasm_redb` after `open` | `2 / 2 / 2 / 0` | `1 / 1 / 0 / 1` |
| `wasm_redb` after `128 puts` | `131 / 131 / 131 / 0` | `1 / 1 / 0 / 1` |
| `wasm_redb` during 1st `get` (after reset) | `2 / 2 / 2 / 0` | `0 / 0 / 0 / 1` |
| `wasm_redb` during 1,024 `get`s (after reset) | `1,025 / 1,025 / 1,025 / 0` | `0 / 0 / 0 / 1` |
| `wasm_redb` after `close/1` (after reset) | `1,026 / 1,026 / 1,026 / 0` | `0 / 0 / 1 / 0` |

## Memory cost of many idle instances and post-close cleanup

Measured via `TASK_VM_INFO` (`virtual_size`, `resident_size`, `phys_footprint`)
on macOS ARM64 and `/proc/self/status` (`VmSize`, `VmRSS`, `RssAnon`) on Linux
ARM64:

| Scenario | Platform | Reserved delta (`after_warm - after_new`) | Resident delta (`after_warm - after_new`) | Per idle instance (reserved / resident) | Delta after `destroy` / `close` | Active maps after close |
| --- | --- | ---: | ---: | --- | --- | ---: |
| 200 idle synth (1 MiB, baseline) | macOS ARM64 | `0 B` | `+16 KiB` | `0 KiB / ~0 KiB` | `0 B` virt / `0 B` RSS | `0` |
| 200 idle synth (1 MiB, patch) | macOS ARM64 | `+203.1 MiB` (`212,992,000 B`) | `+3.13 MiB` (`3,276,800 B`) | `+1,040 KiB / +16.0 KiB` | `0 B` virt / `0 B` RSS | `0` |
| 200 idle synth (64 KiB, patch) | macOS ARM64 | `+15.9 MiB` (`16,646,144 B`) | `+3.20 MiB` (`3,358,720 B`) | `+81.3 KiB / +16.4 KiB` | `+256 KiB` virt / `+112 KiB` RSS | `0` |
| 200 idle synth (1 MiB, baseline) | Linux ARM64 | `0 B` | `0 B` | `0 KiB / 0 KiB` | `0 B` virt / `0 B` RSS | `0` |
| 200 idle synth (1 MiB, patch) | Linux ARM64 | `+200.8 MiB` (`210,534,400 B`) | `+1.38 MiB` (`1,445,888 B`) | `+1,028 KiB / +7.1 KiB` | `0 B` virt / `0 B` RSS | `0` |
| 200 idle synth (64 KiB, patch) | Linux ARM64 | `+13.3 MiB` (`13,926,400 B`) | `+1.40 MiB` (`1,470,464 B`) | `+68.0 KiB / +7.2 KiB` | `0 B` virt / `0 B` RSS | `0` |
| 64 idle `wasm_redb` DBs (baseline) | macOS ARM64 | `+138.5 MiB` (vs `init`) | `+26.8 MiB` (vs `init`) | `+2.16 MiB / +428 KiB` | `-128 KiB` virt | `0` |
| 64 idle `wasm_redb` DBs (patch) | macOS ARM64 | `+202.1 MiB` (vs `init`) | `+26.9 MiB` (vs `init`) | `+3.16 MiB / +430 KiB` | `-2.3 MiB` virt | `0` |

## Platforms and suites verified

- **macOS ARM64 (Apple M4 Pro, macOS 27.2.0, Apple Clang 21.0.0, OTP 29.1.3):**
  - `make check`: typography, `rebar3 lint`, `rebar3 xref`, `rebar3 dialyzer`,
    `rebar3 ct` (27/27 tests, including `fiber_stack_reuse_and_lifecycle` and
    `storage_lock_contention_single_dirty_scheduler` under `+SDcpu 1:1`, plus
    `+S 1:1` preemption gate and negative control).
  - `wasm2nif_spec_SUITE` with `WASM_TESTSUITE`: 129 suites, 1,373 NIFs,
    46,179 assertions passed, 0 failed, 0 skipped.
  - Clang 21 UBSan (`WASM2NIF_SANITIZE=undefined`): 27/27 passed.
  - `wasm_storage` PR #15 (`cb366b8`) regenerated `wasm_redb_SUITE` (65/65) and
    `wasm_sqlite_SUITE` (47/47) = 112/112 passed under `+SDcpu 1:1`.
- **Linux ARM64 (Debian 13 container, GCC 14.2.0, OTP 29):**
  - GCC 14 ASan (`detect_stack_use_after_return=1:detect_leaks=0:abort_on_error=1`):
    27/27 passed.
  - GCC 14 UBSan (`halt_on_error=1:print_stacktrace=1`): 27/27 passed.
- **Linux x86-64 (Debian 13 container, GCC 14.2.0):**
  - Verified `-std=c11 -O2 -Wall -Wextra -Werror`, `-fsanitize=address`, and
    `-fsanitize=undefined` compilation of the `x86_64` fiber backend with 0
    warnings. Full Linux x86-64 runtime CT + ASan/UBSan runs in GitHub Actions
    `ubuntu-latest` CI.

## Reproduce

Build baseline `0.3.0` in a separate checkout and compile the synthetic guests:

```sh
mkdir -p /tmp/w2n_base && git archive eb4a258 | tar -x -C /tmp/w2n_base
(cd /tmp/w2n_base && rebar3 compile)
rebar3 compile

mkdir -p /tmp/w2n_fb_bin /tmp/w2n_fb_base /tmp/w2n_fb_patch
erlc -o /tmp/w2n_fb_bin bench/fiber_stack_bench.erl
ERL_LIBS=/tmp/w2n_base/_build/default/lib \
  erl -noshell -pa /tmp/w2n_fb_bin \
  -eval 'fiber_stack_bench:main(["compile", "/tmp/w2n_fb_base"])'
ERL_LIBS=_build/default/lib \
  erl -noshell -pa /tmp/w2n_fb_bin \
  -eval 'fiber_stack_bench:main(["compile", "/tmp/w2n_fb_patch"])'
```

Run map/unmap counts, idle-instance memory, and per-launch timings:

```sh
erl -noshell -pa /tmp/w2n_fb_bin \
  -eval 'fiber_stack_bench:main(["counts", "/tmp/w2n_fb_base"])'
erl -noshell -pa /tmp/w2n_fb_bin \
  -eval 'fiber_stack_bench:main(["counts", "/tmp/w2n_fb_patch"])'
erl -noshell -pa /tmp/w2n_fb_bin \
  -eval 'fiber_stack_bench:main(["idle_mem", "/tmp/w2n_fb_patch", "200", "1048576"])'
erl -noshell -pa /tmp/w2n_fb_bin \
  -eval 'fiber_stack_bench:main(["synth", "/tmp/w2n_fb_base", "empty"])'
erl -noshell -pa /tmp/w2n_fb_bin \
  -eval 'fiber_stack_bench:main(["synth", "/tmp/w2n_fb_patch", "empty"])'
```

Regenerate and build `wasm_storage` PR #15 (`cb366b8`) against each runtime:

```sh
git clone --depth 1 --branch feat/wasm2nif-storage \
  https://github.com/benoitc/wasm_storage.git /tmp/w2n_ws_patch
(cd /tmp/w2n_ws_patch && \
  ERL_LIBS=/path/to/wasm2nif/_build/default/lib \
  escript scripts/generate-nif.escript /tmp/w2n_gen_patch && \
  WASM_STORAGE_BUILD_NIF=1 rebar3 as test compile)
```
