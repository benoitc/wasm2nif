%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0

-module(real_guests_bench).
-moduledoc """
Compiles, verifies, and benchmarks real bundled WebAssembly guests:
  1. wasm_storage SQLite (`wasm_sqlite.wasm`)
  2. QuickJS CLI (`qjs.wasm`) and reactor (`qjs_reactor.wasm`)
  3. CPython reactor (`py_reactor.wasm`, sharded parallel C build + sparse snapshot)

Runs paired interleaved trials (6 pairs A-B + 6 pairs B-A) with null controls
(A-A and B-B) head-to-head against `erlang_wasm` and `erlang-wasmtime`, asserting
every guest's output on every timed run.

Usage:
  erl -noshell -pa _build/default/lib/wasm2nif/ebin \\
      -pa _build/default/checkouts/wasm/ebin \\
      -pa /path/to/erlang-wasmtime/_build/default/lib/erlang_wasmtime/ebin \\
      -pa bench \\
      -eval 'real_guests_bench:main(["all", "/tmp/w2n_real"])' -s init stop
""".

-export([main/1]).
-export([run_sqlite/2, run_qjs/2, run_qjs_reactor/2, run_cpython/2]).

-define(WS_IMPORTS, #{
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
}).

-define(WORKER_IMPORTS, #{
    {<<"worker">>, <<"result">>}       => "w2n_worker_result",
    {<<"worker">>, <<"context_size">>} => "w2n_worker_context_size",
    {<<"worker">>, <<"context">>}      => "w2n_worker_context"
}).

main([Which, WorkDir | Rest]) ->
    Opts = parse_kv(Rest),
    {ok, _} = application:ensure_all_started(wasm),
    _ = application:ensure_all_started(erlang_wasmtime),
    ok = filelib:ensure_path(WorkDir),
    io:format("================================================================~n"),
    io:format("Host: ~s", [os:cmd("uname -a")]),
    io:format("OTP: ~s  Schedulers: ~b  HasWasmtime: ~p~n",
              [erlang:system_info(otp_release),
               erlang:system_info(schedulers_online),
               has_wasmtime()]),
    io:format("Load at start: ~s", [os:cmd("uptime")]),
    io:format("================================================================~n~n"),
    Targets = case Which of
                  "all"         -> [sqlite, qjs, qjs_reactor, cpython];
                  "sqlite"      -> [sqlite];
                  "qjs"         -> [qjs];
                  "qjs_reactor" -> [qjs_reactor];
                  "cpython"     -> [cpython]
              end,
    lists:foreach(
        fun(sqlite)      -> run_sqlite(WorkDir, Opts);
           (qjs)         -> run_qjs(WorkDir, Opts);
           (qjs_reactor) -> run_qjs_reactor(WorkDir, Opts);
           (cpython)     -> run_cpython(WorkDir, Opts)
        end, Targets),
    io:format("~nLoad at end: ~s", [os:cmd("uptime")]),
    ok.

parse_kv(Args) ->
    lists:foldl(
        fun(S, Acc) ->
                case string:split(S, "=") of
                    [K, V] -> Acc#{list_to_atom(K) => V};
                    _ -> Acc
                end
        end, #{}, Args).

has_wasmtime() ->
    code:which(wasmtime) =/= non_existing.

host_inc_dir(Opts) ->
    maps:get(host_inc, Opts, filename:absname("bench/hosts")).

fixture_path(Key, Default, Opts) ->
    maps:get(Key, Opts, Default).

%%% =========================================================================
%%% 1. SQLite (wasm_sqlite.wasm)
%%% =========================================================================

run_sqlite(WorkDir, Opts) ->
    io:format("--- 1. wasm_storage SQLite (wasm_sqlite.wasm) ---~n"),
    WasmPath = fixture_path(sqlite_wasm,
        "/Users/benoitc/Projects/wasm_storage/apps/wasm_sqlite/priv/wasm_sqlite.wasm", Opts),
    case filelib:is_regular(WasmPath) of
        false ->
            io:format("SKIP: ~s not found~n~n", [WasmPath]);
        true ->
            OutDir = filename:join(WorkDir, "sqlite_nif"),
            ok = filelib:ensure_path(OutDir),
            Shards = list_to_integer(maps:get(sqlite_shards, Opts, "8")),
            {BuildUs, {ok, BuildInfo}} = timer:tc(fun() ->
                wasm2nif:compile_file(WasmPath, w2n_bench_sqlite, #{
                    out_dir => OutDir,
                    shards => Shards,
                    host_headers => ["wasm_storage_host.h"],
                    host_imports => ?WS_IMPORTS,
                    host_init => "w2n_ws_init",
                    include_dirs => [host_inc_dir(Opts)],
                    load => true
                })
            end),
            io:format("Build wasm_sqlite.wasm (shards=~b): ~.2f s~n",
                      [maps:get(shards, BuildInfo), BuildUs / 1_000_000]),

            %% Prepare database on disk and populate N=5000 rows via wasm2nif.
            DbDir = filename:join(WorkDir, "sqlite_db"),
            _ = os:cmd("rm -rf " ++ DbDir),
            ok = filelib:ensure_path(DbDir),
            N = 5000,
            Blob = binary:copy(<<7>>, 100),

            W2nDb = w2n_sql_open(w2n_bench_sqlite, DbDir, <<"bench.sqlite">>),
            ok = w2n_sql_exec(W2nDb, <<"CREATE TABLE t (id INTEGER PRIMARY KEY, k TEXT, v BLOB, n INTEGER); "
                                       "CREATE INDEX t_n ON t(n);">>),
            {InsUs, ok} = timer:tc(fun() ->
                ok = w2n_sql_exec(W2nDb, <<"BEGIN IMMEDIATE">>),
                {StmtId, _} = w2n_sql_prepare(W2nDb, <<"INSERT INTO t VALUES (?, ?, ?, ?)">>),
                lists:foreach(fun(I) ->
                    K = iolist_to_binary(io_lib:format("k~8..0B", [I])),
                    ok = w2n_sql_bind(W2nDb, StmtId, [I, K, {blob, Blob}, I rem 1000]),
                    {true, []} = w2n_sql_step(W2nDb, StmtId, 1, 0)
                end, lists:seq(0, N - 1)),
                ok = w2n_sql_finalize(W2nDb, StmtId),
                ok = w2n_sql_exec(W2nDb, <<"COMMIT">>)
            end),
            [[<<"ok">>]] = w2n_sql_query(W2nDb, <<"PRAGMA integrity_check">>, []),
            [[N, TotalBlobLen]] = w2n_sql_query(W2nDb, <<"SELECT count(*), sum(length(v)) FROM t">>, []),
            TotalBlobLen = N * 100,
            io:format("Verified DB: ~b rows inserted in ~.2f ms (~.1f us/row), integrity_check=ok~n",
                      [N, InsUs / 1000, InsUs / N]),

            %% Measure scan_aggregate & index_range_100 on wasm2nif.
            {ScanUs, [[N, TotalBlobLen]]} = timer:tc(fun() ->
                w2n_sql_query(W2nDb, <<"SELECT count(*), sum(length(v)) FROM t">>, [])
            end),
            RangeKeys = lists:seq(0, 99),
            {RangeUs, ok} = timer:tc(fun() ->
                lists:foreach(fun(I) ->
                    Rows = w2n_sql_query(W2nDb,
                        <<"SELECT id, k, v FROM t WHERE n = ? ORDER BY id LIMIT 100">>, [I]),
                    5 = length(Rows)
                end, RangeKeys)
            end),
            io:format("wasm2nif scan_aggregate (~b rows): ~.2f ms | index_range_100: ~.1f us/op~n",
                      [N, ScanUs / 1000, RangeUs / length(RangeKeys)]),

            %% Point select (both ad-hoc query AND prepared statement).
            Keys = rand_keys(N, 500),
            ExpectedMap = maps:from_list([{I, [iolist_to_binary(io_lib:format("k~8..0B", [I])),
                                               {blob, Blob}]} || I <- Keys]),
            PointSql = <<"SELECT k, v FROM t WHERE id = ?">>,
            {PrepId, _} = w2n_sql_prepare(W2nDb, PointSql),

            W2nAdHoc = fun() ->
                lists:foreach(fun(I) ->
                    [Row] = w2n_sql_query(W2nDb, PointSql, [I]),
                    Row = maps:get(I, ExpectedMap)
                end, Keys)
            end,
            W2nPrep = fun() ->
                lists:foreach(fun(I) ->
                    ok = w2n_sql_bind(W2nDb, PrepId, [I]),
                    {true, [Row]} = w2n_sql_step(W2nDb, PrepId, 2, 2),
                    Row = maps:get(I, ExpectedMap)
                end, Keys)
            end,

            %% Warm up
            W2nAdHoc(),
            W2nPrep(),
            {AdHocUs, AdHocNull} = bench_single(W2nAdHoc, 6),
            {PrepUs, PrepNull} = bench_single(W2nPrep, 6),
            io:format("wasm2nif point_select (ad-hoc, 500 ops):   ~.2f us/op (null=~.3f)~n",
                      [AdHocUs / length(Keys), AdHocNull]),
            io:format("wasm2nif point_select (prepared, 500 ops): ~.2f us/op (null=~.3f)~n",
                      [PrepUs / length(Keys), PrepNull]),

            %% Head-to-head vs erlang_wasm (and erlang-wasmtime if available) on same DB file!
            ok = w2n_sql_finalize(W2nDb, PrepId),
            %% Also prepare read-only copy for ew/wasmtime comparison (no lock contention).
            DbCopyEw = filename:join(WorkDir, "sqlite_db_ew"),
            _ = os:cmd("rm -rf " ++ DbCopyEw ++ " && cp -R " ++ DbDir ++ " " ++ DbCopyEw),
            {ok, WasmBin} = file:read_file(WasmPath),
            EwDb = ew_sql_open(WasmBin, DbCopyEw, <<"bench.sqlite">>),
            EwAdHoc = fun() ->
                lists:foreach(fun(I) ->
                    [Row] = ew_sql_query(EwDb, PointSql, [I]),
                    Row = maps:get(I, ExpectedMap)
                end, lists:sublist(Keys, 50))
            end,
            W2nAdHoc50 = fun() ->
                lists:foreach(fun(I) ->
                    [Row] = w2n_sql_query(W2nDb, PointSql, [I]),
                    Row = maps:get(I, ExpectedMap)
                end, lists:sublist(Keys, 50))
            end,
            EwAdHoc(),
            P_Ew = paired_bench(W2nAdHoc50, EwAdHoc, 6),
            io:format("Paired point_select (50 ops) wasm2nif vs erlang_wasm(interp): "
                      "~.2f us/op vs ~.1f us/op (~.1fx faster, nullA=~.3f nullB=~.3f)~n",
                      [maps:get(med_a, P_Ew) / 50, maps:get(med_b, P_Ew) / 50,
                       maps:get(med_b, P_Ew) / maps:get(med_a, P_Ew),
                       maps:get(null_a, P_Ew), maps:get(null_b, P_Ew)]),
            ew_sql_close(EwDb),

            case has_wasmtime() of
                true ->
                    DbCopyWt = filename:join(WorkDir, "sqlite_db_wt"),
                    _ = os:cmd("rm -rf " ++ DbCopyWt ++ " && cp -R " ++ DbDir ++ " " ++ DbCopyWt),
                    WtDb = wt_sql_open(WasmBin, DbCopyWt, <<"bench.sqlite">>),
                    WtAdHoc = fun() ->
                        lists:foreach(fun(I) ->
                            [Row] = wt_sql_query(WtDb, PointSql, [I]),
                            Row = maps:get(I, ExpectedMap)
                        end, Keys)
                    end,
                    WtAdHoc(),
                    P_Wt = paired_bench(W2nAdHoc, WtAdHoc, 6),
                    io:format("Paired point_select (500 ops) wasm2nif vs wasmtime: "
                              "~.2f us/op vs ~.2f us/op (~.2fx, nullA=~.3f nullB=~.3f)~n",
                              [maps:get(med_a, P_Wt) / length(Keys),
                               maps:get(med_b, P_Wt) / length(Keys),
                               maps:get(med_b, P_Wt) / maps:get(med_a, P_Wt),
                               maps:get(null_a, P_Wt), maps:get(null_b, P_Wt)]),
                    wt_sql_close(WtDb);
                false ->
                    ok
            end,
            w2n_sql_close(W2nDb),
            io:format("~n")
    end.

%%% =========================================================================
%%% 2. QuickJS CLI (qjs.wasm) - realbench 30k JS iterations
%%% =========================================================================

run_qjs(WorkDir, Opts) ->
    io:format("--- 2. QuickJS CLI (qjs.wasm - realbench 30k iterations) ---~n"),
    WasmPath = fixture_path(qjs_wasm,
        "/Users/benoitc/Projects/erlang_wasm/test/fixtures/lang/qjs.wasm", Opts),
    case filelib:is_regular(WasmPath) of
        false ->
            io:format("SKIP: ~s not found~n~n", [WasmPath]);
        true ->
            OutDir = filename:join(WorkDir, "qjs_nif"),
            ok = filelib:ensure_path(OutDir),
            Shards = list_to_integer(maps:get(qjs_shards, Opts, "8")),
            {BuildUs, {ok, BuildInfo}} = timer:tc(fun() ->
                wasm2nif:compile_file(WasmPath, w2n_bench_qjs, #{
                    out_dir => OutDir,
                    shards => Shards,
                    wasi => true,
                    load => true
                })
            end),
            io:format("Build qjs.wasm (shards=~b): ~.2f s~n",
                      [maps:get(shards, BuildInfo), BuildUs / 1_000_000]),

            ScriptDir = filename:join(WorkDir, "qjs_script"),
            ok = filelib:ensure_path(ScriptDir),
            Script = <<"var a=0; for (var i=0;i<30000;i++) { a=(a+i*3)^(a>>>7); } print(a);">>,
            ok = file:write_file(filename:join(ScriptDir, "bench.js"), Script),

            W2nRun = fun() ->
                {ok, I} = w2n_bench_qjs:new(#{
                    args => [<<"qjs">>, <<"/s/bench.js">>],
                    dirs => [{<<"/s">>, ScriptDir, read}]
                }),
                {ok, []} = w2n_bench_qjs:'_start'(I),
                {ok, #{stdout := Out}} = w2n_bench_qjs:read_output(I),
                ok = w2n_bench_qjs:destroy(I),
                string:trim(Out)
            end,
            ExpectedOut = W2nRun(),
            true = byte_size(ExpectedOut) > 0,
            io:format("Verified qjs.wasm stdout: ~s~n", [ExpectedOut]),

            %% Measure wasm2nif alone (new + _start + destroy)
            W2nTimed = fun() -> ExpectedOut = W2nRun() end,
            {W2nUs, W2nNull} = bench_single(W2nTimed, 6),
            io:format("wasm2nif qjs _start (30k iters): ~.2f ms (null=~.3f)~n",
                      [W2nUs / 1000, W2nNull]),

            %% Compare against erlang_wasm (fresh process per run, per realbench.erl)
            {ok, WasmBin} = file:read_file(WasmPath),
            {ok, EwMod} = wasm:compile(WasmBin),
            EwRun = fun() ->
                Self = self(),
                _Pid = spawn_link(fun() ->
                    Self ! {qjs_ew_out, run_qjs_ew(EwMod, ScriptDir, #{})}
                end),
                receive {qjs_ew_out, Out} -> Out = ExpectedOut end,
                ok
            end,
            EwRun(),
            P_Ew = paired_bench(W2nTimed, EwRun, 3),
            io:format("Paired qjs _start wasm2nif vs erlang_wasm(interp): "
                      "~.2f ms vs ~.1f ms (~.1fx faster)~n",
                      [maps:get(med_a, P_Ew) / 1000, maps:get(med_b, P_Ew) / 1000,
                       maps:get(med_b, P_Ew) / maps:get(med_a, P_Ew)]),

            %% Compare against erlang-wasmtime if available (note: qjs.wasm has WasmEdge sock_* imports)
            case has_wasmtime() of
                true ->
                    case try_qjs_wasmtime(WasmBin, ScriptDir, ExpectedOut) of
                        {ok, WtFun} ->
                            P_Wt = paired_bench(W2nTimed, WtFun, 6),
                            io:format("Paired qjs _start wasm2nif vs wasmtime: "
                                      "~.2f ms vs ~.2f ms (~.2fx, nullA=~.3f nullB=~.3f)~n",
                                      [maps:get(med_a, P_Wt) / 1000, maps:get(med_b, P_Wt) / 1000,
                                       maps:get(med_b, P_Wt) / maps:get(med_a, P_Wt),
                                       maps:get(null_a, P_Wt), maps:get(null_b, P_Wt)]);
                        {skip, Why} ->
                            io:format("wasmtime qjs.wasm skipped (~p)~n", [Why])
                    end;
                false -> ok
            end,
            io:format("~n")
    end.

run_qjs_ew(EwMod, ScriptDir, InstOpts) ->
    Self = self(),
    Cfg = #{args => [<<"qjs">>, <<"/s/bench.js">>], env => #{},
            dirs => [{<<"/s">>, ScriptDir, read}],
            clocks => [monotonic, realtime], random => strong,
            stdout => fun(B) -> Self ! {out, B}, ok end,
            stderr => fun(_) -> ok end},
    {ok, I} = wasm:instantiate(EwMod, wasi_preview1:imports(Cfg), InstOpts),
    {ok, _} = wasm:call(I, <<"_start">>, []),
    ok = wasm:destroy(I),
    string:trim(drain_out([])).

drain_out(Acc) ->
    receive {out, B} -> drain_out([B | Acc])
    after 0 -> iolist_to_binary(lists:reverse(Acc))
    end.

try_qjs_wasmtime(WasmBin, ScriptDir, ExpectedOut) ->
    case wasmtime:compile(WasmBin) of
        {error, E} -> {skip, E};
        {ok, Mod} ->
            %% Provide stub imports for WasmEdge sock_* extensions that standard WASI lacks.
            SockStubs = maps:from_list([
                {{<<"wasi_snapshot_preview1">>, N}, fun(_, _) -> {ok, [52]} end}
                || {<<"wasi_snapshot_preview1">>, N, _} <- wasmtime:imports(Mod),
                   binary:match(N, <<"sock_">>) =/= nomatch
            ]),
            Wasi = #{args => [<<"qjs">>, <<"/s/bench.js">>],
                     dirs => [{<<"/s">>, ScriptDir, read}],
                     stdout => capture, stderr => none},
            Run = fun() ->
                {ok, I} = wasmtime:instantiate(Mod, SockStubs, #{wasi => Wasi}),
                {ok, _} = wasmtime:call(I, <<"_start">>, []),
                {ok, {Out, _, _}} = wasmtime:read_output(I),
                ok = wasmtime:destroy(I),
                ExpectedOut = string:trim(Out)
            end,
            try
                Run(),
                {ok, Run}
            catch _:R ->
                {skip, R}
            end
    end.

%%% =========================================================================
%%% 3. QuickJS Reactor (qjs_reactor.wasm) - snapshot + handle
%%% =========================================================================

run_qjs_reactor(WorkDir, Opts) ->
    io:format("--- 3. QuickJS Reactor (qjs_reactor.wasm - snapshot/restore) ---~n"),
    WasmPath = fixture_path(qjs_reactor_wasm,
        "/Users/benoitc/Projects/erlang_wasm/test/fixtures/lang/qjs_reactor.wasm", Opts),
    case filelib:is_regular(WasmPath) of
        false ->
            io:format("SKIP: ~s not found~n~n", [WasmPath]);
        true ->
            OutDir = filename:join(WorkDir, "qjs_reactor_nif"),
            ok = filelib:ensure_path(OutDir),
            Shards = list_to_integer(maps:get(qjs_shards, Opts, "8")),
            {BuildUs, {ok, BuildInfo}} = timer:tc(fun() ->
                wasm2nif:compile_file(WasmPath, w2n_bench_qjs_reactor, #{
                    out_dir => OutDir,
                    shards => Shards,
                    wasi => true,
                    host_headers => ["worker_host.h"],
                    host_imports => ?WORKER_IMPORTS,
                    host_init => "w2n_worker_init",
                    include_dirs => [host_inc_dir(Opts)],
                    load => true
                })
            end),
            io:format("Build qjs_reactor.wasm (shards=~b): ~.2f s~n",
                      [maps:get(shards, BuildInfo), BuildUs / 1_000_000]),

            StageDir = filename:join(WorkDir, "qjs_stage"),
            ok = filelib:ensure_path(StageDir),
            ok = file:write_file(filename:join(StageDir, "main.js"),
                <<"export function main(c) { return {answer: c.value + 1}; }\n">>),
            ok = file:write_file(filename:join(StageDir, "context.json"),
                <<"{\"value\":41}">>),

            {ok, I0} = w2n_bench_qjs_reactor:new(#{dirs => [{<<"/">>, StageDir, read}]}),
            {ok, []} = w2n_bench_qjs_reactor:'_initialize'(I0),
            {ok, [0]} = w2n_bench_qjs_reactor:init(I0),
            {ok, [1]} = w2n_bench_qjs_reactor:ready(I0),
            {ok, MemPages} = w2n_bench_qjs_reactor:memory_size(I0),
            {CapUs, {ok, Snap}} = timer:tc(fun() -> w2n_bench_qjs_reactor:snapshot(I0) end),
            ok = w2n_bench_qjs_reactor:destroy(I0),
            io:format("qjs_reactor snapshot: ~b KiB (vs ~b KiB linear memory), capture=~.2f ms~n",
                      [byte_size(Snap) div 1024, MemPages * 64, CapUs / 1000]),

            Expect = <<"{\"ok\":{\"answer\":42}}">>,
            {ok, WarmI} = w2n_bench_qjs_reactor:restore(Snap, #{dirs => [{<<"/">>, StageDir, read}]}),
            RestoreIntoRun = fun() ->
                ok = w2n_bench_qjs_reactor:restore(WarmI, Snap),
                ok = w2n_bench_qjs_reactor:host_call(WarmI, clear_result),
                {ok, [0]} = w2n_bench_qjs_reactor:handle(WarmI),
                {ok, Expect} = w2n_bench_qjs_reactor:host_call(WarmI, get_result)
            end,
            RestoreNewRun = fun() ->
                {ok, R} = w2n_bench_qjs_reactor:restore(Snap, #{dirs => [{<<"/">>, StageDir, read}]}),
                {ok, [0]} = w2n_bench_qjs_reactor:handle(R),
                {ok, Expect} = w2n_bench_qjs_reactor:host_call(R, get_result),
                ok = w2n_bench_qjs_reactor:destroy(R)
            end,
            RestoreIntoRun(),
            RestoreNewRun(),
            {IntoUs, IntoNull} = bench_single(fun() -> [RestoreIntoRun() || _ <- lists:seq(1, 20)] end, 6),
            {NewUs, NewNull} = bench_single(fun() -> [RestoreNewRun() || _ <- lists:seq(1, 20)] end, 6),
            io:format("qjs_reactor restore_into + handle: ~.1f us/req (null=~.3f)~n",
                      [IntoUs / 20, IntoNull]),
            io:format("qjs_reactor restore_new  + handle: ~.1f us/req (null=~.3f)~n",
                      [NewUs / 20, NewNull]),
            ok = w2n_bench_qjs_reactor:destroy(WarmI),

            %% Head-to-head vs wasmtime preinit/snapshot if available
            case has_wasmtime() of
                true ->
                    {ok, WasmBin} = file:read_file(WasmPath),
                    case try_qjs_reactor_wasmtime(WasmBin, StageDir, Expect) of
                        {ok, WtFun} ->
                            W2n20 = fun() -> [RestoreNewRun() || _ <- lists:seq(1, 10)] end,
                            Wt20 = fun() -> [WtFun() || _ <- lists:seq(1, 10)] end,
                            P_Wt = paired_bench(W2n20, Wt20, 6),
                            io:format("Paired qjs_reactor restore_new+handle wasm2nif vs wasmtime: "
                                      "~.1f us vs ~.1f us (~.2fx, nullA=~.3f nullB=~.3f)~n",
                                      [maps:get(med_a, P_Wt) / 10, maps:get(med_b, P_Wt) / 10,
                                       maps:get(med_b, P_Wt) / maps:get(med_a, P_Wt),
                                       maps:get(null_a, P_Wt), maps:get(null_b, P_Wt)]);
                        {skip, Why} ->
                            io:format("wasmtime qjs_reactor skipped (~p)~n", [Why])
                    end;
                false -> ok
            end,
            io:format("~n")
    end.

try_qjs_reactor_wasmtime(WasmBin, StageDir, Expect) ->
    try
        {ok, Mod} = wasmtime:load(WasmBin),
        Imps = #{{<<"worker">>, <<"result">>} => fun(#{instance := Inst}, [Ptr, Len]) ->
                     {ok, Bin} = wasmtime:read_memory(Inst, Ptr, Len),
                     put(wt_worker_res, Bin),
                     {ok, []}
                 end},
        Wasi = #{dirs => [{<<"/">>, StageDir, read}], stdout => none, stderr => none},
        {ok, I0} = wasmtime:instantiate(Mod, Imps, #{wasi => Wasi, snapshotable => true}),
        {ok, []} = wasmtime:call(I0, <<"_initialize">>, []),
        {ok, [0]} = wasmtime:call(I0, <<"init">>, []),
        {ok, [1]} = wasmtime:call(I0, <<"ready">>, []),
        {ok, Snap} = wasmtime:snapshot(I0),
        ok = wasmtime:destroy(I0),
        Run = fun() ->
            erase(wt_worker_res),
            {ok, R} = wasmtime:restore(Snap, Imps, #{wasi => Wasi}),
            {ok, [0]} = wasmtime:call(R, <<"handle">>, []),
            Expect = get(wt_worker_res),
            ok = wasmtime:destroy(R)
        end,
        Run(),
        {ok, Run}
    catch _:Why ->
        {skip, Why}
    end.

%%% =========================================================================
%%% 4. CPython Reactor (py_reactor.wasm, 30.9 MB) - sharded C build + call()
%%% =========================================================================

run_cpython(WorkDir, Opts) ->
    io:format("--- 4. CPython Reactor (py_reactor.wasm, 30.9 MB sharded build) ---~n"),
    WasmPath = fixture_path(py_wasm,
        "/Users/benoitc/Projects/erlang_wasm/test/fixtures/lang/py_reactor.wasm", Opts),
    PyLib = fixture_path(py_lib,
        "/Users/benoitc/Projects/erlang_wasm/test/fixtures/lang/py_reactor_lib", Opts),
    case filelib:is_regular(WasmPath) andalso filelib:is_dir(PyLib) of
        false ->
            io:format("SKIP: ~s or ~s not found~n~n", [WasmPath, PyLib]);
        true ->
            OutDir = filename:join(WorkDir, "cpython_nif"),
            ok = filelib:ensure_path(OutDir),
            Shards = list_to_integer(maps:get(py_shards, Opts, "16")),
            Jobs = list_to_integer(maps:get(py_jobs, Opts,
                integer_to_list(erlang:system_info(schedulers_online)))),
            {BuildUs, {ok, BuildInfo}} = timer:tc(fun() ->
                wasm2nif:compile_file(WasmPath, w2n_bench_cpython, #{
                    out_dir => OutDir,
                    shards => Shards,
                    jobs => Jobs,
                    wasi => true,
                    host_headers => ["worker_host.h"],
                    host_imports => ?WORKER_IMPORTS,
                    host_init => "w2n_worker_init",
                    include_dirs => [host_inc_dir(Opts)],
                    load => true
                })
            end),
            io:format("Build py_reactor.wasm (30.9 MB, shards=~b, jobs=~b): ~.2f s~n",
                      [maps:get(shards, BuildInfo), Jobs, BuildUs / 1_000_000]),

            StageDir = filename:join(WorkDir, "py_stage"),
            ok = filelib:ensure_path(StageDir),
            %% Fixed entry set once during capture; call() invokes it with worker.context()!
            ok = file:write_file(filename:join(StageDir, "main.py"),
                <<"import worker\n"
                  "def entry(c):\n"
                  "    return {'answer': c['value'] + 1}\n"
                  "worker.set_entry(entry)\n"
                  "def main(c):\n"
                  "    return entry(c)\n">>),
            ok = file:write_file(filename:join(StageDir, "context.json"),
                <<"{\"value\":41}">>),

            Dirs = [{<<"/lib">>, PyLib, read}, {<<"/">>, StageDir, read}],
            {InitUs, {ok, I0}} = timer:tc(fun() ->
                {ok, I} = w2n_bench_cpython:new(#{dirs => Dirs, max_call_depth => 4096,
                                                  max_stack_bytes => 1024 * 1024}),
                {ok, []} = w2n_bench_cpython:'_initialize'(I),
                {ok, [0]} = w2n_bench_cpython:init(I),
                {ok, [1]} = w2n_bench_cpython:ready(I),
                {ok, [0]} = w2n_bench_cpython:handle(I),
                {ok, [1]} = w2n_bench_cpython:has_entry(I),
                {ok, I}
            end),
            {ok, MemPages} = w2n_bench_cpython:memory_size(I0),
            {CapUs, {ok, Snap}} = timer:tc(fun() -> w2n_bench_cpython:snapshot(I0) end),
            io:format("CPython init+set_entry: ~.2f s | snapshot: ~b KiB (vs ~b KiB linear memory), capture=~.2f ms~n",
                      [InitUs / 1_000_000, byte_size(Snap) div 1024, MemPages * 64, CapUs / 1000]),

            Expect = <<"{\"ok\": {\"answer\": 42}}">>,
            Ctx = <<"{\"value\":41}">>,
            ok = w2n_bench_cpython:host_call(I0, {set_context, Ctx}),
            ok = w2n_bench_cpython:host_call(I0, clear_result),
            {ok, [0]} = w2n_bench_cpython:call(I0, <<"call">>, []),
            {ok, Expect} = w2n_bench_cpython:host_call(I0, get_result),
            io:format("Verified CPython fixed-entry call(): ~s~n", [Expect]),

            %% 1. Warm fixed-entry compute (target < 0.5 ms!)
            WarmCall = fun() ->
                ok = w2n_bench_cpython:host_call(I0, {set_context, Ctx}),
                ok = w2n_bench_cpython:host_call(I0, clear_result),
                {ok, [0]} = w2n_bench_cpython:call(I0, <<"call">>, []),
                {ok, Expect} = w2n_bench_cpython:host_call(I0, get_result)
            end,
            WarmCall(),
            {WarmUs, WarmNull} = bench_single(fun() -> [WarmCall() || _ <- lists:seq(1, 100)] end, 6),
            io:format("wasm2nif CPython warm fixed-entry call():    ~.1f us (~.3f ms, null=~.3f)~n",
                      [WarmUs / 100, WarmUs / 100_000, WarmNull]),

            %% 2. Sparse 4 KiB snapshot restore_into + call()
            {ok, RInst} = w2n_bench_cpython:restore(Snap, #{dirs => Dirs, context => Ctx,
                                                            max_call_depth => 4096,
                                                            max_stack_bytes => 1024 * 1024}),
            RestoreIntoOnly = fun() -> ok = w2n_bench_cpython:restore(RInst, Snap) end,
            RestoreIntoOnly(),
            {RestOnlyUs, RestOnlyNull} = bench_single(fun() -> [RestoreIntoOnly() || _ <- lists:seq(1, 20)] end, 6),
            io:format("wasm2nif CPython sparse restore_into only:   ~.2f ms (null=~.3f)~n",
                      [RestOnlyUs / 20_000, RestOnlyNull]),

            RestoreIntoAndCall = fun() ->
                ok = w2n_bench_cpython:restore(RInst, Snap),
                ok = w2n_bench_cpython:host_call(RInst, clear_result),
                {ok, [0]} = w2n_bench_cpython:call(RInst, <<"call">>, []),
                {ok, Expect} = w2n_bench_cpython:host_call(RInst, get_result)
            end,
            RestoreIntoAndCall(),
            {RestCallUs, RestCallNull} = bench_single(fun() -> [RestoreIntoAndCall() || _ <- lists:seq(1, 20)] end, 6),
            io:format("wasm2nif CPython restore_into + call():      ~.2f ms (null=~.3f)~n",
                      [RestCallUs / 20_000, RestCallNull]),

            %% 3. Head-to-head vs wasmtime (if available)
            case has_wasmtime() of
                true ->
                    {ok, WasmBin} = file:read_file(WasmPath),
                    case try_cpython_wasmtime(WasmBin, PyLib, StageDir, Ctx, Expect) of
                        {ok, #{warm := WtWarm, restore_call := WtRestCall, compile_s := WtCompS}} ->
                            io:format("Wasmtime compile py_reactor.wasm: ~.2f s~n", [WtCompS]),
                            P_Warm = paired_bench(
                                fun() -> [WarmCall() || _ <- lists:seq(1, 50)] end,
                                fun() -> [WtWarm() || _ <- lists:seq(1, 50)] end, 6),
                            io:format("Paired CPython warm call() wasm2nif vs wasmtime: "
                                      "~.1f us vs ~.1f us (~.2fx, nullA=~.3f nullB=~.3f)~n",
                                      [maps:get(med_a, P_Warm) / 50, maps:get(med_b, P_Warm) / 50,
                                       maps:get(med_b, P_Warm) / maps:get(med_a, P_Warm),
                                       maps:get(null_a, P_Warm), maps:get(null_b, P_Warm)]),
                            P_Rest = paired_bench(
                                fun() -> [RestoreIntoAndCall() || _ <- lists:seq(1, 5)] end,
                                fun() -> [WtRestCall() || _ <- lists:seq(1, 5)] end, 6),
                            io:format("Paired CPython restore+call() wasm2nif vs wasmtime: "
                                      "~.2f ms vs ~.2f ms (~.2fx, nullA=~.3f nullB=~.3f)~n",
                                      [maps:get(med_a, P_Rest) / 5000, maps:get(med_b, P_Rest) / 5000,
                                       maps:get(med_b, P_Rest) / maps:get(med_a, P_Rest),
                                       maps:get(null_a, P_Rest), maps:get(null_b, P_Rest)]);
                        {skip, Why} ->
                            io:format("wasmtime py_reactor skipped (~p)~n", [Why])
                    end;
                false -> ok
            end,

            ok = w2n_bench_cpython:destroy(I0),
            ok = w2n_bench_cpython:destroy(RInst),
            io:format("~n")
    end.

try_cpython_wasmtime(WasmBin, PyLib, StageDir, Ctx, Expect) ->
    try
        {CompUs, {ok, Mod}} = timer:tc(fun() -> wasmtime:load(WasmBin) end),
        Imps = #{
            {<<"worker">>, <<"result">>} => fun(#{instance := Inst}, [Ptr, Len]) ->
                {ok, Bin} = wasmtime:read_memory(Inst, Ptr, Len),
                put(wt_py_res, Bin),
                {ok, []}
            end,
            {<<"worker">>, <<"context_size">>} => fun(_, []) ->
                {ok, [byte_size(Ctx)]}
            end,
            {<<"worker">>, <<"context">>} => fun(#{instance := Inst}, [Ptr, Len]) ->
                N = min(Len, byte_size(Ctx)),
                ok = wasmtime:write_memory(Inst, Ptr, binary:part(Ctx, 0, N)),
                {ok, [N]}
            end
        },
        Wasi = #{dirs => [{<<"/lib">>, PyLib, read}, {<<"/">>, StageDir, read}],
                 stdout => none, stderr => none},
        {ok, I0} = wasmtime:instantiate(Mod, Imps, #{wasi => Wasi, snapshotable => true}),
        {ok, []} = wasmtime:call(I0, <<"_initialize">>, []),
        {ok, [0]} = wasmtime:call(I0, <<"init">>, []),
        {ok, [1]} = wasmtime:call(I0, <<"ready">>, []),
        {ok, [0]} = wasmtime:call(I0, <<"handle">>, []),
        {ok, [1]} = wasmtime:call(I0, <<"has_entry">>, []),
        {ok, Snap} = wasmtime:snapshot(I0),
        Warm = fun() ->
            erase(wt_py_res),
            {ok, [0]} = wasmtime:call(I0, <<"call">>, []),
            Expect = get(wt_py_res)
        end,
        Warm(),
        RestCall = fun() ->
            erase(wt_py_res),
            {ok, R} = wasmtime:restore(Snap, Imps, #{wasi => Wasi}),
            {ok, [0]} = wasmtime:call(R, <<"call">>, []),
            Expect = get(wt_py_res),
            ok = wasmtime:destroy(R)
        end,
        RestCall(),
        {ok, #{warm => Warm, restore_call => RestCall, compile_s => CompUs / 1_000_000}}
    catch _:Why ->
        {skip, Why}
    end.

%%% =========================================================================
%%% Paired interleaved benchmarking & null controls
%%% =========================================================================

bench_single(Fun, Pairs) ->
    %% Pairs of (A1, A2) to check null stability + median duration
    Res = [{t(Fun), t(Fun)} || _ <- lists:seq(1, Pairs)],
    T1 = [A || {A, _} <- Res],
    T2 = [B || {_, B} <- Res],
    Med = median(T1 ++ T2),
    Null = median(T2) / max(1.0, median(T1)),
    {Med, Null}.

paired_bench(FunA, FunB, PairsPerOrder) ->
    %% 6 pairs A-B, 6 pairs B-A
    AB = [begin A = t(FunA), B = t(FunB), {A, B} end || _ <- lists:seq(1, PairsPerOrder)],
    BA = [begin B = t(FunB), A = t(FunA), {A, B} end || _ <- lists:seq(1, PairsPerOrder)],
    All = AB ++ BA,
    As = [A || {A, _} <- All],
    Bs = [B || {_, B} <- All],
    %% Null controls: A vs A and B vs B
    NullA = null_ratio(FunA, PairsPerOrder),
    NullB = null_ratio(FunB, PairsPerOrder),
    #{med_a => median(As), med_b => median(Bs),
      min_a => lists:min(As), min_b => lists:min(Bs),
      null_a => NullA, null_b => NullB}.

null_ratio(Fun, N) ->
    Ps = [{t(Fun), t(Fun)} || _ <- lists:seq(1, N)],
    median([B || {_, B} <- Ps]) / max(1.0, median([A || {A, _} <- Ps])).

t(Fun) ->
    T0 = erlang:monotonic_time(microsecond),
    Fun(),
    erlang:monotonic_time(microsecond) - T0.

median(L) ->
    S = lists:sort(L),
    Len = length(S),
    case Len rem 2 of
        1 -> float(lists:nth((Len + 1) div 2, S));
        0 -> (lists:nth(Len div 2, S) + lists:nth(Len div 2 + 1, S)) / 2.0
    end.

%%% =========================================================================
%%% SQLite wire protocol helpers (exact match to wasm_sqlite_proto.erl)
%%% =========================================================================

-define(OP_OPEN, 1).
-define(OP_CLOSE, 2).
-define(OP_EXEC, 3).
-define(OP_PREPARE, 4).
-define(OP_BIND, 5).
-define(OP_STEP, 6).
-define(OP_FINALIZE, 8).
-define(OP_QUERY, 9).

b32(X) -> <<(byte_size(X)):32/little, X/binary>>.

enc_params(Ps) ->
    iolist_to_binary([<<(length(Ps)):32/little>> | [enc_val(V) || V <- Ps]]).

enc_val(null) -> <<0>>;
enc_val(I) when is_integer(I) -> <<1, I:64/little-signed>>;
enc_val(F) when is_float(F) -> <<2, F:64/little-float>>;
enc_val(B) when is_binary(B) -> [<<3>>, b32(B)];
enc_val({blob, B}) when is_binary(B) -> [<<4>>, b32(B)].

dec_names(<<N:32/little, R/binary>>) -> dec_names(N, R, []).
dec_names(0, R, Acc) -> {lists:reverse(Acc), R};
dec_names(N, <<L:32/little, Name:L/binary, R/binary>>, Acc) ->
    dec_names(N - 1, R, [Name | Acc]).

dec_rows(Bin, _NCols, 0) -> {[], Bin};
dec_rows(Bin, NCols, N) -> dec_rows(Bin, NCols, N, []).
dec_rows(Bin, _NCols, 0, Acc) -> {lists:reverse(Acc), Bin};
dec_rows(Bin, NCols, N, Acc) ->
    {Row, R} = dec_row(Bin, NCols, []),
    dec_rows(R, NCols, N - 1, [Row | Acc]).

dec_row(Bin, 0, Acc) -> {lists:reverse(Acc), Bin};
dec_row(<<0, R/binary>>, N, Acc) -> dec_row(R, N - 1, [null | Acc]);
dec_row(<<1, I:64/little-signed, R/binary>>, N, Acc) -> dec_row(R, N - 1, [I | Acc]);
dec_row(<<2, F:64/little-float, R/binary>>, N, Acc) -> dec_row(R, N - 1, [F | Acc]);
dec_row(<<3, L:32/little, T:L/binary, R/binary>>, N, Acc) -> dec_row(R, N - 1, [T | Acc]);
dec_row(<<4, L:32/little, B:L/binary, R/binary>>, N, Acc) -> dec_row(R, N - 1, [{blob, B} | Acc]).

%% --- wasm2nif SQLite driver ---

w2n_sql_open(Mod, Dir, File) ->
    {ok, Inst} = Mod:new(#{dir => Dir}),
    {ok, [Ptr]} = Mod:wsg_buffer(Inst, 65536),
    Db = {Mod, Inst, Ptr band 16#FFFFFFFF},
    {ok, <<>>} = w2n_wsg_call(Db, ?OP_OPEN, iolist_to_binary([b32(File), <<0:32/little>>])),
    ok = w2n_sql_exec(Db, <<"PRAGMA journal_mode=TRUNCATE; PRAGMA synchronous=FULL;">>),
    Db.

w2n_sql_close({Mod, Inst, _} = Db) ->
    _ = w2n_wsg_call(Db, ?OP_CLOSE, <<>>),
    ok = Mod:destroy(Inst).

w2n_wsg_call({Mod, Inst, Ptr}, Op, Bin) ->
    Len = byte_size(Bin),
    case Len of 0 -> ok; _ -> ok = Mod:write_memory(Inst, Ptr, Bin) end,
    {ok, [Packed]} = Mod:wsg_call(Inst, Op, Len),
    RP = (Packed bsr 32) band 16#FFFFFFFF,
    RL = Packed band 16#FFFFFFFF,
    {ok, Resp} = Mod:read_memory(Inst, RP, RL),
    case Resp of
        <<0, Body/binary>> -> {ok, Body};
        <<2, Code:16/little, _Fl, Msg/binary>> -> error({sqlite_err, Code, Msg})
    end.

w2n_sql_exec(Db, Sql) ->
    {ok, _} = w2n_wsg_call(Db, ?OP_EXEC, b32(Sql)),
    ok.

w2n_sql_prepare(Db, Sql) ->
    {ok, <<Id:64/little, _P:32/little, _RO, _Tail:32/little, Rest/binary>>} =
        w2n_wsg_call(Db, ?OP_PREPARE, b32(Sql)),
    {Cols, <<>>} = dec_names(Rest),
    {Id, Cols}.

w2n_sql_bind(Db, Id, Params) ->
    {ok, <<>>} = w2n_wsg_call(Db, ?OP_BIND, iolist_to_binary([<<Id:64/little>>, enc_params(Params)])),
    ok.

w2n_sql_step(Db, Id, Max, NCols) ->
    {ok, <<Done, N:32/little, Rest/binary>>} =
        w2n_wsg_call(Db, ?OP_STEP, <<Id:64/little, Max:32/little>>),
    {Rows, _} = dec_rows(Rest, NCols, N),
    {Done =:= 1, Rows}.

w2n_sql_finalize(Db, Id) ->
    {ok, <<>>} = w2n_wsg_call(Db, ?OP_FINALIZE, <<Id:64/little>>),
    ok.

w2n_sql_query(Db, Sql, Params) ->
    Payload = iolist_to_binary([b32(Sql), enc_params(Params), <<0:32/little>>]),
    {ok, Body} = w2n_wsg_call(Db, ?OP_QUERY, Payload),
    {Cols, <<_Done, N:32/little, Rest/binary>>} = dec_names(Body),
    {Rows, _} = dec_rows(Rest, length(Cols), N),
    Rows.

%% --- erlang_wasm SQLite driver (direct POSIX file host in pure Erlang) ---

ew_sql_open(WasmBin, Dir, File) ->
    {ok, Mod} = wasm:compile(WasmBin),
    Tab = ets:new(ew_ws_devs, [set, private]),
    put(ew_ws_next, 0),
    Imps = make_erl_ws_imports(Dir, Tab,
        fun(Inst, P, L) -> {ok, B} = wasm:read_memory(Inst, P, L), B end,
        fun(Inst, P, B) -> ok = wasm:write_memory(Inst, P, B) end),
    {ok, Inst} = wasm:instantiate(Mod, Imps, #{fuel => infinity, max_host_calls => infinity}),
    {ok, [Ptr]} = wasm:call(Inst, <<"wsg_buffer">>, [65536]),
    Db = {ew, Inst, Ptr band 16#FFFFFFFF, Tab},
    {ok, <<>>} = ew_wsg_call(Db, ?OP_OPEN, iolist_to_binary([b32(File), <<0:32/little>>])),
    {ok, _} = ew_wsg_call(Db, ?OP_EXEC, b32(<<"PRAGMA journal_mode=TRUNCATE; PRAGMA synchronous=FULL;">>)),
    Db.

ew_sql_close({ew, Inst, _, Tab} = Db) ->
    _ = ew_wsg_call(Db, ?OP_CLOSE, <<>>),
    ok = wasm:destroy(Inst),
    [file:close(Fd) || {_, Fd} <- ets:tab2list(Tab)],
    ets:delete(Tab).

ew_wsg_call({ew, Inst, Ptr, _}, Op, Bin) ->
    Len = byte_size(Bin),
    case Len of 0 -> ok; _ -> ok = wasm:write_memory(Inst, Ptr, Bin) end,
    {ok, [Packed]} = wasm:call(Inst, <<"wsg_call">>, [Op, Len]),
    {ok, Resp} = wasm:read_memory(Inst, (Packed bsr 32) band 16#FFFFFFFF, Packed band 16#FFFFFFFF),
    case Resp of
        <<0, Body/binary>> -> {ok, Body};
        <<2, Code:16/little, _Fl, Msg/binary>> -> error({sqlite_err, Code, Msg})
    end.

ew_sql_query(Db, Sql, Params) ->
    Payload = iolist_to_binary([b32(Sql), enc_params(Params), <<0:32/little>>]),
    {ok, Body} = ew_wsg_call(Db, ?OP_QUERY, Payload),
    {Cols, <<_Done, N:32/little, Rest/binary>>} = dec_names(Body),
    {Rows, _} = dec_rows(Rest, length(Cols), N),
    Rows.

%% --- erlang-wasmtime SQLite driver ---

wt_sql_open(WasmBin, Dir, File) ->
    {ok, Mod} = wasmtime:compile(WasmBin),
    Tab = ets:new(wt_ws_devs, [set, private]),
    put(ew_ws_next, 0),
    Imps = make_erl_ws_imports(Dir, Tab,
        fun(#{instance := Inst}, P, L) -> {ok, B} = wasmtime:read_memory(Inst, P, L), B end,
        fun(#{instance := Inst}, P, B) -> ok = wasmtime:write_memory(Inst, P, B) end),
    {ok, Inst} = wasmtime:instantiate(Mod, Imps, #{}),
    {ok, [Ptr]} = wasmtime:call(Inst, <<"wsg_buffer">>, [65536]),
    Db = {wt, Inst, Ptr band 16#FFFFFFFF, Tab},
    {ok, <<>>} = wt_wsg_call(Db, ?OP_OPEN, iolist_to_binary([b32(File), <<0:32/little>>])),
    {ok, _} = wt_wsg_call(Db, ?OP_EXEC, b32(<<"PRAGMA journal_mode=TRUNCATE; PRAGMA synchronous=FULL;">>)),
    Db.

wt_sql_close({wt, Inst, _, Tab} = Db) ->
    _ = wt_wsg_call(Db, ?OP_CLOSE, <<>>),
    ok = wasmtime:destroy(Inst),
    [file:close(Fd) || {_, Fd} <- ets:tab2list(Tab)],
    ets:delete(Tab).

wt_wsg_call({wt, Inst, Ptr, _}, Op, Bin) ->
    Len = byte_size(Bin),
    case Len of 0 -> ok; _ -> ok = wasmtime:write_memory(Inst, Ptr, Bin) end,
    {ok, [Packed]} = wasmtime:call(Inst, <<"wsg_call">>, [Op, Len]),
    {ok, Resp} = wasmtime:read_memory(Inst, (Packed bsr 32) band 16#FFFFFFFF, Packed band 16#FFFFFFFF),
    case Resp of
        <<0, Body/binary>> -> {ok, Body};
        <<2, Code:16/little, _Fl, Msg/binary>> -> error({sqlite_err, Code, Msg})
    end.

wt_sql_query(Db, Sql, Params) ->
    Payload = iolist_to_binary([b32(Sql), enc_params(Params), <<0:32/little>>]),
    {ok, Body} = wt_wsg_call(Db, ?OP_QUERY, Payload),
    {Cols, <<_Done, N:32/little, Rest/binary>>} = dec_names(Body),
    {Rows, _} = dec_rows(Rest, length(Cols), N),
    Rows.

make_erl_ws_imports(Dir, Tab, ReadMem, WriteMem) ->
    #{
        {<<"wasm_storage">>, <<"open">>} => fun(Ctx, [P, L, Flags]) ->
            Name = binary_to_list(ReadMem(Ctx, P, L)),
            Path = filename:join(Dir, Name),
            Modes = case Flags band 4 of
                        0 -> [raw, binary, read, write];
                        _ -> [raw, binary, read]
                    end,
            case file:open(Path, Modes) of
                {ok, Fd} ->
                    Id = get(ew_ws_next),
                    put(ew_ws_next, Id + 1),
                    ets:insert(Tab, {Id, Fd}),
                    {ok, [Id]};
                {error, enoent} -> {ok, [-5]};
                {error, _} -> {ok, [-1]}
            end
        end,
        {<<"wasm_storage">>, <<"close">>} => fun(_Ctx, [Id]) ->
            case ets:take(Tab, Id) of
                [{Id, Fd}] -> _ = file:close(Fd), {ok, [0]};
                [] -> {ok, [-3]}
            end
        end,
        {<<"wasm_storage">>, <<"pread">>} => fun(Ctx, [Id, Off, BufP, Len]) ->
            [{Id, Fd}] = ets:lookup(Tab, Id),
            case file:pread(Fd, Off, Len) of
                {ok, Data} -> WriteMem(Ctx, BufP, Data), {ok, [byte_size(Data)]};
                eof -> {ok, [0]};
                {error, _} -> {ok, [-1]}
            end
        end,
        {<<"wasm_storage">>, <<"pwrite">>} => fun(Ctx, [Id, Off, BufP, Len]) ->
            [{Id, Fd}] = ets:lookup(Tab, Id),
            Data = ReadMem(Ctx, BufP, Len),
            case file:pwrite(Fd, Off, Data) of
                ok -> {ok, [0]};
                {error, _} -> {ok, [-1]}
            end
        end,
        {<<"wasm_storage">>, <<"size">>} => fun(_Ctx, [Id]) ->
            [{Id, Fd}] = ets:lookup(Tab, Id),
            {ok, Sz} = file:position(Fd, eof),
            {ok, [Sz]}
        end,
        {<<"wasm_storage">>, <<"resize">>} => fun(_Ctx, [Id, Sz]) ->
            [{Id, Fd}] = ets:lookup(Tab, Id),
            {ok, Sz} = file:position(Fd, Sz),
            ok = file:truncate(Fd),
            {ok, [0]}
        end,
        {<<"wasm_storage">>, <<"sync">>} => fun(_Ctx, [Id, Mode]) ->
            [{Id, Fd}] = ets:lookup(Tab, Id),
            ok = case Mode of 0 -> file:datasync(Fd); _ -> file:sync(Fd) end,
            {ok, [0]}
        end,
        {<<"wasm_storage">>, <<"delete">>} => fun(Ctx, [P, L, _SyncDir]) ->
            Name = binary_to_list(ReadMem(Ctx, P, L)),
            case file:delete(filename:join(Dir, Name)) of
                ok -> {ok, [0]};
                {error, enoent} -> {ok, [-5]};
                {error, _} -> {ok, [-1]}
            end
        end,
        {<<"wasm_storage">>, <<"exists">>} => fun(Ctx, [P, L]) ->
            Name = binary_to_list(ReadMem(Ctx, P, L)),
            case filelib:is_regular(filename:join(Dir, Name)) of
                true -> {ok, [1]};
                false -> {ok, [0]}
            end
        end,
        {<<"wsg">>, <<"now">>} => fun(_Ctx, []) ->
            {ok, [erlang:system_time(millisecond)]}
        end,
        {<<"wsg">>, <<"random">>} => fun(Ctx, [P, L]) ->
            WriteMem(Ctx, P, crypto:strong_rand_bytes(L)),
            {ok, []}
        end
    }.

rand_keys(N, Count) -> rand_keys(N, Count, 88172645463325252, []).
rand_keys(_N, 0, _X, Acc) -> lists:reverse(Acc);
rand_keys(N, C, X0, Acc) ->
    M = 16#FFFFFFFFFFFFFFFF,
    X1 = (X0 bxor (X0 bsl 13)) band M,
    X2 = (X1 bxor (X1 bsr 7)) band M,
    X3 = (X2 bxor (X2 bsl 17)) band M,
    rand_keys(N, C - 1, X3, [X3 rem N | Acc]).
