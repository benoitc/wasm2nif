# Getting started

This guide shows you how to compile a WebAssembly module into a native Erlang
NIF with `wasm2nif`, call it from Erlang, wire it into `rebar3`, run WASI
guests, and use snapshots for fast startup. Read this page first when you want
to bundle a `.wasm` library inside your Erlang application.

## When to use `wasm2nif` vs `erlang_wasm`

`wasm2nif` is a **build-time** compiler. It decodes and validates a `.wasm`
module during your build, generates portable C11 code and a thin Erlang wrapper
module, and compiles a native `.so` NIF with your system C compiler. At runtime,
your application needs neither `wasm2nif` nor `erlang_wasm`.

| Your use case | Use |
| --- | --- |
| A fixed `.wasm` library shipped with your app (SQLite, codec, parser, JS or Python runtime) | `wasm2nif` |
| Untrusted or user-uploaded `.wasm` bytes loaded at runtime | `erlang_wasm` |
| Pure Erlang deployment with no native NIF code allowed | `erlang_wasm` |

Never call `wasm2nif:compile/3` on untrusted `.wasm` bytes at runtime. See the
[Security model](security.md) for details.

## What you need

- Erlang/OTP 27 or newer (CI tests OTP 29)
- `rebar3`
- A C11 compiler (`cc`, `clang`, or `gcc`) on your build machine
- A WebAssembly 2.0 (`.wasm`) or WebAssembly text (`.wat`) module

At runtime, the target machine only needs Erlang/OTP and the compiled `.beam`
and `.so` files.

## 1. Compile and call your first module

Start with a small module in WebAssembly text format (`.wat`). It exports an
`add` function and a `sum_bytes` function that sums bytes stored in linear
memory.

```erlang
Wat = <<
    "(module\n"
    "  (memory (export \"memory\") 1)\n"
    "  (func (export \"add\") (param i32 i32) (result i32)\n"
    "    (i32.add (local.get 0) (local.get 1)))\n"
    "  (func (export \"sum_bytes\") (param $ptr i32) (param $len i32) (result i32)\n"
    "    (local $i i32)\n"
    "    (local $acc i32)\n"
    "    (block $done\n"
    "      (loop $loop\n"
    "        (br_if $done (i32.ge_u (local.get $i) (local.get $len)))\n"
    "        (local.set $acc\n"
    "          (i32.add (local.get $acc)\n"
    "                   (i32.load8_u (i32.add (local.get $ptr) (local.get $i)))))\n"
    "        (local.set $i (i32.add (local.get $i) (i32.const 1)))\n"
    "        (br $loop)))\n"
    "    (local.get $acc))\n"
    ")\n"
>>.
```

Compile it to a module named `demo_nif` and load it into the current Erlang VM:

```erlang
{ok, _Info} = wasm2nif:compile({wat, Wat}, demo_nif, #{
    out_dir => "_build/demo",
    load    => true
}).
```

To compile a `.wasm` file on disk instead of inline `.wat`, call
`wasm2nif:compile_file("priv/demo.wasm", demo_nif, Opts)`.

Now create an instance, call exported functions, and pass data through linear
memory:

```erlang
%% Create an instance with explicit safety limits.
{ok, Inst} = demo_nif:new(#{
    max_memory_pages => 16,      %% 16 * 64 KiB = 1 MiB
    max_call_depth   => 256
}),

%% Every safe export gets direct Erlang wrapper functions.
{ok, [42]} = demo_nif:add(Inst, 20, 22),

%% Pass per-call budgets with the extra Opts argument, or use call/4.
{ok, [42]} = demo_nif:add(Inst, 20, 22, #{fuel => 10_000, timeout => 100}),
{ok, [42]} = demo_nif:call(Inst, <<"add">>, [20, 22], #{fuel => 10_000}),

%% Write bytes into linear memory, call sum_bytes, and read memory back.
ok = demo_nif:write_memory(Inst, 0, <<10, 20, 30, 40>>),
{ok, [100]} = demo_nif:sum_bytes(Inst, 0, 4),
{ok, <<10, 20, 30, 40>>} = demo_nif:read_memory(Inst, 0, 4),

%% Free linear memory and tables immediately when done.
ok = demo_nif:destroy(Inst).
```

Key points to remember:

- Exported functions always return `{ok, Results}` where `Results` is a list
  (matching WebAssembly multi-value returns). A `void` function returns
  `{ok, []}`.
- One instance runs one call at a time. Calling the same instance from two
  processes at once returns `{error, #{class := trap, kind := busy}}`. Create
  one instance per worker process when you want concurrency.
- Calling `destroy/1` frees C memory right away instead of waiting for garbage
  collection.

## 2. Build automatically with `rebar3`

In a real Erlang application, you usually keep your `.wasm` file in `priv/` and
let the `wasm2nif` rebar3 plugin build the `.erl` wrapper and `.so` NIF during
`rebar3 compile`.

Add `wasm2nif` to your `rebar.config`:

```erlang
{plugins, [
    {wasm2nif, "~> 0.3.1"}
]}.

{wasm2nif, [
    #{wasm    => "priv/my_codec.wasm",
      module  => my_codec_nif,
      out_dir => "src",
      c_dir   => "_build/wasm2nif/my_codec",
      so_dir  => "priv",
      shards  => auto}
]}.

{provider_hooks, [
    {pre, [{compile, {wasm2nif, compile}}]}
]}.
```

Run `rebar3 compile`. Before Erlang compiles `src/`, the plugin:

1. Hashes the `.wasm` bytes, compile options, runtime headers, host headers,
   ERTS version, and CPU/OS target into a `.w2n.stamp` file.
2. Skips rebuilding if the stamp and outputs already match.
3. Otherwise emits `src/my_codec_nif.erl`, generates C11 files under
   `_build/wasm2nif/my_codec`, compiles them in parallel, and links
   `priv/my_codec_nif.so`.

Because `wasm2nif` is only in `{plugins, ...}` (not in `{deps, ...}`), your
compiled release has zero runtime dependency on `wasm2nif` or `erlang_wasm`.
When `my_codec_nif` loads, its `-on_load` hook automatically finds
`priv/my_codec_nif.so` via `code:priv_dir/1`.

Tip: for large `.wasm` modules (hundreds of kilobytes or more), `shards => auto`
(or an explicit count like `shards => 8`) splits the generated C across multiple
files and compiles them in parallel across your CPU cores.

## 3. Run a WASI Preview 1 guest

If your `.wasm` module imports functions from `wasi_snapshot_preview1` (for
example, a Rust `wasm32-wasip1` binary or C program compiled with `wasi-sdk`),
`wasm2nif` enables its built-in WASI shim automatically (`wasi => auto`).

By default, a WASI guest cannot see any host files. Pass `dirs` in `new/1` to
grant access to specific directories, and pass `args`, `env`, and `stdin` as
needed:

```erlang
{ok, Inst} = cli_guest_nif:new(#{
    max_memory_pages => 256,
    args             => [<<"tool">>, <<"/work/input.txt">>],
    env              => #{<<"MODE">> => <<"strict">>},
    stdin            => <<"hello from erlang\n">>,
    stdout           => capture,
    stderr           => capture,
    dirs             => [
        {<<"/work">>, "/path/to/sandbox", read}
    ]
}),

Res = cli_guest_nif:call(Inst, <<"_start">>, [], #{
    fuel    => 50_000_000,
    timeout => 1000
}),
{ok, #{stdout := Out, stderr := Err}} = cli_guest_nif:read_output(Inst),
ok = cli_guest_nif:destroy(Inst).
```

How WASI exits and directories behave:

- `proc_exit(0)` returns `{ok, []}`.
- Non-zero `proc_exit(Code)` returns `{error, {exit, Code}}`.
- Directory entries take `{GuestPath, HostPath}` (read-only) or
  `{GuestPath, HostPath, read | read_write}`.
- Paths inside `dirs` are confined with `openat(..., O_NOFOLLOW | O_CLOEXEC)`
  and root identity checks on `..`. Symlinks and `..` cannot escape the granted
  directory.
- Pass `stdout => discard` and `stderr => discard` if you do not need captured
  output.

## 4. Fast cold start with snapshots

Some guests (such as embedded interpreters or modules with large static setup)
spend noticeable time initializing before handling their first request. You can
initialize once, take a sparse 4 KiB snapshot, and restore from it in
microseconds:

```erlang
%% Initialize once and capture state.
{ok, Seed} = guest_nif:new(#{max_memory_pages => 256}),
{ok, []} = guest_nif:call(Seed, <<"init_tables">>, []),
{ok, Snap} = guest_nif:snapshot(Seed),
ok = guest_nif:destroy(Seed),

%% Option A: create a fresh instance from the snapshot.
{ok, Worker} = guest_nif:restore(Snap, #{max_memory_pages => 256}),
{ok, [Res1]} = guest_nif:call(Worker, <<"handle">>, [1]),

%% Option B: reset an existing instance back to the snapshot in place.
ok = guest_nif:restore(Worker, Snap),
{ok, [Res2]} = guest_nif:call(Worker, <<"handle">>, [2]),
ok = guest_nif:destroy(Worker).
```

Notes on snapshots:

- Zero 4 KiB memory chunks are skipped, so snapshots stay compact.
- Every snapshot carries the module's SHA-256 hash. Restoring a snapshot into a
  different module returns
  `{error, #{class := invalid, kind := snapshot_module_mismatch}}`.
- Only restore snapshots produced by your own trusted code.

## 5. Handle errors, budgets, and cancellation

Guest bugs never raise Erlang exceptions. Traps, out-of-bounds memory access,
fuel exhaustion, timeouts, and stack overflow all return a structured error map:

```erlang
case demo_nif:call(Inst, <<"compute">>, [N], #{fuel => 1_000_000, timeout => 50}) of
    {ok, Results} ->
        {ok, Results};
    {error, #{class := exhaustion, kind := out_of_fuel}} ->
        {error, budget_exceeded};
    {error, #{class := exhaustion, kind := timeout}} ->
        {error, timed_out};
    {error, #{class := trap, kind := Kind, msg := Msg}} ->
        {error, {guest_trapped, Kind, Msg}}
end.
```

Every guest call runs on a dirty CPU scheduler (`ERL_NIF_DIRTY_JOB_CPU_BOUND`)
and monitors its caller process. Normal BEAM schedulers stay responsive even if
a guest enters an infinite loop. If you kill the calling Erlang process with
`exit(Pid, kill)`, the C runtime detects the exit at the next loop back-edge or
function prologue and aborts the call in microseconds.

## Read next

- Concrete examples:
  - [Bundle a C or Rust library](examples/c-or-rust-library.md)
  - [Run SQLite in a compiled NIF](examples/sqlite.md)
  - [Run JavaScript and Python](examples/javascript-and-python.md)
- [Writing a pluggable C host](host-bridges.md): connect non-WASI imports,
  share native resources across instances, and use `host_on_load`,
  `host_unload`, and `host_ctl/1`.
- [Reference](reference.md): complete tables of compile options, generated
  functions, runtime options, value types, and error maps.
- [Security model](security.md): production limits checklist and threat model.
