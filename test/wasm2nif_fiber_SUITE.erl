%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0

-module(wasm2nif_fiber_SUITE).
-moduledoc """
Common Test suite for imported linear memory sizing, module metadata,
cooperative stackful fibers, and yield-to-Erlang host imports.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    imported_memory_sizing_and_metadata/1,
    erlang_imports_and_hybrid_c_imports/1,
    cooperative_multi_fiber_unkernel_switch/1,
    fiber_trap_isolation_and_limits/1,
    fiber_idle_and_preemption_kill/1,
    fiber_stack_reuse_and_lifecycle/1,
    storage_lock_contention_single_dirty_scheduler/1,
    rebar_cache_key_fiber_options/1
]).

all() ->
    [
        imported_memory_sizing_and_metadata,
        erlang_imports_and_hybrid_c_imports,
        cooperative_multi_fiber_unkernel_switch,
        fiber_trap_isolation_and_limits,
        fiber_idle_and_preemption_kill,
        fiber_stack_reuse_and_lifecycle,
        storage_lock_contention_single_dirty_scheduler,
        rebar_cache_key_fiber_options
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm),
    OutDir = filename:join(?config(priv_dir, Config), "fiber_out"),
    ok = filelib:ensure_path(OutDir),
    [{out_dir, OutDir} | Config].

end_per_suite(_Config) ->
    ok.

%%% --------------------------------- 1. Imported memory & module metadata ---

imported_memory_sizing_and_metadata(Config) ->
    Dir = filename:join(?config(out_dir, Config), "imp_mem"),
    ok = filelib:ensure_path(Dir),
    Wat = <<
        "(module\n"
        "  (import \"env\" \"memory\" (memory 2 8))\n"
        "  (func (export \"size\") (result i32) (memory.size))\n"
        "  (func (export \"grow\") (param i32) (result i32)\n"
        "    (memory.grow (local.get 0)))\n"
        "  (func (export \"store_load\") (param i32 i32) (result i32)\n"
        "    (i32.store (local.get 0) (local.get 1))\n"
        "    (i32.load (local.get 0)))\n"
        ")\n"
    >>,
    {ok, Wasm0} = wasm:encode({wat, Wat}),
    %% Append two custom sections: one requested, one ignored.
    Wasm = <<Wasm0/binary,
             (encode_custom_section(<<"meta.keep">>, <<"payload-ok">>))/binary,
             (encode_custom_section(<<"meta.skip">>, <<"ignored">>))/binary>>,
    ExpectedSha = crypto:hash(sha256, Wasm),

    Mod = w2n_test_imp_mem,
    {ok, _} = wasm2nif:compile(Wasm, Mod, #{
        out_dir => Dir,
        load => true,
        keep_custom_sections => [<<"meta.keep">>]
    }),

    ?assertEqual(ExpectedSha, Mod:sha256()),
    ?assertEqual([{<<"meta.keep">>, <<"payload-ok">>}], Mod:custom_sections()),
    ?assertMatch(
        [#{kind := mem, index := 0, module := <<"env">>, name := <<"memory">>,
           min := 2, max := 8}],
        Mod:imports()),

    %% Default allocation uses declared min = 2 pages.
    {ok, I0} = Mod:new(#{}),
    ?assertEqual({ok, 2}, Mod:memory_size(I0)),
    ?assertEqual({ok, [2]}, Mod:size(I0)),
    ok = Mod:destroy(I0),

    %% Explicit memory_pages => 5 allocates 5 pages and allows writes up to page 5.
    {ok, I1} = Mod:new(#{memory_pages => 5}),
    ?assertEqual({ok, 5}, Mod:memory_size(I1)),
    ?assertEqual({ok, [12345]}, Mod:store_load(I1, 4 * 65536 + 16, 12345)),
    ok = Mod:destroy(I1),

    %% Map form #{0 => 4} works as well.
    {ok, I2} = Mod:new(#{memory_pages => #{0 => 4}, max_memory_pages => 5}),
    ?assertEqual({ok, 4}, Mod:memory_size(I2)),
    ?assertEqual({ok, [4]}, Mod:grow(I2, 1)),
    ?assertEqual({ok, 5}, Mod:memory_size(I2)),
    ?assertEqual({ok, [-1]}, Mod:grow(I2, 1)),
    ok = Mod:destroy(I2),

    %% Out-of-range memory_pages rejected cleanly with memory_limit.
    ?assertMatch(
        {error, #{class := exhaustion, kind := memory_limit}},
        Mod:new(#{memory_pages => 1})),
    ?assertMatch(
        {error, #{class := exhaustion, kind := memory_limit}},
        Mod:new(#{memory_pages => 9})),
    ?assertMatch(
        {error, #{class := exhaustion, kind := memory_limit}},
        Mod:new(#{memory_pages => 5, max_memory_pages => 4})),
    ?assertMatch(
        {error, #{class := exhaustion, kind := memory_limit}},
        Mod:new(#{memory_pages => bad})).

%%% ----------------------------- 2. Erlang imports + hybrid C host imports ---

erlang_imports_and_hybrid_c_imports(Config) ->
    Dir = filename:join(?config(out_dir, Config), "hybrid_imp"),
    ok = filelib:ensure_path(Dir),
    HostHdr = filename:join(Dir, "hybrid_host.h"),
    ok = file:write_file(HostHdr, <<
        "#ifndef W2N_HYBRID_HOST_H\n"
        "#define W2N_HYBRID_HOST_H\n"
        "static inline uint32_t c_double(w2n_rt_t *rt, uint32_t x) {\n"
        "    (void)rt;\n"
        "    return x * 2u;\n"
        "}\n"
        "#endif\n"
    >>),
    Wat = <<
        "(module\n"
        "  (import \"c\" \"double\" (func $cdbl (param i32) (result i32)))\n"
        "  (import \"erl\" \"add_mem\" (func $add_mem (param i32 i32) (result i32)))\n"
        "  (import \"erl\" \"multi\" (func $multi (param i64 f64) (result i64 f64)))\n"
        "  (import \"erl\" \"fail\" (func $fail (param i32)))\n"
        "  (memory (export \"memory\") 1)\n"
        "  (func (export \"compute\") (param i32 i32) (result i32)\n"
        "    (call $cdbl (call $add_mem (local.get 0) (local.get 1))))\n"
        "  (func (export \"call_multi\") (param i64 f64) (result i64 f64)\n"
        "    (call $multi (local.get 0) (local.get 1)))\n"
        "  (func (export \"trigger_fail\") (param i32)\n"
        "    (call $fail (local.get 0)))\n"
        "  (func (export \"spin_host\") (param i32)\n"
        "    (local $i i32)\n"
        "    (block $done\n"
        "      (loop $l\n"
        "        (br_if $done (i32.ge_u (local.get $i) (local.get 0)))\n"
        "        (call $fail (i32.const 99))\n"
        "        (local.set $i (i32.add (local.get $i) (i32.const 1)))\n"
        "        (br $l))))\n"
        ")\n"
    >>,
    Mod = w2n_test_hybrid_erl,
    {ok, _} = wasm2nif:compile({wat, Wat}, Mod, #{
        out_dir => Dir,
        shards => 2,
        load => true,
        host_headers => [HostHdr],
        host_imports => #{{<<"c">>, <<"double">>} => "c_double"},
        erlang_imports => all
    }),

    %% Missing required Erlang imports rejected upfront in new/1.
    ?assertMatch(
        {error, #{class := link, kind := missing_import}},
        Mod:new(#{})),

    Imps = #{
        {<<"erl">>, <<"add_mem">>} => fun(Inst, [Ptr, Len]) ->
            {ok, Bytes} = Mod:read_memory(Inst, Ptr, Len),
            Sum = lists:sum(binary_to_list(Bytes)),
            ok = Mod:write_memory(Inst, Ptr + Len, <<Sum:32/little>>),
            {ok, [Sum]}
        end,
        {<<"erl">>, <<"multi">>} => fun(_Inst, [I64, F64]) ->
            {ok, [I64 + 1000000000000, F64 * 2.5]}
        end,
        {<<"erl">>, <<"fail">>} => fun(_Inst, [Mode]) ->
            case Mode of
                1 -> {trap, <<"explicit host trap">>};
                2 -> error(erlang_callback_crash);
                3 -> {ok, [not_an_empty_list]};
                4 -> {suspend, paused_payload};
                99 ->
                    timer:sleep(15),
                    {ok, []}
            end
        end
    },
    {ok, Inst} = Mod:new(#{imports => Imps}),

    %% Hybrid call: Erlang callback reads/writes linear memory, C import doubles it.
    ok = Mod:write_memory(Inst, 64, <<10, 20, 30>>),
    ?assertEqual({ok, [120]}, Mod:compute(Inst, 64, 3)),
    ?assertEqual({ok, <<60:32/little>>}, Mod:read_memory(Inst, 67, 4)),

    %% Multi-value i64 + f64 round-trip across fiber yield.
    ?assertEqual({ok, [1000000000042, 3.75]}, Mod:call_multi(Inst, 42, 1.5)),

    %% Explicit {trap, Msg}, Erlang exception, bad arity, and unexpected suspend
    %% all return structured errors and leave the instance usable.
    ?assertMatch(
        {error, #{class := trap, kind := host_error, msg := <<"explicit host trap">>}},
        Mod:trigger_fail(Inst, 1)),
    ?assertMatch(
        {error, #{class := trap, kind := host_error}},
        Mod:trigger_fail(Inst, 2)),
    ?assertMatch(
        {error, #{class := trap, kind := host_error}},
        Mod:trigger_fail(Inst, 3)),
    ?assertMatch(
        {error, #{class := trap, kind := unexpected_suspend}},
        Mod:trigger_fail(Inst, 4)),

    %% Wall-clock timeout applies across multiple host yields, not per slice.
    ?assertMatch(
        {error, #{class := exhaustion, kind := timeout}},
        Mod:spin_host(Inst, 20, #{timeout => 40})),

    %% Instance is still IDLE and healthy after all error paths.
    ?assertEqual({ok, [120]}, Mod:compute(Inst, 64, 3)),
    ok = Mod:destroy(Inst).

%%% ---------------------- 3. Multi-fiber cooperative unkernel-style switch ---

cooperative_multi_fiber_unkernel_switch(Config) ->
    Dir = filename:join(?config(out_dir, Config), "multi_fiber"),
    ok = filelib:ensure_path(Dir),
    %% Mirrors unkernel.wasm:
    %%   - imported env.memory
    %%   - _start + ret_from_fork(Prev, Next)
    %%   - wasm_switch_to(Prev, Next, IsNew, PrevDead) -> PrevTaskId
    %% Exercises scalar (i32, i64) and float (f64) locals preserved across
    %% deep cooperative context switches among 10 tasks.
    Wat = <<
        "(module\n"
        "  (import \"env\" \"memory\" (memory 2 4))\n"
        "  (import \"unkernel\" \"wasm_switch_to\"\n"
        "    (func $switch_to (param i32 i32 i32 i32) (result i32)))\n"
        "  (global $steps (export \"steps\") (mut i32) (i32.const 0))\n"
        "  (global $trace_pos (export \"trace_pos\") (mut i32) (i32.const 0))\n"
        "\n"
        "  (func $record (param $v i32)\n"
        "    (local $p i32)\n"
        "    (local.set $p (global.get $trace_pos))\n"
        "    (i32.store (local.get $p) (local.get $v))\n"
        "    (global.set $trace_pos (i32.add (local.get $p) (i32.const 4)))\n"
        "    (global.set $steps (i32.add (global.get $steps) (i32.const 1))))\n"
        "\n"
        "  (func (export \"_start\") (result i32)\n"
        "    (local $i i32)\n"
        "    (local $acc_f f64)\n"
        "    (local $from i32)\n"
        "    (local.set $acc_f (f64.const 1.5))\n"
        "    (local.set $i (i32.const 1))\n"
        "    ;; Fork tasks 1..10; each yields back to task 0 once, then finishes.\n"
        "    (block $d1\n"
        "      (loop $l1\n"
        "        (br_if $d1 (i32.gt_u (local.get $i) (i32.const 10)))\n"
        "        (local.set $from (call $switch_to (i32.const 0) (local.get $i) (i32.const 1) (i32.const 0)))\n"
        "        (call $record (i32.add (i32.const 100) (local.get $from)))\n"
        "        (local.set $acc_f (f64.add (local.get $acc_f) (f64.const 2.25)))\n"
        "        (local.set $i (i32.add (local.get $i) (i32.const 1)))\n"
        "        (br $l1)))\n"
        "    ;; Resume tasks 1..10 in reverse order so each finishes and dies (PrevDead=1).\n"
        "    (local.set $i (i32.const 10))\n"
        "    (block $d2\n"
        "      (loop $l2\n"
        "        (br_if $d2 (i32.eqz (local.get $i)))\n"
        "        (local.set $from (call $switch_to (i32.const 0) (local.get $i) (i32.const 0) (i32.const 0)))\n"
        "        (call $record (i32.add (i32.const 200) (local.get $from)))\n"
        "        (local.set $i (i32.sub (local.get $i) (i32.const 1)))\n"
        "        (br $l2)))\n"
        "    ;; 1.5 + 10 * 2.25 = 24.0 -> return 2400 if f64 locals survived every switch!\n"
        "    (i32.trunc_f64_s (f64.mul (local.get $acc_f) (f64.const 100.0))))\n"
        "\n"
        "  (func (export \"ret_from_fork\") (param $prev i32) (param $self i32)\n"
        "    (local $saved_f f64)\n"
        "    (local $saved_i64 i64)\n"
        "    (local.set $saved_f (f64.add (f64.convert_i32_u (local.get $self)) (f64.const 0.5)))\n"
        "    (local.set $saved_i64 (i64.add (i64.extend_i32_u (local.get $self)) (i64.const 1000)))\n"
        "    (call $record (local.get $self))\n"
        "    ;; Yield back to task 0 while staying alive (PrevDead = 0).\n"
        "    (drop (call $switch_to (local.get $self) (local.get $prev) (i32.const 0) (i32.const 0)))\n"
        "    ;; Verify our f64 and i64 locals survived being parked while 9 other fibers ran.\n"
        "    (if (f64.ne (local.get $saved_f)\n"
        "                (f64.add (f64.convert_i32_u (local.get $self)) (f64.const 0.5)))\n"
        "      (then (unreachable)))\n"
        "    (if (i64.ne (local.get $saved_i64)\n"
        "                (i64.add (i64.extend_i32_u (local.get $self)) (i64.const 1000)))\n"
        "      (then (unreachable)))\n"
        "    (call $record (i32.add (i32.const 1000) (local.get $self)))\n"
        "    ;; Switch back to task 0 with PrevDead = 1.\n"
        "    (drop (call $switch_to (local.get $self) (i32.const 0) (i32.const 0) (i32.const 1)))\n"
        "    (unreachable))\n"
        ")\n"
    >>,
    Mod = w2n_test_uk_switch,
    {ok, _} = wasm2nif:compile({wat, Wat}, Mod, #{
        out_dir => Dir,
        shards => 2,
        load => true,
        fibers => true,
        erlang_imports => all,
        wasi => false
    }),

    Imps = #{
        {<<"unkernel">>, <<"wasm_switch_to">>} =>
            fun(_Inst, [Prev, Next, IsNew, PrevDead]) ->
                {suspend, {switch, Prev, Next, IsNew =/= 0, PrevDead =/= 0}}
            end
    },
    {ok, Inst} = Mod:new(#{memory_pages => 3, max_fibers => 32, imports => Imps}),
    ?assertEqual({ok, 3}, Mod:memory_size(Inst)),

    Res = dispatch_uk_fiber(Mod, Inst, Mod:start_fiber(Inst, <<"_start">>, []), #{}),
    ?assertEqual({ok, [2400]}, Res),
    %% 10 forks (record self) + 10 task0 returns + 10 finishes + 10 task0 returns = 40 steps.
    ?assertEqual({ok, 40}, Mod:get_global(Inst, <<"steps">>)),
    {ok, RawTrace} = Mod:read_memory(Inst, 0, 40 * 4),
    Trace = [V || <<V:32/little>> <= RawTrace],
    ExpectedPart1 = lists:append([[I, 100 + I] || I <- lists:seq(1, 10)]),
    ExpectedPart2 = lists:append([[1000 + I, 200 + I] || I <- lists:seq(10, 1, -1)]),
    ?assertEqual(ExpectedPart1 ++ ExpectedPart2, Trace),

    ok = Mod:destroy(Inst).

dispatch_uk_fiber(Mod, Inst, {suspended, Fid, {switch, Prev, Next, IsNew, PrevDead}}, Tasks0) ->
    Tasks1 = case PrevDead of
                 true ->
                     ok = Mod:drop_fiber(Inst, Fid),
                     Tasks0;
                 false ->
                     Tasks0#{Prev => Fid}
             end,
    case IsNew of
        true ->
            NextRes = Mod:start_fiber(Inst, <<"ret_from_fork">>, [Prev, Next]),
            dispatch_uk_fiber(Mod, Inst, NextRes, Tasks1);
        false ->
            {NextFid, Tasks2} = maps:take(Next, Tasks1),
            NextRes = Mod:resume_fiber(Inst, NextFid, {ok, [Prev]}),
            dispatch_uk_fiber(Mod, Inst, NextRes, Tasks2)
    end;
dispatch_uk_fiber(_Mod, _Inst, Done, Tasks) ->
    ?assertEqual(#{}, Tasks),
    Done.

%%% ------------------ 4. Per-fiber trap isolation, stack guard, max_fibers ---

fiber_trap_isolation_and_limits(Config) ->
    Dir = filename:join(?config(out_dir, Config), "fiber_iso"),
    ok = filelib:ensure_path(Dir),
    Wat = <<
        "(module\n"
        "  (import \"h\" \"pause\" (func $pause (param i32) (result i32)))\n"
        "  (func (export \"good\") (param i32) (result i32)\n"
        "    (i32.add (local.get 0) (call $pause (local.get 0))))\n"
        "  (func (export \"div0\") (param i32) (result i32)\n"
        "    (i32.div_s (local.get 0) (i32.const 0)))\n"
        "  (func $rec (export \"rec\") (param i32) (result i32)\n"
        "    (if (result i32) (i32.eqz (local.get 0))\n"
        "      (then (i32.const 0))\n"
        "      (else (i32.add (i32.const 1)\n"
        "                     (call $rec (i32.sub (local.get 0) (i32.const 1)))))))\n"
        ")\n"
    >>,
    Mod = w2n_test_fiber_iso,
    {ok, _} = wasm2nif:compile({wat, Wat}, Mod, #{
        out_dir => Dir,
        load => true,
        fibers => true,
        erlang_imports => all
    }),
    Imps = #{
        {<<"h">>, <<"pause">>} => fun(_Inst, [X]) -> {suspend, {paused, X}} end
    },
    {ok, Inst} = Mod:new(#{max_fibers => 2, max_call_depth => 64, imports => Imps}),

    %% Park Fiber A.
    {suspended, FidA, {paused, 10}} = Mod:start_fiber(Inst, <<"good">>, [10]),

    %% Start Fiber B which traps with div0: must not corrupt Fiber A's jmp_buf!
    ?assertMatch(
        {error, #{class := trap, kind := integer_divide_by_zero}},
        Mod:start_fiber(Inst, <<"div0">>, [42])),

    %% Start Fiber C which exhausts call stack inside a fiber: traps cleanly!
    ?assertMatch(
        {error, #{class := exhaustion, kind := call_stack_exhausted}},
        Mod:start_fiber(Inst, <<"rec">>, [200])),

    %% Park Fiber D (now 2/2 max_fibers live): 3rd concurrent fiber returns max_fibers.
    {suspended, FidD, {paused, 20}} = Mod:start_fiber(Inst, <<"good">>, [20]),
    ?assertMatch(
        {error, #{class := exhaustion, kind := max_fibers}},
        Mod:start_fiber(Inst, <<"good">>, [30])),

    %% Resume Fiber A: completes cleanly after B and C trapped!
    ?assertEqual({ok, [110]}, Mod:resume_fiber(Inst, FidA, {ok, [100]})),

    %% Unknown fiber rejected cleanly.
    ?assertMatch(
        {error, #{class := invalid, kind := unknown_fiber}},
        Mod:resume_fiber(Inst, FidA, {ok, [0]})),
    ?assertMatch(
        {error, #{class := invalid, kind := unknown_fiber}},
        Mod:drop_fiber(Inst, 999999)),

    %% Destroy instance while FidD is still parked (must free its stack with zero leak).
    ok = Mod:destroy(Inst),
    ?assertMatch(
        {error, #{class := trap, kind := destroyed}},
        Mod:drop_fiber(Inst, FidD)).

%%% ---------------------- 5. Non-blocking idle & +S 1:1 instant kill gate ---

fiber_idle_and_preemption_kill(Config) ->
    Dir = filename:join(?config(out_dir, Config), "fiber_preempt"),
    ok = filelib:ensure_path(Dir),
    Wat = <<
        "(module\n"
        "  (import \"h\" \"wait_once\" (func $wait_once (result i32)))\n"
        "  (func (export \"wait_then_spin\") (result i32)\n"
        "    (local $v i32)\n"
        "    (local.set $v (call $wait_once))\n"
        "    (loop $l\n"
        "      (local.set $v (i32.add (local.get $v) (i32.const 1)))\n"
        "      (br $l))\n"
        "    (local.get $v))\n"
        "  (func (export \"wait_and_return\") (result i32)\n"
        "    (i32.add (call $wait_once) (i32.const 1)))\n"
        ")\n"
    >>,
    Mod = w2n_test_fiber_preempt,
    {ok, _} = wasm2nif:compile({wat, Wat}, Mod, #{
        out_dir => Dir,
        load => true,
        fibers => true,
        erlang_imports => all
    }),

    %% 1. Blocking inside an Erlang callback releases the dirty scheduler cleanly.
    Self = self(),
    ImpsIdle = #{
        {<<"h">>, <<"wait_once">>} => fun(_Inst, []) ->
            Self ! {waiting, self()},
            receive {wake, V} -> {ok, [V]} after 5000 -> {ok, [-1]} end
        end
    },
    {ok, Inst1} = Mod:new(#{imports => ImpsIdle}),
    W1 = spawn_link(fun() ->
        Self ! {res1, Mod:start_fiber(Inst1, <<"wait_and_return">>, [])}
    end),
    receive {waiting, W1} -> ok after 2000 -> ct:fail(idle_did_not_start) end,
    %% While W1 is blocked in the Erlang callback, Inst1 is IDLE (memory readable).
    ?assertMatch({error, #{class := trap, kind := unknown_memory}}, Mod:memory_size(Inst1)),
    W1 ! {wake, 41},
    receive {res1, {ok, [42]}} -> ok after 2000 -> ct:fail(idle_did_not_resume) end,
    ok = Mod:destroy(Inst1),

    %% 2. +S 1:1 instant kill inside an infinite loop on a fiber stack.
    ImpsSpin = #{
        {<<"h">>, <<"wait_once">>} => fun(_Inst, []) -> {ok, [7]} end
    },
    {ok, Inst2} = Mod:new(#{imports => ImpsSpin}),
    {Worker, MRef} = spawn_monitor(fun() ->
        Self ! {spinning, self()},
        _ = Mod:start_fiber(Inst2, <<"wait_then_spin">>, [])
    end),
    receive {spinning, Worker} -> ok after 2000 -> ct:fail(spin_did_not_start) end,
    timer:sleep(30),
    T0 = erlang:monotonic_time(microsecond),
    exit(Worker, kill),
    receive
        {'DOWN', MRef, process, Worker, killed} -> ok
    after 2000 ->
        ct:fail(fiber_worker_not_killed)
    end,
    KillUs = erlang:monotonic_time(microsecond) - T0,
    ?assert(KillUs < 200_000),
    %% Wait briefly for dirty NIF teardown, then verify Inst2 is IDLE and destroyable.
    ok = wait_destroy(Mod, Inst2, 50).

wait_destroy(Mod, Inst, Attempts) ->
    case Mod:destroy(Inst) of
        ok -> ok;
        {error, #{kind := busy}} when Attempts > 0 ->
            timer:sleep(5),
            wait_destroy(Mod, Inst, Attempts - 1);
        Other ->
            Other
    end.

%%% ----------------- 6. Guarded fiber stack reuse and full lifecycle check ---

fiber_stack_reuse_and_lifecycle(Config) ->
    Dir = filename:join(?config(out_dir, Config), "stack_reuse"),
    ok = filelib:ensure_path(Dir),
    ProbeHdr = filename:join(Dir, "stack_probe.h"),
    ok = file:write_file(ProbeHdr, stack_probe_header()),
    Wat = <<
        "(module\n"
        "  (import \"probe\" \"sp\" (func $sp (result i64)))\n"
        "  (import \"h\" \"cb\" (func $cb (param i32 i64) (result i32)))\n"
        "  (func (export \"run_sp\") (result i64)\n"
        "    (call $sp))\n"
        "  (func (export \"cb_sp\") (param $mode i32) (result i32 i64)\n"
        "    (local $sp0 i64)\n"
        "    (local $res i32)\n"
        "    (local.set $sp0 (call $sp))\n"
        "    (local.set $res (call $cb (local.get $mode) (local.get $sp0)))\n"
        "    (i32.add (local.get $mode) (local.get $res))\n"
        "    (call $sp))\n"
        "  (func (export \"div0\") (param i32) (result i32)\n"
        "    (i32.div_s (local.get 0) (i32.const 0)))\n"
        "  (func $rec (export \"rec\") (param i32) (result i32)\n"
        "    (if (result i32) (i32.eqz (local.get 0))\n"
        "      (then (i32.const 0))\n"
        "      (else (i32.add (i32.const 1)\n"
        "                     (call $rec (i32.sub (local.get 0) (i32.const 1)))))))\n"
        "  (func (export \"spin\") (result i32)\n"
        "    (local $i i32)\n"
        "    (loop $l\n"
        "      (local.set $i (i32.add (local.get $i) (i32.const 1)))\n"
        "      (br $l))\n"
        "    (local.get $i))\n"
        ")\n"
    >>,
    Mod = w2n_test_stack_reuse,
    {ok, _} = wasm2nif:compile({wat, Wat}, Mod, #{
        out_dir => Dir,
        shards => 2,
        load => true,
        fibers => true,
        host_headers => [ProbeHdr],
        host_on_load => "w2n_probe_on_load",
        host_unload => "w2n_probe_unload",
        host_ctl => "w2n_probe_ctl",
        host_imports => #{{<<"probe">>, <<"sp">>} => "w2n_probe_sp"},
        erlang_imports => all
    }),
    ok = Mod:host_ctl(reset),

    Imps = #{
        {<<"h">>, <<"cb">>} => fun(_Inst, [Mode, Sp0]) ->
            case Mode of
                0 -> {ok, [7]};
                1 -> {trap, <<"explicit cb trap">>};
                2 -> {ok, [not_an_int]};
                3 -> bogus_callback_term;
                _ -> {suspend, {paused, Mode, Sp0}}
            end
        end
    },
    {ok, Inst} = Mod:new(#{
        max_fibers => 2,
        max_call_depth => 64,
        fiber_stack_bytes => 65536,
        imports => Imps
    }),

    %% 1. No stack mapped before the first fiber call.
    ?assertMatch(
        #{maps := 0, unmaps := 0, mprotects := 0, guard_ok := 0,
          bad_unmaps := 0, active := []},
        Mod:host_ctl(stats)),

    %% 2. First call maps and guards one stack; subsequent calls reuse it.
    {ok, [Sp1]} = Mod:call(Inst, <<"run_sp">>, []),
    #{maps := 1, unmaps := 0, mprotects := 1, guard_ok := 1,
      bad_unmaps := 0, page_size := PageSz, active := [Map1]} =
        Mod:host_ctl(stats),
    ?assert(sp_in_mapping(Sp1, Map1, PageSz)),

    lists:foreach(
        fun(_) ->
            {ok, [SpN]} = Mod:call(Inst, <<"run_sp">>, []),
            ?assert(sp_in_mapping(SpN, Map1, PageSz)),
            {ok, [7, SpCb]} = Mod:call(Inst, <<"cb_sp">>, [0]),
            ?assert(sp_in_mapping(SpCb, Map1, PageSz))
        end, lists:seq(1, 10)),
    ?assertMatch(
        #{maps := 1, unmaps := 0, mprotects := 1, guard_ok := 1,
          bad_unmaps := 0, active := [Map1]},
        Mod:host_ctl(stats)),

    %% 3. Traps, depth exhaustion, fuel, and timeout reuse the cached stack.
    ?assertMatch(
        {error, #{class := trap, kind := integer_divide_by_zero}},
        Mod:call(Inst, <<"div0">>, [1])),
    ?assertMatch(
        {error, #{class := exhaustion, kind := call_stack_exhausted}},
        Mod:call(Inst, <<"rec">>, [200])),
    ?assertMatch(
        {error, #{class := exhaustion, kind := out_of_fuel}},
        Mod:call(Inst, <<"spin">>, [], #{fuel => 100})),
    ?assertMatch(
        {error, #{class := exhaustion, kind := timeout}},
        Mod:call(Inst, <<"spin">>, [], #{timeout => 20})),
    ?assertMatch(
        #{maps := 1, unmaps := 0, mprotects := 1, guard_ok := 1,
          bad_unmaps := 0, active := [Map1]},
        Mod:host_ctl(stats)),

    %% 4. Invalid callback returns, host traps, and unexpected suspend recycle.
    ?assertMatch(
        {error, #{class := trap, kind := host_error, msg := <<"explicit cb trap">>}},
        Mod:call(Inst, <<"cb_sp">>, [1])),
    ?assertMatch(
        {error, #{class := trap, kind := host_error}},
        Mod:call(Inst, <<"cb_sp">>, [2])),
    ?assertMatch(
        {error, #{class := trap, kind := host_error}},
        Mod:call(Inst, <<"cb_sp">>, [3])),
    ?assertMatch(
        {error, #{class := trap, kind := unexpected_suspend}},
        Mod:call(Inst, <<"cb_sp">>, [10])),
    {ok, [SpAfterErr]} = Mod:call(Inst, <<"run_sp">>, []),
    ?assert(sp_in_mapping(SpAfterErr, Map1, PageSz)),
    ?assertMatch(
        #{maps := 1, unmaps := 0, mprotects := 1, guard_ok := 1,
          bad_unmaps := 0, active := [Map1]},
        Mod:host_ctl(stats)),

    %% 5. Explicit drop recycles the stack and invalidates the dropped fiber ID.
    {suspended, FidDrop, {paused, 11, SpDrop}} =
        Mod:start_fiber(Inst, <<"cb_sp">>, [11]),
    ?assert(sp_in_mapping(SpDrop, Map1, PageSz)),
    ok = Mod:drop_fiber(Inst, FidDrop),
    ?assertMatch(
        {error, #{class := invalid, kind := unknown_fiber}},
        Mod:resume_fiber(Inst, FidDrop, {ok, [1]})),
    {ok, [SpAfterDrop]} = Mod:call(Inst, <<"run_sp">>, []),
    ?assert(sp_in_mapping(SpAfterDrop, Map1, PageSz)),
    ?assertMatch(
        #{maps := 1, unmaps := 0, mprotects := 1, guard_ok := 1,
          bad_unmaps := 0, active := [Map1]},
        Mod:host_ctl(stats)),

    %% 6. Parked fiber keeps its own stack; concurrent calls map a 2nd stack,
    %%    reuse it, enforce max_fibers, release excess promptly, and reject
    %%    stale fiber IDs.
    {suspended, FidA, {paused, 10, SpA1}} =
        Mod:start_fiber(Inst, <<"cb_sp">>, [10]),
    ?assert(sp_in_mapping(SpA1, Map1, PageSz)),
    ?assertMatch(#{maps := 1, unmaps := 0}, Mod:host_ctl(stats)),

    {ok, [SpB]} = Mod:call(Inst, <<"run_sp">>, []),
    #{maps := 2, unmaps := 0, mprotects := 2, guard_ok := 2,
      bad_unmaps := 0, active := Active2} = Mod:host_ctl(stats),
    [Map2] = Active2 -- [Map1],
    ?assertNotEqual(Map1, Map2),
    ?assert(sp_in_mapping(SpB, Map2, PageSz)),
    ?assertNot(sp_in_mapping(SpB, Map1, PageSz)),

    %% Next call while Fiber A is still parked reuses Map2.
    {ok, [SpC]} = Mod:call(Inst, <<"run_sp">>, []),
    ?assert(sp_in_mapping(SpC, Map2, PageSz)),
    ?assertMatch(#{maps := 2, unmaps := 0}, Mod:host_ctl(stats)),

    %% Park Fiber D on Map2; now 2/2 max_fibers are live.
    {suspended, FidD, {paused, 20, SpD1}} =
        Mod:start_fiber(Inst, <<"cb_sp">>, [20]),
    ?assert(FidD > FidA),
    ?assert(sp_in_mapping(SpD1, Map2, PageSz)),
    ?assertMatch(
        {error, #{class := exhaustion, kind := max_fibers}},
        Mod:start_fiber(Inst, <<"run_sp">>, [])),
    ?assertMatch(#{maps := 2, unmaps := 0}, Mod:host_ctl(stats)),

    %% Resume Fiber A; it still runs on Map1 and caches Map1 on completion.
    {ok, [110, SpA2]} = Mod:resume_fiber(Inst, FidA, {ok, [100]}),
    ?assert(sp_in_mapping(SpA2, Map1, PageSz)),
    ?assertMatch(#{maps := 2, unmaps := 0}, Mod:host_ctl(stats)),

    %% Start Fiber F on reused Map1; stale FidA cannot resume Fiber F.
    {suspended, FidF, {paused, 30, SpF1}} =
        Mod:start_fiber(Inst, <<"cb_sp">>, [30]),
    ?assert(FidF > FidD),
    ?assert(sp_in_mapping(SpF1, Map1, PageSz)),
    ?assertMatch(#{maps := 2, unmaps := 0}, Mod:host_ctl(stats)),
    ?assertMatch(
        {error, #{class := invalid, kind := unknown_fiber}},
        Mod:resume_fiber(Inst, FidA, {ok, [999]})),
    {ok, [330, SpF2]} = Mod:resume_fiber(Inst, FidF, {ok, [300]}),
    ?assert(sp_in_mapping(SpF2, Map1, PageSz)),
    ?assertMatch(#{maps := 2, unmaps := 0}, Mod:host_ctl(stats)),

    %% Resume Fiber D on Map2; cache already holds Map1, so Map2 is unmapped.
    {ok, [220, SpD2]} = Mod:resume_fiber(Inst, FidD, {ok, [200]}),
    ?assert(sp_in_mapping(SpD2, Map2, PageSz)),
    ?assertMatch(
        #{maps := 2, unmaps := 1, bad_unmaps := 0, active := [Map1]},
        Mod:host_ctl(stats)),

    %% 7. Caller death during spin leaves the cached stack reusable.
    Self = self(),
    {Killer, MRef} = spawn_monitor(fun() ->
        Self ! {spinning, self()},
        _ = Mod:call(Inst, <<"spin">>, [])
    end),
    receive {spinning, Killer} -> ok after 2000 -> ct:fail(killer_not_started) end,
    timer:sleep(20),
    exit(Killer, kill),
    receive {'DOWN', MRef, process, Killer, killed} -> ok
    after 2000 -> ct:fail(killer_not_down) end,
    {ok, [SpAfterKill]} = wait_run_sp(Mod, Inst, 200),
    ?assert(sp_in_mapping(SpAfterKill, Map1, PageSz)),
    ?assertMatch(
        #{maps := 2, unmaps := 1, bad_unmaps := 0, active := [Map1]},
        Mod:host_ctl(stats)),

    %% 8. Destroying the instance unmaps the cached stack (and is idempotent).
    ok = Mod:destroy(Inst),
    ?assertMatch(
        #{maps := 2, unmaps := 2, bad_unmaps := 0, active := []},
        Mod:host_ctl(stats)),
    ok = Mod:destroy(Inst),
    ?assertMatch(
        #{maps := 2, unmaps := 2, bad_unmaps := 0, active := []},
        Mod:host_ctl(stats)),

    %% 9. C stack-limit redzone trap (not just max_call_depth) keeps the guard
    %%    page intact and leaves the mapping reusable.
    ok = Mod:host_ctl(reset),
    {ok, InstRedzone} = Mod:new(#{
        max_fibers => 1,
        max_call_depth => 100000,
        fiber_stack_bytes => 65536,
        imports => Imps
    }),
    ?assertMatch(
        {error, #{class := exhaustion, kind := call_stack_exhausted}},
        Mod:call(InstRedzone, <<"rec">>, [20000])),
    {ok, [SpRz]} = Mod:call(InstRedzone, <<"run_sp">>, []),
    #{maps := 1, unmaps := 0, mprotects := 1, guard_ok := 1,
      bad_unmaps := 0, active := [MapRz]} = Mod:host_ctl(stats),
    ?assert(sp_in_mapping(SpRz, MapRz, PageSz)),
    ok = Mod:destroy(InstRedzone),
    ?assertMatch(
        #{maps := 1, unmaps := 1, bad_unmaps := 0, active := []},
        Mod:host_ctl(stats)),

    %% 10. GC teardown releases both parked and cached mappings without destroy/1.
    ok = Mod:host_ctl(reset),
    {GcPid, GcRef} = spawn_monitor(fun() ->
        {ok, InstGc} = Mod:new(#{max_fibers => 2, imports => Imps}),
        {suspended, _Fid, _} = Mod:start_fiber(InstGc, <<"cb_sp">>, [50]),
        {ok, [_]} = Mod:call(InstGc, <<"run_sp">>, []),
        Self ! gc_ready
    end),
    receive gc_ready -> ok after 2000 -> ct:fail(gc_worker_stuck) end,
    receive {'DOWN', GcRef, process, GcPid, normal} -> ok
    after 2000 -> ct:fail(gc_worker_not_down) end,
    ok = wait_zero_active(Mod, 100),
    ?assertMatch(
        #{maps := 2, unmaps := 2, bad_unmaps := 0, active := []},
        Mod:host_ctl(stats)).

%%% ------------ 7. Storage lock contention on one dirty CPU scheduler ---

storage_lock_contention_single_dirty_scheduler(Config) ->
    Dir = filename:join(?config(out_dir, Config), "lock_contention"),
    ok = filelib:ensure_path(Dir),
    ProbeHdr = filename:join(Dir, "stack_probe.h"),
    ok = file:write_file(ProbeHdr, stack_probe_header()),
    Wat = <<
        "(module\n"
        "  (import \"storage\" \"lock\" (func $lock (param i32) (result i32)))\n"
        "  (import \"storage\" \"unlock\" (func $unlock (param i32) (result i32)))\n"
        "  (import \"storage\" \"step\" (func $step (param i32) (result i32)))\n"
        "  (func (export \"tx\") (param $k i32) (param $v i32) (result i32)\n"
        "    (local $out i32)\n"
        "    (drop (call $lock (local.get $k)))\n"
        "    (local.set $out (call $step (local.get $v)))\n"
        "    (drop (call $unlock (local.get $k)))\n"
        "    (local.get $out))\n"
        ")\n"
    >>,
    Mod = w2n_test_lock_contend,
    {ok, _} = wasm2nif:compile({wat, Wat}, Mod, #{
        out_dir => Dir,
        load => true,
        fibers => true,
        host_headers => [ProbeHdr],
        host_on_load => "w2n_probe_on_load",
        host_unload => "w2n_probe_unload",
        host_ctl => "w2n_probe_ctl",
        erlang_imports => all
    }),
    %% Run inside a child BEAM with +SDcpu 1:1 (one dirty CPU scheduler) so a
    %% waiter blocked in an Erlang lock callback must release the sole dirty
    %% scheduler for the lock holder to make progress.
    {ok, {DoneCount, Maps, Unmaps, ActiveCount}} =
        run_lock_contention_child(Dir, Mod),
    ?assertEqual(82, DoneCount),
    ?assertEqual(4, Maps),
    ?assertEqual(4, Unmaps),
    ?assertEqual(0, ActiveCount).

run_lock_contention_child(OutDir, Mod) ->
    Erl = find_erl_exec(),
    Expr = lists:flatten(io_lib:format(
        "1 = erlang:system_info(dirty_cpu_schedulers_online), "
        "Self = self(), "
        "LockMgr = spawn_link(fun() -> "
        "  Loop = fun L(Held, Q, WaitNotify) -> "
        "    receive "
        "      {acquire, From, Ref} when Held =:= none -> "
        "        From ! {granted, Ref}, L(From, Q, WaitNotify); "
        "      {acquire, From, Ref} -> "
        "        case WaitNotify of undefined -> ok; P -> P ! waiter_blocked end, "
        "        L(Held, Q ++ [{From, Ref}], undefined); "
        "      {release, From, Ref} when Held =:= From -> "
        "        From ! {released, Ref}, "
        "        case Q of "
        "          [] -> L(none, [], WaitNotify); "
        "          [{Next, NRef} | Rest] -> Next ! {granted, NRef}, L(Next, Rest, WaitNotify) "
        "        end; "
        "      {notify_waiter, P} -> L(Held, Q, P) "
        "    end "
        "  end, Loop(none, [], undefined) "
        "end), "
        "Acq = fun() -> Ref = make_ref(), LockMgr ! {acquire, self(), Ref}, "
        "  receive {granted, Ref} -> {ok, [0]} after 5000 -> exit(lock_timeout) end end, "
        "Rel = fun() -> Ref = make_ref(), LockMgr ! {release, self(), Ref}, "
        "  receive {released, Ref} -> {ok, [0]} after 5000 -> exit(unlock_timeout) end end, "
        "ok = ~p:host_ctl(reset), "
        "%% Phase 1: deterministic handoff with holder paused until waiter blocks.\n"
        "LockMgr ! {notify_waiter, Self}, "
        "HImps = #{{<<\"storage\">>, <<\"lock\">>} => fun(_, _) -> Acq() end, "
        "  {<<\"storage\">>, <<\"unlock\">>} => fun(_, _) -> Rel() end, "
        "  {<<\"storage\">>, <<\"step\">>} => fun(_, [V]) -> "
        "    Self ! holder_in_step, receive proceed -> {ok, [V + 1]} after 5000 -> exit(no_proceed) end end}, "
        "WImps = #{{<<\"storage\">>, <<\"lock\">>} => fun(_, _) -> Acq() end, "
        "  {<<\"storage\">>, <<\"unlock\">>} => fun(_, _) -> Rel() end, "
        "  {<<\"storage\">>, <<\"step\">>} => fun(_, [V]) -> {ok, [V + 1]} end}, "
        "Holder = spawn_link(fun() -> "
        "  {ok, I} = ~p:new(#{max_fibers => 1, imports => HImps}), "
        "  {ok, [101]} = ~p:call(I, <<\"tx\">>, [1, 100]), "
        "  ok = ~p:destroy(I), Self ! holder_done end), "
        "receive holder_in_step -> ok after 5000 -> halt(2) end, "
        "Waiter = spawn_link(fun() -> "
        "  {ok, I} = ~p:new(#{max_fibers => 1, imports => WImps}), "
        "  {ok, [201]} = ~p:call(I, <<\"tx\">>, [1, 200]), "
        "  ok = ~p:destroy(I), Self ! waiter_done end), "
        "receive waiter_blocked -> ok after 5000 -> halt(3) end, "
        "Holder ! proceed, "
        "receive holder_done -> ok after 5000 -> halt(4) end, "
        "receive waiter_done -> ok after 5000 -> halt(5) end, "
        "ok = ~p:host_ctl(reset), "
        "%% Phase 2: 4 instances x 20 contended transactions reusing 1 stack each.\n"
        "Workers = [spawn_link(fun() -> "
        "  {ok, I} = ~p:new(#{max_fibers => 1, imports => WImps}), "
        "  lists:foreach(fun(N) -> "
        "    {ok, [R]} = ~p:call(I, <<\"tx\">>, [1, N]), "
        "    R = N + 1 "
        "  end, lists:seq(1, 20)), "
        "  ok = ~p:destroy(I), Self ! {w_done, W} "
        "end) || W <- lists:seq(1, 4)], "
        "lists:foreach(fun(W) -> receive {w_done, W} -> ok after 10000 -> halt(6) end end, lists:seq(1, 4)), "
        "_ = {Waiter, Workers}, "
        "#{maps := Maps, unmaps := Unmaps, bad_unmaps := 0, active := Act} = ~p:host_ctl(stats), "
        "io:format(\"CONTEND:~~p:~~p:~~p:~~p~~n\", [2 + 80, Maps, Unmaps, length(Act)]), "
        "halt(0).",
        [Mod, Mod, Mod, Mod, Mod, Mod, Mod, Mod, Mod, Mod, Mod, Mod])),
    Port = open_port({spawn_executable, Erl},
                     [{args, ["+SDcpu", "1:1", "-noshell", "-pa", OutDir,
                              "-eval", Expr]},
                      binary, exit_status, stderr_to_stdout]),
    Out = collect_port_out(Port, []),
    case re:run(Out, <<"CONTEND:([0-9]+):([0-9]+):([0-9]+):([0-9]+)">>,
                [{capture, all_but_first, list}]) of
        {match, [D, M, U, A]} ->
            {ok, {list_to_integer(D), list_to_integer(M),
                  list_to_integer(U), list_to_integer(A)}};
        nomatch ->
            ct:fail({lock_contention_child_failed, Out})
    end.

%%% --------------------------------- 8. Rebar3 cache key fiber invalidation ---

rebar_cache_key_fiber_options(Config) ->
    Dir = ?config(out_dir, Config),
    Wasm = <<0, "asm", 1, 0, 0, 0>>,
    Base = #{wasm => "x.wasm", module => w2n_ck_fiber},
    K0 = wasm2nif_rebar:cache_key(Wasm, Dir, Base),
    K1 = wasm2nif_rebar:cache_key(Wasm, Dir, Base#{fibers => true}),
    K2 = wasm2nif_rebar:cache_key(Wasm, Dir, Base#{erlang_imports => all}),
    K3 = wasm2nif_rebar:cache_key(Wasm, Dir, Base#{keep_custom_sections => [<<"a">>]}),
    ?assertNotEqual(K0, K1),
    ?assertNotEqual(K0, K2),
    ?assertNotEqual(K0, K3),
    ?assertNotEqual(K1, K2).

%%% ---------------------------------------------------------------- helpers ---

sp_in_mapping(SpSigned, {Base, Len}, PageSz) ->
    Sp = SpSigned band 16#FFFFFFFFFFFFFFFF,
    Sp >= Base + PageSz andalso Sp < Base + Len.

wait_run_sp(Mod, Inst, Attempts) ->
    case Mod:call(Inst, <<"run_sp">>, []) of
        {error, #{kind := busy}} when Attempts > 0 ->
            timer:sleep(5),
            wait_run_sp(Mod, Inst, Attempts - 1);
        Other ->
            Other
    end.

wait_zero_active(Mod, Attempts) ->
    erlang:garbage_collect(),
    case Mod:host_ctl(stats) of
        #{active := []} ->
            ok;
        _ when Attempts > 0 ->
            timer:sleep(10),
            wait_zero_active(Mod, Attempts - 1);
        Stats ->
            ct:fail({expected_zero_active_mappings, Stats})
    end.

find_erl_exec() ->
    case os:getenv("BINDIR") of
        false ->
            os:find_executable("erl");
        BinDir ->
            Cand = filename:join(BinDir, "erlexec"),
            case filelib:is_regular(Cand) of
                true -> Cand;
                false -> os:find_executable("erl")
            end
    end.

collect_port_out(Port, Acc) ->
    receive
        {Port, {data, D}} ->
            collect_port_out(Port, [D | Acc]);
        {Port, {exit_status, _}} ->
            iolist_to_binary(lists:reverse(Acc))
    end.

stack_probe_header() ->
    <<
        "#ifndef W2N_TEST_STACK_PROBE_H\n"
        "#define W2N_TEST_STACK_PROBE_H\n"
        "#include <sys/mman.h>\n"
        "#include <unistd.h>\n"
        "#include <stdlib.h>\n"
        "#include <string.h>\n"
        "#define W2N_PROBE_MAX_ACTIVE 64\n"
        "typedef struct {\n"
        "    uintptr_t base;\n"
        "    size_t len;\n"
        "} w2n_probe_map_t;\n"
        "static W2N_UNUSED ErlNifMutex *w2n_probe_lock = NULL;\n"
        "static W2N_UNUSED uint64_t w2n_probe_maps = 0;\n"
        "static W2N_UNUSED uint64_t w2n_probe_unmaps = 0;\n"
        "static W2N_UNUSED uint64_t w2n_probe_mprotects = 0;\n"
        "static W2N_UNUSED uint64_t w2n_probe_guard_ok = 0;\n"
        "static W2N_UNUSED uint64_t w2n_probe_bad_unmaps = 0;\n"
        "static W2N_UNUSED w2n_probe_map_t w2n_probe_active[W2N_PROBE_MAX_ACTIVE];\n"
        "static W2N_UNUSED size_t w2n_probe_active_n = 0;\n"
        "static W2N_UNUSED size_t w2n_probe_page_size(void) {\n"
        "    long ps = sysconf(_SC_PAGESIZE);\n"
        "    return (ps > 0 && (ps & (ps - 1)) == 0) ? (size_t)ps : 4096u;\n"
        "}\n"
        "static W2N_UNUSED int w2n_probe_on_load(ErlNifEnv *env, void **priv, ERL_NIF_TERM info) {\n"
        "    (void)env; (void)priv; (void)info;\n"
        "    w2n_probe_lock = enif_mutex_create(\"w2n_probe\");\n"
        "    return w2n_probe_lock ? 0 : -1;\n"
        "}\n"
        "static W2N_UNUSED void w2n_probe_unload(ErlNifEnv *env, void *priv) {\n"
        "    (void)env; (void)priv;\n"
        "    if (w2n_probe_lock) {\n"
        "        enif_mutex_destroy(w2n_probe_lock);\n"
        "        w2n_probe_lock = NULL;\n"
        "    }\n"
        "}\n"
        "static W2N_NOINLINE W2N_UNUSED uint64_t w2n_probe_sp(w2n_rt_t *rt) {\n"
        "    (void)rt;\n"
        "#if defined(__GNUC__) || defined(__clang__)\n"
        "    return (uint64_t)(uintptr_t)__builtin_frame_address(0);\n"
        "#else\n"
        "    uint8_t marker = 0;\n"
        "    volatile uintptr_t addr = (uintptr_t)&marker;\n"
        "    return (uint64_t)addr;\n"
        "#endif\n"
        "}\n"
        "static W2N_UNUSED void *w2n_probe_mmap(void *addr, size_t len, int prot,\n"
        "                                       int flags, int fd, off_t off) {\n"
        "    void *p = mmap(addr, len, prot, flags, fd, off);\n"
        "    if (p != MAP_FAILED) {\n"
        "        if (w2n_probe_lock) enif_mutex_lock(w2n_probe_lock);\n"
        "        w2n_probe_maps++;\n"
        "        if (w2n_probe_active_n < W2N_PROBE_MAX_ACTIVE) {\n"
        "            w2n_probe_active[w2n_probe_active_n].base = (uintptr_t)p;\n"
        "            w2n_probe_active[w2n_probe_active_n].len = len;\n"
        "            w2n_probe_active_n++;\n"
        "        }\n"
        "        if (w2n_probe_lock) enif_mutex_unlock(w2n_probe_lock);\n"
        "    }\n"
        "    return p;\n"
        "}\n"
        "static W2N_UNUSED int w2n_probe_mprotect(void *addr, size_t len, int prot) {\n"
        "    int rc = mprotect(addr, len, prot);\n"
        "    if (rc == 0 && prot == PROT_NONE) {\n"
        "        size_t ps = w2n_probe_page_size();\n"
        "        if (w2n_probe_lock) enif_mutex_lock(w2n_probe_lock);\n"
        "        w2n_probe_mprotects++;\n"
        "        if (len == ps) {\n"
        "            for (size_t i = 0; i < w2n_probe_active_n; i++) {\n"
        "                if (w2n_probe_active[i].base == (uintptr_t)addr) {\n"
        "                    w2n_probe_guard_ok++;\n"
        "                    break;\n"
        "                }\n"
        "            }\n"
        "        }\n"
        "        if (w2n_probe_lock) enif_mutex_unlock(w2n_probe_lock);\n"
        "    }\n"
        "    return rc;\n"
        "}\n"
        "static W2N_UNUSED int w2n_probe_munmap(void *addr, size_t len) {\n"
        "    int rc = munmap(addr, len);\n"
        "    if (w2n_probe_lock) enif_mutex_lock(w2n_probe_lock);\n"
        "    w2n_probe_unmaps++;\n"
        "    int found = 0;\n"
        "    for (size_t i = 0; i < w2n_probe_active_n; i++) {\n"
        "        if (w2n_probe_active[i].base == (uintptr_t)addr &&\n"
        "            w2n_probe_active[i].len == len) {\n"
        "            w2n_probe_active[i] = w2n_probe_active[w2n_probe_active_n - 1];\n"
        "            w2n_probe_active_n--;\n"
        "            found = 1;\n"
        "            break;\n"
        "        }\n"
        "    }\n"
        "    if (!found) w2n_probe_bad_unmaps++;\n"
        "    if (w2n_probe_lock) enif_mutex_unlock(w2n_probe_lock);\n"
        "    return rc;\n"
        "}\n"
        "static W2N_UNUSED ERL_NIF_TERM w2n_probe_ctl(ErlNifEnv *env, void *priv,\n"
        "                                             ERL_NIF_TERM arg) {\n"
        "    char atom[16];\n"
        "    (void)priv;\n"
        "    if (!enif_get_atom(env, arg, atom, sizeof(atom), ERL_NIF_LATIN1))\n"
        "        return enif_make_badarg(env);\n"
        "    if (strcmp(atom, \"reset\") == 0) {\n"
        "        if (w2n_probe_lock) enif_mutex_lock(w2n_probe_lock);\n"
        "        w2n_probe_maps = 0;\n"
        "        w2n_probe_unmaps = 0;\n"
        "        w2n_probe_mprotects = 0;\n"
        "        w2n_probe_guard_ok = 0;\n"
        "        w2n_probe_bad_unmaps = 0;\n"
        "        if (w2n_probe_lock) enif_mutex_unlock(w2n_probe_lock);\n"
        "        return enif_make_atom(env, \"ok\");\n"
        "    }\n"
        "    if (strcmp(atom, \"stats\") == 0) {\n"
        "        if (w2n_probe_lock) enif_mutex_lock(w2n_probe_lock);\n"
        "        uint64_t maps = w2n_probe_maps;\n"
        "        uint64_t unmaps = w2n_probe_unmaps;\n"
        "        uint64_t mprotects = w2n_probe_mprotects;\n"
        "        uint64_t guard_ok = w2n_probe_guard_ok;\n"
        "        uint64_t bad_unmaps = w2n_probe_bad_unmaps;\n"
        "        size_t n = w2n_probe_active_n;\n"
        "        w2n_probe_map_t snap[W2N_PROBE_MAX_ACTIVE];\n"
        "        if (n > 0) memcpy(snap, w2n_probe_active, n * sizeof(snap[0]));\n"
        "        if (w2n_probe_lock) enif_mutex_unlock(w2n_probe_lock);\n"
        "        ERL_NIF_TERM act = enif_make_list(env, 0);\n"
        "        for (size_t i = n; i > 0; i--) {\n"
        "            ERL_NIF_TERM pair = enif_make_tuple2(\n"
        "                env,\n"
        "                enif_make_uint64(env, (ErlNifUInt64)snap[i - 1].base),\n"
        "                enif_make_uint64(env, (ErlNifUInt64)snap[i - 1].len));\n"
        "            act = enif_make_list_cell(env, pair, act);\n"
        "        }\n"
        "        ERL_NIF_TERM keys[7] = {\n"
        "            enif_make_atom(env, \"maps\"),\n"
        "            enif_make_atom(env, \"unmaps\"),\n"
        "            enif_make_atom(env, \"mprotects\"),\n"
        "            enif_make_atom(env, \"guard_ok\"),\n"
        "            enif_make_atom(env, \"bad_unmaps\"),\n"
        "            enif_make_atom(env, \"page_size\"),\n"
        "            enif_make_atom(env, \"active\")\n"
        "        };\n"
        "        ERL_NIF_TERM vals[7] = {\n"
        "            enif_make_uint64(env, maps),\n"
        "            enif_make_uint64(env, unmaps),\n"
        "            enif_make_uint64(env, mprotects),\n"
        "            enif_make_uint64(env, guard_ok),\n"
        "            enif_make_uint64(env, bad_unmaps),\n"
        "            enif_make_uint64(env, (ErlNifUInt64)w2n_probe_page_size()),\n"
        "            act\n"
        "        };\n"
        "        ERL_NIF_TERM map;\n"
        "        enif_make_map_from_arrays(env, keys, vals, 7, &map);\n"
        "        return map;\n"
        "    }\n"
        "    return enif_make_badarg(env);\n"
        "}\n"
        "#define mmap(a, l, p, f, fd, o) w2n_probe_mmap((a), (l), (p), (f), (fd), (o))\n"
        "#define munmap(a, l)            w2n_probe_munmap((a), (l))\n"
        "#define mprotect(a, l, p)       w2n_probe_mprotect((a), (l), (p))\n"
        "#endif\n"
    >>.

encode_custom_section(Name, Payload) ->
    NameLen = encode_uleb128(byte_size(Name)),
    Body = <<NameLen/binary, Name/binary, Payload/binary>>,
    BodyLen = encode_uleb128(byte_size(Body)),
    <<0, BodyLen/binary, Body/binary>>.

encode_uleb128(N) when N < 128 ->
    <<N:8>>;
encode_uleb128(N) ->
    B = (N band 16#7F) bor 16#80,
    <<B:8, (encode_uleb128(N bsr 7))/binary>>.
