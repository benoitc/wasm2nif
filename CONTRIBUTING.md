# Contributing

This page is for you if you are changing `wasm2nif` rather than using it. It
says where to start reading, what every change must pass, what CI runs, and
the rules a reviewer will hold you to. Read it once before your first pull
request.

## Find your way in

| path | what is in it |
| --- | --- |
| `src/wasm2nif.erl` | public API (`compile/2,3`, `compile_file/2,3`), runtime header copy, and parallel sharded `cc` driver |
| `src/wasm2nif_c.erl` | pure-Erlang WebAssembly 2.0 + SIMD128 to portable C11 transpiler and weight-balanced sharding |
| `src/wasm2nif_erl.erl` | self-contained Erlang NIF wrapper generator |
| `src/wasm2nif_rebar.erl` | rebar3 `wasm2nif compile` provider and SHA-256 stamp cache |
| `priv/c_src/wasm2nif_rt.h` | portable C11 runtime: bounds checks, UB-free numerics, traps, process monitor cancel, fuel/timeout, stack guard, `IDLE`/`BUSY` guard, sparse 4 KiB snapshots |
| `priv/c_src/wasm2nif_simd.h` | portable C11 WebAssembly SIMD128 (`v128`) implementation |
| `priv/c_src/wasm2nif_wasi.h` | optional capability-scoped WASI Preview 1 shim (`openat(..., O_NOFOLLOW)`, `(st_dev, st_ino)` root check, NUL rejection) |
| `test/wasm2nif_core_SUITE.erl` | core compiler, traps, fuel, timeout, `+S 1:1` preemption gate + negative control, sharded builds, direct NIF wrappers |
| `test/wasm2nif_wasi_rebar_SUITE.erl` | WASI Preview 1 functional and confinement tests, snapshots, rebar3 SHA-256 build cache |
| `test/wasm2nif_spec_SUITE.erl` | WebAssembly 2.0 + SIMD128 differential conformance suite against `.wast` specs and `erlang_wasm` |
| `bench/` | paired benchmark harnesses (`gap_bench.erl`, `real_guests_bench.erl`, `export_linux_bundle.erl`, `linux_verify.erl`, `run_linux.sh`) and sample C host shims under `bench/hosts/` |

Read the module docs of what you are about to touch, plus
[Security model](docs/security.md) before changing anything on the sandbox or
WASI boundary, and [Changing the NIF runtime](docs/contributing/nif.md) before
touching `priv/c_src/` or C code generation.

## The shape of a change

```text
  read the module docs and runtime headers you will touch
        |
  write a test, and watch it fail on the code as it is
        |
  make the change
        |
  run the required checks (compile, lint, xref, dialyzer, ct)
        |
  does it touch C generation or priv/c_src/? --no---------+
        | yes                                             |
  run UBSan/ASan, spec suite, and +S 1:1 preemption gate  |
        |                                                 |
  does it claim speed? --no-------------------------------+
        | yes                                             |
  write the gate down first, then measure paired runs     |
        |                                                 |
  gate passes? --no--> stop: find where and why,          |
        | yes          report, ask before reverting       |
        |                                                 |
  record it in BENCHMARKS.md                              |
        |                                                 |
  update the affected docs  <-----------------------------+
        |
  open the pull request
```

A gate is fixed before the numbers arrive and is never moved after them.

## Run the checks

Every change passes these before it is committed or reviewed:

```sh
rebar3 compile      # warnings_as_errors is on
rebar3 lint         # elvis
rebar3 xref
rebar3 dialyzer
rebar3 ct           # every suite under test/
```

Two shortcuts run the check sequence:

- `make check` runs `scripts/check-typography.sh`, `rebar3 lint`,
  `rebar3 xref`, `rebar3 dialyzer`, and `rebar3 ct`, in that order.
- `rebar3 check`, an alias in `rebar.config`, runs `xref`, `dialyzer`, and
  `ct`. Run `rebar3 lint` beside it.

### Differential spec conformance

`wasm2nif_spec_SUITE` runs the upstream WebAssembly 2.0 + SIMD128 `.wast`
suites differentially against `erlang_wasm`. It skips when the upstream
checkout is absent; point `WASM_TESTSUITE` at a checkout of the WebAssembly
spec `test/core` directory (or keep a sibling `../erlang_wasm/testsuite`):

```sh
WASM_TESTSUITE=/path/to/spec/test/core \
  rebar3 ct --suite=test/wasm2nif_spec_SUITE
```

Never report a run as passing conformance without checking that
`wasm2nif_spec_SUITE` actually executed rather than skipped.

### Sanitizers

Whenever you change `src/wasm2nif_c.erl` or anything under `priv/c_src/`, run
the suites under UndefinedBehaviorSanitizer (macOS or Linux) and
AddressSanitizer (Linux):

```sh
WASM2NIF_SANITIZE=undefined \
  UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1" \
  rebar3 ct --suite=test/wasm2nif_core_SUITE,test/wasm2nif_wasi_rebar_SUITE
```

[Changing the NIF runtime](docs/contributing/nif.md) has the full Linux ASan
and UBSan commands and explains why ASan runs on Linux rather than macOS.

## What CI runs

CI runs on every push to `main` and every pull request against `main`.
Third-party GitHub Actions are pinned by commit SHA, and
`.github/dependabot.yml` proposes weekly updates.

| job | what it runs | what it needs | what skips there |
| --- | --- | --- | --- |
| Compile | `rebar3 compile` with `warnings_as_errors` | OTP 29, rebar3 3.27 | nothing |
| Typography | `scripts/check-typography.sh` (rejects em-dashes, en-dashes, smart quotes, and trailing whitespace) | POSIX shell | nothing |
| Lint | `rebar3 lint` (Elvis) | `rebar3_lint` | nothing |
| Xref | `rebar3 xref` | | nothing |
| Dialyzer | `rebar3 dialyzer`, with PLT cached on `rebar.lock` | | nothing |
| Tests (`ubuntu-latest`, `ubuntu-24.04-arm`, `macos-latest`) | `rebar3 compile`, `rebar3 xref`, `rebar3 ct` | system C compiler (`gcc` or `clang`) | `wasm2nif_spec_SUITE` skips without `WASM_TESTSUITE` |
| ASan + UBSan (Linux) | `wasm2nif_core_SUITE` and `wasm2nif_wasi_rebar_SUITE` with `WASM2NIF_SANITIZE=address` (`LD_PRELOAD=libasan.so`) and `WASM2NIF_SANITIZE=undefined` (`LD_PRELOAD=libubsan.so`) | `gcc`, `libasan`, `libubsan` | nothing in those two suites |
| Locked dependencies (`audit.yml`) | `scripts/audit-deps.sh`: every Hex package in `rebar.lock` against OSV (`api.osv.dev`) and `hex.pm` retirements | `curl`, `jq` | runs on pull requests, every Monday, and by hand |

`rebar.lock` is committed so every CI job keys its build and PLT cache on its
hash and `audit.yml` checks the exact locked dependency versions.

## The rules

- **A test must fail without your change.** Run every new case against the
  commit before the fix and watch it fail. Include a negative control when a
  passing check could otherwise succeed vacuously (as the `+S 1:1` preemption
  gate in `wasm2nif_core_SUITE` does).
- **Nothing a guest supplies makes a call raise.** Guest traps, exhausted
  fuel, timeouts, and out-of-bounds accesses return structured error maps
  `{error, #{class := ..., kind := ..., msg := ..., ctx := ...}}`. WASI
  `proc_exit(0)` returns `{ok, []}` and non-zero exits return
  `{error, {exit, Code}}`.
- **Nothing a guest supplies becomes an atom.** The atom table is node-wide
  and never reclaimed. Generated NIFs and wrappers must never call
  `binary_to_atom` or `enif_make_atom` on guest-supplied strings or runtime
  export lookups.
- **Zero runtime dependency on `erlang_wasm` or `wasm2nif`.** `erlang_wasm` is
  used at build time only to decode and validate modules. Generated `.erl` and
  C sources must build and run without `wasm` or `wasm2nif` on the code path.
- **Strict, portable, UB-free C11.** Generated C and `priv/c_src/*.h` compile
  with `-std=c11 -O2 -Wall -Wextra -Werror` under both Clang and GCC. No JIT,
  no `PROT_EXEC`, and no `SIGSEGV` handlers.
- **Non-blocking BEAM contract.** Guest calls execute on dirty CPU schedulers
  (`ERL_NIF_DIRTY_JOB_CPU_BOUND`) with `enif_monitor_process` cancellation,
  fuel/timeout slicing, C stack and call-depth guards, and atomic
  `IDLE`/`BUSY`/`DESTROYED` state transitions.
- **Measure before you claim.** Every performance claim cites
  [BENCHMARKS.md](BENCHMARKS.md), added in the same commit and measured under
  the [Measuring](docs/contributing/measuring.md) protocol.
- **A failed gate is diagnosed, not redefined.** Gates are written down before
  the numbers arrive. When one fails, find where and why, and report it; do
  not move the gate or revert silently.
- **Options say what the embedder knows**: limits, capabilities, output paths,
  and explicit sharding. Never expose an opaque internal heuristic as an
  option.
- **Use documented OTP and ERTS NIF APIs only.**

## Write code that reads like the code around it

- **80 columns, kept by review.** There is no formatter; do not run `erlfmt`.
  Keep new code and prose within 80 columns by hand where practical.
- **Elvis must pass.** Run `rebar3 lint`. A per-module or per-rule ignore goes
  in `rebar.config` with a one-line reason explaining why it is needed.
- **Every Erlang module opens with a `-moduledoc`** saying what it is and what
  it owns.
- **Copyright headers:** every source, header, test, benchmark, script,
  Makefile, and workflow file opens with `Copyright (c) 2026 Benoit Chesneau.`
  and `SPDX-License-Identifier: Apache-2.0`. `scripts/check-typography.sh`
  enforces this.
- **C code follows the headers around it:** strict C11, static inline helpers
  prefixed with `w2n_`, explicit widths (`uint32_t`, `uint64_t`, `int32_t`,
  `int64_t`), unsigned arithmetic for wraparound semantics, and zero compiler
  warnings under `-Wall -Wextra -Werror`.
- **Typography:** do not use the em-dash character (U+2014), en-dash (U+2013),
  or typographic smart quotes in code, docs, comments, or error messages. Use
  plain ASCII punctuation (`:`, `,`, parentheses, or `--` where appropriate).

## Write documentation the same way

Pages are task-oriented: second person, plain English, one opening paragraph
saying what the page is and when you need it, then steps or tables with concise
prose between code blocks.

- Label every fenced code block with its language (`erlang`, `sh`, `c`,
  `text`).
- Keep prose to 80 columns and plain ASCII punctuation (no em-dashes or smart
  quotes).
- Link every new page under `docs/` from `README.md` or the relevant guide so
  there are no orphaned pages or broken relative links.

## Commit and open a pull request

- Branch from `main`.
- One pull request per feature or defect family: one branch, one commit per
  step or per defect. Do not split one feature across several pull requests;
  stack the steps as commits instead.
- A commit message is one imperative subject line, with a body only for the
  reason that is not obvious. No restating of the diff, and no attribution
  trailers (no "generated by" or "co-authored-by" lines).
- A pull request description is plain English, for a reader who does not know
  the code: what was wrong and why it matters, then what changes, in everyday
  words. Explain a project term the first time you use it. Do not list the
  tests or describe the diff. End with the breaking changes, or say there are
  none.

## Where the evidence lives

| file | what it holds |
| --- | --- |
| [BENCHMARKS.md](BENCHMARKS.md) | paired benchmark measurements across platforms and runtimes |
| `test/wasm2nif_core_SUITE.erl` | traps, fuel, timeout, `+S 1:1` preemption gate + negative control, sharded builds |
| `test/wasm2nif_wasi_rebar_SUITE.erl` | WASI Preview 1 confinement, sparse snapshots, SHA-256 build cache |
| `test/wasm2nif_spec_SUITE.erl` | 129-suite WebAssembly 2.0 + SIMD128 differential conformance check |

## Read this next

- [Security model](docs/security.md) and [SECURITY.md](SECURITY.md), before
  touching bounds checks, WASI confinement, snapshots, or host hooks.
- [Changing the NIF runtime](docs/contributing/nif.md), if you touch
  `priv/c_src/` or `src/wasm2nif_c.erl`.
- [Measuring](docs/contributing/measuring.md), if your change claims speed,
  compile-time, or memory improvements.
