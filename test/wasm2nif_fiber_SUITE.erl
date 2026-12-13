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
    rebar_cache_key_fiber_options/1
]).

all() ->
    [
        imported_memory_sizing_and_metadata,
        erlang_imports_and_hybrid_c_imports,
        cooperative_multi_fiber_unkernel_switch,
        fiber_trap_isolation_and_limits,
        fiber_idle_and_preemption_kill,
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

%%% --------------------------------- 6. Rebar3 cache key fiber invalidation ---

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
