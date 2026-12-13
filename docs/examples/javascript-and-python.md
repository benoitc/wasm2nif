# Example: Run JavaScript and Python

This example shows how to embed QuickJS (JavaScript) and CPython (Python)
WebAssembly guests in Erlang using `wasm2nif`. It covers three common patterns:

1. Running a one-shot JavaScript CLI script over WASI Preview 1 (no custom C
   host needed).
2. Running a QuickJS reactor with sparse 4 KiB snapshots for microsecond
   per-request isolation.
3. Compiling a large CPython reactor (~31 MB `.wasm`) in parallel with shards
   and passing per-request JSON via `host_call/2`.

All three patterns are tested end-to-end in `bench/real_guests_bench.erl`.

## 1. Run JavaScript over WASI (`qjs.wasm`)

A standard WASI build of QuickJS imports only `wasi_snapshot_preview1`, so you
do not need any custom C host code.

Compile `qjs.wasm` once:

```erlang
{ok, _Info} = wasm2nif:compile_file("priv/qjs.wasm", qjs_nif, #{
    out_dir => "_build/qjs",
    shards  => 8,
    wasi    => true,
    load    => true
}).
```

Mount a read-only directory containing your script, run `'_start'`, and read
captured stdout:

```erlang
ScriptDir = "/tmp/my_js_scripts",
ok = filelib:ensure_path(ScriptDir),
ok = file:write_file(
    filename:join(ScriptDir, "hello.js"),
    <<"const nums = [1, 2, 3, 4]; print(nums.reduce((a, b) => a + b, 0));\n">>
),

{ok, Inst} = qjs_nif:new(#{
    max_memory_pages => 512,
    args             => [<<"qjs">>, <<"/s/hello.js">>],
    dirs             => [{<<"/s">>, ScriptDir, read}]
}),
{ok, []} = qjs_nif:'_start'(Inst, #{fuel => 10_000_000, timeout => 500}),
{ok, #{stdout := Out}} = qjs_nif:read_output(Inst),
<<"10">> = string:trim(Out),
ok = qjs_nif:destroy(Inst).
```

## 2. Fast per-request JavaScript with snapshots (`qjs_reactor.wasm`)

Booting a JavaScript engine on every request wastes time parsing startup code.
With a reactor guest and `bench/hosts/worker_host.h`, you initialize the engine
once, take a sparse 4 KiB snapshot, and reset a warm instance in place before
each request.

Compile with `worker_host.h`:

```erlang
WorkerImports = #{
    {<<"worker">>, <<"result">>}       => "w2n_worker_result",
    {<<"worker">>, <<"context_size">>} => "w2n_worker_context_size",
    {<<"worker">>, <<"context">>}      => "w2n_worker_context"
},

{ok, _Info} = wasm2nif:compile_file("priv/qjs_reactor.wasm", qjs_reactor_nif, #{
    out_dir      => "_build/qjs_reactor",
    shards       => 8,
    wasi         => true,
    host_headers => ["worker_host.h"],
    include_dirs => ["bench/hosts"],
    host_init    => "w2n_worker_init",
    host_imports => WorkerImports,
    load         => true
}).
```

Initialize once and capture the snapshot:

```erlang
StageDir = "/tmp/qjs_stage",
ok = filelib:ensure_path(StageDir),
ok = file:write_file(
    filename:join(StageDir, "main.js"),
    <<"export function main(c) { return {answer: c.value + 1}; }\n">>
),
ok = file:write_file(
    filename:join(StageDir, "context.json"),
    <<"{\"value\":41}">>
),

{ok, Seed} = qjs_reactor_nif:new(#{dirs => [{<<"/">>, StageDir, read}]}),
{ok, []}  = qjs_reactor_nif:'_initialize'(Seed),
{ok, [0]} = qjs_reactor_nif:init(Seed),
{ok, [1]} = qjs_reactor_nif:ready(Seed),
{ok, Snap} = qjs_reactor_nif:snapshot(Seed),
ok = qjs_reactor_nif:destroy(Seed).
```

Reuse one warm instance across requests by resetting it to `Snap` in place:

```erlang
{ok, Worker} = qjs_reactor_nif:restore(Snap, #{
    dirs => [{<<"/">>, StageDir, read}]
}),

%% Per request: reset memory and globals, clear previous result, run, read.
ok = qjs_reactor_nif:restore(Worker, Snap),
ok = qjs_reactor_nif:host_call(Worker, clear_result),
{ok, [0]} = qjs_reactor_nif:handle(Worker, #{timeout => 100}),
{ok, <<"{\"ok\":{\"answer\":42}}">>} =
    qjs_reactor_nif:host_call(Worker, get_result),

ok = qjs_reactor_nif:destroy(Worker).
```

## 3. Compile and run CPython (`py_reactor.wasm`)

Large modules like CPython (around 31 MB of `.wasm`) benefit from parallel
sharded compilation and a larger C stack budget.

```erlang
{ok, _Info} = wasm2nif:compile_file("priv/py_reactor.wasm", py_reactor_nif, #{
    out_dir      => "_build/cpython",
    shards       => 16,
    jobs         => erlang:system_info(schedulers_online),
    wasi         => true,
    host_headers => ["worker_host.h"],
    include_dirs => ["bench/hosts"],
    host_init    => "w2n_worker_init",
    host_imports => WorkerImports,
    load         => true
}).
```

Mount the Python standard library read-only alongside your app directory, pass
a deeper call and stack budget, initialize once, and snapshot:

```erlang
Dirs = [
    {<<"/lib">>, "/path/to/py_reactor_lib", read},
    {<<"/">>,    "/path/to/py_stage",       read}
],
InstOpts = #{
    dirs            => Dirs,
    max_call_depth  => 4096,
    max_stack_bytes => 1024 * 1024
},

{ok, Seed} = py_reactor_nif:new(InstOpts),
{ok, []}  = py_reactor_nif:'_initialize'(Seed),
{ok, [0]} = py_reactor_nif:init(Seed),
{ok, [1]} = py_reactor_nif:ready(Seed),
{ok, [0]} = py_reactor_nif:handle(Seed),
{ok, Snap} = py_reactor_nif:snapshot(Seed),
ok = py_reactor_nif:destroy(Seed),

%% Restore and pass a per-request JSON context via host_call/2.
{ok, Py} = py_reactor_nif:restore(Snap, InstOpts),
ok = py_reactor_nif:host_call(Py, {set_context, <<"{\"value\":41}">>}),
ok = py_reactor_nif:host_call(Py, clear_result),
{ok, [0]} = py_reactor_nif:call(Py, <<"call">>, [], #{timeout => 250}),
{ok, <<"{\"ok\": {\"answer\": 42}}">>} =
    py_reactor_nif:host_call(Py, get_result),
ok = py_reactor_nif:destroy(Py).
```

See [BENCHMARKS.md](../../BENCHMARKS.md) for measured build times, snapshot
sizes, and per-request latencies across macOS ARM64 and Linux x86-64.
