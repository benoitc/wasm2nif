%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0

-module(wasm2nif_core_SUITE).
-moduledoc """
Core compiler, runtime, traps, fuel, timeout, `+S 1:1` preemption gate,
sharded build, and direct NIF wrapper tests.
""".

-compile([export_all, nowarn_export_all]).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

all() ->
    [gap_kernels_bit_for_bit,
     traps_and_errors,
     fuel_and_timeout,
     call_stack_guard,
     concurrent_busy_guard,
     memory_rw_and_grow,
     snapshot_and_restore,
     multi_value_and_tail_calls,
     preemption_and_instant_kill,
     negative_kill_without_cancel,
     sharded_build_matches_single,
     compiler_timeout_single_and_sharded,
     host_lifecycle_shared_resource_and_errors].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm),
    TmpDir = filename:join(?config(priv_dir, Config), "w2n_core"),
    ok = filelib:ensure_path(TmpDir),
    [{out_dir, TmpDir} | Config].

end_per_suite(_Config) -> ok.

%%% ---------------------------------------------------- gap.erl bit-for-bit ---

gap_kernels_bit_for_bit(Config) ->
    OutDir = ?config(out_dir, Config),
    Kernels = [
        {gap_loop, loop_wat(), <<"bench">>, [100000]},
        {gap_fib, fib_wat(), <<"fib">>, [25]},
        {gap_sieve, sieve_wat(), <<"sieve">>, [100000]},
        {gap_rmw, rmw_wat(), <<"rmw">>, [65536 * 4]},
        {gap_mandel, mandel_wat(), <<"mandel">>, [100, 100, 64]},
        {gap_fnv, fnv_wat(), <<"fnv">>, [100000]},
        {gap_xorshift, xorshift_wat(), <<"xs">>, [100000]},
        {gap_indirect, indirect_wat(), <<"ind">>, [100000]},
        {gap_brtable, brtable_wat(), <<"brt">>, [100000]}
    ],
    lists:foreach(
        fun({Mod, Wat, Export, Args}) ->
                %% Reference result from pure-Erlang erlang_wasm (`wasm_exec`).
                {ok, RefM} = wasm:compile({wat, Wat}),
                {ok, RefI} = wasm:instantiate(RefM, #{}),
                {ok, RefRes} = wasm:call(RefI, Export, Args),
                ok = wasm:destroy(RefI),

                %% Compiled C11 NIF result from wasm2nif.
                {ok, _} = wasm2nif:compile({wat, Wat}, Mod,
                                           #{out_dir => OutDir, load => true}),
                {ok, Inst} = Mod:new(),
                {ok, NifRes} = Mod:call(Inst, Export, Args),
                ?assertEqual(RefRes, NifRes),

                %% Also verify direct typed Erlang wrapper matches.
                {ok, DirectRes} = apply(Mod, binary_to_atom(Export), [Inst | Args]),
                case Mod of
                    gap_rmw ->
                        %% rmw mutates memory between calls, so compare on fresh inst.
                        {ok, Inst2} = Mod:new(),
                        {ok, DirectRes2} = apply(Mod, binary_to_atom(Export), [Inst2 | Args]),
                        ?assertEqual(RefRes, DirectRes2),
                        ok = Mod:destroy(Inst2);
                    _ ->
                        ?assertEqual(RefRes, DirectRes)
                end,
                ok = Mod:destroy(Inst)
        end, Kernels).

%%% ------------------------------------------------------ traps and errors ---

traps_and_errors(Config) ->
    OutDir = ?config(out_dir, Config),
    Wat = <<"(module
      (type $t0 (func (result i32)))
      (type $t1 (func (param i32) (result i32)))
      (memory 1)
      (table 2 funcref)
      (elem (i32.const 0) $f0)
      (func $f0 (type $t0) (i32.const 42))
      (func (export \"unreach\") (unreachable))
      (func (export \"div_s\") (param i32 i32) (result i32)
        (i32.div_s (local.get 0) (local.get 1)))
      (func (export \"rem_s\") (param i32 i32) (result i32)
        (i32.rem_s (local.get 0) (local.get 1)))
      (func (export \"oob_load\") (param i32) (result i32)
        (i32.load (local.get 0)))
      (func (export \"ind_call\") (param i32) (result i32)
        (call_indirect (type $t0) (local.get 0)))
      (func (export \"ind_bad_type\") (result i32)
        (call_indirect (type $t1) (i32.const 7) (i32.const 0)))
      (func (export \"trunc_s\") (param f64) (result i32)
        (i32.trunc_f64_s (local.get 0)))
    )">>,
    {ok, _} = wasm2nif:compile({wat, Wat}, w2n_traps_t,
                               #{out_dir => OutDir, load => true}),
    {ok, I} = w2n_traps_t:new(),
    ?assertMatch({error, #{class := trap, kind := unreachable}},
                 w2n_traps_t:unreach(I)),
    ?assertMatch({error, #{class := trap, kind := integer_divide_by_zero}},
                 w2n_traps_t:div_s(I, 10, 0)),
    ?assertMatch({error, #{class := trap, kind := integer_overflow}},
                 w2n_traps_t:div_s(I, -2147483648, -1)),
    ?assertEqual({ok, [0]}, w2n_traps_t:rem_s(I, -2147483648, -1)),
    ?assertMatch({error, #{class := trap, kind := out_of_bounds_memory_access}},
                 w2n_traps_t:oob_load(I, 65533)),
    ?assertEqual({ok, [42]}, w2n_traps_t:ind_call(I, 0)),
    ?assertMatch({error, #{class := trap, kind := uninitialized_element}},
                 w2n_traps_t:ind_call(I, 1)),
    ?assertMatch({error, #{class := trap, kind := undefined_element}},
                 w2n_traps_t:ind_call(I, 2)),
    ?assertMatch({error, #{class := trap, kind := indirect_call_type_mismatch}},
                 w2n_traps_t:ind_bad_type(I)),
    ?assertMatch({error, #{class := trap, kind := invalid_conversion_to_integer}},
                 w2n_traps_t:trunc_s(I, {nan, 0, 16#8000000000000})),
    ?assertMatch({error, #{class := trap, kind := integer_overflow}},
                 w2n_traps_t:trunc_s(I, infinity)),
    %% Instance remains usable after traps!
    ?assertEqual({ok, [42]}, w2n_traps_t:ind_call(I, 0)),
    ok = w2n_traps_t:destroy(I),
    ?assertMatch({error, #{class := trap, kind := destroyed}},
                 w2n_traps_t:ind_call(I, 0)).

%%% ------------------------------------------------------ fuel and timeout ---

fuel_and_timeout(Config) ->
    OutDir = ?config(out_dir, Config),
    Wat = <<"(module
      (func (export \"spin\") (param $n i32) (result i32)
        (local $i i32)
        (block $d (loop $l
          (br_if $d (i32.ge_u (local.get $i) (local.get $n)))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br $l)))
        (local.get $i))
      (func (export \"forever\") (loop $l (br $l)))
    )">>,
    {ok, _} = wasm2nif:compile({wat, Wat}, w2n_budget_t,
                               #{out_dir => OutDir, load => true}),
    {ok, I} = w2n_budget_t:new(),
    ?assertEqual({ok, [100]}, w2n_budget_t:spin(I, 100, #{fuel => 500})),
    ?assertMatch({error, #{class := exhaustion, kind := out_of_fuel}},
                 w2n_budget_t:spin(I, 10000, #{fuel => 100})),
    {T, Res} = timer:tc(fun() -> w2n_budget_t:forever(I, #{timeout => 25}) end),
    ?assertMatch({error, #{class := exhaustion, kind := timeout}}, Res),
    ?assert(T >= 20000 andalso T < 200000),
    ok = w2n_budget_t:destroy(I).

%%% ------------------------------------------------------ call stack guard ---

call_stack_guard(Config) ->
    OutDir = ?config(out_dir, Config),
    Wat = <<"(module
      (func $rec (export \"rec\") (param $n i32) (result i32)
        (if (result i32) (i32.eqz (local.get $n))
          (then (i32.const 0))
          (else (i32.add (i32.const 1)
                         (call $rec (i32.sub (local.get $n) (i32.const 1)))))))
    )">>,
    {ok, _} = wasm2nif:compile({wat, Wat}, w2n_stack_t,
                               #{out_dir => OutDir, load => true}),
    {ok, I} = w2n_stack_t:new(#{max_call_depth => 100}),
    ?assertEqual({ok, [50]}, w2n_stack_t:rec(I, 50)),
    ?assertMatch({error, #{class := exhaustion, kind := call_stack_exhausted}},
                 w2n_stack_t:rec(I, 500)),
    %% Depth counter must reset cleanly after stack trap.
    ?assertEqual({ok, [50]}, w2n_stack_t:rec(I, 50)),
    ok = w2n_stack_t:destroy(I).

%%% ------------------------------------------------- concurrent BUSY guard ---

concurrent_busy_guard(Config) ->
    OutDir = ?config(out_dir, Config),
    Wat = <<"(module
      (func (export \"forever\") (loop $l (br $l)))
      (func (export \"ping\") (result i32) (i32.const 7))
    )">>,
    {ok, _} = wasm2nif:compile({wat, Wat}, w2n_busy_t,
                               #{out_dir => OutDir, load => true}),
    {ok, I} = w2n_busy_t:new(),
    Parent = self(),
    Spinner = spawn(fun() ->
        Parent ! started,
        _ = w2n_busy_t:forever(I)
    end),
    receive started -> ok end,
    timer:sleep(10),
    ?assertMatch({error, #{class := trap, kind := busy}}, w2n_busy_t:ping(I)),
    MRef = monitor(process, Spinner),
    K0 = erlang:monotonic_time(microsecond),
    exit(Spinner, kill),
    receive {'DOWN', MRef, process, Spinner, killed} -> ok after 2000 -> ct:fail(spinner_stuck) end,
    ?assertEqual({ok, [7]}, wait_ping(w2n_busy_t, I, 50000)),
    KUs = erlang:monotonic_time(microsecond) - K0,
    ?assert(KUs < 5000),
    ok = w2n_busy_t:destroy(I).

wait_ping(Mod, I, MaxUs) ->
    Deadline = erlang:monotonic_time(microsecond) + MaxUs,
    wait_ping_loop(Mod, I, Deadline).

wait_ping_loop(Mod, I, Deadline) ->
    case Mod:ping(I) of
        {error, #{kind := busy}} ->
            case erlang:monotonic_time(microsecond) > Deadline of
                true -> {error, still_busy};
                false -> wait_ping_loop(Mod, I, Deadline)
            end;
        Other -> Other
    end.

%%% ----------------------------------------------------- memory rw & grow ---

memory_rw_and_grow(Config) ->
    OutDir = ?config(out_dir, Config),
    Wat = <<"(module
      (memory 1 4)
      (func (export \"grow\") (param i32) (result i32) (memory.grow (local.get 0)))
      (func (export \"size\") (result i32) (memory.size))
      (func (export \"load32\") (param i32) (result i32) (i32.load (local.get 0)))
    )">>,
    {ok, _} = wasm2nif:compile({wat, Wat}, w2n_mem_t,
                               #{out_dir => OutDir, load => true}),
    {ok, I} = w2n_mem_t:new(#{max_memory_pages => 3}),
    ?assertEqual({ok, 1}, w2n_mem_t:memory_size(I)),
    ok = w2n_mem_t:write_memory(I, 16, <<16#78, 16#56, 16#34, 16#12>>),
    ?assertEqual({ok, [16#12345678]}, w2n_mem_t:load32(I, 16)),
    ?assertEqual({ok, <<16#78, 16#56, 16#34, 16#12>>}, w2n_mem_t:read_memory(I, 16, 4)),
    ?assertEqual({ok, [1]}, w2n_mem_t:grow(I, 2)),
    ?assertEqual({ok, 3}, w2n_mem_t:memory_size(I)),
    %% Respects max_memory_pages => 3 even though module max is 4.
    ?assertEqual({ok, [-1]}, w2n_mem_t:grow(I, 1)),
    ok = w2n_mem_t:destroy(I).

%%% --------------------------------------------------- snapshot & restore ---

snapshot_and_restore(Config) ->
    OutDir = ?config(out_dir, Config),
    Wat = <<"(module
      (memory 4)
      (global $g (mut i32) (i32.const 10))
      (func (export \"bump\") (param $addr i32) (param $val i32) (result i32)
        (global.set $g (i32.add (global.get $g) (i32.const 1)))
        (i32.store (local.get $addr) (local.get $val))
        (global.get $g))
      (func (export \"get_g\") (result i32) (global.get $g))
      (func (export \"load\") (param i32) (result i32) (i32.load (local.get 0)))
    )">>,
    {ok, _} = wasm2nif:compile({wat, Wat}, w2n_snap_t,
                               #{out_dir => OutDir, load => true}),
    {ok, I1} = w2n_snap_t:new(),
    ?assertEqual({ok, [11]}, w2n_snap_t:bump(I1, 4096, 16#CAFEBABE)),
    {ok, Snap} = w2n_snap_t:snapshot(I1),
    %% Sparse 4 KiB snapshot of 256 KiB memory with only 1 dirty 4 KiB chunk is tiny!
    ?assert(byte_size(Snap) < 8192),
    %% Mutate I1 after snapshot, then restore I1 and also restore into fresh I2.
    ?assertEqual({ok, [12]}, w2n_snap_t:bump(I1, 4096, 999)),
    ?assertEqual({ok, [12]}, w2n_snap_t:get_g(I1)),
    ok = w2n_snap_t:restore(I1, Snap),
    ?assertEqual({ok, [11]}, w2n_snap_t:get_g(I1)),
    ?assertEqual({ok, [-889275714]}, w2n_snap_t:load(I1, 4096)),

    {ok, I2} = w2n_snap_t:restore(Snap, #{}),
    ?assertEqual({ok, [11]}, w2n_snap_t:get_g(I2)),
    ?assertEqual({ok, [-889275714]}, w2n_snap_t:load(I2, 4096)),
    ok = w2n_snap_t:destroy(I1),
    ok = w2n_snap_t:destroy(I2).

%%% --------------------------------------------- multi-value & tail calls ---

multi_value_and_tail_calls(Config) ->
    OutDir = ?config(out_dir, Config),
    Wat = <<"(module
      (func $swap (export \"swap\") (param i32 i64) (result i64 i32)
        (local.get 1) (local.get 0))
      (func $even (export \"even\") (param $n i32) (result i32)
        (if (result i32) (i32.eqz (local.get $n))
          (then (i32.const 1))
          (else (return_call $odd (i32.sub (local.get $n) (i32.const 1))))))
      (func $odd (export \"odd\") (param $n i32) (result i32)
        (if (result i32) (i32.eqz (local.get $n))
          (then (i32.const 0))
          (else (return_call $even (i32.sub (local.get $n) (i32.const 1))))))
      (func $self_sum (export \"self_sum\") (param $n i32) (param $acc i32) (result i32)
        (if (result i32) (i32.eqz (local.get $n))
          (then (local.get $acc))
          (else (return_call $self_sum
                  (i32.sub (local.get $n) (i32.const 1))
                  (i32.add (local.get $acc) (local.get $n))))))
    )">>,
    {ok, _} = wasm2nif:compile({wat, Wat}, w2n_mv_tail_t,
                               #{out_dir => OutDir, load => true}),
    {ok, I} = w2n_mv_tail_t:new(#{max_call_depth => 32}),
    ?assertEqual({ok, [99, 7]}, w2n_mv_tail_t:swap(I, 7, 99)),
    %% 100,000 mutual tail calls with max_call_depth = 32 proves O(1) stack!
    ?assertEqual({ok, [1]}, w2n_mv_tail_t:even(I, 100000)),
    ?assertEqual({ok, [0]}, w2n_mv_tail_t:even(I, 100001)),
    ?assertEqual({ok, [50005000]}, w2n_mv_tail_t:self_sum(I, 10000, 0)),
    ok = w2n_mv_tail_t:destroy(I).

%%% ------------------------------------ preemption + instant kill (+S 1:1) ---

preemption_and_instant_kill(Config) ->
    OutDir = ?config(out_dir, Config),
    Wat = <<"(module
      (func (export \"forever\") (loop $l (br $l)))
      (func (export \"ping\") (result i32) (i32.const 42))
    )">>,
    {ok, _} = wasm2nif:compile({wat, Wat}, w2n_preempt_t,
                               #{out_dir => OutDir, load => true}),
    %% Run the exact `+S 1:1` gate in a child BEAM node with 1 normal scheduler!
    {ok, {P99Us, KillUs}} = run_preempt_child(OutDir, w2n_preempt_t, true),
    ct:pal("Preemption gate (+S 1:1): ticker p99 = ~p us, kill latency = ~p us",
           [P99Us, KillUs]),
    ?assert(P99Us < 500),
    ?assert(KillUs < 500).

negative_kill_without_cancel(Config) ->
    OutDir = ?config(out_dir, Config),
    Wat = <<"(module
      (func (export \"forever\") (loop $l (br $l)))
      (func (export \"ping\") (result i32) (i32.const 42))
    )">>,
    {ok, _} = wasm2nif:compile({wat, Wat}, w2n_nocancel_t,
                               #{out_dir => OutDir, load => true}),
    %% With check_cancel => false, exit(Pid, kill) MUST NOT abort within 500 us
    %% (proving the kill gate cannot pass vacuously).
    {ok, {_P99Us, KillUs}} = run_preempt_child(OutDir, w2n_nocancel_t, false),
    ct:pal("Negative kill control (cancel disabled): kill latency = ~p us (expected > 5000 us)",
           [KillUs]),
    ?assert(KillUs > 5000).

run_preempt_child(OutDir, Mod, CancelEnabled) ->
    Erl = case os:getenv("BINDIR") of
              false -> os:find_executable("erl");
              BinDir ->
                  Cand = filename:join(BinDir, "erlexec"),
                  case filelib:is_regular(Cand) of
                      true -> Cand;
                      false -> os:find_executable("erl")
                  end
          end,
    FuelArg = case CancelEnabled of
                  true -> "infinity";
                  false -> "300000000"
              end,
    Expr = lists:flatten(io_lib:format(
        "{ok, I} = ~p:new(#{check_cancel => ~p}), "
        "Self = self(), "
        "Spin = spawn(fun() -> Self ! running, _ = ~p:forever(I, #{fuel => ~s}) end), "
        "receive running -> ok end, "
        "timer:sleep(10), "
        "Pong = spawn_link(fun Loop() -> receive {ping, P} -> P ! pong, Loop() end end), "
        "Lats = lists:sort([begin T0 = erlang:monotonic_time(microsecond), "
        "  Pong ! {ping, self()}, receive pong -> ok end, "
        "  erlang:monotonic_time(microsecond) - T0 end || _ <- lists:seq(1, 500)]), "
        "P99 = lists:nth(495, Lats), "
        "MRef = monitor(process, Spin), "
        "K0 = erlang:monotonic_time(microsecond), "
        "exit(Spin, kill), "
        "receive {'DOWN', MRef, process, Spin, killed} -> ok after 10000 -> halt(2) end, "
        "Wait = fun W() -> case ~p:memory_size(I) of {error, #{kind := busy}} -> erlang:yield(), W(); _ -> ok end end, "
        "ok = Wait(), "
        "KUs = erlang:monotonic_time(microsecond) - K0, "
        "ok = ~p:destroy(I), "
        "io:format(\"RESULT:~~p:~~p~~n\", [P99, KUs]), "
        "halt(0).",
        [Mod, CancelEnabled, Mod, FuelArg, Mod, Mod])),
    Port = open_port({spawn_executable, Erl},
                     [{args, ["+S", "1:1", "-noshell", "-pa", OutDir, "-eval", Expr]},
                      binary, exit_status, stderr_to_stdout]),
    Out = collect_out(Port, []),
    case re:run(Out, <<"RESULT:([0-9]+):([0-9]+)">>, [{capture, all_but_first, list}]) of
        {match, [P99S, KS]} ->
            {ok, {list_to_integer(P99S), list_to_integer(KS)}};
        nomatch ->
            ct:fail({preempt_child_failed, Out})
    end.

collect_out(Port, Acc) ->
    receive
        {Port, {data, D}} -> collect_out(Port, [D | Acc]);
        {Port, {exit_status, _}} -> iolist_to_binary(lists:reverse(Acc))
    end.

%%% ---------------------------------------------- sharded multi-file build ---

sharded_build_matches_single(Config) ->
    OutDir = ?config(out_dir, Config),
    Wat = indirect_wat(),
    {ok, Info} = wasm2nif:compile({wat, Wat}, w2n_sharded_t,
                                  #{out_dir => OutDir, shards => 3, load => true}),
    ?assertEqual(3, maps:get(shards, Info)),
    {ok, I} = w2n_sharded_t:new(),
    {ok, [R]} = w2n_sharded_t:ind(I, 10000),
    {ok, RefM} = wasm:compile({wat, Wat}),
    {ok, RefI} = wasm:instantiate(RefM, #{}),
    {ok, [RefR]} = wasm:call(RefI, <<"ind">>, [10000]),
    ?assertEqual(RefR, R),
    ok = wasm:destroy(RefI),
    ok = w2n_sharded_t:destroy(I).

%%% ---------------------------------------------- compiler timeout & cleanup ---

compiler_timeout_single_and_sharded(Config) ->
    BaseDir = filename:join(?config(priv_dir, Config), "cc_timeout_test"),
    ok = filelib:ensure_path(BaseDir),

    %% 1. Fake compiler that writes a partial output file, prints diagnostics,
    %%    records its PID, and then hangs indefinitely.
    HangCC = filename:join(BaseDir, "fake_hang_cc.sh"),
    PidLog = filename:join(BaseDir, "hang_pids.txt"),
    HangScript = io_lib:format(
        "#!/bin/sh\n"
        "echo $$ >> '~s'\n"
        "out=''\n"
        "while [ $# -gt 0 ]; do\n"
        "  if [ \"$1\" = '-o' ]; then out=\"$2\"; shift 2; continue; fi\n"
        "  shift\n"
        "done\n"
        "if [ -n \"$out\" ]; then echo partial > \"$out\"; fi\n"
        "echo 'fake-cc-hanging'\n"
        "exec sleep 60\n",
        [PidLog]),
    ok = file:write_file(HangCC, HangScript),
    ok = file:change_mode(HangCC, 8#755),

    %% Case A: single-file fast path timeout.
    SingleDir = filename:join(BaseDir, "single"),
    ok = filelib:ensure_path(SingleDir),
    {ok, ResA, ElapsedA, MailboxA} = run_bounded_compile(
        fun() ->
            wasm2nif:compile({wat, loop_wat()}, w2n_hang_single, #{
                out_dir => SingleDir,
                c_dir => SingleDir,
                so_dir => SingleDir,
                shards => 1,
                cc => HangCC,
                cc_timeout => 200
            })
        end, 3000),
    ?assertMatch({error, {cc_timeout, 200, _}}, ResA),
    ?assert(ElapsedA < 2500),
    ?assertEqual([], MailboxA),
    ?assertEqual([], filelib:wildcard(filename:join(SingleDir, "*.tmp"))),
    ?assertEqual([], filelib:wildcard(filename:join(SingleDir, "*.so"))),
    assert_pids_dead(PidLog),
    _ = file:delete(PidLog),

    %% Case B: sharded parallel compilation timeout.
    ShardDir = filename:join(BaseDir, "sharded"),
    ok = filelib:ensure_path(ShardDir),
    {ok, ResB, ElapsedB, MailboxB} = run_bounded_compile(
        fun() ->
            wasm2nif:compile({wat, indirect_wat()}, w2n_hang_sharded, #{
                out_dir => ShardDir,
                c_dir => ShardDir,
                so_dir => ShardDir,
                shards => 3,
                jobs => 3,
                cc => HangCC,
                cc_timeout => 250
            })
        end, 3000),
    ?assertMatch({error, {cc_timeout, 250, _}}, ResB),
    ?assert(ElapsedB < 2500),
    ?assertEqual([], MailboxB),
    ?assertEqual([], filelib:wildcard(filename:join(ShardDir, "*.o"))),
    ?assertEqual([], filelib:wildcard(filename:join(ShardDir, "*.tmp"))),
    ?assertEqual([], filelib:wildcard(filename:join(ShardDir, "*.so"))),
    assert_pids_dead(PidLog),
    _ = file:delete(PidLog),

    %% Case C: one shard fails fast while sibling shards hang; drain must
    %% terminate siblings instead of waiting forever.
    MixedCC = filename:join(BaseDir, "fake_mixed_cc.sh"),
    MixedPidLog = filename:join(BaseDir, "mixed_pids.txt"),
    MixedScript = io_lib:format(
        "#!/bin/sh\n"
        "echo $$ >> '~s'\n"
        "out=''\n"
        "src=''\n"
        "while [ $# -gt 0 ]; do\n"
        "  if [ \"$1\" = '-o' ]; then out=\"$2\"; shift 2; continue; fi\n"
        "  src=\"$1\"\n"
        "  shift\n"
        "done\n"
        "if [ -n \"$out\" ]; then echo partial > \"$out\"; fi\n"
        "case \"$src\" in\n"
        "  *_s0.c) echo 'boom' >&2; exit 1 ;;\n"
        "  *) exec sleep 60 ;;\n"
        "esac\n",
        [MixedPidLog]),
    ok = file:write_file(MixedCC, MixedScript),
    ok = file:change_mode(MixedCC, 8#755),

    MixedDir = filename:join(BaseDir, "mixed"),
    ok = filelib:ensure_path(MixedDir),
    {ok, ResC, ElapsedC, MailboxC} = run_bounded_compile(
        fun() ->
            wasm2nif:compile({wat, indirect_wat()}, w2n_mixed_sharded, #{
                out_dir => MixedDir,
                c_dir => MixedDir,
                so_dir => MixedDir,
                shards => 3,
                jobs => 3,
                cc => MixedCC,
                cc_timeout => 5000
            })
        end, 3000),
    ?assertMatch({error, {compile_shard_failed, _, {cc_failed, 1, _}}}, ResC),
    ?assert(ElapsedC < 2500),
    ?assertEqual([], MailboxC),
    ?assertEqual([], filelib:wildcard(filename:join(MixedDir, "*.o"))),
    ?assertEqual([], filelib:wildcard(filename:join(MixedDir, "*.tmp"))),
    assert_pids_dead(MixedPidLog),

    %% Case D: sharded .c -> .o succeeds, then link step hangs; both .o and
    %% .so.tmp files must be removed cleanly on link timeout.
    LinkHangCC = filename:join(BaseDir, "fake_link_hang_cc.sh"),
    LinkPidLog = filename:join(BaseDir, "link_pids.txt"),
    LinkScript = io_lib:format(
        "#!/bin/sh\n"
        "is_compile=0\n"
        "out=''\n"
        "while [ $# -gt 0 ]; do\n"
        "  if [ \"$1\" = '-c' ]; then is_compile=1; shift; continue; fi\n"
        "  if [ \"$1\" = '-o' ]; then out=\"$2\"; shift 2; continue; fi\n"
        "  shift\n"
        "done\n"
        "if [ -n \"$out\" ]; then echo partial > \"$out\"; fi\n"
        "if [ \"$is_compile\" = '1' ]; then exit 0; fi\n"
        "echo $$ >> '~s'\n"
        "trap '' TERM\n"
        "exec sleep 60\n",
        [LinkPidLog]),
    ok = file:write_file(LinkHangCC, LinkScript),
    ok = file:change_mode(LinkHangCC, 8#755),

    LinkDir = filename:join(BaseDir, "link_hang"),
    ok = filelib:ensure_path(LinkDir),
    {ok, ResD, ElapsedD, MailboxD} = run_bounded_compile(
        fun() ->
            wasm2nif:compile({wat, indirect_wat()}, w2n_link_hang, #{
                out_dir => LinkDir,
                c_dir => LinkDir,
                so_dir => LinkDir,
                shards => 3,
                jobs => 3,
                cc => LinkHangCC,
                cc_timeout => 250
            })
        end, 3000),
    ?assertMatch({error, {cc_timeout, 250, _}}, ResD),
    ?assert(ElapsedD < 2500),
    ?assertEqual([], MailboxD),
    ?assertEqual([], filelib:wildcard(filename:join(LinkDir, "*.o"))),
    ?assertEqual([], filelib:wildcard(filename:join(LinkDir, "*.tmp"))),
    ?assertEqual([], filelib:wildcard(filename:join(LinkDir, "*.so"))),
    assert_pids_dead(LinkPidLog),

    %% Case E: invalid cc_timeout option rejected cleanly.
    ?assertMatch({error, {invalid_option, cc_timeout, 0}},
                 wasm2nif:compile({wat, loop_wat()}, w2n_bad_to, #{
                     out_dir => SingleDir,
                     cc_timeout => 0
                 })).

%%% ----------------------------- host_on_load / host_ctl / host_init errors ---

host_lifecycle_shared_resource_and_errors(Config) ->
    Dir = filename:join(?config(priv_dir, Config), "host_lifecycle"),
    ok = filelib:ensure_path(Dir),

    %% 1. C host header registering a shared ErlNifResourceType in host_on_load,
    %%    exposing module-level host_ctl/1, freeing priv in host_unload, and
    %%    reporting custom error messages via w2n_set_host_err in host_init.
    HostHdr = filename:join(Dir, "test_box_host.h"),
    HostCode = <<
        "#ifndef TEST_BOX_HOST_H\n"
        "#define TEST_BOX_HOST_H\n"
        "#include \"wasm2nif_rt.h\"\n"
        "typedef struct { int64_t val; } test_box_t;\n"
        "typedef struct { ErlNifResourceType *box_res; } test_priv_t;\n"
        "typedef struct { test_box_t *box; } test_inst_host_t;\n"
        "static void test_box_dtor(ErlNifEnv *env, void *obj) { (void)env; (void)obj; }\n"
        "static int test_on_load(ErlNifEnv *env, void **priv, ERL_NIF_TERM info) {\n"
        "    (void)info;\n"
        "    test_priv_t *p = (test_priv_t *)calloc(1, sizeof(test_priv_t));\n"
        "    if (!p) return -1;\n"
        "    p->box_res = enif_open_resource_type(env, NULL, \"test_shared_box\",\n"
        "                                         test_box_dtor, ERL_NIF_RT_CREATE, NULL);\n"
        "    if (!p->box_res) { free(p); return -1; }\n"
        "    *priv = p;\n"
        "    return 0;\n"
        "}\n"
        "static void test_on_unload(ErlNifEnv *env, void *priv) {\n"
        "    (void)env;\n"
        "    free(priv);\n"
        "}\n"
        "static ERL_NIF_TERM test_host_ctl(ErlNifEnv *env, void *priv, ERL_NIF_TERM arg) {\n"
        "    test_priv_t *p = (test_priv_t *)priv;\n"
        "    int arity; const ERL_NIF_TERM *el;\n"
        "    if (!p || !enif_get_tuple(env, arg, &arity, &el) || arity != 2) return enif_make_badarg(env);\n"
        "    char cmd[32];\n"
        "    if (!enif_get_atom(env, el[0], cmd, sizeof(cmd), ERL_NIF_LATIN1)) return enif_make_badarg(env);\n"
        "    if (strcmp(cmd, \"new_box\") == 0) {\n"
        "        ErlNifSInt64 init_v = 0;\n"
        "        if (!enif_get_int64(env, el[1], &init_v)) return enif_make_badarg(env);\n"
        "        test_box_t *b = (test_box_t *)enif_alloc_resource(p->box_res, sizeof(test_box_t));\n"
        "        if (!b) return enif_make_badarg(env);\n"
        "        __atomic_store_n(&b->val, (int64_t)init_v, __ATOMIC_RELEASE);\n"
        "        ERL_NIF_TERM term = enif_make_resource(env, b);\n"
        "        enif_release_resource(b);\n"
        "        return enif_make_tuple2(env, enif_make_atom(env, \"ok\"), term);\n"
        "    }\n"
        "    if (strcmp(cmd, \"get_box\") == 0) {\n"
        "        test_box_t *b = NULL;\n"
        "        if (!enif_get_resource(env, el[1], p->box_res, (void **)&b)) return enif_make_badarg(env);\n"
        "        int64_t cur = __atomic_load_n(&b->val, __ATOMIC_ACQUIRE);\n"
        "        return enif_make_tuple2(env, enif_make_atom(env, \"ok\"), enif_make_int64(env, cur));\n"
        "    }\n"
        "    return enif_make_badarg(env);\n"
        "}\n"
        "static void test_host_free(void *ptr) {\n"
        "    test_inst_host_t *h = (test_inst_host_t *)ptr;\n"
        "    if (!h) return;\n"
        "    if (h->box) enif_release_resource(h->box);\n"
        "    free(h);\n"
        "}\n"
        "static int test_host_init(w2n_rt_t *rt, ErlNifEnv *env, ERL_NIF_TERM opts) {\n"
        "    test_priv_t *p = (test_priv_t *)enif_priv_data(env);\n"
        "    ERL_NIF_TERM v;\n"
        "    test_box_t *b = NULL;\n"
        "    if (!p || !enif_get_map_value(env, opts, enif_make_atom(env, \"box\"), &v) ||\n"
        "        !enif_get_resource(env, v, p->box_res, (void **)&b)) {\n"
        "        w2n_set_host_err(rt, \"missing box\");\n"
        "        return -1;\n"
        "    }\n"
        "    test_inst_host_t *h = (test_inst_host_t *)calloc(1, sizeof(test_inst_host_t));\n"
        "    if (!h) { w2n_set_host_err(rt, \"oom\"); return -1; }\n"
        "    enif_keep_resource(b);\n"
        "    h->box = b;\n"
        "    rt->host = h;\n"
        "    rt->host_dtor = test_host_free;\n"
        "    return 0;\n"
        "}\n"
        "static inline uint32_t test_box_add(w2n_rt_t *rt, uint32_t delta) {\n"
        "    test_inst_host_t *h = (test_inst_host_t *)rt->host;\n"
        "    int64_t next = __atomic_add_fetch(&h->box->val, (int64_t)(int32_t)delta, __ATOMIC_ACQ_REL);\n"
        "    return (uint32_t)next;\n"
        "}\n"
        "#endif\n"
    >>,
    ok = file:write_file(HostHdr, HostCode),

    Wat = <<
        "(module\n"
        "  (import \"box\" \"add\" (func $add (param i32) (result i32)))\n"
        "  (memory (export \"memory\") 1)\n"
        "  (func (export \"bump\") (param i32) (result i32)\n"
        "    (call $add (local.get 0)))\n"
        ")\n"
    >>,
    Mod = w2n_test_box_host,
    {ok, _} = wasm2nif:compile({wat, Wat}, Mod, #{
        out_dir => Dir,
        c_dir => Dir,
        so_dir => Dir,
        load => true,
        host_headers => [HostHdr],
        host_on_load => "test_on_load",
        host_unload => "test_on_unload",
        host_ctl => "test_host_ctl",
        host_init => "test_host_init",
        host_imports => #{{<<"box">>, <<"add">>} => "test_box_add"}
    }),

    %% Allocate shared C resource via host_ctl/1 (no instance needed).
    {ok, BoxRef} = Mod:host_ctl({new_box, 10}),
    ?assertEqual({ok, 10}, Mod:host_ctl({get_box, BoxRef})),

    %% Two instances share BoxRef; state survives destroying Inst1.
    {ok, Inst1} = Mod:new(#{box => BoxRef}),
    {ok, Inst2} = Mod:new(#{box => BoxRef}),
    ?assertEqual({ok, [15]}, Mod:bump(Inst1, 5)),
    ?assertEqual({ok, [22]}, Mod:bump(Inst2, 7)),
    {ok, Snap} = Mod:snapshot(Inst1),
    ok = Mod:destroy(Inst1),
    ?assertEqual({ok, 22}, Mod:host_ctl({get_box, BoxRef})),
    ?assertEqual({ok, [25]}, Mod:bump(Inst2, 3)),

    %% host_init failure reports host_init_failed with rt->host_err (not memory_limit).
    ?assertMatch(
        {error, #{class := host, kind := host_init_failed, msg := <<"missing box">>}},
        Mod:new(#{})),
    ?assertMatch(
        {error, #{class := host, kind := host_init_failed, msg := <<"missing box">>}},
        Mod:restore(Snap, #{})),
    {ok, Inst3} = Mod:restore(Snap, #{box => BoxRef}),
    ?assertEqual({ok, [26]}, Mod:bump(Inst3, 1)),
    ok = Mod:destroy(Inst2),
    ok = Mod:destroy(Inst3),

    %% Unconfigured host_ctl returns structured no_host_ctl error.
    PlainMod = w2n_test_no_host_ctl,
    {ok, _} = wasm2nif:compile({wat, loop_wat()}, PlainMod, #{
        out_dir => Dir, c_dir => Dir, so_dir => Dir, load => true
    }),
    ?assertMatch(
        {error, #{class := link, kind := no_host_ctl}},
        PlainMod:host_ctl(anything)),

    %% Invalid C identifier in host hooks/imports rejected cleanly at compile time.
    ?assertMatch(
        {error, {invalid_c_ident, host_on_load, _}},
        wasm2nif:compile({wat, loop_wat()}, w2n_bad_hook, #{
            out_dir => Dir, host_on_load => "bad;fn()"
        })),
    ?assertMatch(
        {error, {invalid_c_ident, host_ctl, _}},
        wasm2nif:compile({wat, loop_wat()}, w2n_bad_hook2, #{
            out_dir => Dir, host_ctl => "123bad"
        })),
    ?assertMatch(
        {error, {invalid_c_ident, host_unload, _}},
        wasm2nif:compile({wat, loop_wat()}, w2n_bad_hook3, #{
            out_dir => Dir, host_unload => "bad-name"
        })),
    ?assertMatch(
        {error, {invalid_c_ident, host_init, _}},
        wasm2nif:compile({wat, loop_wat()}, w2n_bad_hook4, #{
            out_dir => Dir, host_init => ""
        })),
    ?assertMatch(
        {error, {invalid_c_ident, {host_import, {<<"box">>, <<"add">>}}, _}},
        wasm2nif:compile({wat, Wat}, w2n_bad_hook5, #{
            out_dir => Dir,
            host_imports => #{{<<"box">>, <<"add">>} => "bad fn"}
        })).

run_bounded_compile(Fun, OuterTimeoutMs) ->
    Parent = self(),
    {Pid, MRef} = spawn_monitor(fun() ->
        T0 = erlang:monotonic_time(millisecond),
        Res = Fun(),
        Elapsed = erlang:monotonic_time(millisecond) - T0,
        %% Give any late port/DOWN/cc_done messages 100 ms to surface.
        timer:sleep(100),
        Mailbox = drain_mailbox([]),
        Parent ! {compile_probe, self(), Res, Elapsed, Mailbox}
    end),
    receive
        {compile_probe, Pid, Res, Elapsed, Mailbox} ->
            erlang:demonitor(MRef, [flush]),
            {ok, Res, Elapsed, Mailbox};
        {'DOWN', MRef, process, Pid, Reason} ->
            ct:fail({compile_probe_crashed, Reason})
    after OuterTimeoutMs ->
        exit(Pid, kill),
        receive {'DOWN', MRef, process, Pid, _} -> ok after 1000 -> ok end,
        ct:fail({compiler_hung_past_outer_timeout, OuterTimeoutMs})
    end.

drain_mailbox(Acc) ->
    receive
        Msg -> drain_mailbox([Msg | Acc])
    after 0 ->
        lists:reverse(Acc)
    end.

assert_pids_dead(PidLog) ->
    case file:read_file(PidLog) of
        {ok, Bin} ->
            Pids = [binary_to_list(L) || L <- binary:split(Bin, <<"\n">>, [global, trim_all])],
            ?assert(Pids =/= []),
            Kill = os:find_executable("kill"),
            %% Allow brief kernel reap time, then assert every OS PID is gone.
            lists:foreach(
                fun(PidStr) ->
                        ?assertEqual(dead, wait_pid_dead(Kill, PidStr, 20))
                end, Pids);
        {error, enoent} ->
            ct:fail({pid_log_missing, PidLog})
    end.

wait_pid_dead(_Kill, _PidStr, 0) -> alive;
wait_pid_dead(Kill, PidStr, Attempts) ->
    Port = open_port({spawn_executable, Kill},
                     [{args, ["-0", PidStr]}, exit_status, stderr_to_stdout, hide]),
    Status = collect_exit_status(Port),
    case Status of
        0 ->
            timer:sleep(25),
            wait_pid_dead(Kill, PidStr, Attempts - 1);
        _ ->
            dead
    end.

collect_exit_status(Port) ->
    receive
        {Port, {data, _}} -> collect_exit_status(Port);
        {Port, {exit_status, Code}} -> Code
    after 1000 ->
        try erlang:port_close(Port) catch _:_ -> ok end,
        -1
    end.

%%% ------------------------------------------------------ gap.erl WAT defs ---

loop_wat() ->
    <<"(module
      (func (export \"bench\") (param $n i32) (result i32)
        (local $i i32) (local $acc i32)
        (block $done
          (loop $l
            (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
            (local.set $acc (i32.add (local.get $acc)
                                     (i32.mul (local.get $i) (i32.const 3))))
            (local.set $acc (i32.xor (local.get $acc)
                                     (i32.shr_u (local.get $acc) (i32.const 7))))
            (local.set $i (i32.add (local.get $i) (i32.const 1)))
            (br $l)))
        (local.get $acc)))">>.

fib_wat() ->
    <<"(module
      (func $fib (export \"fib\") (param $n i32) (result i32)
        (if (result i32) (i32.lt_u (local.get $n) (i32.const 2))
          (then (local.get $n))
          (else (i32.add (call $fib (i32.sub (local.get $n) (i32.const 1)))
                         (call $fib (i32.sub (local.get $n) (i32.const 2))))))))">>.

sieve_wat() ->
    <<"(module (memory 16)
      (func (export \"sieve\") (param $n i32) (result i32)
        (local $i i32) (local $j i32) (local $c i32)
        (block $d0 (loop $l0
          (br_if $d0 (i32.ge_u (local.get $i) (local.get $n)))
          (i32.store8 (local.get $i) (i32.const 0))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br $l0)))
        (local.set $i (i32.const 2))
        (block $d1 (loop $l1
          (br_if $d1 (i32.ge_u (local.get $i) (local.get $n)))
          (if (i32.eqz (i32.load8_u (local.get $i)))
            (then
              (local.set $c (i32.add (local.get $c) (i32.const 1)))
              (if (i32.le_u (local.get $i) (i32.const 65535))
                (then
                  (local.set $j (i32.mul (local.get $i) (local.get $i)))
                  (block $d2 (loop $l2
                    (br_if $d2 (i32.ge_u (local.get $j) (local.get $n)))
                    (i32.store8 (local.get $j) (i32.const 1))
                    (local.set $j (i32.add (local.get $j) (local.get $i)))
                    (br $l2)))))))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br $l1)))
        (local.get $c)))">>.

rmw_wat() ->
    <<"(module (memory 1)
      (func (export \"rmw\") (param $n i32) (result i32)
        (local $i i32) (local $a i32) (local $v i32)
        (block $d (loop $l
          (br_if $d (i32.ge_u (local.get $i) (local.get $n)))
          (local.set $v (i32.load8_u (i32.and (local.get $i) (i32.const 65535))))
          (i32.store8 (i32.and (local.get $i) (i32.const 65535))
                      (i32.add (local.get $v) (i32.const 1)))
          (local.set $a (i32.add (local.get $a) (local.get $v)))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br $l)))
        (local.get $a)))">>.

mandel_wat() ->
    <<"(module
      (func (export \"mandel\") (param $w i32) (param $h i32) (param $max i32)
                                (result i32)
        (local $x i32) (local $y i32) (local $k i32) (local $tot i32)
        (local $cr f64) (local $ci f64) (local $zr f64) (local $zi f64)
        (local $t f64)
        (block $yd (loop $yl
          (br_if $yd (i32.ge_u (local.get $y) (local.get $h)))
          (local.set $ci
            (f64.sub (f64.div (f64.mul (f64.convert_i32_u (local.get $y))
                                       (f64.const 2.0))
                              (f64.convert_i32_u (local.get $h)))
                     (f64.const 1.0)))
          (local.set $x (i32.const 0))
          (block $xd (loop $xl
            (br_if $xd (i32.ge_u (local.get $x) (local.get $w)))
            (local.set $cr
              (f64.sub (f64.div (f64.mul (f64.convert_i32_u (local.get $x))
                                         (f64.const 3.0))
                                (f64.convert_i32_u (local.get $w)))
                       (f64.const 2.0)))
            (local.set $zr (f64.const 0)) (local.set $zi (f64.const 0))
            (local.set $k (i32.const 0))
            (block $kd (loop $kl
              (br_if $kd (i32.ge_u (local.get $k) (local.get $max)))
              (br_if $kd (f64.gt (f64.add (f64.mul (local.get $zr) (local.get $zr))
                                          (f64.mul (local.get $zi) (local.get $zi)))
                                 (f64.const 4.0)))
              (local.set $t
                (f64.add (f64.sub (f64.mul (local.get $zr) (local.get $zr))
                                  (f64.mul (local.get $zi) (local.get $zi)))
                         (local.get $cr)))
              (local.set $zi
                (f64.add (f64.mul (f64.mul (f64.const 2.0) (local.get $zr))
                                  (local.get $zi))
                         (local.get $ci)))
              (local.set $zr (local.get $t))
              (local.set $k (i32.add (local.get $k) (i32.const 1)))
              (br $kl)))
            (local.set $tot (i32.add (local.get $tot) (local.get $k)))
            (local.set $x (i32.add (local.get $x) (i32.const 1)))
            (br $xl)))
          (local.set $y (i32.add (local.get $y) (i32.const 1)))
          (br $yl)))
        (local.get $tot)))">>.

fnv_wat() ->
    <<"(module
      (func (export \"fnv\") (param $n i32) (result i64)
        (local $i i32) (local $h i64)
        (local.set $h (i64.const 0xcbf29ce484222325))
        (block $d (loop $l
          (br_if $d (i32.ge_u (local.get $i) (local.get $n)))
          (local.set $h
            (i64.mul (i64.xor (local.get $h)
                              (i64.extend_i32_u (i32.and (local.get $i)
                                                         (i32.const 255))))
                     (i64.const 0x100000001b3)))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br $l)))
        (local.get $h)))">>.

xorshift_wat() ->
    <<"(module
      (func (export \"xs\") (param $n i32) (result i64)
        (local $i i32) (local $x i64)
        (local.set $x (i64.const 88172645463325252))
        (block $d (loop $l
          (br_if $d (i32.ge_u (local.get $i) (local.get $n)))
          (local.set $x (i64.xor (local.get $x)
                                 (i64.shl (local.get $x) (i64.const 13))))
          (local.set $x (i64.xor (local.get $x)
                                 (i64.shr_u (local.get $x) (i64.const 7))))
          (local.set $x (i64.xor (local.get $x)
                                 (i64.shl (local.get $x) (i64.const 17))))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br $l)))
        (local.get $x)))">>.

indirect_wat() ->
    <<"(module
      (type $t (func (param i32) (result i32)))
      (table 4 funcref)
      (elem (i32.const 0) $f0 $f1 $f2 $f3)
      (func $f0 (type $t) (i32.add (local.get 0) (i32.const 1)))
      (func $f1 (type $t) (i32.mul (local.get 0) (i32.const 3)))
      (func $f2 (type $t) (i32.xor (local.get 0) (i32.const 0x5555)))
      (func $f3 (type $t) (i32.shr_u (local.get 0) (i32.const 1)))
      (func (export \"ind\") (param $n i32) (result i32)
        (local $i i32) (local $a i32)
        (block $d (loop $l
          (br_if $d (i32.ge_u (local.get $i) (local.get $n)))
          (local.set $a (call_indirect (type $t) (local.get $a)
                                       (i32.and (local.get $i) (i32.const 3))))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br $l)))
        (local.get $a)))">>.

brtable_wat() ->
    <<"(module
      (func (export \"brt\") (param $n i32) (result i32)
        (local $i i32) (local $a i32)
        (block $d (loop $l
          (br_if $d (i32.ge_u (local.get $i) (local.get $n)))
          (block $next
            (block $c3 (block $c2 (block $c1 (block $c0
              (br_table $c0 $c1 $c2 $c3 (i32.and (local.get $i) (i32.const 3))))
              (local.set $a (i32.add (local.get $a) (i32.const 1))) (br $next))
             (local.set $a (i32.mul (local.get $a) (i32.const 3))) (br $next))
            (local.set $a (i32.xor (local.get $a) (i32.const 0x5555))) (br $next))
           (local.set $a (i32.shr_u (local.get $a) (i32.const 1))))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br $l)))
        (local.get $a)))">>.
