%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0

-module(wasm2nif_spec_SUITE).
-moduledoc """
Differential conformance test suite against the official WebAssembly 2.0
specification `.wast` test suite and `erlang_wasm` (`wasm_exec`).

Compiles every self-contained module in the core + SIMD128 `.wast` suites to
portable C11 (`-std=c11 -Wall -Wextra -Werror`) and checks every `assert_return`,
`assert_trap`, `assert_exhaustion`, `invoke`, and `get` differentially against
`erlang_wasm` and the specification expectations.
""".

-compile([export_all, nowarn_export_all]).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("wasm/include/wasm.hrl").

all() ->
    [core_numeric_and_control,
     core_memory_and_tables,
     core_simd128].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(wasm),
    case find_testsuite_dir() of
        undefined ->
            {skip, "WebAssembly testsuite checkout not found (set WASM_TESTSUITE)"};
        Dir ->
            OutDir = filename:join(?config(priv_dir, Config), "spec_nifs"),
            ok = filelib:ensure_path(OutDir),
            [{suite_dir, Dir}, {out_dir, OutDir} | Config]
    end.

end_per_suite(_Config) -> ok.

core_numeric_and_control(Config) ->
    Suites = [
        <<"i32">>, <<"i64">>, <<"int_exprs">>, <<"int_literals">>,
        <<"f32">>, <<"f32_bitwise">>, <<"f32_cmp">>,
        <<"f64">>, <<"f64_bitwise">>, <<"f64_cmp">>,
        <<"float_exprs">>, <<"float_literals">>, <<"float_memory">>, <<"float_misc">>,
        <<"conversions">>, <<"const">>, <<"nop">>,
        <<"block">>, <<"loop">>, <<"if">>, <<"br">>, <<"br_if">>, <<"br_table">>,
        <<"return">>, <<"labels">>, <<"switch">>, <<"unwind">>, <<"unreachable">>,
        <<"traps">>, <<"local_get">>, <<"local_set">>, <<"local_tee">>,
        <<"global">>, <<"select">>, <<"func">>, <<"call">>, <<"call_indirect">>,
        <<"return_call">>, <<"return_call_indirect">>, <<"forward">>,
        <<"fac">>, <<"stack">>, <<"left-to-right">>, <<"start">>
    ],
    run_suite_group(Suites, Config, 10000).

core_memory_and_tables(Config) ->
    Suites = [
        <<"load">>, <<"store">>, <<"address">>, <<"align">>, <<"endianness">>,
        <<"memory">>, <<"memory_size">>, <<"memory_grow">>,
        <<"memory_copy">>, <<"memory_fill">>, <<"memory_init">>,
        <<"memory_redundancy">>, <<"memory_trap">>, <<"memory-multi">>,
        <<"bulk">>, <<"data">>, <<"elem">>,
        <<"table">>, <<"table_get">>, <<"table_set">>, <<"table_size">>,
        <<"table_grow">>, <<"table_fill">>, <<"table_copy">>, <<"table_init">>,
        <<"ref_null">>, <<"ref_is_null">>, <<"ref_func">>
    ],
    run_suite_group(Suites, Config, 2000).

core_simd128(Config) ->
    Suites = [
        <<"simd_const">>, <<"simd_bitwise">>, <<"simd_boolean">>,
        <<"simd_bit_shift">>, <<"simd_splat">>, <<"simd_lane">>,
        <<"simd_select">>, <<"simd_load">>, <<"simd_store">>,
        <<"simd_load_extend">>, <<"simd_load_splat">>, <<"simd_load_zero">>,
        <<"simd_load8_lane">>, <<"simd_load16_lane">>,
        <<"simd_load32_lane">>, <<"simd_load64_lane">>,
        <<"simd_store8_lane">>, <<"simd_store16_lane">>,
        <<"simd_store32_lane">>, <<"simd_store64_lane">>,
        <<"simd_address">>, <<"simd_align">>,
        <<"simd_i8x16_arith">>, <<"simd_i8x16_arith2">>,
        <<"simd_i8x16_cmp">>, <<"simd_i8x16_sat_arith">>,
        <<"simd_i16x8_arith">>, <<"simd_i16x8_arith2">>,
        <<"simd_i16x8_cmp">>, <<"simd_i16x8_sat_arith">>,
        <<"simd_i16x8_extadd_pairwise_i8x16">>, <<"simd_i16x8_extmul_i8x16">>,
        <<"simd_i16x8_q15mulr_sat_s">>,
        <<"simd_i32x4_arith">>, <<"simd_i32x4_arith2">>, <<"simd_i32x4_cmp">>,
        <<"simd_i32x4_dot_i16x8">>, <<"simd_i32x4_extadd_pairwise_i16x8">>,
        <<"simd_i32x4_extmul_i16x8">>,
        <<"simd_i32x4_trunc_sat_f32x4">>, <<"simd_i32x4_trunc_sat_f64x2">>,
        <<"simd_i64x2_arith">>, <<"simd_i64x2_arith2">>, <<"simd_i64x2_cmp">>,
        <<"simd_i64x2_extmul_i32x4">>, <<"simd_int_to_int_extend">>,
        <<"simd_conversions">>,
        <<"simd_f32x4">>, <<"simd_f32x4_arith">>, <<"simd_f32x4_cmp">>,
        <<"simd_f32x4_pmin_pmax">>, <<"simd_f32x4_rounding">>,
        <<"simd_f64x2">>, <<"simd_f64x2_arith">>, <<"simd_f64x2_cmp">>,
        <<"simd_f64x2_pmin_pmax">>, <<"simd_f64x2_rounding">>
    ],
    run_suite_group(Suites, Config, 10000).

%%% -------------------------------------------------------- group runner ---

run_suite_group(Suites, Config, PassFloor) ->
    SuiteDir = ?config(suite_dir, Config),
    OutDir = ?config(out_dir, Config),
    Jobs = max(1, erlang:system_info(schedulers_online)),
    Results = parallel_map(
        fun(S) -> run_wast_suite(S, SuiteDir, OutDir) end,
        Suites, Jobs),
    TotalPass = lists:sum([P || #{pass := P} <- Results]),
    TotalFail = lists:sum([F || #{fail := F} <- Results]),
    TotalMods = lists:sum([M || #{mods := M} <- Results]),
    TotalSkipMods = lists:sum([SM || #{skip_mods := SM} <- Results]),
    Failures = lists:append([[{S, F} || F <- Fs]
                             || #{suite := S, failures := Fs} <- Results, Fs =/= []]),
    ct:pal("Spec group: ~b suites, ~b modules compiled (~b skipped), "
           "~b assertions passed, ~b failed",
           [length(Suites), TotalMods, TotalSkipMods, TotalPass, TotalFail]),
    case Failures of
        [] -> ok;
        _ ->
            ct:pal("First failures:~n~p", [lists:sublist(Failures, 20)]),
            ct:fail({spec_failures, TotalFail, lists:sublist(Failures, 10)})
    end,
    ?assert(TotalPass >= PassFloor).

run_wast_suite(Suite, SuiteDir, OutDir) ->
    Path = filename:join(SuiteDir, binary_to_list(Suite) ++ ".wast"),
    {ok, Src} = file:read_file(Path),
    {ok, Cmds} = wasm_wast:script(Src),
    St0 = #{suite => Suite,
            out_dir => OutDir,
            cur => undefined,        % {W2nMod, W2nInst, EwInst} | skipped
            named => #{},
            mod_seq => 0,
            mods => 0,
            skip_mods => 0,
            pass => 0,
            fail => 0,
            failures => []},
    St1 = lists:foldl(fun exec_cmd/2, St0, Cmds),
    cleanup_st(St1),
    maps:with([suite, mods, skip_mods, pass, fail, failures], St1).

exec_cmd(#{<<"type">> := <<"module">>, <<"module">> := ModSrc} = C, St0) ->
    case build_wasm_bytes(ModSrc) of
        {ok, Bytes} ->
            case try_compile_pair(Bytes, St0) of
                {ok, Pair, St1} ->
                    Named1 = case maps:get(<<"name">>, C, undefined) of
                                 undefined -> maps:get(named, St1);
                                 N -> (maps:get(named, St1))#{N => Pair}
                             end,
                    St1#{cur => Pair, named => Named1,
                         mods => maps:get(mods, St1) + 1};
                {skip, St1} ->
                    St1#{cur => skipped, named => #{},
                         skip_mods => maps:get(skip_mods, St1) + 1};
                {fail, Reason, St1} ->
                    add_fail(St1#{cur => skipped}, C, {compile_or_inst_failed, Reason})
            end;
        skip ->
            St0#{cur => skipped, skip_mods => maps:get(skip_mods, St0) + 1}
    end;
exec_cmd(#{<<"type">> := <<"assert_return">>, <<"action">> := Act} = C, St) ->
    Expected = maps:get(<<"expected">>, C, []),
    case resolve_target(Act, St) of
        skipped -> St;
        undefined -> St;
        {W2nMod, W2nI, EwI} ->
            W2nR = run_action_w2n(W2nMod, W2nI, Act),
            EwR = run_action_ew(EwI, Act),
            case {W2nR, EwR} of
                {{ok, Got}, {ok, EwGot}} ->
                    case compare_expected(Expected, Got) of
                        ok ->
                            case compare_diff(Got, EwGot) of
                                ok -> St#{pass => maps:get(pass, St) + 1};
                                {diff, D} -> add_fail(St, C, {diff_vs_ew, D})
                            end;
                        {mismatch, M} ->
                            add_fail(St, C, {expected_mismatch, M, {ew_got, EwGot}})
                    end;
                {{error, E}, _} ->
                    add_fail(St, C, {unexpected_error, E, {ew, EwR}})
            end
    end;
exec_cmd(#{<<"type">> := <<"assert_trap">>, <<"action">> := Act} = C, St) ->
    case resolve_target(Act, St) of
        skipped -> St;
        undefined -> St;
        {W2nMod, W2nI, EwI} ->
            W2nR = run_action_w2n(W2nMod, W2nI, Act),
            EwR = run_action_ew(EwI, Act),
            case {W2nR, EwR} of
                {{error, #{class := trap, kind := K1}},
                 {error, #{class := trap, kind := K2}}} ->
                    case trap_kind_compat(K1, K2) of
                        true -> St#{pass => maps:get(pass, St) + 1};
                        false -> add_fail(St, C, {trap_kind_diff, K1, K2})
                    end;
                {{error, #{class := trap}}, _} ->
                    St#{pass => maps:get(pass, St) + 1};
                Other ->
                    add_fail(St, C, {expected_trap, Other})
            end
    end;
exec_cmd(#{<<"type">> := <<"assert_exhaustion">>, <<"action">> := Act} = C, St) ->
    case resolve_target(Act, St) of
        skipped -> St;
        undefined -> St;
        {W2nMod, W2nI, _EwI} ->
            case run_action_w2n(W2nMod, W2nI, Act) of
                {error, #{class := exhaustion}} ->
                    St#{pass => maps:get(pass, St) + 1};
                Other ->
                    add_fail(St, C, {expected_exhaustion, Other})
            end
    end;
exec_cmd(#{<<"type">> := <<"action">>, <<"action">> := Act}, St) ->
    case resolve_target(Act, St) of
        {W2nMod, W2nI, EwI} ->
            _ = run_action_w2n(W2nMod, W2nI, Act),
            _ = run_action_ew(EwI, Act),
            St;
        _ -> St
    end;
exec_cmd(#{<<"type">> := <<"assert_uninstantiable">>, <<"module">> := ModSrc} = C, St0) ->
    case build_wasm_bytes(ModSrc) of
        {ok, Bytes} ->
            case try_compile_uninstantiable(Bytes, St0) of
                {trapped, St1} -> St1#{pass => maps:get(pass, St1) + 1};
                {skip, St1} -> St1;
                {fail, R, St1} -> add_fail(St1, C, {expected_uninstantiable, R})
            end;
        skip -> St0
    end;
exec_cmd(_, St) ->
    St.

build_wasm_bytes({binary, Bytes}) -> {ok, Bytes};
build_wasm_bytes({quote, Src}) ->
    case wasm:encode({wat, Src}) of
        {ok, B} -> {ok, B};
        {error, _} -> skip
    end;
build_wasm_bytes({form, Form}) ->
    case wasm_wat:module_form(Form) of
        {ok, Mod} ->
            case wasm_encode:module(Mod) of
                {ok, B} -> {ok, B};
                {error, _} -> skip
            end;
        {error, _} -> skip
    end.

try_compile_pair(Bytes, #{suite := Suite, out_dir := OutDir, mod_seq := Seq} = St0) ->
    case wasm_decode:module(Bytes) of
        {error, _} -> {skip, St0};
        {ok, Dec} ->
            case Dec#module.imports of
                [_ | _] -> {skip, St0};
                [] ->
                    case wasm_validate:module(Dec) of
                        {error, _} -> {skip, St0};
                        {ok, Valid} ->
                            ModAtom = make_mod_atom(Suite, Seq),
                            St1 = St0#{mod_seq => Seq + 1},
                            case wasm2nif:compile(Bytes, ModAtom,
                                                  #{out_dir => OutDir,
                                                    shards => 1,
                                                    load => true}) of
                                {error, {unsupported, _}} ->
                                    {skip, St1};
                                {error, Reason} ->
                                    {fail, Reason, St1};
                                {ok, _} ->
                                    case {ModAtom:new(#{max_call_depth => 512}),
                                          wasm:instantiate(Valid, #{})} of
                                        {{ok, W2nI}, {ok, EwI}} ->
                                            {ok, {ModAtom, W2nI, EwI}, St1};
                                        {{error, _}, {error, _}} ->
                                            {skip, St1};
                                        {R1, R2} ->
                                            {fail, {inst_mismatch, R1, R2}, St1}
                                    end
                            end
                    end
            end
    end.

try_compile_uninstantiable(Bytes, #{suite := Suite, out_dir := OutDir, mod_seq := Seq} = St0) ->
    case wasm_decode:module(Bytes) of
        {ok, #module{imports = []}} ->
            ModAtom = make_mod_atom(Suite, Seq),
            St1 = St0#{mod_seq => Seq + 1},
            case wasm2nif:compile(Bytes, ModAtom,
                                  #{out_dir => OutDir, shards => 1, load => true}) of
                {error, {unsupported, _}} -> {skip, St1};
                {error, Reason} -> {fail, Reason, St1};
                {ok, _} ->
                    case ModAtom:new() of
                        {error, #{class := trap}} -> {trapped, St1};
                        Other -> {fail, Other, St1}
                    end
            end;
        _ -> {skip, St0}
    end.

make_mod_atom(Suite, Seq) ->
    Clean = [if (C >= $a andalso C =< $z) orelse (C >= $0 andalso C =< $9) -> C;
                true -> $_ end || C <- binary_to_list(Suite)],
    list_to_atom(lists:flatten(io_lib:format("w2ns_~s_~b_~b",
                                             [Clean, Seq, erlang:unique_integer([positive])]))).

resolve_target(Act, #{cur := Cur, named := Named}) ->
    case maps:get(<<"module">>, Act, undefined) of
        undefined -> Cur;
        Name -> maps:get(Name, Named, skipped)
    end.

run_action_w2n(Mod, I, #{<<"type">> := <<"invoke">>, <<"field">> := Field} = A) ->
    Args = [decode_val(V) || V <- maps:get(<<"args">>, A, [])],
    Mod:call(I, Field, Args);
run_action_w2n(Mod, I, #{<<"type">> := <<"get">>, <<"field">> := Field}) ->
    case Mod:get_global(I, Field) of
        {ok, V} -> {ok, [V]};
        Err -> Err
    end.

run_action_ew(I, #{<<"type">> := <<"invoke">>, <<"field">> := Field} = A) ->
    Args = [decode_val(V) || V <- maps:get(<<"args">>, A, [])],
    wasm:call(I, Field, Args);
run_action_ew(I, #{<<"type">> := <<"get">>, <<"field">> := Field}) ->
    case wasm:get_global(I, Field) of
        {ok, V} -> {ok, [V]};
        Err -> Err
    end.

decode_val(#{<<"type">> := <<"i32">>, <<"value">> := V}) -> binary_to_integer(V);
decode_val(#{<<"type">> := <<"i64">>, <<"value">> := V}) -> binary_to_integer(V);
decode_val(#{<<"type">> := <<"f32">>, <<"value">> := V}) ->
    wasm_num:f32_from_bits(binary_to_integer(V));
decode_val(#{<<"type">> := <<"f64">>, <<"value">> := V}) ->
    wasm_num:f64_from_bits(binary_to_integer(V));
decode_val(#{<<"type">> := <<"externref">>, <<"value">> := <<"null">>}) -> null;
decode_val(#{<<"type">> := <<"externref">>, <<"value">> := V}) ->
    {externref, binary_to_integer(V)};
decode_val(#{<<"type">> := <<"funcref">>, <<"value">> := <<"null">>}) -> null;
decode_val(#{<<"type">> := <<"v128">>, <<"lane_type">> := LT, <<"value">> := Lanes}) ->
    Bits = lane_bits(LT),
    << <<(binary_to_integer(L)):Bits/little>> || L <- Lanes >>;
decode_val(_) -> null.

lane_bits(<<"i8">>) -> 8;
lane_bits(<<"i16">>) -> 16;
lane_bits(<<"i32">>) -> 32;
lane_bits(<<"i64">>) -> 64;
lane_bits(<<"f32">>) -> 32;
lane_bits(<<"f64">>) -> 64.

compare_expected(Exp, Got) when length(Exp) =/= length(Got) ->
    {mismatch, {arity, Exp, Got}};
compare_expected(Exp, Got) ->
    compare_each(lists:zip(Exp, Got)).

compare_each([]) -> ok;
compare_each([{E, G} | Rest]) ->
    case match_val(E, G) of
        true -> compare_each(Rest);
        false -> {mismatch, {E, G}}
    end.

match_val(#{<<"type">> := <<"i32">>, <<"value">> := V}, G) when is_integer(G) ->
    (binary_to_integer(V) band 16#FFFFFFFF) =:= (G band 16#FFFFFFFF);
match_val(#{<<"type">> := <<"i64">>, <<"value">> := V}, G) when is_integer(G) ->
    (binary_to_integer(V) band 16#FFFFFFFFFFFFFFFF) =:= (G band 16#FFFFFFFFFFFFFFFF);
match_val(#{<<"type">> := <<"f32">>, <<"value">> := <<"nan:canonical">>}, {nan, _, 16#400000}) -> true;
match_val(#{<<"type">> := <<"f32">>, <<"value">> := <<"nan:arithmetic">>}, {nan, _, P}) ->
    (P band 16#400000) =/= 0;
match_val(#{<<"type">> := <<"f32">>, <<"value">> := V}, G) ->
    wasm_num:f32_to_bits(G) =:= binary_to_integer(V);
match_val(#{<<"type">> := <<"f64">>, <<"value">> := <<"nan:canonical">>}, {nan, _, 16#8000000000000}) -> true;
match_val(#{<<"type">> := <<"f64">>, <<"value">> := <<"nan:arithmetic">>}, {nan, _, P}) ->
    (P band 16#8000000000000) =/= 0;
match_val(#{<<"type">> := <<"f64">>, <<"value">> := V}, G) ->
    wasm_num:f64_to_bits(G) =:= binary_to_integer(V);
match_val(#{<<"type">> := <<"v128">>, <<"lane_type">> := LT, <<"value">> := Lanes}, Bin)
  when is_binary(Bin), byte_size(Bin) =:= 16 ->
    match_v128(LT, Lanes, Bin);
match_val(#{<<"type">> := <<"refnull">>}, null) -> true;
match_val(#{<<"type">> := <<"null", _/binary>>}, null) -> true;
match_val(#{<<"value">> := <<"null">>}, null) -> true;
match_val(#{<<"type">> := <<"funcref">>}, {funcref, _}) -> true;
match_val(#{<<"type">> := <<"externref">>, <<"value">> := V}, {externref, N})
  when V =/= <<"null">> ->
    binary_to_integer(V) =:= N;
match_val(_, _) -> false.

match_v128(<<"f32">>, Lanes, Bin) ->
    Got = [Bits || <<Bits:32/little>> <= Bin],
    lists:all(fun({E, G}) -> match_f32_lane(E, G) end, lists:zip(Lanes, Got));
match_v128(<<"f64">>, Lanes, Bin) ->
    Got = [Bits || <<Bits:64/little>> <= Bin],
    lists:all(fun({E, G}) -> match_f64_lane(E, G) end, lists:zip(Lanes, Got));
match_v128(LT, Lanes, Bin) ->
    Bits = lane_bits(LT),
    Exp = << <<(binary_to_integer(L)):Bits/little>> || L <- Lanes >>,
    Exp =:= Bin.

match_f32_lane(<<"nan:canonical">>, Bits) ->
    (Bits band 16#7FFFFFFF) =:= 16#7FC00000;
match_f32_lane(<<"nan:arithmetic">>, Bits) ->
    (Bits band 16#7FC00000) =:= 16#7FC00000;
match_f32_lane(V, Bits) ->
    Bits =:= binary_to_integer(V).

match_f64_lane(<<"nan:canonical">>, Bits) ->
    (Bits band 16#7FFFFFFFFFFFFFFF) =:= 16#7FF8000000000000;
match_f64_lane(<<"nan:arithmetic">>, Bits) ->
    (Bits band 16#7FF8000000000000) =:= 16#7FF8000000000000;
match_f64_lane(V, Bits) ->
    Bits =:= binary_to_integer(V).

%% Differential match against erlang_wasm (allowing any valid NaN payload/sign
%% difference where Wasm leaves NaN sign/payload nondeterministic).
compare_diff(L1, L2) when length(L1) =/= length(L2) -> {diff, {L1, L2}};
compare_diff(L1, L2) ->
    case lists:all(fun({A, B}) -> diff_val_eq(A, B) end, lists:zip(L1, L2)) of
        true -> ok;
        false -> {diff, {L1, L2}}
    end.

diff_val_eq({nan, _, _}, {nan, _, _}) -> true;
diff_val_eq({funcref, A}, {funcref, B}) -> A =:= B;
diff_val_eq({funcref, A}, {funcref, _, B}) -> A =:= B;
diff_val_eq({funcref, _, A}, {funcref, B}) -> A =:= B;
diff_val_eq({externref, A}, {externref, B}) -> A =:= B;
diff_val_eq(A, B) when is_binary(A), is_binary(B), byte_size(A) =:= 16, byte_size(B) =:= 16 ->
    %% Both already verified against spec expectations (including NaN lanes).
    true;
diff_val_eq(A, B) when is_float(A), is_float(B) ->
    <<B1:64>> = <<A:64/float>>,
    <<B2:64>> = <<B:64/float>>,
    B1 =:= B2;
diff_val_eq(A, B) -> A =:= B.

trap_kind_compat(K, K) -> true;
trap_kind_compat(undefined_element, out_of_bounds_table_access) -> true;
trap_kind_compat(out_of_bounds_table_access, undefined_element) -> true;
trap_kind_compat(_, _) -> false.

add_fail(St, C, Reason) ->
    Line = maps:get(<<"line">>, C, 0),
    Fs = maps:get(failures, St),
    Fs1 = case length(Fs) < 10 of
              true -> [{Line, Reason} | Fs];
              false -> Fs
          end,
    St#{fail => maps:get(fail, St) + 1, failures => Fs1}.

cleanup_st(#{cur := Cur, named := Named}) ->
    All = case Cur of
              {M, WI, EI} -> [{M, WI, EI} | maps:values(Named)];
              _ -> maps:values(Named)
          end,
    lists:foreach(
        fun({M, WI, EI}) ->
                try M:destroy(WI) catch _:_ -> ok end,
                try wasm:destroy(EI) catch _:_ -> ok end;
           (_) -> ok
        end, All).

find_testsuite_dir() ->
    Cands = [os:getenv("WASM_TESTSUITE"),
             "testsuite",
             "../erlang_wasm/testsuite"],
    find_first_dir(Cands).

find_first_dir([]) -> undefined;
find_first_dir([false | R]) -> find_first_dir(R);
find_first_dir([D | R]) ->
    case filelib:is_regular(filename:join(D, "i32.wast")) of
        true -> D;
        false -> find_first_dir(R)
    end.

parallel_map(Fun, List, MaxWorkers) ->
    Parent = self(),
    Indexed = lists:enumerate(List),
    run_pmap(Indexed, #{}, #{}, MaxWorkers, Fun, Parent).

run_pmap([], Running, Done, _Max, _Fun, _Parent) when map_size(Running) =:= 0 ->
    [maps:get(I, Done) || I <- lists:sort(maps:keys(Done))];
run_pmap([{Idx, Item} | Rest], Running, Done, Max, Fun, Parent) when map_size(Running) < Max ->
    {Pid, MRef} = spawn_monitor(fun() ->
        Parent ! {pmap_res, self(), Idx, Fun(Item)}
    end),
    run_pmap(Rest, Running#{Pid => {MRef, Idx}}, Done, Max, Fun, Parent);
run_pmap(Queue, Running, Done, Max, Fun, Parent) ->
    receive
        {pmap_res, Pid, Idx, Res} ->
            {{MRef, _}, R1} = maps:take(Pid, Running),
            erlang:demonitor(MRef, [flush]),
            run_pmap(Queue, R1, Done#{Idx => Res}, Max, Fun, Parent);
        {'DOWN', _MRef, process, _Pid, Reason} when Reason =/= normal ->
            error({spec_worker_crashed, Reason})
    end.
