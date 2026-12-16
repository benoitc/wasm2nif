# Security model

This page tells you what `wasm2nif` protects you against, and what you must
handle yourself. Read it before a compiled guest handles inputs from users or
serves multiple tenants. Start with the checklist in "Before you run a guest".
After it, the list in "What you are still responsible for" is the important
one.

**Do you need this?** Yes, before you ship a compiled `.wasm` NIF in
production or expose one to untrusted input.

## The words on this page

| word | what it means here |
| --- | --- |
| **sandbox** | the checks and limits that keep a compiled guest inside its own linear memory, tables and granted WASI directories. |
| **linear memory** | the guest's byte array, allocated in C outside any BEAM process heap and checked on every access by `w2n_mem_ptr`. |
| **dirty CPU scheduler** | a BEAM scheduler thread (`ERL_NIF_DIRTY_JOB_CPU_BOUND`) dedicated to native work so normal Erlang schedulers stay responsive. |
| **trap** | a WebAssembly runtime fault defined by the specification, returned as `{error, #{class := trap, ...}}` via `setjmp`/`longjmp`. |
| **fuel** | a deterministic work budget decremented at function prologues, loop back-edges and straight-line poll points. |
| **preopen** | a host directory explicitly mapped into a WASI guest via `dirs` in `new/1`. |
| **snapshot** | a sparse 4 KiB binary capturing a guest's globals, tables, dropped segments and non-zero memory chunks, tagged with the module's SHA-256 hash. |
| **pluggable C host** | custom C functions linked into the generated NIF through `host_headers`, `host_imports` and `host_init`. |

## Build-time vs runtime boundary

`wasm2nif` is a **build-time compiler** for fixed `.wasm` guests that you ship
with your Erlang release (such as SQLite, QuickJS, Lua, CPython or compiled
codecs). At build time, it decodes and validates the module with `erlang_wasm`,
emits C11 sources and invokes the host C compiler (`cc`) to produce a native
`.so` library.

**Never call `wasm2nif:compile/3` or `wasm2nif:compile_file/3` on untrusted
`.wasm` bytes or untrusted options (`cc`, `cflags`, `host_headers`,
`host_init`) at runtime.** Doing so feeds untrusted input to the system C
compiler and loads native code into the BEAM node. Dynamic or user-uploaded
`.wasm` modules belong in
[erlang_wasm](https://github.com/benoitc/erlang_wasm), where they stay inside
pure Erlang without compiling native libraries.

## Before you run a guest

```erlang
{ok, Inst} = my_guest_nif:new(#{
    max_memory_pages => 256,        %% 16 MiB cap (256 * 64 KiB)
    max_call_depth   => 512,
    max_stack_bytes  => 262_144,    %% 256 KiB C stack guard
    stdout           => discard,    %% or capture if you bound output
    stderr           => discard,
    dirs             => [{<<"/work">>, SandboxDir, read}]
}),
Res = my_guest_nif:call(Inst, <<"handle">>, [Req], #{
    fuel    => 10_000_000,
    timeout => 500                  %% milliseconds
}).
```

`fuel`, `timeout` and `max_memory_pages` default to unlimited (or the module's
declared maximum) so development builds do not trip unexpectedly. Before a
compiled guest handles untrusted inputs, set all of these:

- **Per-instance memory and stack bounds.** Set `max_memory_pages`,
  `max_call_depth` (default `1024`) and `max_stack_bytes` (default `262144`,
  256 KiB) in `new/1` or `restore/2`.
- **Per-call execution budgets.** Pass `fuel` and/or `timeout` (milliseconds)
  in `call/4` or the generated `<export>/(N+1)` wrapper, or run the call in a
  supervised worker process you can kill with `exit(Pid, kill)`.
- **Bounded concurrency.** Put a pool in front of compiled guests so at most a
  bounded number of dirty CPU scheduler threads run guests at once.
- **Minimal WASI capabilities.** Pass `dirs` only when the guest needs files,
  grant `read` rather than `read_write` whenever possible, and give each
  concurrent writer its own directory.
- **Bounded stdio capture.** Captured `stdout` and `stderr` grow in C memory
  while a guest writes to them. Pass `stdout => discard` and
  `stderr => discard` unless you need the output, or bound the guest with
  `fuel` and `timeout`.
- **Trusted snapshot storage.** Only call `restore/2` on snapshot binaries
  produced by your own trusted initialization path and stored where no
  untrusted user can modify them.
- **Per-tenant snapshots when state must not be shared.** A snapshot freezes
  any random values, clock readings or configuration read before capture (such
  as CPython's hash seed). Every tenant restored from the same snapshot starts
  from those same values.
- **OS isolation for hostile multi-tenancy.** Tenants that must not observe
  each other through timing or share a native C fault domain belong in
  separate OS processes or containers.

## What holds the boundary

A compiled guest stays inside its sandbox at runtime because of eight
invariants:

1. **Build-time validation.** `wasm_decode` and `wasm_validate` verify every
   type, instruction, branch target and index before any C code is generated.
2. **64-bit linear-memory bounds checks.** Every load, store and bulk memory
   operation goes through `w2n_mem_ptr`, which widens `addr` and `offset` to
   `uint64_t` before comparing against `byte_len`. A 32-bit address near
   `2^32` plus a large offset cannot wrap around to a valid address. Table
   reads, writes and `call_indirect` signature checks are bounds- and
   type-checked through `w2n_table_*`.
3. **Strict, UB-free C11.** Runtime headers (`priv/c_src/*.h`) and generated C
   compile with `-std=c11 -O2 -Wall -Wextra -Werror`. Integer wraparound uses
   unsigned arithmetic, shifts mask their counts, division checks zero and
   `INT_MIN / -1`, and float-to-integer truncations check NaN and bounds. There
   is no JIT, no `PROT_EXEC` memory and no `SIGSEGV` handler.
4. **Dirty CPU schedulers and instant cancellation.** Every guest invocation
   runs on `ERL_NIF_DIRTY_JOB_CPU_BOUND`, leaving normal BEAM schedulers free.
   While a call runs, `enif_monitor_process` monitors the calling Erlang
   process; if the caller dies or is killed (`exit(Pid, kill)`), the monitor
   down callback sets an atomic cancel flag sampled at function prologues,
   loop back-edges and every 4,096 straight-line statements, aborting even
   tight infinite loops without leaking the dirty CPU thread.
5. **C call-depth and stack-pointer guard.** Non-leaf prologues check both
   `depth_rem` and the current stack frame pointer
   (`__builtin_frame_address(0)`) against `stack_budget`, trapping cleanly via
   `longjmp` with `stack_exhausted` before overflowing the OS thread stack.
6. **Atomic instance state guard.** Each instance transitions atomically
   between `IDLE`, `BUSY` and `DESTROYED`. Concurrent re-entry refuses the
   second caller with `{error, #{class := trap, kind := busy}}`, and
   `destroy/1` refuses to tear down a busy instance.
7. **Structured errors and zero atom creation.** Guest traps, exhausted fuel,
   timeouts and out-of-bounds accesses return
   `{error, #{class := ..., kind := ..., msg := ..., ctx := ...}}` rather than
   raising. WASI `proc_exit(0)` returns `{ok, []}` and non-zero exits return
   `{error, {exit, Code}}`. Nothing a guest supplies becomes an atom: generated
   wrappers dispatch export names by binary matching, and `wasm2nif_wasi.h`
   never creates atoms from guest strings.
8. **Capability-scoped WASI Preview 1 confinement.** Without `dirs`, a guest
   has zero filesystem access. With `dirs`, each preopen is opened once as a
   directory file descriptor, every path is rejected with `EINVAL` if it
   contains a NUL byte anywhere in its byte length, every component is walked
   with `openat(..., O_NOFOLLOW | O_CLOEXEC)` so symbolic links cannot escape,
   every `..` step checks `(st_dev, st_ino)` against the preopen root so a
   guest cannot ascend out of its directory, read-only preopens refuse writes
   with `EROFS`, and all `sock_*` imports return `ENOSYS`.

## What limits bound

| limit | where set | bounds |
| --- | --- | --- |
| `fuel` | `new/1`, `call/4`, `<export>/(N+1)` | deterministic work ticks checked at prologues, loop back-edges and every 4,096 straight-line statements (sliced in 4,096-tick windows) |
| `timeout` | `new/1`, `call/4`, `<export>/(N+1)` | wall-clock deadline in milliseconds, checked against `enif_monotonic_time(ERL_NIF_USEC)` at every 4,096-tick fuel slice |
| `max_memory_pages` | `new/1`, `restore/2` | cap on each linear memory's 64 KiB pages; `memory.grow` returns `-1` past this cap |
| `max_call_depth` | `new/1`, `restore/2` | maximum nested WebAssembly function call depth (default `1024`) |
| `max_stack_bytes` | `new/1`, `restore/2` | C stack byte budget checked on non-leaf prologues (default `262144`, 256 KiB) |
| `max_fibers` | `new/1`, `restore/2` | maximum concurrently live cooperative fibers per instance (default `256`, when `fibers` is enabled) |
| `fiber_stack_bytes` | `new/1`, `restore/2` | per-fiber demand-paged stack size with a `PROT_NONE` guard page and redzone trap check (default 1 MiB, clamped to 64 KiB..16 MiB); at most one idle mapping is cached per instance until `destroy/1` or GC |
| `dirs` | `new/1`, `restore/2` | explicit host directories and `read` / `read_write` modes reachable from WASI Preview 1 |

When `memory.grow` exceeds `max_memory_pages`, it returns `-1` as the
WebAssembly specification requires rather than trapping immediately. Most
guest allocators then abort with `unreachable`.

## What you are still responsible for

1. **Generated NIFs run native C inside the BEAM OS process.** Unlike pure
   Erlang execution in `erlang_wasm`, a memory-safety defect in C crashes the
   entire node rather than one Erlang process. That is why CI compiles every
   NIF with `-Wall -Wextra -Werror` and runs Linux AddressSanitizer and
   UndefinedBehaviorSanitizer on every change. Treat native NIFs accordingly
   when choosing between `wasm2nif` and `erlang_wasm`.
2. **Pluggable C host headers are part of the trusted computing base.** Any C
   function you supply via `host_headers`, `host_imports`, `host_init`,
   `host_on_load`, `host_unload`, `host_call` or `host_ctl` runs with full
   native privileges in the BEAM process. Always validate guest pointers and
   lengths through `w2n_mem_ptr`, never assume a guest buffer is
   NUL-terminated, never perform blocking I/O in `host_call` or `host_ctl`
   (both run on normal BEAM schedulers), check `rt->cancel` in long-running
   host imports, and test your host headers under ASan and UBSan.
3. **Dirty CPU scheduler pool saturation.** A single runaway call cannot block
   normal BEAM schedulers, and `exit(Pid, kill)` cancels it, but `N`
   simultaneous guest calls will occupy `N` dirty CPU threads (the pool size
   defaults to the number of logical cores, `+SDcpu`). Bound guest concurrency
   with a pool and always set `fuel` and/or `timeout`.
4. **Linear memory and fiber stacks live outside BEAM process heaps.**
   `process_flag(max_heap_size, ...)` does not see linear memory, tables,
   fiber `mmap` stacks, or captured WASI `stdout`/`stderr` buffers allocated in
   C. Set `max_memory_pages`, `max_fibers`, and `fiber_stack_bytes`, discard or
   bound stdio, bound the number of live instances, drop parked fibers promptly,
   and call `destroy/1` when done.
5. **A blocking host or WASI call uses no fuel.** `fuel` and `timeout` are
   sampled at WebAssembly checkpoints. A blocking C host import or slow host
   filesystem I/O is not interrupted until control returns to the generated
   Wasm code.
6. **Snapshot integrity vs authenticity.** `snapshot/1` embeds the 32-byte
   SHA-256 hash of the `.wasm` module and `restore/2` rejects a snapshot whose
   module hash or bounds do not match. That catches accidental mismatches and
   truncation, not an attacker with write access to your snapshot files.
   Protect snapshot storage so only the BEAM node's user can write to it (and
   read it, if initialization read secrets).
7. **Snapshots shared across tenants freeze pre-capture state.** Any PRNG
   seed, clock reading or secret loaded before `snapshot/1` is duplicated into
   every instance restored from it. Capture snapshots only from clean, trusted
   initialization, and re-seed or use separate snapshots when tenants must not
   share initial randomness.
8. **No file locking in WASI.** WASI Preview 1 has no file locking. Two
   instances writing the same file concurrently can corrupt it. Give each
   writer its own preopened directory or serialize writes through one process.
9. **Timing and microarchitectural side channels are not handled.** Nothing in
   a shared BEAM node prevents one guest from measuring CPU cache or scheduler
   timing of another guest. Use separate OS processes or containers when that
   matters.

## Reporting

Report a vulnerability privately through the repository's **Security** tab,
never in a public issue. [SECURITY.md](../SECURITY.md) says how, and what
counts as one.
