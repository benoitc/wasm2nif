%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0

-module(wasm2nif_wasi_rebar_SUITE).
-moduledoc """
Tests for `wasm2nif_wasi.h` (WASI Preview 1 functional + security confinement),
snapshot/restore with WASI + error cases, and `wasm2nif_rebar` SHA-256 build cache.
""".

-compile([export_all, nowarn_export_all]).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

all() ->
    [wasi_args_env_stdio_clocks_random,
     wasi_fs_crud_and_readdir,
     wasi_security_confinement,
     wasi_invalid_out_ptr_no_fd_leak,
     snapshot_restore_wasi_and_errors,
     rebar_plugin_sha256_cache].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm),
    OutDir = filename:join(?config(priv_dir, Config), "wasi_rebar_nifs"),
    ok = filelib:ensure_path(OutDir),
    [{out_dir, OutDir} | Config].

end_per_suite(_Config) -> ok.

%%% ---------------------------------------------- 1. WASI core capabilities ---

wasi_args_env_stdio_clocks_random(Config) ->
    OutDir = ?config(out_dir, Config),
    Wat = <<
        "(module\n"
        "  (import \"wasi_snapshot_preview1\" \"args_sizes_get\" (func $args_sizes (param i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"args_get\" (func $args_get (param i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"environ_sizes_get\" (func $env_sizes (param i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"environ_get\" (func $env_get (param i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_read\" (func $fd_read (param i32 i32 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_write\" (func $fd_write (param i32 i32 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"clock_res_get\" (func $clock_res (param i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"clock_time_get\" (func $clock_time (param i32 i64 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"random_get\" (func $random_get (param i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"proc_exit\" (func $proc_exit (param i32)))\n"
        "  (memory (export \"memory\") 1)\n"
        "  (func (export \"get_argc\") (result i32)\n"
        "    (drop (call $args_sizes (i32.const 0) (i32.const 4)))\n"
        "    (i32.load (i32.const 0)))\n"
        "  (func (export \"load_args\") (param $argv i32) (param $buf i32) (result i32)\n"
        "    (call $args_get (local.get $argv) (local.get $buf)))\n"
        "  (func (export \"get_envc\") (result i32)\n"
        "    (drop (call $env_sizes (i32.const 0) (i32.const 4)))\n"
        "    (i32.load (i32.const 0)))\n"
        "  (func (export \"load_env\") (param $envp i32) (param $buf i32) (result i32)\n"
        "    (call $env_get (local.get $envp) (local.get $buf)))\n"
        "  (func (export \"echo_stdin_to_stdout\") (result i32)\n"
        "    ;; iov at 100: {buf=256, len=64}\n"
        "    (i32.store (i32.const 100) (i32.const 256))\n"
        "    (i32.store (i32.const 104) (i32.const 64))\n"
        "    (drop (call $fd_read (i32.const 0) (i32.const 100) (i32.const 1) (i32.const 108)))\n"
        "    ;; write nread bytes to fd 1 (stdout)\n"
        "    (i32.store (i32.const 104) (i32.load (i32.const 108)))\n"
        "    (drop (call $fd_write (i32.const 1) (i32.const 100) (i32.const 1) (i32.const 112)))\n"
        "    (i32.load (i32.const 112)))\n"
        "  (func (export \"write_stderr\") (param $ptr i32) (param $len i32) (result i32)\n"
        "    (i32.store (i32.const 100) (local.get $ptr))\n"
        "    (i32.store (i32.const 104) (local.get $len))\n"
        "    (drop (call $fd_write (i32.const 2) (i32.const 100) (i32.const 1) (i32.const 112)))\n"
        "    (i32.load (i32.const 112)))\n"
        "  (func (export \"read_clock\") (param $id i32) (result i64)\n"
        "    (if (call $clock_res (local.get $id) (i32.const 200)) (then (return (i64.const -1))))\n"
        "    (if (call $clock_time (local.get $id) (i64.const 1000) (i32.const 208)) (then (return (i64.const -2))))\n"
        "    (i64.load (i32.const 208)))\n"
        "  (func (export \"fill_random\") (param $ptr i32) (param $len i32) (result i32)\n"
        "    (call $random_get (local.get $ptr) (local.get $len)))\n"
        "  (func (export \"do_exit\") (param $code i32)\n"
        "    (call $proc_exit (local.get $code)))\n"
        ")\n"
    >>,
    Mod = w2n_test_wasi_core,
    {ok, _} = wasm2nif:compile({wat, Wat}, Mod, #{out_dir => OutDir, load => true}),
    {ok, I} = Mod:new(#{
        args => [<<"prog">>, <<"hello">>],
        env => #{<<"FOO">> => <<"bar">>},
        stdin => <<"ping-stdin">>
    }),
    ?assertEqual({ok, [2]}, Mod:get_argc(I)),
    ?assertEqual({ok, [0]}, Mod:load_args(I, 512, 600)),
    {ok, ArgBuf} = Mod:read_memory(I, 600, 11),
    ?assertEqual(<<"prog\0hello\0">>, ArgBuf),

    ?assertEqual({ok, [1]}, Mod:get_envc(I)),
    ?assertEqual({ok, [0]}, Mod:load_env(I, 700, 800)),
    {ok, EnvBuf} = Mod:read_memory(I, 800, 8),
    ?assertEqual(<<"FOO=bar\0">>, EnvBuf),

    ?assertEqual({ok, [10]}, Mod:echo_stdin_to_stdout(I)),
    ok = Mod:write_memory(I, 900, <<"err-msg">>),
    ?assertEqual({ok, [7]}, Mod:write_stderr(I, 900, 7)),
    ?assertEqual({ok, #{stdout => <<"ping-stdin">>, stderr => <<"err-msg">>}},
                 Mod:read_output(I)),

    {ok, [RtNs]} = Mod:read_clock(I, 0),
    {ok, [MonoNs]} = Mod:read_clock(I, 1),
    ?assert(RtNs > 1_000_000_000_000_000_000),
    ?assert(MonoNs > 0),

    ?assertEqual({ok, [0]}, Mod:fill_random(I, 1024, 32)),
    {ok, Rand1} = Mod:read_memory(I, 1024, 32),
    ?assertNotEqual(<<0:256>>, Rand1),

    ?assertEqual({ok, []}, Mod:do_exit(I, 0)),
    ?assertEqual({error, {exit, 42}}, Mod:do_exit(I, 42)),
    ok = Mod:destroy(I).

%%% ---------------------------------------------- 2. WASI filesystem CRUD ---

wasi_fs_crud_and_readdir(Config) ->
    OutDir = ?config(out_dir, Config),
    WorkDir = filename:join(?config(priv_dir, Config), "wasi_work"),
    ok = filelib:ensure_path(WorkDir),
    Mod = compile_fs_helper(w2n_test_wasi_fs, OutDir),
    {ok, I} = Mod:new(#{dirs => [{<<"/work">>, WorkDir, read_write}]}),

    %% Prestat on fd 3 should report "/work"
    ?assertEqual({ok, [0]}, Mod:prestat_get(I, 3, 0)),
    {ok, <<0:32/little, 5:32/little>>} = Mod:read_memory(I, 0, 8),
    ?assertEqual({ok, [0]}, Mod:prestat_name(I, 3, 64, 5)),
    ?assertEqual({ok, <<"/work">>}, Mod:read_memory(I, 64, 5)),

    %% Create subdirectory "sub"
    ok = Mod:write_memory(I, 100, <<"sub">>),
    ?assertEqual({ok, [0]}, Mod:mkdir(I, 3, 100, 3)),

    %% Open & create "sub/hello.txt" (O_CREAT=1, O_TRUNC=8 -> 9; rights READ|WRITE = 66)
    ok = Mod:write_memory(I, 128, <<"sub/hello.txt">>),
    ?assertEqual({ok, [0]}, Mod:path_open(I, 3, 0, 128, 13, 9, 66, 0, 0, 200)),
    {ok, <<Fd:32/little>>} = Mod:read_memory(I, 200, 4),
    ?assert(Fd >= 4),

    %% Write "abcdef", seek to 2, read 4 -> "cdef"
    ok = Mod:write_memory(I, 300, <<"abcdef">>),
    ?assertEqual({ok, [0]}, Mod:write1(I, Fd, 300, 6, 204)),
    ?assertEqual({ok, <<6:32/little>>}, Mod:read_memory(I, 204, 4)),
    ?assertEqual({ok, [0]}, Mod:seek(I, Fd, 2, 0, 208)),
    ?assertEqual({ok, [0]}, Mod:read1(I, Fd, 400, 4, 216)),
    ?assertEqual({ok, <<"cdef">>}, Mod:read_memory(I, 400, 4)),

    %% pread at offset 1 len 3 -> "bcd"; pwrite at offset 1 "XY"
    ?assertEqual({ok, [0]}, Mod:pread1(I, Fd, 420, 3, 1, 220)),
    ?assertEqual({ok, <<"bcd">>}, Mod:read_memory(I, 420, 3)),
    ok = Mod:write_memory(I, 430, <<"XY">>),
    ?assertEqual({ok, [0]}, Mod:pwrite1(I, Fd, 430, 2, 1, 224)),
    ?assertEqual({ok, [0]}, Mod:pread1(I, Fd, 440, 6, 0, 228)),
    ?assertEqual({ok, <<"aXYdef">>}, Mod:read_memory(I, 440, 6)),

    %% Close & verify host file contents
    ?assertEqual({ok, [0]}, Mod:close(I, Fd)),
    ?assertEqual({ok, <<"aXYdef">>}, file:read_file(filename:join([WorkDir, "sub", "hello.txt"]))),

    %% Rename "sub/hello.txt" -> "sub/renamed.txt"
    ok = Mod:write_memory(I, 500, <<"sub/renamed.txt">>),
    ?assertEqual({ok, [0]}, Mod:rename(I, 3, 128, 13, 3, 500, 15)),
    ?assertEqual({ok, <<"aXYdef">>}, file:read_file(filename:join([WorkDir, "sub", "renamed.txt"]))),

    %% fd_readdir on fd 3 should include "sub"
    ?assertEqual({ok, [0]}, Mod:readdir(I, 3, 1024, 512, 0, 232)),
    {ok, <<Used:32/little>>} = Mod:read_memory(I, 232, 4),
    ?assert(Used > 0),
    {ok, DirBuf} = Mod:read_memory(I, 1024, Used),
    ?assertNotEqual(nomatch, binary:match(DirBuf, <<"sub">>)),

    %% Unlink & rmdir
    ?assertEqual({ok, [0]}, Mod:unlink(I, 3, 500, 15)),
    ?assertEqual({ok, [0]}, Mod:rmdir(I, 3, 100, 3)),
    ?assertNot(filelib:is_dir(filename:join(WorkDir, "sub"))),
    ok = Mod:destroy(I).

%%% ---------------------------------------------- 3. Security confinement ---

wasi_security_confinement(Config) ->
    OutDir = ?config(out_dir, Config),
    Base = filename:join(?config(priv_dir, Config), "wasi_sec"),
    Sandbox = filename:join(Base, "sandbox"),
    SubDir = filename:join(Sandbox, "sub"),
    ok = filelib:ensure_path(SubDir),
    Secret = filename:join(Base, "secret.txt"),
    ok = file:write_file(Secret, <<"TOP_SECRET">>),
    ok = file:write_file(filename:join(Sandbox, "ok.txt"), <<"public">>),
    LinkOut = filename:join(Sandbox, "escape_link"),
    _ = file:delete(LinkOut),
    ok = file:make_symlink(Secret, LinkOut),

    Mod = compile_fs_helper(w2n_test_wasi_sec, OutDir),
    %% Mount Sandbox read-only at fd 3, read-write at fd 4.
    {ok, I} = Mod:new(#{dirs => [
        {<<"/ro">>, Sandbox, read},
        {<<"/rw">>, Sandbox, read_write}
    ]}),

    %% 1. Control: legitimate read succeeds
    ?assertEqual(0, try_open(Mod, I, 3, <<"ok.txt">>, 0, 2)),

    %% 2. Traversal above preopen root: ../secret.txt -> EPERM (63)
    ?assertEqual(63, try_open(Mod, I, 3, <<"../secret.txt">>, 0, 2)),

    %% 3. Traversal via subdir: sub/../../secret.txt -> EPERM (63)
    ?assertEqual(63, try_open(Mod, I, 3, <<"sub/../../secret.txt">>, 0, 2)),

    %% 4. Absolute path escape: /etc/passwd -> EPERM (63)
    ?assertEqual(63, try_open(Mod, I, 3, <<"/etc/passwd">>, 0, 2)),

    %% 5. Symlink escape inside sandbox -> ELOOP (32)
    ?assertEqual(32, try_open(Mod, I, 3, <<"escape_link">>, 0, 2)),

    %% 6. Embedded NUL byte -> EINVAL (28)
    ?assertEqual(28, try_open(Mod, I, 3, <<"ok.txt\0evil">>, 0, 2)),

    %% 7. Write/create on read-only preopen -> EROFS (69)
    ?assertEqual(69, try_open(Mod, I, 3, <<"new.txt">>, 1, 66)),
    ok = Mod:write_memory(I, 100, <<"newdir">>),
    ?assertEqual({ok, [69]}, Mod:mkdir(I, 3, 100, 6)),
    ok = Mod:write_memory(I, 100, <<"ok.txt">>),
    ?assertEqual({ok, [69]}, Mod:unlink(I, 3, 100, 6)),

    %% 8. Read-only directory still supports stat & readdir (rights bitmask check!)
    ok = Mod:write_memory(I, 100, <<"ok.txt">>),
    ?assertEqual({ok, [0]}, Mod:path_stat(I, 3, 0, 100, 6, 512)),
    ?assertEqual({ok, [0]}, Mod:readdir(I, 3, 1024, 512, 0, 232)),

    %% 9. Invalid preopen directory reports wasi_init_failed (not memory_limit)
    ?assertMatch(
        {error, #{class := host, kind := wasi_init_failed}},
        Mod:new(#{dirs => [{<<"/bad">>, filename:join(Sandbox, "missing_dir")}]})),

    ok = Mod:destroy(I).

%%% ------------------------------ 3b. WASI invalid out-ptr FD leak guard ---

wasi_invalid_out_ptr_no_fd_leak(Config) ->
    OutDir = ?config(out_dir, Config),
    WorkDir = filename:join(?config(priv_dir, Config), "wasi_fd_leak"),
    ok = filelib:ensure_path(WorkDir),
    OkFile = filename:join(WorkDir, "ok.txt"),
    ok = file:write_file(OkFile, <<"hello">>),

    Mod = compile_fs_helper(w2n_test_wasi_fd_leak, OutDir),
    {ok, I} = Mod:new(#{dirs => [{<<"/rw">>, WorkDir, read_write}]}),

    %% Repeatedly call path_open with invalid out_fd_p (memory is 1 page = 65536).
    %% More than W2N_WASI_MAX_FDS (256) attempts must all trap without leaking
    %% host descriptors or exhausting the instance FD table.
    ok = Mod:write_memory(I, 100, <<"ok.txt">>),
    lists:foreach(
        fun(N) ->
                BadOutPtr = case N rem 2 of
                                0 -> 65536;
                                1 -> 65534
                            end,
                ?assertMatch(
                    {error, #{class := trap, kind := out_of_bounds_memory_access}},
                    Mod:path_open(I, 3, 0, 100, 6, 0, 2, 0, 0, BadOutPtr))
        end, lists:seq(1, 300)),

    %% Instance FD table must not be exhausted, and first free slot (fd 4)
    %% should still be available.
    ?assertEqual({ok, [0]}, Mod:path_open(I, 3, 0, 100, 6, 0, 2, 0, 0, 200)),
    {ok, <<Fd:32/little>>} = Mod:read_memory(I, 200, 4),
    ?assertEqual(4, Fd),
    ?assertEqual({ok, [0]}, Mod:close(I, Fd)),

    %% Invalid out_fd_p with O_CREAT must trap BEFORE creating the file on disk.
    NoCreatePath = <<"should_not_exist.txt">>,
    ok = Mod:write_memory(I, 100, NoCreatePath),
    ?assertMatch(
        {error, #{class := trap, kind := out_of_bounds_memory_access}},
        Mod:path_open(I, 3, 0, 100, byte_size(NoCreatePath), 1, 66, 0, 0, 65536)),
    ?assertEqual(false, filelib:is_file(filename:join(WorkDir, "should_not_exist.txt"))),

    %% fd_write / fd_seek / fd_readdir with invalid result pointers must trap
    %% before mutating host file content or file offset.
    ok = Mod:write_memory(I, 100, <<"ok.txt">>),
    ?assertEqual({ok, [0]}, Mod:path_open(I, 3, 0, 100, 6, 0, 66, 0, 0, 200)),
    {ok, <<RwFd:32/little>>} = Mod:read_memory(I, 200, 4),
    ok = Mod:write_memory(I, 300, <<"LEAK">>),
    ?assertMatch(
        {error, #{class := trap, kind := out_of_bounds_memory_access}},
        Mod:write1(I, RwFd, 300, 4, 65536)),
    ?assertEqual({ok, <<"hello">>}, file:read_file(OkFile)),

    ?assertMatch(
        {error, #{class := trap, kind := out_of_bounds_memory_access}},
        Mod:seek(I, RwFd, 3, 0, 65536)),
    ?assertEqual({ok, [0]}, Mod:seek(I, RwFd, 0, 1, 216)),
    ?assertEqual({ok, <<0:64/little>>}, Mod:read_memory(I, 216, 8)),

    ?assertMatch(
        {error, #{class := trap, kind := out_of_bounds_memory_access}},
        Mod:readdir(I, 3, 1024, 512, 0, 65536)),

    ?assertEqual({ok, [0]}, Mod:close(I, RwFd)),
    ok = Mod:destroy(I).

try_open(Mod, I, DirFd, Path, OFlags, Rights) ->
    ok = Mod:write_memory(I, 100, Path),
    {ok, [Rc]} = Mod:path_open(I, DirFd, 0, 100, byte_size(Path), OFlags, Rights, 0, 0, 200),
    case Rc of
        0 ->
            {ok, <<Fd:32/little>>} = Mod:read_memory(I, 200, 4),
            {ok, [0]} = Mod:close(I, Fd),
            0;
        _ -> Rc
    end.

%%% ---------------------------------------------- 4. Snapshot/restore + WASI ---

snapshot_restore_wasi_and_errors(Config) ->
    OutDir = ?config(out_dir, Config),
    Wat1 = <<
        "(module\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_write\" (func $fd_write (param i32 i32 i32 i32) (result i32)))\n"
        "  (memory (export \"memory\") 2)\n"
        "  (global $cnt (mut i32) (i32.const 10))\n"
        "  (func (export \"bump\") (param $x i32) (result i32)\n"
        "    (global.set $cnt (i32.add (global.get $cnt) (local.get $x)))\n"
        "    (i32.store (i32.const 65536) (global.get $cnt))\n"
        "    (i32.store (i32.const 0) (i32.const 16))\n"
        "    (i32.store (i32.const 4) (i32.const 2))\n"
        "    (i32.store8 (i32.const 16) (i32.const 79))\n"
        "    (i32.store8 (i32.const 17) (i32.const 75))\n"
        "    (drop (call $fd_write (i32.const 1) (i32.const 0) (i32.const 1) (i32.const 8)))\n"
        "    (global.get $cnt))\n"
        ")\n"
    >>,
    Wat2 = <<"(module (memory (export \"memory\") 1) (func (export \"id\") (param i32) (result i32) (local.get 0)))">>,
    M1 = w2n_test_snap_wasi_1,
    M2 = w2n_test_snap_wasi_2,
    {ok, _} = wasm2nif:compile({wat, Wat1}, M1, #{out_dir => OutDir, load => true}),
    {ok, _} = wasm2nif:compile({wat, Wat2}, M2, #{out_dir => OutDir, load => true}),

    {ok, I0} = M1:new(),
    ?assertEqual({ok, [15]}, M1:bump(I0, 5)),
    {ok, Snap} = M1:snapshot(I0),
    ok = M1:destroy(I0),

    %% Restore into two fresh instances; each has clean stdout & isolated state.
    {ok, A} = M1:restore(Snap, #{}),
    {ok, B} = M1:restore(Snap, #{}),
    ?assertEqual({ok, #{stdout => <<>>, stderr => <<>>}}, M1:read_output(A)),
    ?assertEqual({ok, [25]}, M1:bump(A, 10)),
    ?assertEqual({ok, [16]}, M1:bump(B, 1)),
    ?assertEqual({ok, #{stdout => <<"OK">>, stderr => <<>>}}, M1:read_output(A)),
    ?assertEqual({ok, #{stdout => <<"OK">>, stderr => <<>>}}, M1:read_output(B)),

    %% Wrong-module snapshot rejected.
    ?assertMatch({error, #{class := invalid, kind := snapshot_module_mismatch}},
                 M2:restore(Snap, #{})),

    %% Memory limit smaller than snapshot rejected.
    ?assertMatch({error, #{class := exhaustion, kind := memory_limit}},
                 M1:restore(Snap, #{max_memory_pages => 1})),

    ok = M1:destroy(A),
    ok = M1:destroy(B).

%%% ---------------------------------------------- 5. rebar3 SHA-256 cache ---

rebar_plugin_sha256_cache(Config) ->
    Root = filename:join(?config(priv_dir, Config), "rebar_cache_test"),
    ok = filelib:ensure_path(Root),
    WasmPath = filename:join(Root, "calc.wasm"),
    {ok, Bytes1} = wasm:encode({wat, <<
        "(module (func (export \"f\") (param i32) (result i32) (i32.add (local.get 0) (i32.const 1))))"
    >>}),
    ok = file:write_file(WasmPath, Bytes1),

    Entry = #{
        wasm => "calc.wasm",
        module => w2n_rebar_cached_mod,
        out_dir => "src",
        c_dir => "c_src",
        so_dir => "priv"
    },
    %% 1. Cold build compiles
    {ok, [R1]} = wasm2nif_rebar:build_all(Root, [Entry]),
    ?assertMatch(#{status := built, module := w2n_rebar_cached_mod}, R1),
    SoPath = filename:join([Root, "priv", "w2n_rebar_cached_mod.so"]),
    ErlPath = filename:join([Root, "src", "w2n_rebar_cached_mod.erl"]),
    ?assert(filelib:is_regular(SoPath)),
    ?assert(filelib:is_regular(ErlPath)),

    %% 2. Warm build hits SHA-256 cache (fast, no cc!)
    {CacheUs, {ok, [R2]}} = timer:tc(fun() ->
        wasm2nif_rebar:build_all(Root, [Entry])
    end),
    ?assertMatch(#{status := cached, module := w2n_rebar_cached_mod}, R2),
    ?assert(CacheUs < 100_000),

    %% 3. Deleting .so invalidates cache
    ok = file:delete(SoPath),
    {ok, [R3]} = wasm2nif_rebar:build_all(Root, [Entry]),
    ?assertMatch(#{status := built}, R3),
    ?assert(filelib:is_regular(SoPath)),

    %% 4. Changing .wasm bytes invalidates cache and changes SHA-256
    {ok, Bytes2} = wasm:encode({wat, <<
        "(module (func (export \"f\") (param i32) (result i32) (i32.add (local.get 0) (i32.const 99))))"
    >>}),
    ok = file:write_file(WasmPath, Bytes2),
    {ok, [R4]} = wasm2nif_rebar:build_all(Root, [Entry]),
    ?assertMatch(#{status := built}, R4),
    ?assertNotEqual(maps:get(cache_key, R1), maps:get(cache_key, R4)),

    %% 5. Verify generated .erl + .so load & execute with zero erlang_wasm dep
    EbinDir = filename:join(Root, "ebin"),
    ok = filelib:ensure_path(EbinDir),
    {ok, w2n_rebar_cached_mod} = compile:file(ErlPath, [{outdir, EbinDir}, return_errors]),
    true = code:add_patha(EbinDir),
    {ok, I} = w2n_rebar_cached_mod:new(),
    ?assertEqual({ok, [100]}, w2n_rebar_cached_mod:f(I, 1)),
    ok = w2n_rebar_cached_mod:destroy(I),

    %% Host lifecycle options must affect cache_key/3.
    KBase = wasm2nif_rebar:cache_key(Bytes1, Root, Entry),
    ?assertNotEqual(KBase, wasm2nif_rebar:cache_key(Bytes1, Root,
                                                    Entry#{host_on_load => "on_load_a"})),
    ?assertNotEqual(KBase, wasm2nif_rebar:cache_key(Bytes1, Root,
                                                    Entry#{host_unload => "on_unload_a"})),
    ?assertNotEqual(KBase, wasm2nif_rebar:cache_key(Bytes1, Root,
                                                    Entry#{host_ctl => "ctl_a"})).

%%% ----------------------------------------------------------- helpers ---

compile_fs_helper(Mod, OutDir) ->
    Wat = <<
        "(module\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_prestat_get\" (func $prestat_get (param i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_prestat_dir_name\" (func $prestat_name (param i32 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"path_open\" (func $path_open (param i32 i32 i32 i32 i32 i64 i64 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"path_create_directory\" (func $mkdir (param i32 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"path_remove_directory\" (func $rmdir (param i32 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"path_unlink_file\" (func $unlink (param i32 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"path_rename\" (func $rename (param i32 i32 i32 i32 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"path_filestat_get\" (func $path_stat (param i32 i32 i32 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_write\" (func $fd_write (param i32 i32 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_read\" (func $fd_read (param i32 i32 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_pread\" (func $fd_pread (param i32 i32 i32 i64 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_pwrite\" (func $fd_pwrite (param i32 i32 i32 i64 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_seek\" (func $fd_seek (param i32 i64 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_readdir\" (func $fd_readdir (param i32 i32 i32 i64 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_close\" (func $fd_close (param i32) (result i32)))\n"
        "  (memory (export \"memory\") 1)\n"
        "  (func (export \"prestat_get\") (param i32 i32) (result i32)\n"
        "    (call $prestat_get (local.get 0) (local.get 1)))\n"
        "  (func (export \"prestat_name\") (param i32 i32 i32) (result i32)\n"
        "    (call $prestat_name (local.get 0) (local.get 1) (local.get 2)))\n"
        "  (func (export \"path_open\") (param i32 i32 i32 i32 i32 i64 i64 i32 i32) (result i32)\n"
        "    (call $path_open (local.get 0) (local.get 1) (local.get 2) (local.get 3) (local.get 4) (local.get 5) (local.get 6) (local.get 7) (local.get 8)))\n"
        "  (func (export \"mkdir\") (param i32 i32 i32) (result i32)\n"
        "    (call $mkdir (local.get 0) (local.get 1) (local.get 2)))\n"
        "  (func (export \"rmdir\") (param i32 i32 i32) (result i32)\n"
        "    (call $rmdir (local.get 0) (local.get 1) (local.get 2)))\n"
        "  (func (export \"unlink\") (param i32 i32 i32) (result i32)\n"
        "    (call $unlink (local.get 0) (local.get 1) (local.get 2)))\n"
        "  (func (export \"rename\") (param i32 i32 i32 i32 i32 i32) (result i32)\n"
        "    (call $rename (local.get 0) (local.get 1) (local.get 2) (local.get 3) (local.get 4) (local.get 5)))\n"
        "  (func (export \"path_stat\") (param i32 i32 i32 i32 i32) (result i32)\n"
        "    (call $path_stat (local.get 0) (local.get 1) (local.get 2) (local.get 3) (local.get 4)))\n"
        "  (func (export \"write1\") (param $fd i32) (param $p i32) (param $l i32) (param $out i32) (result i32)\n"
        "    (i32.store (i32.const 16) (local.get $p))\n"
        "    (i32.store (i32.const 20) (local.get $l))\n"
        "    (call $fd_write (local.get $fd) (i32.const 16) (i32.const 1) (local.get $out)))\n"
        "  (func (export \"read1\") (param $fd i32) (param $p i32) (param $l i32) (param $out i32) (result i32)\n"
        "    (i32.store (i32.const 16) (local.get $p))\n"
        "    (i32.store (i32.const 20) (local.get $l))\n"
        "    (call $fd_read (local.get $fd) (i32.const 16) (i32.const 1) (local.get $out)))\n"
        "  (func (export \"pread1\") (param $fd i32) (param $p i32) (param $l i32) (param $off i64) (param $out i32) (result i32)\n"
        "    (i32.store (i32.const 16) (local.get $p))\n"
        "    (i32.store (i32.const 20) (local.get $l))\n"
        "    (call $fd_pread (local.get $fd) (i32.const 16) (i32.const 1) (local.get $off) (local.get $out)))\n"
        "  (func (export \"pwrite1\") (param $fd i32) (param $p i32) (param $l i32) (param $off i64) (param $out i32) (result i32)\n"
        "    (i32.store (i32.const 16) (local.get $p))\n"
        "    (i32.store (i32.const 20) (local.get $l))\n"
        "    (call $fd_pwrite (local.get $fd) (i32.const 16) (i32.const 1) (local.get $off) (local.get $out)))\n"
        "  (func (export \"seek\") (param i32 i64 i32 i32) (result i32)\n"
        "    (call $fd_seek (local.get 0) (local.get 1) (local.get 2) (local.get 3)))\n"
        "  (func (export \"readdir\") (param i32 i32 i32 i64 i32) (result i32)\n"
        "    (call $fd_readdir (local.get 0) (local.get 1) (local.get 2) (local.get 3) (local.get 4)))\n"
        "  (func (export \"close\") (param i32) (result i32)\n"
        "    (call $fd_close (local.get 0)))\n"
        ")\n"
    >>,
    {ok, _} = wasm2nif:compile({wat, Wat}, Mod, #{out_dir => OutDir, load => true}),
    Mod.
