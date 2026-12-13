# Agents

Instructions for AI coding agents working on this project. The contributor
guide, [CONTRIBUTING.md](CONTRIBUTING.md), applies to you in full; this page
adds what an agent most often gets wrong.

## Project overview

`wasm2nif` is a build-time WebAssembly 2.0 + SIMD128 to portable C11 BEAM NIF
compiler, built as a companion to
[erlang_wasm](https://github.com/benoitc/erlang_wasm) for fixed `.wasm` guests
bundled inside Erlang applications.

- Build-time decoding and validation stay in pure Erlang using `erlang_wasm`
  (`wasm_decode` and `wasm_validate`).
- The emitted Erlang module and `.so` NIF have **zero runtime dependency on
  `erlang_wasm` or `wasm2nif`**.
- The generated C and runtime headers are strict C11
  (`-std=c11 -O2 -Wall -Wextra -Werror`) with no JIT, no `PROT_EXEC` mappings,
  and no `SIGSEGV` handlers.
- Dynamic or untrusted `.wasm` bytes supplied at runtime belong in
  `erlang_wasm`, not here.

Where things live:

- `src/wasm2nif.erl`: public API (`compile/2,3`, `compile_file/2,3`), runtime
  header copy, and parallel sharded `cc` driver.
- `src/wasm2nif_c.erl`: pure-Erlang WebAssembly 2.0 + SIMD128 to portable C11
  transpiler with weight-balanced sharding.
- `src/wasm2nif_erl.erl`: self-contained Erlang NIF wrapper generator.
- `src/wasm2nif_rebar.erl`: rebar3 `wasm2nif compile` provider with SHA-256
  stamp caching.
- `priv/c_src/wasm2nif_rt.h`: portable C11 runtime (bounds checks, UB-free
  numerics, IEEE-754 floats, `setjmp`/`longjmp` traps, `enif_monitor_process`
  cancellation, C stack guard, atomic `IDLE`/`BUSY`/`DESTROYED` state guard,
  and sparse 4 KiB snapshots).
- `priv/c_src/wasm2nif_simd.h`: portable C11 WebAssembly SIMD128 (`v128`)
  operations.
- `priv/c_src/wasm2nif_wasi.h`: optional capability-scoped WASI Preview 1 shim
  (`openat(..., O_NOFOLLOW | O_CLOEXEC)` and `(st_dev, st_ino)` root checks).
- `priv/c_src/wasm2nif_fiber.h`: optional portable cooperative stackful fiber
  runtime (`aarch64`, `x86_64`, POSIX `ucontext` fallback, and ASan hooks).
- `test/`: Common Test suites (`wasm2nif_core_SUITE`,
  `wasm2nif_wasi_rebar_SUITE`, `wasm2nif_fiber_SUITE`, `wasm2nif_spec_SUITE`).
- `bench/`: paired benchmark harnesses (`gap_bench.erl`,
  `real_guests_bench.erl`, `export_linux_bundle.erl`, `linux_verify.erl`,
  `run_linux.sh`) and sample C host shims under `bench/hosts/`.

Authoritative behaviour is the suites under `test/`, the C11 runtime headers
under `priv/c_src/`, and the module docs.

## Required checks

Every change must pass these before you commit or open a pull request:

```sh
rebar3 compile      # warnings_as_errors is on
rebar3 lint         # elvis
rebar3 xref
rebar3 dialyzer
rebar3 ct           # every suite under test/
```

`make check` runs `lint`, `xref`, `dialyzer`, and `ct` in order.

`wasm2nif_spec_SUITE` skips when the upstream WebAssembly `.wast` test suite
is absent (`WASM_TESTSUITE` or `../erlang_wasm/testsuite`), and a skip is
green. Read the skips in the log before you report a run as passing, and run
the spec suite whenever you change `src/wasm2nif_c.erl` or `priv/c_src/`.

Any change to `src/wasm2nif_c.erl` or `priv/c_src/` must also pass under
UndefinedBehaviorSanitizer (macOS or Linux) and AddressSanitizer (Linux):

```sh
WASM2NIF_SANITIZE=undefined \
  UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1" \
  rebar3 ct --suite=test/wasm2nif_core_SUITE,test/wasm2nif_wasi_rebar_SUITE,test/wasm2nif_fiber_SUITE
```

See [Changing the NIF runtime](docs/contributing/nif.md) for Linux ASan
preloading and the `+S 1:1` preemption gate.

## Measure before you claim

This project keeps a measurement record and it is not decoration.

- [BENCHMARKS.md](BENCHMARKS.md) is what every performance claim cites. Update
  it in the same commit as the change it describes.
- [Measuring](docs/contributing/measuring.md) is the protocol: write the gates
  first, check the load average, run each side in a fresh emulator, interleave
  both orderings, assert guest output on every timed run, and compare paired
  runs. Inside one launch an arm may take the minimum of its rounds; never
  compare minimums picked across launches.
- A gate is fixed before the numbers arrive and is never moved after them.
  When a gate fails, find where and why, report it, and ask before reverting.

**A test that cannot fail is worse than no test.** Run every new case against
the commit *before* the fix and watch it fail. The `+S 1:1` preemption test in
`wasm2nif_core_SUITE` includes a negative control (`cancel_disabled => true`)
specifically so that a silent no-op cannot pass green.

## Conventions and typography

The full rules are in [CONTRIBUTING.md](CONTRIBUTING.md): "The rules", "Write
code that reads like the code around it", "Write documentation the same way",
and "Commit and open a pull request". The ones to check before every commit:

- **Nothing a guest supplies makes a call raise.** Malformed arguments aside,
  guest traps, fuel exhaustion, timeouts, and out-of-bounds accesses come back
  as `{error, #{class := ..., kind := ..., msg := ..., ctx := ...}}`. WASI
  `proc_exit(0)` returns `{ok, []}` and non-zero exits return
  `{error, {exit, Code}}`.
- **Nothing a guest supplies becomes an atom.** Never call `binary_to_atom` or
  `enif_make_atom` on guest strings, WASI paths, or arbitrary runtime inputs.
- **Zero runtime dependency on `erlang_wasm` or `wasm2nif`.** Generated `.erl`
  and `.c`/`.h` outputs must compile and run inside any OTP application
  without either dependency present at runtime.
- **Strict, UB-free C11.** All runtime headers and generated C must compile
  cleanly under `-std=c11 -O2 -Wall -Wextra -Werror` on both Clang and GCC,
  without JIT code generation, `PROT_EXEC`, or `SIGSEGV` handlers.
- **Do not block normal BEAM schedulers.** Guest execution runs on dirty CPU
  schedulers (`ERL_NIF_DIRTY_JOB_CPU_BOUND`) with `enif_monitor_process`
  cancellation checked at loop back-edges, prologues, and straight-line poll
  points.
- **Options express what the embedder knows**, never fragile internal
  heuristics.
- **Use documented OTP and ERTS NIF APIs only.**
- **Typography and formatting:**
  - Do not run a formatter (`erlfmt`); keep 80 columns by hand in Erlang and
    Markdown prose.
  - Do not use the em-dash character (U+2014), en-dash (U+2013), or
    typographic smart quotes in code, docs, or messages. Use plain ASCII
    punctuation.
  - Every Erlang module opens with a `-moduledoc`.
  - Every source, header, test, benchmark, script, Makefile, and workflow file
    carries the `Copyright (c) 2026 Benoit Chesneau.` and
    `SPDX-License-Identifier: Apache-2.0` header.
  - Label every fenced code block in Markdown and module docs with its
    language.
  - Documentation is plain English, second-person, and task-oriented.
- **Commits and pull requests:**
  - One pull request per feature or defect family, one commit per step.
  - Imperative subject line; body only for the non-obvious why. No restating
    of the diff, and no "generated by" or "co-authored-by" trailers.
