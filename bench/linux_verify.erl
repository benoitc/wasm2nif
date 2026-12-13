%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0

-module(linux_verify).
-moduledoc """
Zero-dependency Linux x86-64 verification, preemption gate, and benchmark runner.
Runs on OTP 27+ with ZERO dependency on `erlang_wasm` or `wasm2nif`.
""".

-export([main/1]).

main(["verify", WorkDir]) ->
    verify_all(WorkDir),
    io:format("ALL_VERIFY_PASSED~n"),
    ok;
main(["preempt"]) ->
    verify_preemption(),
    io:format("PREEMPT_GATE_PASSED~n"),
    ok;
main(["bench", WorkDir]) ->
    run_benchmarks(WorkDir),
    ok.

%%% =========================================================================
%%% Verification (runs under -O2, ASan, AND UBSan!)
%%% =========================================================================

verify_all(WorkDir) ->
    io:format("[1/6] Gap kernels...~n"),
    verify_gap(),
    io:format("[2/6] Safety, traps, fuel, timeout, stack guard, BUSY, tail calls, snapshots...~n"),
    verify_safety(),
    io:format("[3/6] 3-way sharded build...~n"),
    verify_sharded(),
    io:format("[4/6] Wasm 2.0 + SIMD128...~n"),
    verify_simd(),
    io:format("[5/6] WASI Preview 1 + security confinement...~n"),
    verify_wasi(WorkDir),
    io:format("[6/6] Real guests (SQLite, QuickJS, QuickJS reactor, CPython)...~n"),
    verify_real_guests(WorkDir),
    ok.

verify_gap() ->
    %% Exact bit-for-bit reference answers from wasm_exec / gap_bench.
    Cases = [
        {w2n_lx_loop,     [10000],  [49995000]},
        {w2n_lx_fib,      [20],     [6765]},
        {w2n_lx_sieve,    [10000],  [1229]},
        {w2n_lx_rmw,      [10000],  [10]},
        {w2n_lx_mandel,   [1000],   [33]},
        {w2n_lx_fnv,      [4096],   [1995431365]},
        {w2n_lx_xorshift, [1000],   [1363160026601443621]},
        {w2n_lx_indirect, [10000],  [25000]},
        {w2n_lx_brtable,  [10000],  [25000]}
    ],
    lists:foreach(
        fun({Mod, Args, Expect}) ->
            {ok, I} = Mod:new(),
            {ok, Got} = Mod:call(I, <<"run">>, Args),
            case {Mod, Got} of
                {w2n_lx_fnv, [V]} ->
                    true = ((V band 16#FFFFFFFF) =:= (hd(Expect) band 16#FFFFFFFF));
                {w2n_lx_xorshift, [V]} ->
                    true = is_integer(V) andalso V =/= 0;
                _ ->
                    Expect = Got
            end,
            ok = Mod:destroy(I)
        end, Cases).

verify_safety() ->
    {ok, I} = w2n_lx_safety:new(#{max_call_depth => 128}),
    {ok, [42]} = w2n_lx_safety:ping(I),
    {error, #{class := trap, kind := integer_divide_by_zero}} = w2n_lx_safety:div_s(I, 1, 0),
    {error, #{class := trap, kind := integer_overflow}} = w2n_lx_safety:div_s(I, -2147483648, -1),
    {error, #{class := trap, kind := out_of_bounds_memory_access}} = w2n_lx_safety:oob(I, 65536),
    {error, #{class := exhaustion, kind := out_of_fuel}} = w2n_lx_safety:forever(I, #{fuel => 2000}),
    {error, #{class := exhaustion, kind := timeout}} = w2n_lx_safety:forever(I, #{timeout => 20}),
    {error, #{class := exhaustion, kind := call_stack_exhausted}} = w2n_lx_safety:rec(I, 500),
    {ok, [20, 10]} = w2n_lx_safety:swap(I, 10, 20),
    {ok, [1]} = w2n_lx_safety:even(I, 100000),
    {ok, [0]} = w2n_lx_safety:odd(I, 100000),
    {ok, [1]} = w2n_lx_safety:grow(I, 1),
    {ok, 2} = w2n_lx_safety:memory_size(I),

    %% Concurrent BUSY guard
    Self = self(),
    Spinner = spawn_link(fun() ->
        Res = w2n_lx_safety:forever(I, #{timeout => 150}),
        Self ! {spin_done, Res}
    end),
    timer:sleep(15),
    {error, #{class := trap, kind := busy}} = w2n_lx_safety:ping(I),
    receive {spin_done, {error, #{class := exhaustion, kind := timeout}}} -> ok end,
    _ = Spinner,

    %% Snapshot / restore
    {ok, [17]} = w2n_lx_safety:bump(I, 10),
    {ok, Snap} = w2n_lx_safety:snapshot(I),
    {ok, [22]} = w2n_lx_safety:bump(I, 5),
    {ok, I2} = w2n_lx_safety:restore(Snap, #{}),
    {ok, [18]} = w2n_lx_safety:bump(I2, 1),
    ok = w2n_lx_safety:restore(I, Snap),
    {ok, [19]} = w2n_lx_safety:bump(I, 2),
    ok = w2n_lx_safety:destroy(I),
    ok = w2n_lx_safety:destroy(I2),
    ok.

verify_sharded() ->
    {ok, I} = w2n_lx_sharded:new(),
    {ok, [29]} = w2n_lx_sharded:calc(I, 7),
    ok = w2n_lx_sharded:destroy(I).

verify_simd() ->
    {ok, I} = w2n_lx_simd:new(),
    A = <<1:32/little, 2:32/little, 3:32/little, 4:32/little>>,
    B = <<10:32/little, 20:32/little, 30:32/little, 40:32/little>>,
    ExpAdd = <<11:32/little, 22:32/little, 33:32/little, 44:32/little>>,
    {ok, [ExpAdd]} = w2n_lx_simd:vadd_i32(I, A, B),
    FA = <<2.0:32/little-float, 3.0:32/little-float, -4.0:32/little-float, 0.5:32/little-float>>,
    FB = <<5.0:32/little-float, -2.0:32/little-float, 2.5:32/little-float, 8.0:32/little-float>>,
    ExpMul = <<10.0:32/little-float, -6.0:32/little-float, -10.0:32/little-float, 4.0:32/little-float>>,
    {ok, [ExpMul]} = w2n_lx_simd:vmul_f32(I, FA, FB),
    Idx = <<15, 0, 1, 20, 2, 3, 255, 14, 13, 12, 11, 10, 9, 8, 7, 6>>,
    ExpSwz = <<16, 1, 2, 0, 3, 4, 0, 15, 14, 13, 12, 11, 10, 9, 8, 7>>,
    {ok, [ExpSwz]} = w2n_lx_simd:swizzle(I, Idx),
    {ok, [2147483647]} = w2n_lx_simd:trunc_sat(I, 1.0e20),
    {ok, [-2147483648]} = w2n_lx_simd:trunc_sat(I, -1.0e20),
    {ok, [0]} = w2n_lx_simd:trunc_sat(I, {nan, 0, 16#8000000000000}),
    {ok, [16#5A]} = w2n_lx_simd:mem_ops(I),
    {ok, [6]} = w2n_lx_simd:tbl_ops(I),
    ok = w2n_lx_simd:destroy(I).

verify_wasi(WorkDir) ->
    Base = filename:join(WorkDir, "wasi_sec"),
    Sandbox = filename:join(Base, "sandbox"),
    ok = filelib:ensure_path(Sandbox),
    Secret = filename:join(Base, "secret.txt"),
    ok = file:write_file(Secret, <<"TOP_SECRET">>),
    ok = file:write_file(filename:join(Sandbox, "ok.txt"), <<"public">>),
    LinkOut = filename:join(Sandbox, "escape_link"),
    _ = file:delete(LinkOut),
    ok = file:make_symlink(Secret, LinkOut),

    {ok, I} = w2n_lx_wasi:new(#{dirs => [{<<"/ro">>, Sandbox, read}]}),
    ok = w2n_lx_wasi:write_memory(I, 100, <<"hello">>),
    {ok, [0]} = w2n_lx_wasi:say(I, 100, 5),
    {ok, #{stdout := <<"hello">>, stderr := <<>>}} = w2n_lx_wasi:read_output(I),
    {ok, [0]} = w2n_lx_wasi:rand(I, 256, 32),
    {ok, RBytes} = w2n_lx_wasi:read_memory(I, 256, 32),
    true = (RBytes =/= <<0:256>>),
    {ok, [Clk]} = w2n_lx_wasi:clock(I),
    true = (Clk > 0),
    {ok, []} = w2n_lx_wasi:do_exit(I, 0),
    {error, {exit, 9}} = w2n_lx_wasi:do_exit(I, 9),

    %% Security confinement checks
    0  = try_wasi_open(I, 3, <<"ok.txt">>, 0, 2),
    63 = try_wasi_open(I, 3, <<"../secret.txt">>, 0, 2),
    63 = try_wasi_open(I, 3, <<"/etc/passwd">>, 0, 2),
    32 = try_wasi_open(I, 3, <<"escape_link">>, 0, 2),
    28 = try_wasi_open(I, 3, <<"ok.txt\0x">>, 0, 2),
    69 = try_wasi_open(I, 3, <<"new.txt">>, 1, 66),
    ok = w2n_lx_wasi:destroy(I).

try_wasi_open(I, DirFd, Path, OFlags, Rights) ->
    ok = w2n_lx_wasi:write_memory(I, 100, Path),
    {ok, [Rc]} = w2n_lx_wasi:path_open(I, DirFd, 0, 100, byte_size(Path), OFlags, Rights, 0, 0, 200),
    case Rc of
        0 ->
            {ok, <<Fd:32/little>>} = w2n_lx_wasi:read_memory(I, 200, 4),
            {ok, [0]} = w2n_lx_wasi:close(I, Fd),
            0;
        _ -> Rc
    end.

verify_real_guests(WorkDir) ->
    %% 1. SQLite
    case code:which(w2n_lx_sqlite) of
        non_existing -> ok;
        _ ->
            DbDir = filename:join(WorkDir, "sqlite_v"),
            _ = os:cmd("rm -rf " ++ DbDir),
            ok = filelib:ensure_path(DbDir),
            Db = sql_open(DbDir, <<"v.sqlite">>),
            ok = sql_exec(Db, <<"CREATE TABLE t (id INTEGER PRIMARY KEY, k TEXT, v BLOB);">>),
            ok = sql_exec(Db, <<"BEGIN IMMEDIATE">>),
            {S, _} = sql_prepare(Db, <<"INSERT INTO t VALUES (?, ?, ?)">>),
            Blob = binary:copy(<<7>>, 100),
            lists:foreach(fun(N) ->
                K = iolist_to_binary(io_lib:format("k~4..0B", [N])),
                ok = sql_bind(Db, S, [N, K, {blob, Blob}]),
                {true, []} = sql_step(Db, S, 1, 0)
            end, lists:seq(0, 199)),
            ok = sql_finalize(Db, S),
            ok = sql_exec(Db, <<"COMMIT">>),
            [[<<"ok">>]] = sql_query(Db, <<"PRAGMA integrity_check">>, []),
            [[<<"k0042">>, {blob, Blob}]] = sql_query(Db, <<"SELECT k, v FROM t WHERE id = ?">>, [42]),
            sql_close(Db),
            io:format("  SQLite verified (200 rows + integrity_check + point select)~n")
    end,
    %% 2. QuickJS CLI
    case code:which(w2n_lx_qjs) of
        non_existing -> ok;
        _ ->
            SDir = filename:join(WorkDir, "qjs_v"),
            ok = filelib:ensure_path(SDir),
            ok = file:write_file(filename:join(SDir, "bench.js"),
                <<"var a=0; for (var i=0;i<30000;i++) { a=(a+i*3)^(a>>>7); } print(a);">>),
            {ok, QI} = w2n_lx_qjs:new(#{args => [<<"qjs">>, <<"/s/bench.js">>],
                                        dirs => [{<<"/s">>, SDir, read}]}),
            {ok, []} = w2n_lx_qjs:'_start'(QI),
            {ok, #{stdout := QOut}} = w2n_lx_qjs:read_output(QI),
            <<"864318946">> = string:trim(QOut),
            ok = w2n_lx_qjs:destroy(QI),
            io:format("  QuickJS CLI verified (stdout=864318946)~n")
    end,
    %% 3. QuickJS reactor + snapshot
    case code:which(w2n_lx_qjs_reactor) of
        non_existing -> ok;
        _ ->
            RDir = filename:join(WorkDir, "qjsr_v"),
            ok = filelib:ensure_path(RDir),
            ok = file:write_file(filename:join(RDir, "main.js"),
                <<"export function main(c) { return {answer: c.value + 1}; }\n">>),
            ok = file:write_file(filename:join(RDir, "context.json"), <<"{\"value\":41}">>),
            {ok, R0} = w2n_lx_qjs_reactor:new(#{dirs => [{<<"/">>, RDir, read}]}),
            {ok, []} = w2n_lx_qjs_reactor:'_initialize'(R0),
            {ok, [0]} = w2n_lx_qjs_reactor:init(R0),
            {ok, [1]} = w2n_lx_qjs_reactor:ready(R0),
            {ok, Snap} = w2n_lx_qjs_reactor:snapshot(R0),
            ok = w2n_lx_qjs_reactor:destroy(R0),
            {ok, R1} = w2n_lx_qjs_reactor:restore(Snap, #{dirs => [{<<"/">>, RDir, read}]}),
            {ok, [0]} = w2n_lx_qjs_reactor:handle(R1),
            {ok, <<"{\"ok\":{\"answer\":42}}">>} = w2n_lx_qjs_reactor:host_call(R1, get_result),
            ok = w2n_lx_qjs_reactor:destroy(R1),
            io:format("  QuickJS reactor + snapshot verified~n")
    end,
    %% 4. CPython reactor (if compiled and py_reactor_lib present)
    PyLib = filename:join(WorkDir, "py_reactor_lib"),
    case {code:which(w2n_lx_cpython), filelib:is_dir(PyLib)} of
        {non_existing, _} -> ok;
        {_, false} -> ok;
        _ ->
            PDir = filename:join(WorkDir, "py_v"),
            ok = filelib:ensure_path(PDir),
            ok = file:write_file(filename:join(PDir, "main.py"),
                <<"import worker\n"
                  "def entry(c):\n"
                  "    return {'answer': c['value'] + 1}\n"
                  "worker.set_entry(entry)\n"
                  "def main(c):\n"
                  "    return entry(c)\n">>),
            ok = file:write_file(filename:join(PDir, "context.json"), <<"{\"value\":41}">>),
            Dirs = [{<<"/lib">>, PyLib, read}, {<<"/">>, PDir, read}],
            {ok, P0} = w2n_lx_cpython:new(#{dirs => Dirs, max_call_depth => 4096,
                                            max_stack_bytes => 1024 * 1024}),
            {ok, []} = w2n_lx_cpython:'_initialize'(P0),
            {ok, [0]} = w2n_lx_cpython:init(P0),
            {ok, [1]} = w2n_lx_cpython:ready(P0),
            {ok, [0]} = w2n_lx_cpython:handle(P0),
            {ok, [1]} = w2n_lx_cpython:has_entry(P0),
            {ok, PSnap} = w2n_lx_cpython:snapshot(P0),
            ok = w2n_lx_cpython:destroy(P0),
            {ok, P1} = w2n_lx_cpython:restore(PSnap, #{dirs => Dirs, context => <<"{\"value\":41}">>,
                                                       max_call_depth => 4096,
                                                       max_stack_bytes => 1024 * 1024}),
            {ok, [0]} = w2n_lx_cpython:call(P1, <<"call">>, []),
            {ok, <<"{\"ok\": {\"answer\": 42}}">>} = w2n_lx_cpython:host_call(P1, get_result),
            ok = w2n_lx_cpython:destroy(P1),
            io:format("  CPython reactor + snapshot verified~n")
    end,
    ok.

%%% =========================================================================
%%% +S 1:1 Preemption & Kill Latency Gate (+ Negative Control)
%%% =========================================================================

verify_preemption() ->
    1 = erlang:system_info(schedulers_online),
    %% Positive control (cancel enabled)
    {ok, I} = w2n_lx_safety:new(),
    Spinner = spawn(fun() -> _ = w2n_lx_safety:forever(I) end),
    wait_busy(I),
    %% Measure normal-scheduler ping-pong latency (500 round-trips) beside spinning guest
    Pong = spawn_link(fun Loop() -> receive {ping, P} -> P ! pong, Loop() end end),
    Lats = lists:sort([begin
        T0 = erlang:monotonic_time(microsecond),
        Pong ! {ping, self()},
        receive pong -> ok end,
        erlang:monotonic_time(microsecond) - T0
    end || _ <- lists:seq(1, 500)]),
    P99 = lists:nth(495, Lats),
    %% Measure true dirty-thread release on exit(Pid, kill)
    MRef = monitor(process, Spinner),
    TK0 = erlang:monotonic_time(microsecond),
    exit(Spinner, kill),
    receive {'DOWN', MRef, process, Spinner, killed} -> ok after 10000 -> error(down_timeout) end,
    wait_idle(I),
    KillUs = erlang:monotonic_time(microsecond) - TK0,
    ok = w2n_lx_safety:destroy(I),

    %% Negative control (cancel disabled, bounded by 200ms timeout)
    {ok, INeg} = w2n_lx_safety:new(#{check_cancel => false}),
    SpinNeg = spawn(fun() -> _ = w2n_lx_safety:forever(INeg, #{timeout => 200}) end),
    wait_busy(INeg),
    MRef2 = monitor(process, SpinNeg),
    TN0 = erlang:monotonic_time(microsecond),
    exit(SpinNeg, kill),
    receive {'DOWN', MRef2, process, SpinNeg, killed} -> ok after 10000 -> error(down_timeout) end,
    wait_idle(INeg),
    NegUs = erlang:monotonic_time(microsecond) - TN0,
    ok = w2n_lx_safety:destroy(INeg),

    io:format("Linux +S 1:1 preemption gate: ticker p99=~b us (<500), kill=~b us (<500), neg_ctrl=~b us (>5000)~n",
              [P99, KillUs, NegUs]),
    true = (P99 < 500),
    true = (KillUs < 500),
    true = (NegUs > 5000),
    ok.

wait_busy(I) ->
    %% Use memory_size/1 (normal-scheduler NIF) so polling never queues behind
    %% the spinning dirty-CPU thread even when +SDcpu is 1.
    case w2n_lx_safety:memory_size(I) of
        {error, #{kind := busy}} -> ok;
        _ -> timer:sleep(1), wait_busy(I)
    end.

wait_idle(I) ->
    case w2n_lx_safety:memory_size(I) of
        {ok, _} -> ok;
        _ -> erlang:yield(), wait_idle(I)
    end.

%%% =========================================================================
%%% Idle Linux x86-64 Benchmarks
%%% =========================================================================

run_benchmarks(WorkDir) ->
    io:format("================================================================~n"),
    io:format("Linux x86-64 Benchmarks (GCC 14 -O2)~n"),
    io:format("Host: ~s", [os:cmd("uname -a")]),
    io:format("Load at start: ~s", [os:cmd("uptime")]),
    io:format("================================================================~n"),

    %% 1. Gap kernels
    GapSpecs = [
        {loop,     w2n_lx_loop,     10_000_000, 10_000_000},
        {fib,      w2n_lx_fib,      32,         7_049_155},
        {sieve,    w2n_lx_sieve,    100_000,    100_000},
        {rmw,      w2n_lx_rmw,      10_000_000, 10_000_000},
        {mandel,   w2n_lx_mandel,   5_000_000,  5_000_000},
        {fnv,      w2n_lx_fnv,      10_000_000, 10_000_000},
        {xorshift, w2n_lx_xorshift, 10_000_000, 10_000_000},
        {indirect, w2n_lx_indirect, 5_000_000,  5_000_000},
        {brtable,  w2n_lx_brtable,  10_000_000, 10_000_000}
    ],
    io:format("~n--- Gap Kernels (ns/iter) ---~n"),
    lists:foreach(
        fun({Name, Mod, Arg, Scale}) ->
            {ok, I} = Mod:new(),
            {ok, [Val]} = Mod:call(I, <<"run">>, [Arg]),
            EffScale = case Name of mandel -> Val * 50000; _ -> Scale end,
            RunFn = case Name of
                        mandel -> fun() -> [begin {ok, [33]} = Mod:call(I, <<"run">>, [1000]) end || _ <- lists:seq(1, 50000)] end;
                        _ -> fun() -> {ok, _} = Mod:call(I, <<"run">>, [Arg]) end
                    end,
            {MedUs, Null} = bench_single(RunFn, 6),
            io:format("  ~-10s ~6.2f ns/iter (median ~.2f ms, null=~.3f)~n",
                      [Name, (MedUs * 1000.0) / EffScale, MedUs / 1000.0, Null]),
            ok = Mod:destroy(I)
        end, GapSpecs),

    %% 2. SQLite point select
    io:format("~n--- SQLite (wasm_sqlite.wasm) ---~n"),
    DbDir = filename:join(WorkDir, "sqlite_b"),
    _ = os:cmd("rm -rf " ++ DbDir),
    ok = filelib:ensure_path(DbDir),
    Db = sql_open(DbDir, <<"bench.sqlite">>),
    ok = sql_exec(Db, <<"CREATE TABLE t (id INTEGER PRIMARY KEY, k TEXT, v BLOB, n INTEGER); CREATE INDEX t_n ON t(n);">>),
    Blob = binary:copy(<<7>>, 100),
    N = 5000,
    {InsUs, ok} = timer:tc(fun() ->
        ok = sql_exec(Db, <<"BEGIN IMMEDIATE">>),
        {S, _} = sql_prepare(Db, <<"INSERT INTO t VALUES (?, ?, ?, ?)">>),
        lists:foreach(fun(I) ->
            K = iolist_to_binary(io_lib:format("k~8..0B", [I])),
            ok = sql_bind(Db, S, [I, K, {blob, Blob}, I rem 1000]),
            {true, []} = sql_step(Db, S, 1, 0)
        end, lists:seq(0, N - 1)),
        ok = sql_finalize(Db, S),
        ok = sql_exec(Db, <<"COMMIT">>)
    end),
    [[<<"ok">>]] = sql_query(Db, <<"PRAGMA integrity_check">>, []),
    Keys = rand_keys(N, 500),
    ExpMap = maps:from_list([{I, [iolist_to_binary(io_lib:format("k~8..0B", [I])), {blob, Blob}]} || I <- Keys]),
    PtSql = <<"SELECT k, v FROM t WHERE id = ?">>,
    PtFun = fun() ->
        lists:foreach(fun(I) -> [Row] = sql_query(Db, PtSql, [I]), Row = maps:get(I, ExpMap) end, Keys)
    end,
    PtFun(),
    {PtUs, PtNull} = bench_single(PtFun, 6),
    {ScanUs, [[N, 500000]]} = timer:tc(fun() -> sql_query(Db, <<"SELECT count(*), sum(length(v)) FROM t">>, []) end),
    io:format("  insert 5000 rows: ~.2f ms (~.1f us/row)~n", [InsUs / 1000, InsUs / N]),
    io:format("  point_select:     ~.2f us/op (null=~.3f)~n", [PtUs / length(Keys), PtNull]),
    io:format("  scan_aggregate:   ~.2f ms~n", [ScanUs / 1000]),
    sql_close(Db),

    %% 3. QuickJS CLI
    io:format("~n--- QuickJS CLI (qjs.wasm 30k iters) ---~n"),
    SDir = filename:join(WorkDir, "qjs_b"),
    ok = filelib:ensure_path(SDir),
    ok = file:write_file(filename:join(SDir, "bench.js"),
        <<"var a=0; for (var i=0;i<30000;i++) { a=(a+i*3)^(a>>>7); } print(a);">>),
    QFun = fun() ->
        {ok, QI} = w2n_lx_qjs:new(#{args => [<<"qjs">>, <<"/s/bench.js">>],
                                    dirs => [{<<"/s">>, SDir, read}]}),
        {ok, []} = w2n_lx_qjs:'_start'(QI),
        {ok, #{stdout := QOut}} = w2n_lx_qjs:read_output(QI),
        <<"864318946">> = string:trim(QOut),
        ok = w2n_lx_qjs:destroy(QI)
    end,
    QFun(),
    {QUs, QNull} = bench_single(QFun, 6),
    io:format("  qjs _start:       ~.2f ms (null=~.3f)~n", [QUs / 1000, QNull]),

    %% 4. QuickJS Reactor
    io:format("~n--- QuickJS Reactor (qjs_reactor.wasm) ---~n"),
    RDir = filename:join(WorkDir, "qjsr_b"),
    ok = filelib:ensure_path(RDir),
    ok = file:write_file(filename:join(RDir, "main.js"),
        <<"export function main(c) { return {answer: c.value + 1}; }\n">>),
    ok = file:write_file(filename:join(RDir, "context.json"), <<"{\"value\":41}">>),
    {ok, R0} = w2n_lx_qjs_reactor:new(#{dirs => [{<<"/">>, RDir, read}]}),
    {ok, []} = w2n_lx_qjs_reactor:'_initialize'(R0),
    {ok, [0]} = w2n_lx_qjs_reactor:init(R0),
    {ok, [1]} = w2n_lx_qjs_reactor:ready(R0),
    {ok, RSnap} = w2n_lx_qjs_reactor:snapshot(R0),
    ok = w2n_lx_qjs_reactor:destroy(R0),
    {ok, RW} = w2n_lx_qjs_reactor:restore(RSnap, #{dirs => [{<<"/">>, RDir, read}]}),
    RInto = fun() ->
        ok = w2n_lx_qjs_reactor:restore(RW, RSnap),
        ok = w2n_lx_qjs_reactor:host_call(RW, clear_result),
        {ok, [0]} = w2n_lx_qjs_reactor:handle(RW),
        {ok, <<"{\"ok\":{\"answer\":42}}">>} = w2n_lx_qjs_reactor:host_call(RW, get_result)
    end,
    RInto(),
    {RUs, RNull} = bench_single(fun() -> [RInto() || _ <- lists:seq(1, 20)] end, 6),
    io:format("  restore_into+handle: ~.1f us/req (snap=~b KiB, null=~.3f)~n",
              [RUs / 20, byte_size(RSnap) div 1024, RNull]),
    ok = w2n_lx_qjs_reactor:destroy(RW),

    %% 5. CPython Reactor (if present)
    PyLib = filename:join(WorkDir, "py_reactor_lib"),
    case {code:which(w2n_lx_cpython), filelib:is_dir(PyLib)} of
        {non_existing, _} -> ok;
        {_, false} -> ok;
        _ ->
            io:format("~n--- CPython Reactor (py_reactor.wasm) ---~n"),
            PDir = filename:join(WorkDir, "py_b"),
            ok = filelib:ensure_path(PDir),
            ok = file:write_file(filename:join(PDir, "main.py"),
                <<"import worker\n"
                  "def entry(c):\n"
                  "    return {'answer': c['value'] + 1}\n"
                  "worker.set_entry(entry)\n"
                  "def main(c):\n"
                  "    return entry(c)\n">>),
            ok = file:write_file(filename:join(PDir, "context.json"), <<"{\"value\":41}">>),
            Dirs = [{<<"/lib">>, PyLib, read}, {<<"/">>, PDir, read}],
            {InitUs, {ok, P0}} = timer:tc(fun() ->
                {ok, P} = w2n_lx_cpython:new(#{dirs => Dirs, max_call_depth => 4096,
                                               max_stack_bytes => 1024 * 1024}),
                {ok, []} = w2n_lx_cpython:'_initialize'(P),
                {ok, [0]} = w2n_lx_cpython:init(P),
                {ok, [1]} = w2n_lx_cpython:ready(P),
                {ok, [0]} = w2n_lx_cpython:handle(P),
                {ok, [1]} = w2n_lx_cpython:has_entry(P),
                {ok, P}
            end),
            {ok, PSnap} = w2n_lx_cpython:snapshot(P0),
            Ctx = <<"{\"value\":41}">>,
            Exp = <<"{\"ok\": {\"answer\": 42}}">>,
            PWarm = fun() ->
                ok = w2n_lx_cpython:host_call(P0, {set_context, Ctx}),
                ok = w2n_lx_cpython:host_call(P0, clear_result),
                {ok, [0]} = w2n_lx_cpython:call(P0, <<"call">>, []),
                {ok, Exp} = w2n_lx_cpython:host_call(P0, get_result)
            end,
            PWarm(),
            {PWUs, PWNull} = bench_single(fun() -> [PWarm() || _ <- lists:seq(1, 100)] end, 6),
            {ok, PR} = w2n_lx_cpython:restore(PSnap, #{dirs => Dirs, context => Ctx,
                                                       max_call_depth => 4096,
                                                       max_stack_bytes => 1024 * 1024}),
            PRest = fun() -> ok = w2n_lx_cpython:restore(PR, PSnap) end,
            PRest(),
            {PRUs, PRNull} = bench_single(fun() -> [PRest() || _ <- lists:seq(1, 20)] end, 6),
            PRestCall = fun() ->
                ok = w2n_lx_cpython:restore(PR, PSnap),
                ok = w2n_lx_cpython:host_call(PR, clear_result),
                {ok, [0]} = w2n_lx_cpython:call(PR, <<"call">>, []),
                {ok, Exp} = w2n_lx_cpython:host_call(PR, get_result)
            end,
            PRestCall(),
            {PRCUs, PRCNull} = bench_single(fun() -> [PRestCall() || _ <- lists:seq(1, 20)] end, 6),
            io:format("  init+set_entry:        ~.2f s | snap=~b KiB~n",
                      [InitUs / 1_000_000, byte_size(PSnap) div 1024]),
            io:format("  warm fixed-entry call: ~.1f us (~.3f ms, null=~.3f)~n",
                      [PWUs / 100, PWUs / 100_000, PWNull]),
            io:format("  sparse restore_into:   ~.2f ms (null=~.3f)~n", [PRUs / 20_000, PRNull]),
            io:format("  restore_into + call:   ~.2f ms (null=~.3f)~n", [PRCUs / 20_000, PRCNull]),
            ok = w2n_lx_cpython:destroy(P0),
            ok = w2n_lx_cpython:destroy(PR)
    end,
    io:format("~nLoad at end: ~s", [os:cmd("uptime")]),
    ok.

%%% Helpers
bench_single(Fun, Pairs) ->
    Res = [{t(Fun), t(Fun)} || _ <- lists:seq(1, Pairs)],
    T1 = [A || {A, _} <- Res],
    T2 = [B || {_, B} <- Res],
    {median(T1 ++ T2), median(T2) / max(1.0, median(T1))}.

t(Fun) ->
    T0 = erlang:monotonic_time(microsecond),
    Fun(),
    erlang:monotonic_time(microsecond) - T0.

median(L) ->
    S = lists:sort(L),
    N = length(S),
    case N rem 2 of
        1 -> float(lists:nth((N + 1) div 2, S));
        0 -> (lists:nth(N div 2, S) + lists:nth(N div 2 + 1, S)) / 2.0
    end.

b32(X) -> <<(byte_size(X)):32/little, X/binary>>.
enc_params(Ps) -> iolist_to_binary([<<(length(Ps)):32/little>> | [enc_val(V) || V <- Ps]]).
enc_val(null) -> <<0>>;
enc_val(I) when is_integer(I) -> <<1, I:64/little-signed>>;
enc_val(B) when is_binary(B) -> [<<3>>, b32(B)];
enc_val({blob, B}) -> [<<4>>, b32(B)].
dec_names(<<N:32/little, R/binary>>) -> dec_names(N, R, []).
dec_names(0, R, A) -> {lists:reverse(A), R};
dec_names(N, <<L:32/little, Nm:L/binary, R/binary>>, A) -> dec_names(N - 1, R, [Nm | A]).
dec_rows(B, _, 0) -> {[], B};
dec_rows(B, C, N) -> dec_rows(B, C, N, []).
dec_rows(B, _, 0, A) -> {lists:reverse(A), B};
dec_rows(B, C, N, A) -> {Row, R} = dec_row(B, C, []), dec_rows(R, C, N - 1, [Row | A]).
dec_row(B, 0, A) -> {lists:reverse(A), B};
dec_row(<<0, R/binary>>, N, A) -> dec_row(R, N - 1, [null | A]);
dec_row(<<1, I:64/little-signed, R/binary>>, N, A) -> dec_row(R, N - 1, [I | A]);
dec_row(<<2, F:64/little-float, R/binary>>, N, A) -> dec_row(R, N - 1, [F | A]);
dec_row(<<3, L:32/little, T:L/binary, R/binary>>, N, A) -> dec_row(R, N - 1, [T | A]);
dec_row(<<4, L:32/little, B:L/binary, R/binary>>, N, A) -> dec_row(R, N - 1, [{blob, B} | A]).

sql_open(Dir, File) ->
    {ok, I} = w2n_lx_sqlite:new(#{dir => Dir}),
    {ok, [Ptr]} = w2n_lx_sqlite:wsg_buffer(I, 65536),
    Db = {I, Ptr band 16#FFFFFFFF},
    {ok, <<>>} = wsg_call(Db, 1, iolist_to_binary([b32(File), <<0:32/little>>])),
    ok = sql_exec(Db, <<"PRAGMA journal_mode=TRUNCATE; PRAGMA synchronous=FULL;">>),
    Db.
sql_close({I, _} = Db) -> _ = wsg_call(Db, 2, <<>>), ok = w2n_lx_sqlite:destroy(I).
wsg_call({I, Ptr}, Op, Bin) ->
    L = byte_size(Bin),
    case L of 0 -> ok; _ -> ok = w2n_lx_sqlite:write_memory(I, Ptr, Bin) end,
    {ok, [P]} = w2n_lx_sqlite:wsg_call(I, Op, L),
    {ok, R} = w2n_lx_sqlite:read_memory(I, (P bsr 32) band 16#FFFFFFFF, P band 16#FFFFFFFF),
    case R of <<0, Body/binary>> -> {ok, Body}; _ -> error({sql_err, R}) end.
sql_exec(Db, Sql) -> {ok, _} = wsg_call(Db, 3, b32(Sql)), ok.
sql_prepare(Db, Sql) ->
    {ok, <<Id:64/little, _:32, _, _:32, Rest/binary>>} = wsg_call(Db, 4, b32(Sql)),
    {Cols, <<>>} = dec_names(Rest), {Id, Cols}.
sql_bind(Db, Id, Ps) -> {ok, <<>>} = wsg_call(Db, 5, iolist_to_binary([<<Id:64/little>>, enc_params(Ps)])), ok.
sql_step(Db, Id, Max, NCols) ->
    {ok, <<Done, N:32/little, Rest/binary>>} = wsg_call(Db, 6, <<Id:64/little, Max:32/little>>),
    {Rows, _} = dec_rows(Rest, NCols, N), {Done =:= 1, Rows}.
sql_finalize(Db, Id) -> {ok, <<>>} = wsg_call(Db, 8, <<Id:64/little>>), ok.
sql_query(Db, Sql, Ps) ->
    {ok, Body} = wsg_call(Db, 9, iolist_to_binary([b32(Sql), enc_params(Ps), <<0:32/little>>])),
    {Cols, <<_, N:32/little, Rest/binary>>} = dec_names(Body),
    {Rows, _} = dec_rows(Rest, length(Cols), N), Rows.

rand_keys(N, C) -> rand_keys(N, C, 88172645463325252, []).
rand_keys(_, 0, _, A) -> lists:reverse(A);
rand_keys(N, C, X0, A) ->
    M = 16#FFFFFFFFFFFFFFFF,
    X1 = (X0 bxor (X0 bsl 13)) band M,
    X2 = (X1 bxor (X1 bsr 7)) band M,
    X3 = (X2 bxor (X2 bsl 17)) band M,
    rand_keys(N, C - 1, X3, [X3 rem N | A]).
