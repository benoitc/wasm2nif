# Measuring

How to measure a change in `wasm2nif` and turn the number into a claim someone
else can check. Use this protocol whenever your change claims faster guest
execution, lower NIF call overhead, faster C compilation, or smaller snapshot
size.

Every published performance claim cites [BENCHMARKS.md](../../BENCHMARKS.md),
updated in the same commit as the change it describes.

## Write the gates down first

Before you measure, write what counts as a win and what counts as a
regression: which benchmark arm, which statistic, and which threshold. A gate
set after the numbers arrive can be made to say anything. Gate every cost the
change can move, not only the one it targets (for example, check C compile
time and binary size alongside runtime speedup when changing code generation
in `src/wasm2nif_c.erl`).

If a gate fails, find where and why before doing anything else, and report it.
Do not move the gate, and do not revert silently.

## Benchmark harnesses

The harnesses live under `bench/`:

| file | what it measures |
| --- | --- |
| `bench/gap_bench.erl` | synthetic CPU, call-overhead, memory, and SIMD128 arms (`wasm2nif` vs `erlang_wasm` vs `erlang-wasmtime`) |
| `bench/real_guests_bench.erl` | real bundled guests (SQLite via `wasm_storage`, QuickJS CLI and reactor, CPython 3.14 reactor) including compile time, startup/restore, and steady-state calls |
| `bench/export_linux_bundle.erl` | exports pre-generated C11 bundles so Linux machines can compile and test generated NIFs without needing the full host fixtures |
| `bench/linux_verify.erl` | verifies and benchmarks exported bundles on Linux (including ASan, UBSan, and `+S 1:1` preemption) |
| `bench/run_linux.sh` | wrapper for running the Linux verification and benchmark matrix |

## Compare two revisions

1. **Build the baseline in a separate directory**, never by rebuilding in
   place:

   ```sh
   mkdir -p /tmp/w2n_base && git archive main | tar -x -C /tmp/w2n_base
   (cd /tmp/w2n_base && rebar3 compile)
   ```

2. **Check the load average** before starting and after finishing (the
   5-minute average on macOS from `sysctl -n vm.loadavg`, or `/proc/loadavg`
   on Linux). Discard and redo any run taken on a noisy machine.
3. **Run each arm in a fresh emulator.** Do not compare measurements taken
   from different heap histories inside one long-lived process.
4. **Interleave both orderings (AB and BA)** so thermal drift or background
   load lands on both sides.
5. **Assert guest output on every timed run.** A fast run that silently
   trapped or returned the wrong answer is invalid.
6. **Compare paired runs.** Inside one launch an arm may take the median or
   minimum of its warmup-excluded rounds; never compare minimums picked across
   separate launches.

## Decide on paired ratios

Hold timed comparisons to this rule:

- Run six pairs per ordering (twelve pairs in total). A pair is one run of
  each side in fresh emulators, one after the other; its ratio is the change's
  value over the baseline's.
- Run a null set first (the baseline against itself). The machine is quiet
  enough when the median paired ratio falls in `[0.95, 1.05]` in each ordering
  and neither side is bimodal. Discard and retry up to three times if the null
  set fails; after three failures, declare the run inconclusive.
- Decide from the median of the paired ratios in each ordering; both orderings
  must pass. Thresholds are one-sided (a win is at or below `X`; a
  no-regression gate is at or below `1.03`).
- Report every pair alongside the medians, not only the summary ratio.

## Record it

Add the result to [BENCHMARKS.md](../../BENCHMARKS.md) in the same commit as
the change:

- the question and the gates written beforehand
- the exact command and guest fixture
- the machine (CPU, OS, OTP version, C compiler version, and load average)
- the paired numbers, medians, and conclusion

## Read this next

- [BENCHMARKS.md](../../BENCHMARKS.md), for the existing cross-platform
  measurement record.
- [Changing the NIF runtime](nif.md), for sanitizer and preemption checks.
