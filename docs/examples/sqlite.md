# Example: Run SQLite in a compiled NIF

This example shows how to compile SQLite (built as a WebAssembly module) into a
self-contained C11 BEAM NIF using `wasm2nif` and a capability-scoped POSIX
storage host. Use this pattern when you want an embedded database or storage
engine without installing native SQLite libraries on your target machines.

The repository includes a complete working POSIX host shim in
`bench/hosts/wasm_storage_host.h` and a runnable benchmark harness in
`bench/real_guests_bench.erl`.

## What you need

- A SQLite `.wasm` guest built against the `wasm_storage` ABI (for example
  `wasm_sqlite.wasm` from
  [`wasm_storage`](https://github.com/benoitc/wasm_storage))
- The sample C11 storage host header `bench/hosts/wasm_storage_host.h`
- A C11 compiler (`cc`, `clang`, or `gcc`)

## Step 1: Configure the build

In a `rebar3` project, copy `wasm_sqlite.wasm` to `priv/` and
`wasm_storage_host.h` to `c_src/`, then add this block to `rebar.config`:

```erlang
{plugins, [
    {wasm2nif, "~> 0.2.0"}
]}.

{wasm2nif, [
    #{wasm         => "priv/wasm_sqlite.wasm",
      module       => my_sqlite_nif,
      out_dir      => "src",
      c_dir        => "_build/wasm2nif/sqlite",
      so_dir       => "priv",
      shards       => 8,
      host_headers => ["c_src/wasm_storage_host.h"],
      host_init    => "w2n_ws_init",
      host_imports => #{
          {<<"wasm_storage">>, <<"open">>}   => "w2n_ws_open",
          {<<"wasm_storage">>, <<"close">>}  => "w2n_ws_close",
          {<<"wasm_storage">>, <<"pread">>}  => "w2n_ws_pread",
          {<<"wasm_storage">>, <<"pwrite">>} => "w2n_ws_pwrite",
          {<<"wasm_storage">>, <<"size">>}   => "w2n_ws_size",
          {<<"wasm_storage">>, <<"resize">>} => "w2n_ws_resize",
          {<<"wasm_storage">>, <<"sync">>}   => "w2n_ws_sync",
          {<<"wasm_storage">>, <<"delete">>} => "w2n_ws_delete",
          {<<"wasm_storage">>, <<"exists">>} => "w2n_ws_exists",
          {<<"wsg">>, <<"now">>}             => "w2n_wsg_now",
          {<<"wsg">>, <<"random">>}          => "w2n_wsg_random"
      }}
]}.

{provider_hooks, [
    {pre, [{compile, {wasm2nif, compile}}]}
]}.
```

Or compile directly from Erlang:

```erlang
{ok, _Info} = wasm2nif:compile_file("priv/wasm_sqlite.wasm", my_sqlite_nif, #{
    out_dir      => "_build/sqlite_nif",
    shards       => 8,
    host_headers => ["wasm_storage_host.h"],
    include_dirs => ["bench/hosts"],
    host_init    => "w2n_ws_init",
    host_imports => #{
        {<<"wasm_storage">>, <<"open">>}   => "w2n_ws_open",
        {<<"wasm_storage">>, <<"close">>}  => "w2n_ws_close",
        {<<"wasm_storage">>, <<"pread">>}  => "w2n_ws_pread",
        {<<"wasm_storage">>, <<"pwrite">>} => "w2n_ws_pwrite",
        {<<"wasm_storage">>, <<"size">>}   => "w2n_ws_size",
        {<<"wasm_storage">>, <<"resize">>} => "w2n_ws_resize",
        {<<"wasm_storage">>, <<"sync">>}   => "w2n_ws_sync",
        {<<"wasm_storage">>, <<"delete">>} => "w2n_ws_delete",
        {<<"wasm_storage">>, <<"exists">>} => "w2n_ws_exists",
        {<<"wsg">>, <<"now">>}             => "w2n_wsg_now",
        {<<"wsg">>, <<"random">>}          => "w2n_wsg_random"
    },
    load => true
}).
```

`shards => 8` splits SQLite's ~1,600 functions across 8 `.c` files and compiles
them in parallel across your CPU cores.

## Step 2: How the C host keeps storage confined

Inside `bench/hosts/wasm_storage_host.h`:

1. `w2n_ws_init` reads `#{dir := DbDir}` from `my_sqlite_nif:new/1` and opens
   the directory once with `open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)`.
   If `dir` is missing or cannot be opened, `new/1` returns
   `{error, #{class := host, kind := host_init_failed, ...}}`.
2. Every file open validates the guest filename (rejecting empty names, `/`,
   `.`, `..`, and embedded NUL bytes) and opens files relative to `root_fd`
   with `openat(root_fd, name, flags | O_NOFOLLOW | O_CLOEXEC)`.
3. Every `pread` and `pwrite` checks the guest buffer with `w2n_mem_ptr` before
   calling POSIX `pread`/`pwrite`.
4. `w2n_ws_host_free` closes every open descriptor and unlinks any
   `delete_on_close` temporary files when you call `destroy/1` or when the
   instance is garbage-collected.

## Step 3: Open a database and run SQL from Erlang

The SQLite guest exchanges framed requests through a shared linear-memory
buffer returned by `wsg_buffer/2`, and dispatches operations through
`wsg_call/3`:

```erlang
%% Open a fresh guest confined to DbDir.
{ok, Inst} = my_sqlite_nif:new(#{
    dir              => "/tmp/my_app_db",
    max_memory_pages => 1024,
    max_call_depth   => 4096,
    max_stack_bytes  => 1024 * 1024
}),
{ok, [BufPtr0]} = my_sqlite_nif:wsg_buffer(Inst, 65536),
BufPtr = BufPtr0 band 16#FFFFFFFF,

%% Helper to send one request frame and read back the response frame.
Call = fun(Op, Payload) ->
    Len = byte_size(Payload),
    case Len of
        0 -> ok;
        _ -> ok = my_sqlite_nif:write_memory(Inst, BufPtr, Payload)
    end,
    {ok, [Packed]} = my_sqlite_nif:wsg_call(Inst, Op, Len),
    RespPtr = (Packed bsr 32) band 16#FFFFFFFF,
    RespLen = Packed band 16#FFFFFFFF,
    {ok, Resp} = my_sqlite_nif:read_memory(Inst, RespPtr, RespLen),
    case Resp of
        <<0, Body/binary>> -> {ok, Body};
        <<2, Code:16/little, _Flags, Msg/binary>> -> {error, {sqlite, Code, Msg}}
    end
end,

B32 = fun(Bin) -> <<(byte_size(Bin)):32/little, Bin/binary>> end,

%% 1. Open "app.sqlite" inside /tmp/my_app_db (OP_OPEN = 1).
{ok, <<>>} = Call(1, iolist_to_binary([B32(<<"app.sqlite">>), <<0:32/little>>])),

%% 2. Create a table and insert two rows (OP_EXEC = 3).
{ok, _} = Call(3, B32(<<
    "CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY, name TEXT);"
    "INSERT OR REPLACE INTO users VALUES (1, 'alice'), (2, 'bob');"
>>)),

%% 3. Query rows (OP_QUERY = 9, 0 bound params, 0 max rows = all).
{ok, Body} = Call(9, iolist_to_binary([
    B32(<<"SELECT id, name FROM users ORDER BY id">>),
    <<0:32/little, 0:32/little>>
])),

%% 4. Close the database (OP_CLOSE = 2) and free the NIF instance.
{ok, _} = Call(2, <<>>),
ok = my_sqlite_nif:destroy(Inst).
```

For the full row decoder (`dec_names/1`, `dec_rows/3`) and prepared-statement
helpers (`OP_PREPARE`, `OP_BIND`, `OP_STEP`, `OP_FINALIZE`), see
`bench/real_guests_bench.erl`.

## Going further: sharing locks or memory across instances

If you run a writer instance and multiple reader instances on the same database
(or want an in-memory database that survives guest restarts), register shared
`ErlNifResourceType` handles in `host_on_load` and manage them through
`host_ctl/1`. See [Writing a pluggable C host](../host-bridges.md) for a
complete working example of that pattern.
