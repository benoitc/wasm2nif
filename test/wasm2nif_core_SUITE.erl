-module(wasm2nif_core_SUITE).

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
     sharded_build_matches_single].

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
