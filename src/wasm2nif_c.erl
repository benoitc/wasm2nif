%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0

-module(wasm2nif_c).
-moduledoc """
Pure-Erlang WebAssembly to portable C11 transpiler.

Translates a validated `#module{}` (from `erlang_wasm`) into one or more
portable C11 translation units (`shards => K`) plus a generated NIF entry
point. Structured Wasm control flow (`block`, `loop`, `if`, `br`, `br_if`,
`br_table`) compiles directly to C labels, `goto`, and typed scalar stack
locals so `cc -O2` performs full register allocation and inlining.
""".

-include_lib("wasm/include/wasm.hrl").

-export([generate/3]).

-define(DIRECT_NIF_MAX_EXPORTS, 64).
-define(DIRECT_NIF_MAX_ARGS, 8).
-define(STRAIGHT_LINE_POLL, 4096).

-type w2n_valtype() :: i32 | i64 | f32 | f64 | v128 | funcref | externref.

-record(mi, {
    mod_name       :: string(),
    sha256         :: binary(),
    types          :: tuple(),           % {#functype{}, ...}
    canon_ids      :: tuple(),           % canonical signature id per typeidx
    sig_map        :: map(),             % {Params, Results} => SigId
    sigs           :: [{non_neg_integer(), [w2n_valtype()], [w2n_valtype()]}],
    func_types     :: tuple(),           % typeidx per funcidx (imports ++ defs)
    n_imp_funcs    :: non_neg_integer(),
    imp_funcs      :: [{non_neg_integer(), binary(), binary(), typeidx()}],
    n_imp_mems     :: non_neg_integer(),
    imp_mems       :: [{binary(), binary(), #memtype{}}],
    global_types   :: tuple(),           % #globaltype{} per globalidx
    mems           :: [#memtype{}],
    tables         :: [#tabletype{}],
    datas          :: [#data{}],
    elems          :: [#elem{}],
    exports        :: [#export{}],
    start          :: undefined | funcidx(),
    uses_simd      :: boolean(),
    uses_wasi      :: boolean(),
    uses_fibers    :: boolean(),
    erlang_imp_set :: #{non_neg_integer() => true},
    has_cross_tail :: boolean(),
    host_headers   :: [string()],
    host_imports   :: map(),
    host_init      :: undefined | string(),
    host_on_load   :: undefined | string(),
    host_unload    :: undefined | string(),
    host_ctl       :: undefined | string(),
    keep_customs   :: [{binary(), binary()}],
    jobs           :: pos_integer(),
    shards         :: pos_integer(),
    linkage        :: string()           % "static " when 1 shard, "" when >1
}).

-record(frame, {
    kind     :: func | block | loop | if_,
    base     :: non_neg_integer(),
    params   :: [w2n_valtype()],
    results  :: [w2n_valtype()],
    label_id :: non_neg_integer(),
    br_types :: [w2n_valtype()]
}).

-record(cg, {
    mi          :: #mi{},
    func_idx    :: non_neg_integer(),
    func_params :: [w2n_valtype()],
    func_res    :: [w2n_valtype()],
    is_leaf     :: boolean(),
    locals      :: tuple(),
    stack       = [] :: [{non_neg_integer(), w2n_valtype()}],
    frames      = [] :: [#frame{}],
    used_vars   = #{} :: #{{non_neg_integer(), atom()} => true},
    used_labels = #{} :: #{non_neg_integer() => true},
    next_label  = 0 :: non_neg_integer(),
    unreachable = false :: boolean(),
    stmt_count  = 0 :: non_neg_integer(),
    out         = [] :: iolist()
}).

%%% ------------------------------------------------------------------- api ---

-doc """
Generate C11 source files for a validated `#module{}`.

Returns `{ok, #{files => [{Filename, IOData}], exports => ExportMeta,
uses_simd => boolean(), uses_wasi => boolean()}}` or `{error, Reason}`.
""".
-spec generate(#module{}, atom(), map()) ->
          {ok, map()} | {error, term()}.
generate(#module{} = Mod, ModNameAtom, Opts) ->
    try
        do_generate(Mod, ModNameAtom, Opts)
    catch
        throw:{wasm2nif_unsupported, Reason} ->
            {error, {unsupported, Reason}};
        throw:{wasm2nif_invalid_c_ident, Key, Bad} ->
            {error, {invalid_c_ident, Key, Bad}};
        throw:{wasm2nif_invalid_opt, Key, Bad} ->
            {error, {invalid_option, Key, Bad}}
    end.

do_generate(Mod, ModNameAtom, Opts) ->
    check_supported_module(Mod),
    ModName = atom_to_list(ModNameAtom),
    Sha256 = maps:get(sha256, Opts, <<0:256>>),
    HostHeaders = maps:get(host_headers, Opts, []),
    HostImports = maps:get(host_imports, Opts, #{}),
    HostInit = validate_opt_c_ident(host_init, maps:get(host_init, Opts, undefined)),
    HostOnLoad = validate_opt_c_ident(host_on_load, maps:get(host_on_load, Opts, undefined)),
    HostUnload = validate_opt_c_ident(host_unload, maps:get(host_unload, Opts, undefined)),
    HostCtl = validate_opt_c_ident(host_ctl, maps:get(host_ctl, Opts, undefined)),
    validate_host_import_idents(HostImports),
    FibersOpt = parse_bool_opt(fibers, maps:get(fibers, Opts, false)),
    ErlangImpsOpt = parse_erlang_imports_opt(maps:get(erlang_imports, Opts, none)),
    KeepCustomNames = parse_keep_customs_opt(maps:get(keep_custom_sections, Opts, [])),
    Jobs = max(1, maps:get(jobs, Opts, erlang:system_info(schedulers_online))),

    %% Extract function bodies once (avoiding repeated decoding).
    FuncBodies = [wasm_validate:body(F) || F <- Mod#module.funcs],
    {UsesSimd, HasCrossTail} = scan_module_features(Mod, FuncBodies),

    %% Inspect imports (functions and imported linear memories).
    ImpFuncs = collect_imported_funcs(Mod#module.imports),
    ImpMems = collect_imported_mems(Mod#module.imports),
    AllMems = [MT || {_, _, MT} <- ImpMems] ++ Mod#module.mems,

    UsesWasiOpt = maps:get(wasi, Opts, auto),
    UsesWasi = resolve_uses_wasi(UsesWasiOpt, ImpFuncs, HostImports, ErlangImpsOpt),
    ErlangImpSet = resolve_erlang_imports(ImpFuncs, UsesWasi, HostImports, ErlangImpsOpt),
    UsesFibers = FibersOpt orelse (map_size(ErlangImpSet) > 0),

    %% Build canonical function type table.
    Types = list_to_tuple([functype_of(S) || S <- Mod#module.types]),
    {CanonIds, SigMap, Sigs} = build_sigs(Mod#module.types),
    FuncTypeList = [T || {_, _, _, T} <- ImpFuncs] ++
                   [F#func.type || F <- Mod#module.funcs],
    GlobalTypeList = [G#global.type || G <- Mod#module.globals],

    %% Validate fiber value count limits on exports and Erlang imports.
    case UsesFibers of
        true -> validate_fiber_arities(ImpFuncs, ErlangImpSet, Mod#module.exports,
                                       list_to_tuple(FuncTypeList), Types);
        false -> ok
    end,

    KeepCustoms = [{Name, Data} || {Name, Data} <- Mod#module.customs,
                                   lists:member(Name, KeepCustomNames)],

    NFuncs = length(Mod#module.funcs),
    Shards = resolve_shards(maps:get(shards, Opts, auto), NFuncs),
    Linkage = case Shards of 1 -> "static "; _ -> "" end,

    MI = #mi{
        mod_name = ModName,
        sha256 = Sha256,
        types = Types,
        canon_ids = CanonIds,
        sig_map = SigMap,
        sigs = Sigs,
        func_types = list_to_tuple(FuncTypeList),
        n_imp_funcs = length(ImpFuncs),
        imp_funcs = ImpFuncs,
        n_imp_mems = length(ImpMems),
        imp_mems = ImpMems,
        global_types = list_to_tuple(GlobalTypeList),
        mems = AllMems,
        tables = Mod#module.tables,
        datas = Mod#module.datas,
        elems = Mod#module.elems,
        exports = Mod#module.exports,
        start = Mod#module.start,
        uses_simd = UsesSimd,
        uses_wasi = UsesWasi,
        uses_fibers = UsesFibers,
        erlang_imp_set = ErlangImpSet,
        has_cross_tail = HasCrossTail,
        host_headers = HostHeaders,
        host_imports = HostImports,
        host_init = HostInit,
        host_on_load = HostOnLoad,
        host_unload = HostUnload,
        host_ctl = HostCtl,
        keep_customs = KeepCustoms,
        jobs = Jobs,
        shards = Shards,
        linkage = Linkage
    },

    ExportMeta = build_export_meta(MI),
    Files = case Shards of
                1 ->
                    Single = emit_single_file(MI, Mod, FuncBodies, ExportMeta),
                    [{ModName ++ ".c", Single}];
                K ->
                    emit_sharded_files(MI, Mod, FuncBodies, ExportMeta, K)
            end,
    {ok, #{files => Files,
           exports => ExportMeta,
           uses_simd => UsesSimd,
           uses_wasi => UsesWasi,
           uses_fibers => UsesFibers,
           shards => Shards}}.

%%% ----------------------------------------------------- module validation ---

validate_opt_c_ident(_Key, undefined) ->
    undefined;
validate_opt_c_ident(Key, Name) ->
    Str = to_c_str(Key, Name),
    case is_valid_c_ident(Str) of
        true -> Str;
        false -> throw({wasm2nif_invalid_c_ident, Key, Name})
    end.

validate_host_import_idents(HostImports) ->
    maps:foreach(
        fun(ImpKey, FnName) ->
                _ = validate_opt_c_ident({host_import, ImpKey}, FnName),
                ok
        end, HostImports).

to_c_str(_Key, B) when is_binary(B) -> binary_to_list(B);
to_c_str(_Key, A) when is_atom(A) -> atom_to_list(A);
to_c_str(_Key, L) when is_list(L) -> L;
to_c_str(Key, Bad) -> throw({wasm2nif_invalid_c_ident, Key, Bad}).

is_valid_c_ident([C | Rest])
  when (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse C =:= $_ ->
    lists:all(
        fun(X) ->
                (X >= $a andalso X =< $z) orelse (X >= $A andalso X =< $Z) orelse
                (X >= $0 andalso X =< $9) orelse X =:= $_
        end, Rest);
is_valid_c_ident(_) ->
    false.

parse_bool_opt(_Key, true) -> true;
parse_bool_opt(_Key, false) -> false;
parse_bool_opt(Key, Bad) -> throw({wasm2nif_invalid_opt, Key, Bad}).

parse_erlang_imports_opt(none) -> none;
parse_erlang_imports_opt(all) -> all;
parse_erlang_imports_opt(List) when is_list(List) ->
    lists:foreach(
        fun({M, N}) when is_binary(M), is_binary(N) -> ok;
           (Bad) -> throw({wasm2nif_invalid_opt, erlang_imports, Bad})
        end, List),
    List;
parse_erlang_imports_opt(Bad) ->
    throw({wasm2nif_invalid_opt, erlang_imports, Bad}).

parse_keep_customs_opt(List) when is_list(List) ->
    lists:foreach(
        fun(B) when is_binary(B) -> ok;
           (Bad) -> throw({wasm2nif_invalid_opt, keep_custom_sections, Bad})
        end, List),
    List;
parse_keep_customs_opt(Bad) ->
    throw({wasm2nif_invalid_opt, keep_custom_sections, Bad}).

check_supported_module(#module{imports = Imports, mems = Mems, tables = Tables}) ->
    lists:foreach(
        fun(#import{desc = {func, _}}) -> ok;
           (#import{desc = {mem, #memtype{limits = #limits{shared = true}}}}) ->
               throw({wasm2nif_unsupported, shared_memory});
           (#import{desc = {mem, #memtype{limits = #limits{index_type = i64}}}}) ->
               throw({wasm2nif_unsupported, memory64});
           (#import{desc = {mem, #memtype{}}}) -> ok;
           (#import{module = M, name = N, desc = D}) ->
               throw({wasm2nif_unsupported,
                      {non_func_import, M, N, element(1, D)}})
        end, Imports),
    lists:foreach(
        fun(#memtype{limits = #limits{shared = true}}) ->
               throw({wasm2nif_unsupported, shared_memory});
           (#memtype{limits = #limits{index_type = i64}}) ->
               throw({wasm2nif_unsupported, memory64});
           (_) -> ok
        end, Mems),
    lists:foreach(
        fun(#tabletype{limits = #limits{index_type = i64}}) ->
               throw({wasm2nif_unsupported, table64});
           (_) -> ok
        end, Tables),
    ok.

functype_of(#subtype{body = #functype{} = FT}) -> FT;
functype_of(#subtype{body = Other}) ->
    throw({wasm2nif_unsupported, {gc_type, element(1, Other)}}).

collect_imported_funcs(Imports) ->
    {Acc, _} = lists:foldl(
        fun(#import{module = M, name = N, desc = {func, T}}, {List, Idx}) ->
                {[{Idx, M, N, T} | List], Idx + 1};
           (_, AccIn) -> AccIn
        end, {[], 0}, Imports),
    lists:reverse(Acc).

collect_imported_mems(Imports) ->
    [{M, N, MT} || #import{module = M, name = N, desc = {mem, MT}} <- Imports].

resolve_uses_wasi(true, _ImpFuncs, _HostImports, _ErlangImpsOpt) -> true;
resolve_uses_wasi(false, _ImpFuncs, _HostImports, _ErlangImpsOpt) -> false;
resolve_uses_wasi(auto, _ImpFuncs, _HostImports, all) -> false;
resolve_uses_wasi(auto, ImpFuncs, HostImports, ErlangImpsOpt) ->
    ErlList = case ErlangImpsOpt of none -> []; L -> L end,
    lists:any(
        fun({_, <<"wasi_snapshot_preview1">> = M, N, _}) ->
                not maps:is_key({M, N}, HostImports) andalso
                not lists:member({M, N}, ErlList);
           (_) -> false
        end, ImpFuncs).

resolve_erlang_imports(ImpFuncs, UsesWasi, HostImports, ErlangImpsOpt) ->
    ErlSet = case ErlangImpsOpt of
                 none -> #{};
                 all -> all;
                 L -> maps:from_list([{K, true} || K <- L])
             end,
    lists:foldl(
        fun({Idx, Mod, Name, _T}, Acc) ->
                Key = {Mod, Name},
                IsHost = maps:is_key(Key, HostImports),
                IsExplicitErl = is_map(ErlSet) andalso maps:is_key(Key, ErlSet),
                IsWasi = UsesWasi andalso Mod =:= <<"wasi_snapshot_preview1">>,
                case {IsHost, IsExplicitErl, IsWasi, ErlSet} of
                    {true, _, _, _} -> Acc;
                    {false, true, _, _} -> Acc#{Idx => true};
                    {false, false, true, _} -> Acc;
                    {false, false, false, all} -> Acc#{Idx => true};
                    _ ->
                        throw({wasm2nif_unsupported,
                               {unresolved_import, Mod, Name}})
                end
        end, #{}, ImpFuncs).

validate_fiber_arities(ImpFuncs, ErlangImpSet, Exports, FuncTypes, Types) ->
    lists:foreach(
        fun({Idx, M, N, TIdx}) ->
                case maps:is_key(Idx, ErlangImpSet) of
                    true ->
                        #functype{params = P, results = R} = element(TIdx + 1, Types),
                        case length(P) =< 32 andalso length(R) =< 32 of
                            true -> ok;
                            false -> throw({wasm2nif_unsupported, {too_many_fiber_vals, M, N}})
                        end;
                    false -> ok
                end
        end, ImpFuncs),
    lists:foreach(
        fun(#export{name = Name, desc = {func, FIdx}}) ->
                TIdx = element(FIdx + 1, FuncTypes),
                #functype{params = P, results = R} = element(TIdx + 1, Types),
                case length(P) =< 32 andalso length(R) =< 32 of
                    true -> ok;
                    false -> throw({wasm2nif_unsupported, {too_many_fiber_vals, Name}})
                end;
           (_) -> ok
        end, Exports),
    ok.

build_sigs(Subtypes) ->
    {RevIds, SigMap, RevSigs, _Next} = lists:foldl(
        fun(#subtype{body = #functype{params = P, results = R}},
            {Ids, Map, Sigs, Next}) ->
                Key = {norm_types(P), norm_types(R)},
                case maps:find(Key, Map) of
                    {ok, Id} ->
                        {[Id | Ids], Map, Sigs, Next};
                    error ->
                        {[Next | Ids], Map#{Key => Next},
                         [{Next, Key} | Sigs], Next + 1}
                end
        end, {[], #{}, [], 0}, Subtypes),
    SigsFlat = [{Id, P, R} || {Id, {P, R}} <- lists:reverse(RevSigs)],
    {list_to_tuple(lists:reverse(RevIds)), SigMap, SigsFlat}.

norm_types(Ts) -> [norm_type(T) || T <- Ts].
norm_type({ref, _, func}) -> funcref;
norm_type({ref, _, extern}) -> externref;
norm_type({ref, _, _}) -> funcref;
norm_type(T) -> T.

resolve_shards(auto, NFuncs) when NFuncs =< 250 -> 1;
resolve_shards(auto, NFuncs) ->
    Max = max(erlang:system_info(schedulers_online), 32),
    min(Max, max(2, (NFuncs + 499) div 500));
resolve_shards(K, _NFuncs) when is_integer(K), K >= 1 -> K.

scan_module_features(Mod, FuncBodies) ->
    TypeSimd = lists:any(
        fun(#subtype{body = #functype{params = P, results = R}}) ->
                lists:member(v128, P) orelse lists:member(v128, R);
           (#subtype{}) ->
                false
        end, Mod#module.types),
    GlobalSimd = lists:any(
        fun(#global{type = #globaltype{valtype = T}}) -> T =:= v128 end,
        Mod#module.globals),
    LocalSimd = lists:any(
        fun(#func{locals = Ls}) -> lists:member(v128, Ls) end,
        Mod#module.funcs),
    NImp = length([1 || #import{desc = {func, _}} <- Mod#module.imports]),
    {BodySimd, CrossTail} = lists:foldl(
        fun({Idx, Body}, {S0, T0}) ->
                {S1, T1} = scan_body(Body, NImp + Idx, S0, T0),
                {S1, T1}
        end, {TypeSimd orelse GlobalSimd orelse LocalSimd, false},
        lists:enumerate(0, FuncBodies)),
    {BodySimd, CrossTail}.

scan_body([], _FIdx, S, T) -> {S, T};
scan_body([I | Rest], FIdx, S, T) ->
    {S1, T1} = scan_instr(I, FIdx, S, T),
    scan_body(Rest, FIdx, S1, T1).

scan_instr({block, _, B}, FIdx, S, T) -> scan_body(B, FIdx, S, T);
scan_instr({loop, _, B}, FIdx, S, T) -> scan_body(B, FIdx, S, T);
scan_instr({if_, _, Th, El}, FIdx, S, T) ->
    {S1, T1} = scan_body(Th, FIdx, S, T),
    scan_body(El, FIdx, S1, T1);
scan_instr({return_call, Target}, FIdx, S, _T) when Target =/= FIdx -> {S, true};
scan_instr({return_call_indirect, _, _}, _FIdx, S, _T) -> {S, true};
scan_instr({return_call_ref, _}, _FIdx, S, _T) -> {S, true};
scan_instr(I, _FIdx, S, T) ->
    case is_simd_instr(I) of
        true -> {true, T};
        false -> {S, T}
    end.

is_simd_instr(I) when is_tuple(I) -> is_simd_atom(element(1, I));
is_simd_instr(I) when is_atom(I) -> is_simd_atom(I).

is_simd_atom(A) ->
    case atom_to_list(A) of
        "v128_" ++ _ -> true;
        "i8x16_" ++ _ -> true;
        "i16x8_" ++ _ -> true;
        "i32x4_" ++ _ -> true;
        "i64x2_" ++ _ -> true;
        "f32x4_" ++ _ -> true;
        "f64x2_" ++ _ -> true;
        _ -> false
    end.

%%% ----------------------------------------------------------- export meta ---

build_export_meta(#mi{sha256 = Sha256, exports = Exports, func_types = FTs,
                      types = Types, global_types = GTs, imp_funcs = ImpFuncs,
                      imp_mems = ImpMems, erlang_imp_set = ErlImpSet,
                      uses_fibers = UsesFibers, keep_customs = KeepCustoms}) ->
    FuncExports0 = [{Name, Idx} || #export{name = Name, desc = {func, Idx}} <- Exports],
    FuncExports = lists:map(
        fun({ExpIdx, {Name, FuncIdx}}) ->
                TIdx = element(FuncIdx + 1, FTs),
                #functype{params = P, results = R} = element(TIdx + 1, Types),
                Direct = ExpIdx < ?DIRECT_NIF_MAX_EXPORTS andalso
                         length(P) =< ?DIRECT_NIF_MAX_ARGS andalso
                         map_size(ErlImpSet) =:= 0,
                #{export_idx => ExpIdx,
                  name => Name,
                  func_idx => FuncIdx,
                  params => norm_types(P),
                  results => norm_types(R),
                  direct_nif => Direct}
        end, lists:enumerate(0, FuncExports0)),
    GlobalExports = lists:map(
        fun({Name, GIdx}) ->
                #globaltype{valtype = VT, mut = Mut} = element(GIdx + 1, GTs),
                #{name => Name, global_idx => GIdx, valtype => norm_type(VT), mut => Mut}
        end, [{Name, Idx} || #export{name = Name, desc = {global, Idx}} <- Exports]),
    FuncImpMeta = lists:map(
        fun({Idx, ModBin, NameBin, TIdx}) ->
                #functype{params = P, results = R} = element(TIdx + 1, Types),
                #{kind => func, index => Idx, module => ModBin, name => NameBin,
                  params => norm_types(P), results => norm_types(R)}
        end, ImpFuncs),
    MemImpMeta = lists:map(
        fun({Idx, {ModBin, NameBin, #memtype{limits = #limits{min = Min, max = Max}}}}) ->
                #{kind => mem, index => Idx, module => ModBin, name => NameBin,
                  min => Min, max => Max}
        end, lists:enumerate(0, ImpMems)),
    ErlangImpMeta = [{Idx, ModBin, NameBin}
                     || {Idx, ModBin, NameBin, _} <- ImpFuncs,
                        maps:is_key(Idx, ErlImpSet)],
    #{sha256 => Sha256,
      funcs => FuncExports,
      globals => GlobalExports,
      imports => FuncImpMeta ++ MemImpMeta,
      n_imp_funcs => length(ImpFuncs),
      erlang_imports => ErlangImpMeta,
      uses_fibers => UsesFibers,
      custom_sections => KeepCustoms}.

%%% ------------------------------------------------------ file emission top ---

emit_single_file(MI, Mod, FuncBodies, ExportMeta) ->
    [
        emit_common_header(MI),
        case MI#mi.uses_fibers of
            true -> "#include \"wasm2nif_fiber.h\"\n\n";
            false -> ""
        end,
        emit_data_and_elem_tables(MI),
        emit_func_decls(MI, Mod),
        case MI#mi.has_cross_tail of
            true -> "static W2N_UNUSED void w2n_run_tail_trampoline(w2n_inst_t *inst);\n";
            false -> ""
        end,
        emit_fn_pointer_tables(MI),
        emit_import_wrappers(MI),
        emit_defined_funcs(MI, Mod, FuncBodies, 0),
        emit_tail_trampoline(MI),
        emit_inst_lifecycle(MI, Mod),
        emit_nif_layer(MI, ExportMeta)
    ].

emit_sharded_files(MI, Mod, FuncBodies, ExportMeta, K) ->
    HdrName = MI#mi.mod_name ++ "_common.h",
    CommonHdr = [
        "#ifndef W2N_COMMON_H\n#define W2N_COMMON_H\n",
        emit_common_header(MI),
        emit_func_decls(MI, Mod),
        "extern void (*const w2n_fn_ptrs[])(void);\n",
        "extern const uint32_t w2n_func_canon[];\n",
        case MI#mi.has_cross_tail of
            true -> "void w2n_run_tail_trampoline(w2n_inst_t *inst);\n";
            false -> ""
        end,
        emit_data_externs(MI),
        "#endif\n"
    ],
    %% Partition defined functions evenly by instruction weight across K shards.
    IndexedFuncs = lists:zip3(lists:seq(0, length(Mod#module.funcs) - 1),
                              Mod#module.funcs, FuncBodies),
    Buckets = partition_funcs(IndexedFuncs, K),
    ShardFiles = emit_shard_buckets(MI, HdrName, Buckets),
    NifFile = {
        MI#mi.mod_name ++ "_nif.c",
        [
            io_lib:format("#include \"~s\"\n", [HdrName]),
            case MI#mi.uses_fibers of
                true -> "#include \"wasm2nif_fiber.h\"\n\n";
                false -> "\n"
            end,
            emit_data_and_elem_tables(MI),
            emit_fn_pointer_tables(MI),
            emit_import_wrappers(MI),
            emit_tail_trampoline(MI),
            emit_inst_lifecycle(MI, Mod),
            emit_nif_layer(MI, ExportMeta)
        ]
    },
    [{HdrName, CommonHdr}, NifFile | ShardFiles].

emit_shard_buckets(MI, HdrName, Buckets) ->
    Tasks = lists:enumerate(0, Buckets),
    case {MI#mi.jobs > 1, Tasks} of
        {true, [_, _ | _]} -> emit_shards_parallel(MI, HdrName, Tasks, MI#mi.jobs);
        _ -> [emit_one_shard(MI, HdrName, T) || T <- Tasks]
    end.

emit_one_shard(MI, HdrName, {ShardIdx, Items}) ->
    Fname = lists:flatten(io_lib:format("~s_s~b.c", [MI#mi.mod_name, ShardIdx])),
    Body = iolist_to_binary([
        io_lib:format("#include \"~s\"\n\n", [HdrName]),
        [emit_one_func(MI, MI#mi.n_imp_funcs + LocalIdx, F, B)
         || {LocalIdx, F, B} <- Items]
    ]),
    {Fname, Body}.

emit_shards_parallel(MI, HdrName, Tasks, Jobs) ->
    Ref = make_ref(),
    Parent = self(),
    ResMap = emit_shards_loop(Tasks, #{}, #{}, Jobs, MI, HdrName, Ref, Parent),
    [maps:get(I, ResMap) || {I, _} <- Tasks].

emit_shards_loop([], Running, Acc, _Jobs, _MI, _Hdr, _Ref, _Parent)
  when map_size(Running) =:= 0 ->
    Acc;
emit_shards_loop([{Idx, _} = Task | Rest], Running, Acc, Jobs, MI, Hdr, Ref, Parent)
  when map_size(Running) < Jobs ->
    {Pid, MRef} = spawn_monitor(fun() ->
        try
            Out = emit_one_shard(MI, Hdr, Task),
            Parent ! {w2n_shard_ok, Ref, self(), Idx, Out}
        catch
            throw:Reason ->
                Parent ! {w2n_shard_throw, Ref, self(), Reason}
        end
    end),
    emit_shards_loop(Rest, Running#{Pid => MRef}, Acc, Jobs, MI, Hdr, Ref, Parent);
emit_shards_loop(Pending, Running, Acc, Jobs, MI, Hdr, Ref, Parent) ->
    receive
        {w2n_shard_ok, Ref, Pid, Idx, Out} when is_map_key(Pid, Running) ->
            MRef = maps:get(Pid, Running),
            erlang:demonitor(MRef, [flush]),
            emit_shards_loop(Pending, maps:remove(Pid, Running),
                             Acc#{Idx => Out}, Jobs, MI, Hdr, Ref, Parent);
        {w2n_shard_throw, Ref, Pid, Reason} when is_map_key(Pid, Running) ->
            kill_shard_workers(Running, Ref),
            throw(Reason);
        {'DOWN', MRef, process, Pid, Reason} when is_map_key(Pid, Running) ->
            case maps:get(Pid, Running) =:= MRef of
                true when Reason =:= normal ->
                    receive
                        {w2n_shard_ok, Ref, Pid, Idx, Out} ->
                            emit_shards_loop(Pending, maps:remove(Pid, Running),
                                             Acc#{Idx => Out}, Jobs, MI, Hdr, Ref, Parent);
                        {w2n_shard_throw, Ref, Pid, ThrowReason} ->
                            kill_shard_workers(maps:remove(Pid, Running), Ref),
                            throw(ThrowReason)
                    after 0 ->
                        kill_shard_workers(maps:remove(Pid, Running), Ref),
                        error({shard_worker_exited, normal})
                    end;
                true ->
                    kill_shard_workers(maps:remove(Pid, Running), Ref),
                    error({shard_worker_crashed, Reason});
                false ->
                    emit_shards_loop(Pending, Running, Acc, Jobs, MI, Hdr, Ref, Parent)
            end
    end.

kill_shard_workers(Running, Ref) ->
    maps:foreach(
        fun(Pid, MRef) ->
                exit(Pid, kill),
                receive {'DOWN', MRef, process, Pid, _} -> ok after 1000 -> ok end,
                erlang:demonitor(MRef, [flush])
        end, Running),
    flush_shard_msgs(Ref).

flush_shard_msgs(Ref) ->
    receive
        {w2n_shard_ok, Ref, _, _, _} -> flush_shard_msgs(Ref);
        {w2n_shard_throw, Ref, _, _} -> flush_shard_msgs(Ref)
    after 0 -> ok
    end.

partition_funcs(IndexedFuncs, K) ->
    Weighted = [{body_weight(B), Item} || {_, _, B} = Item <- IndexedFuncs],
    Sorted = lists:reverse(lists:keysort(1, Weighted)),
    Init = list_to_tuple(lists:duplicate(K, {0, []})),
    Final = lists:foldl(
        fun({W, Item}, Acc) ->
                Idx = min_bucket(Acc, 1, K, 1, element(1, element(1, Acc))),
                {CurW, Items} = element(Idx, Acc),
                setelement(Idx, Acc, {CurW + W, [Item | Items]})
        end, Init, Sorted),
    [lists:reverse(Items) || {_, Items} <- tuple_to_list(Final)].

min_bucket(_Acc, I, K, BestIdx, _BestW) when I > K -> BestIdx;
min_bucket(Acc, I, K, BestIdx, BestW) ->
    {W, _} = element(I, Acc),
    case W < BestW of
        true -> min_bucket(Acc, I + 1, K, I, W);
        false -> min_bucket(Acc, I + 1, K, BestIdx, BestW)
    end.

body_weight(Is) ->
    lists:foldl(fun instr_weight/2, 1, Is).

instr_weight({block, _, B}, A) -> A + body_weight(B);
instr_weight({loop, _, B}, A) -> A + body_weight(B);
instr_weight({if_, _, Th, El}, A) -> A + body_weight(Th) + body_weight(El);
instr_weight(_, A) -> A + 1.

%%% ---------------------------------------------------- headers & typedefs ---

emit_common_header(#mi{} = MI) ->
    NMems = max(1, length(MI#mi.mems)),
    NTables = max(1, length(MI#mi.tables)),
    NDatas = max(1, length(MI#mi.datas)),
    NElems = max(1, length(MI#mi.elems)),
    GlobalsFields = case tuple_size(MI#mi.global_types) of
                        0 -> "        uint8_t _empty;\n";
                        NG ->
                            [io_lib:format("        ~s g~b;\n",
                                           [c_type(norm_type((element(I + 1, MI#mi.global_types))#globaltype.valtype)), I])
                             || I <- lists:seq(0, NG - 1)]
                    end,
    [
        "/* Generated by wasm2nif - do not edit by hand. */\n",
        "#include \"wasm2nif_rt.h\"\n",
        case MI#mi.uses_simd of
            true -> "#include \"wasm2nif_simd.h\"\n";
            false -> ""
        end,
        case MI#mi.uses_wasi of
            true -> "#include \"wasm2nif_wasi.h\"\n";
            false -> ""
        end,
        [io_lib:format("#include \"~s\"\n", [H]) || H <- MI#mi.host_headers],
        "\n",
        emit_mv_structs(MI#mi.sigs),
        "typedef struct w2n_inst_s {\n",
        "    w2n_rt_t rt;\n",
        io_lib:format("    w2n_mem_t mems[~b];\n", [NMems]),
        io_lib:format("    w2n_table_t tables[~b];\n", [NTables]),
        io_lib:format("    uint8_t dropped_datas[~b];\n", [NDatas]),
        io_lib:format("    uint8_t dropped_elems[~b];\n", [NElems]),
        "    struct {\n",
        GlobalsFields,
        "    } g;\n",
        "} w2n_inst_t;\n\n",
        emit_sig_typedefs(MI#mi.sigs),
        "\n"
    ].

emit_mv_structs(Sigs) ->
    lists:map(
        fun({Id, _P, [_, _ | _] = R}) ->
                Fields = [io_lib:format("    ~s r~b;\n", [c_type(T), I])
                          || {I, T} <- lists:enumerate(0, R)],
                [io_lib:format("typedef struct {\n", []),
                 Fields,
                 io_lib:format("} w2n_mv_~b_t;\n", [Id])];
           (_) -> ""
        end, Sigs).

emit_sig_typedefs(Sigs) ->
    lists:map(
        fun({Id, P, R}) ->
                RetT = c_ret_type(Id, R),
                ParamStr = c_param_types(P),
                io_lib:format("typedef ~s (*w2n_sig_~b_t)(w2n_inst_t *~s);\n",
                              [RetT, Id, ParamStr])
        end, Sigs).

emit_data_externs(#mi{datas = Datas, elems = Elems}) ->
    [
        [case byte_size(D#data.init) of
             0 -> "";
             _ -> io_lib:format("extern const uint8_t w2n_data_~b[];\n", [I])
         end || {I, D} <- lists:enumerate(0, Datas)],
        [case E#elem.init of
             [] -> "";
             _ -> io_lib:format("extern const w2n_ref_t w2n_elem_~b[];\n", [I])
         end || {I, E} <- lists:enumerate(0, Elems)]
    ].

emit_data_and_elem_tables(#mi{datas = Datas, elems = Elems, linkage = Link}) ->
    Unused = case Link of "static " -> "W2N_UNUSED "; _ -> "" end,
    DataDefs = lists:map(
        fun({I, #data{init = Bin}}) ->
                case byte_size(Bin) of
                    0 -> "";
                    _ ->
                        [io_lib:format("~s~sconst uint8_t w2n_data_~b[] = {\n", [Link, Unused, I]),
                         format_byte_array(Bin),
                         "\n};\n"]
                end
        end, lists:enumerate(0, Datas)),
    ElemDefs = lists:map(
        fun({I, #elem{init = Exprs}}) ->
                case Exprs of
                    [] -> "";
                    _ ->
                        Vals = [const_ref_str(E) || E <- Exprs],
                        [io_lib:format("~s~sconst w2n_ref_t w2n_elem_~b[] = { ", [Link, Unused, I]),
                         lists:join(", ", Vals),
                         " };\n"]
                end
        end, lists:enumerate(0, Elems)),
    [DataDefs, ElemDefs, "\n"].

format_byte_array(Bin) ->
    Hex = hex_byte_tuple(),
    format_byte_lines(Bin, Hex, []).

hex_byte_tuple() ->
    list_to_tuple([
        iolist_to_binary(io_lib:format("0x~2.16.0B,", [B]))
        || B <- lists:seq(0, 255)
    ]).

format_byte_lines(<<>>, _Hex, Acc) ->
    lists:reverse(Acc);
format_byte_lines(<<B0, B1, B2, B3, B4, B5, B6, B7,
                    B8, B9, B10, B11, B12, B13, B14, B15, Rest/binary>>,
                  Hex, Acc) ->
    Line = [<<"    ">>,
            element(B0 + 1, Hex), element(B1 + 1, Hex), element(B2 + 1, Hex), element(B3 + 1, Hex),
            element(B4 + 1, Hex), element(B5 + 1, Hex), element(B6 + 1, Hex), element(B7 + 1, Hex),
            element(B8 + 1, Hex), element(B9 + 1, Hex), element(B10 + 1, Hex), element(B11 + 1, Hex),
            element(B12 + 1, Hex), element(B13 + 1, Hex), element(B14 + 1, Hex), element(B15 + 1, Hex),
            <<"\n">>],
    format_byte_lines(Rest, Hex, [Line | Acc]);
format_byte_lines(Tail, Hex, Acc) ->
    Line = [<<"    ">>, [element(B + 1, Hex) || <<B:8>> <= Tail], <<"\n">>],
    lists:reverse([Line | Acc]).

const_ref_str([{ref_func, F}]) -> io_lib:format("(w2n_ref_t)~b", [F]);
const_ref_str([{ref_null, _}]) -> "W2N_NULL_REF";
const_ref_str([]) -> "W2N_NULL_REF";
const_ref_str(Other) ->
    %% Global-get or complex elem init handled dynamically if needed;
    %% for static tables emit sentinel and evaluate at init.
    throw({wasm2nif_unsupported, {elem_init_expr, Other}}).

%%% ----------------------------------------------------- function prototypes ---

emit_func_decls(#mi{n_imp_funcs = NImp, func_types = FTs, types = Types,
                    canon_ids = CIds, linkage = Link}, Mod) ->
    Total = NImp + length(Mod#module.funcs),
    Unused = case Link of "static " -> "W2N_UNUSED "; _ -> "" end,
    lists:map(
        fun(Idx) ->
                TIdx = element(Idx + 1, FTs),
                SigId = element(TIdx + 1, CIds),
                #functype{params = P, results = R} = element(TIdx + 1, Types),
                RetT = c_ret_type(SigId, norm_types(R)),
                ParamStr = c_param_decls(norm_types(P)),
                io_lib:format("~s~s~s w2n_fn_~b(w2n_inst_t *inst~s);\n",
                              [Link, Unused, RetT, Idx, ParamStr])
        end, lists:seq(0, Total - 1)).

emit_fn_pointer_tables(#mi{func_types = FTs, canon_ids = CIds, linkage = Link}) ->
    Total = tuple_size(FTs),
    Unused = case Link of "static " -> "W2N_UNUSED "; _ -> "" end,
    case Total of
        0 ->
            [io_lib:format("~s~svoid (*const w2n_fn_ptrs[1])(void) = { (void (*)(void))0 };\n", [Link, Unused]),
             io_lib:format("~s~sconst uint32_t w2n_func_canon[1] = { 0u };\n\n", [Link, Unused])];
        _ ->
            Ptrs = [io_lib:format("    (void (*)(void))w2n_fn_~b", [I])
                    || I <- lists:seq(0, Total - 1)],
            Canons = [io_lib:format("~bu", [element(element(I + 1, FTs) + 1, CIds)])
                      || I <- lists:seq(0, Total - 1)],
            [io_lib:format("~s~svoid (*const w2n_fn_ptrs[~b])(void) = {\n", [Link, Unused, Total]),
             lists:join(",\n", Ptrs),
             "\n};\n",
             io_lib:format("~s~sconst uint32_t w2n_func_canon[~b] = { ", [Link, Unused, Total]),
             lists:join(", ", Canons),
             " };\n\n"]
    end.

%%% -------------------------------------------------------- import wrappers ---

emit_import_wrappers(#mi{imp_funcs = ImpFuncs, types = Types, canon_ids = CIds,
                         host_imports = HostImports, erlang_imp_set = ErlImpSet,
                         linkage = Link}) ->
    lists:map(
        fun({Idx, ModBin, NameBin, TIdx}) ->
                SigId = element(TIdx + 1, CIds),
                #functype{params = P0, results = R0} = element(TIdx + 1, Types),
                P = norm_types(P0),
                R = norm_types(R0),
                RetT = c_ret_type(SigId, R),
                ParamStr = c_param_decls(P),
                case maps:is_key(Idx, ErlImpSet) of
                    true ->
                        emit_erlang_import_wrapper(Link, RetT, Idx, SigId, ParamStr, P, R);
                    false ->
                        ArgList = [io_lib:format(", l~b", [I]) || I <- lists:seq(0, length(P) - 1)],
                        TargetFn = resolve_import_c_fn(ModBin, NameBin, length(P), HostImports),
                        RetPrefix = case R of [] -> ""; _ -> "return " end,
                        [io_lib:format("~s~s w2n_fn_~b(w2n_inst_t *inst~s) {\n",
                                       [Link, RetT, Idx, ParamStr]),
                         "    w2n_tick(&inst->rt);\n",
                         io_lib:format("    ~s~s(&inst->rt~s);\n", [RetPrefix, TargetFn, ArgList]),
                         "}\n\n"]
                end
        end, ImpFuncs).

emit_erlang_import_wrapper(Link, RetT, Idx, SigId, ParamStr, P, R) ->
    PackArgs = [io_lib:format("    _f->io_vals[~b].~s = l~b;\n", [I, c_val_field(T), I])
                || {I, T} <- lists:enumerate(0, P)],
    UnpackRes = case R of
                    [] -> "";
                    [T] -> io_lib:format("    return _f->io_vals[0].~s;\n", [c_val_field(T)]);
                    _ ->
                        Fields = [io_lib:format("    _mv.r~b = _f->io_vals[~b].~s;\n",
                                                [I, I, c_val_field(T)])
                                  || {I, T} <- lists:enumerate(0, R)],
                        [io_lib:format("    w2n_mv_~b_t _mv;\n", [SigId]),
                         Fields,
                         "    return _mv;\n"]
                end,
    [io_lib:format("~s~s w2n_fn_~b(w2n_inst_t *inst~s) {\n",
                   [Link, RetT, Idx, ParamStr]),
     "    w2n_tick(&inst->rt);\n",
     "    w2n_fiber_t *_f = w2n_fiber_current_or_trap(&inst->rt);\n",
     PackArgs,
     io_lib:format("    w2n_fiber_yield_host(&inst->rt, ~bu, ~bu);\n", [Idx, length(P)]),
     UnpackRes,
     "}\n\n"].

resolve_import_c_fn(ModBin, NameBin, Arity, HostImports) ->
    case maps:find({ModBin, NameBin}, HostImports) of
        {ok, CFn} when is_list(CFn) -> CFn;
        {ok, CFn} when is_binary(CFn) -> binary_to_list(CFn);
        {ok, #{fn := CFn}} ->
            if is_binary(CFn) -> binary_to_list(CFn); true -> CFn end;
        error when ModBin =:= <<"wasi_snapshot_preview1">>,
                   NameBin =:= <<"sock_accept">>, Arity =:= 2 ->
            "w2n_wasi_sock_accept2";
        error when ModBin =:= <<"wasi_snapshot_preview1">> ->
            "w2n_wasi_" ++ binary_to_list(NameBin)
    end.

%%% --------------------------------------------------- function compilation ---

emit_defined_funcs(MI, Mod, FuncBodies, StartLocalIdx) ->
    lists:map(
        fun({Offset, F, Body}) ->
                emit_one_func(MI, MI#mi.n_imp_funcs + StartLocalIdx + Offset, F, Body)
        end, lists:zip3(lists:seq(0, length(Mod#module.funcs) - 1),
                        Mod#module.funcs, FuncBodies)).

emit_one_func(#mi{types = Types, canon_ids = CIds, linkage = Link} = MI,
              FuncIdx, #func{type = TIdx, locals = DeclLocals0}, Body) ->
    SigId = element(TIdx + 1, CIds),
    #functype{params = Params0, results = Results0} = element(TIdx + 1, Types),
    Params = norm_types(Params0),
    Results = norm_types(Results0),
    DeclLocals = norm_types(DeclLocals0),
    AllLocals = list_to_tuple(Params ++ DeclLocals),
    RetT = c_ret_type(SigId, Results),
    ParamStr = c_param_decls(Params),

    FuncFrame = #frame{
        kind = func,
        base = 0,
        params = Params,
        results = Results,
        label_id = 0,
        br_types = Results
    },
    IsLeaf = is_leaf_body(Body),
    CG0 = #cg{
        mi = MI,
        func_idx = FuncIdx,
        func_params = Params,
        func_res = Results,
        is_leaf = IsLeaf,
        locals = AllLocals,
        stack = [],
        frames = [FuncFrame],
        next_label = 1
    },
    CG1 = emit_instrs(Body, CG0),
    CG2 = case {CG1#cg.unreachable, Results} of
              {false, _} ->
                  emit_func_return(CG1);
              {true, []} ->
                  CG1;
              {true, _} ->
                  %% Ensure non-void functions never trigger -Wreturn-type.
                  emit_line(CG1, "    w2n_trap(&inst->rt, W2N_TRAP_UNREACHABLE);")
          end,

    SelfTailLabel = case maps:is_key(0, CG2#cg.used_labels) of
                        true -> "L_self_tail: ;\n";
                        false -> ""
                    end,
    DeclLocalLines = emit_declared_locals(length(Params), DeclLocals),
    StackVarLines = emit_stack_vars(CG2#cg.used_vars),
    UnusedParams = ["    (void)inst;\n" |
                    [io_lib:format("    (void)l~b;\n", [I])
                     || I <- lists:seq(0, length(Params) - 1)]],
    EnterLine = case IsLeaf of
                    true -> "    w2n_enter_leaf(&inst->rt);\n";
                    false -> "    uint32_t _saved_d = w2n_enter(&inst->rt); (void)_saved_d;\n"
                end,
    [
        io_lib:format("~s~s w2n_fn_~b(w2n_inst_t *inst~s) {\n",
                      [Link, RetT, FuncIdx, ParamStr]),
        UnusedParams,
        DeclLocalLines,
        StackVarLines,
        EnterLine,
        SelfTailLabel,
        lists:reverse(CG2#cg.out),
        "}\n\n"
    ].

is_leaf_body([]) -> true;
is_leaf_body([{block, _, B} | R]) -> is_leaf_body(B) andalso is_leaf_body(R);
is_leaf_body([{loop, _, B} | R]) -> is_leaf_body(B) andalso is_leaf_body(R);
is_leaf_body([{if_, _, Th, El} | R]) ->
    is_leaf_body(Th) andalso is_leaf_body(El) andalso is_leaf_body(R);
is_leaf_body([{call, _} | _]) -> false;
is_leaf_body([{call_indirect, _, _} | _]) -> false;
is_leaf_body([{call_ref, _} | _]) -> false;
is_leaf_body([{return_call, _} | _]) -> false;
is_leaf_body([{return_call_indirect, _, _} | _]) -> false;
is_leaf_body([{return_call_ref, _} | _]) -> false;
is_leaf_body([_ | R]) -> is_leaf_body(R).

emit_declared_locals(StartIdx, DeclLocals) ->
    lists:map(
        fun({Off, T}) ->
                Idx = StartIdx + Off,
                io_lib:format("    ~s l~b = ~s; (void)l~b;\n",
                              [c_type(T), Idx, c_zero(T), Idx])
        end, lists:enumerate(0, DeclLocals)).

emit_stack_vars(UsedVars) ->
    Sorted = lists:sort(maps:keys(UsedVars)),
    lists:map(
        fun({Slot, Tag}) ->
                T = tag_to_valtype(Tag),
                io_lib:format("    W2N_UNUSED ~s ~s = ~s;\n",
                              [c_type(T), slot_name(Slot, Tag), c_zero(T)])
        end, Sorted).

%%% ------------------------------------------------ instruction codegen loop ---

emit_instrs([], CG) -> CG;
emit_instrs(_, #cg{unreachable = true} = CG) -> CG;
emit_instrs([I | Rest], CG0) ->
    CG1 = maybe_poll(CG0),
    CG2 = emit_instr(I, CG1),
    emit_instrs(Rest, CG2).

maybe_poll(#cg{stmt_count = C} = CG) when C >= ?STRAIGHT_LINE_POLL ->
    emit_line(CG#cg{stmt_count = 0}, "    w2n_tick(&inst->rt);");
maybe_poll(#cg{stmt_count = C} = CG) ->
    CG#cg{stmt_count = C + 1}.

%%% ------------------------------------------------------------ control ops ---

emit_instr(nop, CG) -> CG;

emit_instr(unreachable, CG) ->
    CG1 = emit_line(CG, "    w2n_trap(&inst->rt, W2N_TRAP_UNREACHABLE);"),
    CG1#cg{unreachable = true};

emit_instr({block, BT, Body}, #cg{stack = Stack, frames = Frames,
                                  next_label = LId} = CG0) ->
    {Params, Results} = resolve_blocktype(BT, CG0#cg.mi),
    Base = length(Stack) - length(Params),
    BaseStack = lists:nthtail(length(Params), Stack),
    Frame = #frame{kind = block, base = Base, params = Params,
                   results = Results, label_id = LId, br_types = Results},
    CG1 = emit_instrs(Body, CG0#cg{frames = [Frame | Frames],
                                   next_label = LId + 1}),
    LabelUsed = maps:is_key(LId, CG1#cg.used_labels),
    CG2 = case LabelUsed of
              true -> emit_line(CG1, io_lib:format("L_~b: ;", [LId]));
              false -> CG1
          end,
    Reachable = (not CG1#cg.unreachable) orelse LabelUsed,
    {NewStack, CG3} = case Reachable of
                          true -> push_types(Results, Base, BaseStack, CG2);
                          false -> {BaseStack, CG2}
                      end,
    CG3#cg{frames = Frames, stack = NewStack, unreachable = not Reachable};

emit_instr({loop, BT, Body}, #cg{stack = Stack, frames = Frames,
                                 next_label = LId, out = OuterOut} = CG0) ->
    {Params, Results} = resolve_blocktype(BT, CG0#cg.mi),
    Base = length(Stack) - length(Params),
    BaseStack = lists:nthtail(length(Params), Stack),
    Frame = #frame{kind = loop, base = Base, params = Params,
                   results = Results, label_id = LId, br_types = Params},
    CG1 = emit_instrs(Body, CG0#cg{frames = [Frame | Frames],
                                   next_label = LId + 1,
                                   out = []}),
    BodyOut = lists:reverse(CG1#cg.out),
    LabelUsed = maps:is_key(LId, CG1#cg.used_labels),
    CombinedOut = case LabelUsed of
                      true -> [BodyOut, io_lib:format("L_~b: ;\n", [LId]) | OuterOut];
                      false -> [BodyOut | OuterOut]
                  end,
    Reachable = not CG1#cg.unreachable,
    {NewStack, CG2} = case Reachable of
                          true -> push_types(Results, Base, BaseStack,
                                             CG1#cg{out = CombinedOut});
                          false -> {BaseStack, CG1#cg{out = CombinedOut}}
                      end,
    CG2#cg{frames = Frames, stack = NewStack, unreachable = not Reachable};

emit_instr({if_, BT, Then, Else}, #cg{frames = Frames, next_label = LId} = CG0) ->
    {CondVar, CG1} = pop_val(CG0),
    Stack = CG1#cg.stack,
    {Params, Results} = resolve_blocktype(BT, CG1#cg.mi),
    Base = length(Stack) - length(Params),
    BaseStack = lists:nthtail(length(Params), Stack),
    Frame = #frame{kind = if_, base = Base, params = Params,
                   results = Results, label_id = LId, br_types = Results},
    OuterOut = CG1#cg.out,
    CGThen = emit_instrs(Then, CG1#cg{frames = [Frame | Frames],
                                      next_label = LId + 1,
                                      out = []}),
    ThenOut = lists:reverse(CGThen#cg.out),
    CGElse = emit_instrs(Else, CGThen#cg{stack = Stack,
                                         frames = [Frame | Frames],
                                         unreachable = false,
                                         out = []}),
    ElseOut = lists:reverse(CGElse#cg.out),
    IfBlock = case Else of
                  [] ->
                      [io_lib:format("    if (~s) {\n", [CondVar]),
                       ThenOut,
                       "    }\n"];
                  _ ->
                      [io_lib:format("    if (~s) {\n", [CondVar]),
                       ThenOut,
                       "    } else {\n",
                       ElseOut,
                       "    }\n"]
              end,
    LabelUsed = maps:is_key(LId, CGElse#cg.used_labels),
    OutWithLabel = case LabelUsed of
                       true -> [io_lib:format("L_~b: ;\n", [LId]), IfBlock | OuterOut];
                       false -> [IfBlock | OuterOut]
                   end,
    Reachable = (not CGThen#cg.unreachable) orelse
                (not CGElse#cg.unreachable) orelse LabelUsed,
    CG2 = CGElse#cg{out = OutWithLabel},
    {NewStack, CG3} = case Reachable of
                          true -> push_types(Results, Base, BaseStack, CG2);
                          false -> {BaseStack, CG2}
                      end,
    CG3#cg{frames = Frames, stack = NewStack, unreachable = not Reachable};

emit_instr({br, Depth}, CG0) ->
    CG1 = emit_branch(Depth, CG0),
    CG1#cg{unreachable = true};

emit_instr({br_if, Depth}, CG0) ->
    {CondVar, CG1} = pop_val(CG0),
    OuterOut = CG1#cg.out,
    CGBr = emit_branch(Depth, CG1#cg{out = []}),
    BrBody = lists:reverse(CGBr#cg.out),
    Line = [io_lib:format("    if (~s) {\n", [CondVar]), BrBody, "    }\n"],
    CGBr#cg{out = [Line | OuterOut]};

emit_instr({br_table, Labels, Default}, CG0) ->
    {IdxVar, CG1} = pop_val(CG0),
    %% Group case indices by target label depth so big switches stay compact.
    Grouped = group_br_table(Labels),
    {CaseLines, CG2} = lists:foldl(
        fun({TargetDepth, Indices}, {Acc, C}) ->
                CBr = emit_branch(TargetDepth, C#cg{out = []}),
                BrBody = lists:reverse(CBr#cg.out),
                CaseHdrs = [io_lib:format("    case ~bu:\n", [Idx]) || Idx <- Indices],
                Block = [CaseHdrs, "    {\n", BrBody, "    }\n"],
                {[Block | Acc], CBr#cg{out = C#cg.out}}
        end, {[], CG1}, Grouped),
    CGDef = emit_branch(Default, CG2#cg{out = []}),
    DefBody = lists:reverse(CGDef#cg.out),
    Switch = [
        io_lib:format("    switch (~s) {\n", [IdxVar]),
        lists:reverse(CaseLines),
        "    default: {\n",
        DefBody,
        "    }\n    }\n"
    ],
    CGDef#cg{out = [Switch | CG2#cg.out], unreachable = true};

emit_instr(return, CG0) ->
    CG1 = emit_func_return(CG0),
    CG1#cg{unreachable = true};

emit_instr({call, FuncIdx}, #cg{mi = MI} = CG0) ->
    TIdx = element(FuncIdx + 1, MI#mi.func_types),
    SigId = element(TIdx + 1, MI#mi.canon_ids),
    #functype{params = P0, results = R0} = element(TIdx + 1, MI#mi.types),
    P = norm_types(P0),
    R = norm_types(R0),
    {ArgVars, CG1} = pop_n(length(P), CG0),
    ArgStr = [io_lib:format(", ~s", [V]) || V <- ArgVars],
    CallExpr = io_lib:format("w2n_fn_~b(inst~s)", [FuncIdx, ArgStr]),
    emit_call_result(CallExpr, SigId, R, CG1);

emit_instr({call_indirect, TypeIdx, TableIdx}, #cg{mi = MI} = CG0) ->
    {ElemIdxVar, CG1} = pop_val(CG0),
    SigId = element(TypeIdx + 1, MI#mi.canon_ids),
    #functype{params = P0, results = R0} = element(TypeIdx + 1, MI#mi.types),
    P = norm_types(P0),
    R = norm_types(R0),
    {ArgVars, CG2} = pop_n(length(P), CG1),
    ArgStr = [io_lib:format(", ~s", [V]) || V <- ArgVars],
    CheckLines = io_lib:format(
        "    {\n"
        "        const w2n_table_t *_t = &inst->tables[~b];\n"
        "        if (W2N_UNLIKELY(~s >= _t->len)) w2n_trap(&inst->rt, W2N_TRAP_UNDEF_ELEM);\n"
        "        w2n_ref_t _r = _t->elems[~s];\n"
        "        if (W2N_UNLIKELY(_r < 0)) w2n_trap(&inst->rt, W2N_TRAP_UNINIT_ELEM);\n"
        "        uint32_t _fi = (uint32_t)_r;\n"
        "        if (W2N_UNLIKELY(w2n_func_canon[_fi] != ~bu)) w2n_trap(&inst->rt, W2N_TRAP_INDIRECT_TYPE);\n",
        [TableIdx, ElemIdxVar, ElemIdxVar, SigId]),
    CallExpr = io_lib:format("((w2n_sig_~b_t)w2n_fn_ptrs[_fi])(inst~s)", [SigId, ArgStr]),
    CG3 = emit_line(CG2, CheckLines),
    CG4 = emit_call_result(CallExpr, SigId, R, CG3),
    emit_line(CG4, "    }");

emit_instr({return_call, TargetIdx}, #cg{func_idx = SelfIdx, func_params = Params,
                                         locals = AllLocals} = CG0)
  when TargetIdx =:= SelfIdx ->
    %% Fast zero-stack self-tail-call via parameter reassignment + goto!
    {ArgVars, CG1} = pop_n(length(Params), CG0),
    NParams = length(Params),
    NTotal = tuple_size(AllLocals),
    AssignParams = [io_lib:format("    l~b = ~s;\n", [I, V])
                    || {I, V} <- lists:enumerate(0, ArgVars)],
    ZeroLocals = [io_lib:format("    l~b = ~s;\n", [I, c_zero(element(I + 1, AllLocals))])
                  || I <- lists:seq(NParams, NTotal - 1)],
    CG2 = emit_line(CG1, [AssignParams, ZeroLocals,
                          "    w2n_tick(&inst->rt);\n",
                          "    goto L_self_tail;"]),
    CG2#cg{used_labels = (CG2#cg.used_labels)#{0 => true}, unreachable = true};

emit_instr({return_call, TargetIdx}, #cg{mi = MI} = CG0) ->
    TIdx = element(TargetIdx + 1, MI#mi.func_types),
    #functype{params = P0} = element(TIdx + 1, MI#mi.types),
    P = norm_types(P0),
    {ArgVars, CG1} = pop_n(length(P), CG0),
    emit_cross_tail_return(io_lib:format("~bu", [TargetIdx]), P, ArgVars, CG1);

emit_instr({return_call_indirect, TypeIdx, TableIdx}, #cg{mi = MI} = CG0) ->
    {ElemIdxVar, CG1} = pop_val(CG0),
    SigId = element(TypeIdx + 1, MI#mi.canon_ids),
    #functype{params = P0} = element(TypeIdx + 1, MI#mi.types),
    P = norm_types(P0),
    {ArgVars, CG2} = pop_n(length(P), CG1),
    Check = io_lib:format(
        "    uint32_t _tfi;\n"
        "    {\n"
        "        const w2n_table_t *_t = &inst->tables[~b];\n"
        "        if (W2N_UNLIKELY(~s >= _t->len)) w2n_trap(&inst->rt, W2N_TRAP_UNDEF_ELEM);\n"
        "        w2n_ref_t _r = _t->elems[~s];\n"
        "        if (W2N_UNLIKELY(_r < 0)) w2n_trap(&inst->rt, W2N_TRAP_UNINIT_ELEM);\n"
        "        _tfi = (uint32_t)_r;\n"
        "        if (W2N_UNLIKELY(w2n_func_canon[_tfi] != ~bu)) w2n_trap(&inst->rt, W2N_TRAP_INDIRECT_TYPE);\n"
        "    }",
        [TableIdx, ElemIdxVar, ElemIdxVar, SigId]),
    CG3 = emit_line(CG2, Check),
    emit_cross_tail_return("_tfi", P, ArgVars, CG3);

%%% --------------------------------------------------------- parametric ops ---

emit_instr(drop, CG0) ->
    {_V, CG1} = pop_val(CG0),
    CG1;

emit_instr({select, _}, CG0) ->
    {Cond, CG1} = pop_val(CG0),
    {Val2, T, CG2} = pop_typed(CG1),
    {Val1, _T1, CG3} = pop_typed(CG2),
    {Dst, CG4} = push_val(T, CG3),
    emit_line(CG4, io_lib:format("    ~s = ~s ? ~s : ~s;", [Dst, Cond, Val1, Val2]));

%%% ----------------------------------------------------------- variable ops ---

emit_instr({local_get, Idx}, #cg{locals = Locals} = CG0) ->
    T = element(Idx + 1, Locals),
    {Dst, CG1} = push_val(T, CG0),
    emit_line(CG1, io_lib:format("    ~s = l~b;", [Dst, Idx]));

emit_instr({local_set, Idx}, CG0) ->
    {Src, CG1} = pop_val(CG0),
    emit_line(CG1, io_lib:format("    l~b = ~s;", [Idx, Src]));

emit_instr({local_tee, Idx}, CG0) ->
    {Src, _T, _} = peek_typed(CG0),
    emit_line(CG0, io_lib:format("    l~b = ~s;", [Idx, Src]));

emit_instr({global_get, Idx}, #cg{mi = MI} = CG0) ->
    #globaltype{valtype = VT} = element(Idx + 1, MI#mi.global_types),
    {Dst, CG1} = push_val(norm_type(VT), CG0),
    emit_line(CG1, io_lib:format("    ~s = inst->g.g~b;", [Dst, Idx]));

emit_instr({global_set, Idx}, CG0) ->
    {Src, CG1} = pop_val(CG0),
    emit_line(CG1, io_lib:format("    inst->g.g~b = ~s;", [Idx, Src]));

%%% -------------------------------------------------------------- table ops ---

emit_instr({table_get, TIdx}, #cg{mi = MI} = CG0) ->
    {Idx, CG1} = pop_val(CG0),
    #tabletype{elemtype = ET} = lists:nth(TIdx + 1, MI#mi.tables),
    {Dst, CG2} = push_val(norm_type(ET), CG1),
    emit_line(CG2, io_lib:format("    ~s = w2n_table_get(&inst->rt, &inst->tables[~b], ~s);",
                                 [Dst, TIdx, Idx]));

emit_instr({table_set, TIdx}, CG0) ->
    {Val, CG1} = pop_val(CG0),
    {Idx, CG2} = pop_val(CG1),
    emit_line(CG2, io_lib:format("    w2n_table_set(&inst->rt, &inst->tables[~b], ~s, ~s);",
                                 [TIdx, Idx, Val]));

emit_instr({table_size, TIdx}, CG0) ->
    {Dst, CG1} = push_val(i32, CG0),
    emit_line(CG1, io_lib:format("    ~s = inst->tables[~b].len;", [Dst, TIdx]));

emit_instr({table_grow, TIdx}, CG0) ->
    {Delta, CG1} = pop_val(CG0),
    {Val, CG2} = pop_val(CG1),
    {Dst, CG3} = push_val(i32, CG2),
    emit_line(CG3, io_lib:format("    ~s = w2n_table_grow(&inst->tables[~b], ~s, ~s);",
                                 [Dst, TIdx, Val, Delta]));

emit_instr({table_fill, TIdx}, CG0) ->
    {Len, CG1} = pop_val(CG0),
    {Val, CG2} = pop_val(CG1),
    {Dst, CG3} = pop_val(CG2),
    emit_line(CG3, io_lib:format("    w2n_table_fill(&inst->rt, &inst->tables[~b], ~s, ~s, ~s);",
                                 [TIdx, Dst, Val, Len]));

emit_instr({table_copy, DstT, SrcT}, CG0) ->
    {Len, CG1} = pop_val(CG0),
    {Src, CG2} = pop_val(CG1),
    {Dst, CG3} = pop_val(CG2),
    emit_line(CG3, io_lib:format(
        "    w2n_table_copy(&inst->rt, &inst->tables[~b], &inst->tables[~b], ~s, ~s, ~s);",
        [DstT, SrcT, Dst, Src, Len]));

emit_instr({table_init, ElemIdx, TableIdx}, #cg{mi = MI} = CG0) ->
    {Len, CG1} = pop_val(CG0),
    {Src, CG2} = pop_val(CG1),
    {Dst, CG3} = pop_val(CG2),
    #elem{init = Exprs} = lists:nth(ElemIdx + 1, MI#mi.elems),
    SegPtr = case Exprs of [] -> "NULL"; _ -> io_lib:format("w2n_elem_~b", [ElemIdx]) end,
    emit_line(CG3, io_lib:format(
        "    w2n_table_init_seg(&inst->rt, &inst->tables[~b], ~s, ~bu, inst->dropped_elems[~b], ~s, ~s, ~s);",
        [TableIdx, SegPtr, length(Exprs), ElemIdx, Dst, Src, Len]));

emit_instr({elem_drop, ElemIdx}, CG0) ->
    emit_line(CG0, io_lib:format("    inst->dropped_elems[~b] = 1;", [ElemIdx]));

%%% ---------------------------------------------------------- reference ops ---

emit_instr({ref_null, RT}, CG0) ->
    {Dst, CG1} = push_val(norm_type(RT), CG0),
    emit_line(CG1, io_lib:format("    ~s = W2N_NULL_REF;", [Dst]));

emit_instr(ref_is_null, CG0) ->
    {Val, CG1} = pop_val(CG0),
    {Dst, CG2} = push_val(i32, CG1),
    emit_line(CG2, io_lib:format("    ~s = (~s < 0) ? 1u : 0u;", [Dst, Val]));

emit_instr({ref_func, FuncIdx}, CG0) ->
    {Dst, CG1} = push_val(funcref, CG0),
    emit_line(CG1, io_lib:format("    ~s = (w2n_ref_t)~b;", [Dst, FuncIdx]));

%%% ------------------------------------------------------------- memory ops ---

emit_instr({i32_load, {_, Off, M}}, CG) -> emit_load("w2n_load_u32", i32, M, Off, CG);
emit_instr({i64_load, {_, Off, M}}, CG) -> emit_load("w2n_load_u64", i64, M, Off, CG);
emit_instr({f32_load, {_, Off, M}}, CG) -> emit_load("w2n_load_f32", f32, M, Off, CG);
emit_instr({f64_load, {_, Off, M}}, CG) -> emit_load("w2n_load_f64", f64, M, Off, CG);
emit_instr({i32_load8_s, {_, Off, M}}, CG) -> emit_load("w2n_load_s8_32", i32, M, Off, CG);
emit_instr({i32_load8_u, {_, Off, M}}, CG) -> emit_load("w2n_load_u8", i32, M, Off, CG);
emit_instr({i32_load16_s, {_, Off, M}}, CG) -> emit_load("w2n_load_s16_32", i32, M, Off, CG);
emit_instr({i32_load16_u, {_, Off, M}}, CG) -> emit_load("w2n_load_u16", i32, M, Off, CG);
emit_instr({i64_load8_s, {_, Off, M}}, CG) -> emit_load("w2n_load_s8_64", i64, M, Off, CG);
emit_instr({i64_load8_u, {_, Off, M}}, CG) -> emit_load("(uint64_t)w2n_load_u8", i64, M, Off, CG);
emit_instr({i64_load16_s, {_, Off, M}}, CG) -> emit_load("w2n_load_s16_64", i64, M, Off, CG);
emit_instr({i64_load16_u, {_, Off, M}}, CG) -> emit_load("(uint64_t)w2n_load_u16", i64, M, Off, CG);
emit_instr({i64_load32_s, {_, Off, M}}, CG) -> emit_load("w2n_load_s32_64", i64, M, Off, CG);
emit_instr({i64_load32_u, {_, Off, M}}, CG) -> emit_load("(uint64_t)w2n_load_u32", i64, M, Off, CG);

emit_instr({i32_store, {_, Off, M}}, CG) -> emit_store("w2n_store_u32", M, Off, "", CG);
emit_instr({i64_store, {_, Off, M}}, CG) -> emit_store("w2n_store_u64", M, Off, "", CG);
emit_instr({f32_store, {_, Off, M}}, CG) -> emit_store("w2n_store_f32", M, Off, "", CG);
emit_instr({f64_store, {_, Off, M}}, CG) -> emit_store("w2n_store_f64", M, Off, "", CG);
emit_instr({i32_store8, {_, Off, M}}, CG) -> emit_store("w2n_store_u8", M, Off, "", CG);
emit_instr({i32_store16, {_, Off, M}}, CG) -> emit_store("w2n_store_u16", M, Off, "", CG);
emit_instr({i64_store8, {_, Off, M}}, CG) -> emit_store("w2n_store_u8", M, Off, "(uint32_t)", CG);
emit_instr({i64_store16, {_, Off, M}}, CG) -> emit_store("w2n_store_u16", M, Off, "(uint32_t)", CG);
emit_instr({i64_store32, {_, Off, M}}, CG) -> emit_store("w2n_store_u32", M, Off, "(uint32_t)", CG);

emit_instr({memory_size, M}, CG0) ->
    {Dst, CG1} = push_val(i32, CG0),
    emit_line(CG1, io_lib:format("    ~s = inst->mems[~b].pages;", [Dst, M]));

emit_instr({memory_grow, M}, CG0) ->
    {Delta, CG1} = pop_val(CG0),
    {Dst, CG2} = push_val(i32, CG1),
    emit_line(CG2, io_lib:format("    ~s = w2n_mem_grow(&inst->mems[~b], ~s);",
                                 [Dst, M, Delta]));

emit_instr({memory_copy, DstM, SrcM}, CG0) ->
    {Len, CG1} = pop_val(CG0),
    {Src, CG2} = pop_val(CG1),
    {Dst, CG3} = pop_val(CG2),
    emit_line(CG3, io_lib:format(
        "    w2n_mem_copy(&inst->rt, &inst->mems[~b], &inst->mems[~b], ~s, ~s, ~s);",
        [DstM, SrcM, Dst, Src, Len]));

emit_instr({memory_fill, M}, CG0) ->
    {Len, CG1} = pop_val(CG0),
    {Val, CG2} = pop_val(CG1),
    {Dst, CG3} = pop_val(CG2),
    emit_line(CG3, io_lib:format(
        "    w2n_mem_fill(&inst->rt, &inst->mems[~b], ~s, ~s, ~s);",
        [M, Dst, Val, Len]));

emit_instr({memory_init, DataIdx, MemIdx}, #cg{mi = MI} = CG0) ->
    {Len, CG1} = pop_val(CG0),
    {Src, CG2} = pop_val(CG1),
    {Dst, CG3} = pop_val(CG2),
    #data{init = Bin} = lists:nth(DataIdx + 1, MI#mi.datas),
    SegPtr = case byte_size(Bin) of 0 -> "NULL"; _ -> io_lib:format("w2n_data_~b", [DataIdx]) end,
    emit_line(CG3, io_lib:format(
        "    w2n_mem_init_seg(&inst->rt, &inst->mems[~b], ~s, ~bu, inst->dropped_datas[~b], ~s, ~s, ~s);",
        [MemIdx, SegPtr, byte_size(Bin), DataIdx, Dst, Src, Len]));

emit_instr({data_drop, DataIdx}, CG0) ->
    emit_line(CG0, io_lib:format("    inst->dropped_datas[~b] = 1;", [DataIdx]));

%%% -------------------------------------------------------------- constants ---

emit_instr({i32_const, V}, CG0) ->
    {Dst, CG1} = push_val(i32, CG0),
    emit_line(CG1, io_lib:format("    ~s = 0x~8.16.0Bu;", [Dst, V band 16#FFFFFFFF]));

emit_instr({i64_const, V}, CG0) ->
    {Dst, CG1} = push_val(i64, CG0),
    emit_line(CG1, io_lib:format("    ~s = 0x~16.16.0BULL;", [Dst, V band 16#FFFFFFFFFFFFFFFF]));

emit_instr({f32_const, V}, CG0) ->
    Bits = wasm_num:f32_to_bits(V),
    {Dst, CG1} = push_val(f32, CG0),
    emit_line(CG1, io_lib:format("    ~s = w2n_f32_from_bits(0x~8.16.0Bu);", [Dst, Bits]));

emit_instr({f64_const, V}, CG0) ->
    Bits = wasm_num:f64_to_bits(V),
    {Dst, CG1} = push_val(f64, CG0),
    emit_line(CG1, io_lib:format("    ~s = w2n_f64_from_bits(0x~16.16.0BULL);", [Dst, Bits]));

%%% ---------------------------------------------------------- i32/i64 ops ---

emit_instr(i32_eqz, CG) -> emit_unop(i32, fun(A) -> io_lib:format("(~s == 0u) ? 1u : 0u", [A]) end, CG);
emit_instr(i32_eq, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s == ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i32_ne, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s != ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i32_lt_s, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("((int32_t)~s < (int32_t)~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i32_lt_u, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s < ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i32_gt_s, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("((int32_t)~s > (int32_t)~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i32_gt_u, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s > ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i32_le_s, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("((int32_t)~s <= (int32_t)~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i32_le_u, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s <= ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i32_ge_s, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("((int32_t)~s >= (int32_t)~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i32_ge_u, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s >= ~s) ? 1u : 0u", [A, B]) end, CG);

emit_instr(i64_eqz, CG) -> emit_unop(i32, fun(A) -> io_lib:format("(~s == 0ULL) ? 1u : 0u", [A]) end, CG);
emit_instr(i64_eq, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s == ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i64_ne, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s != ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i64_lt_s, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("((int64_t)~s < (int64_t)~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i64_lt_u, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s < ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i64_gt_s, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("((int64_t)~s > (int64_t)~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i64_gt_u, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s > ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i64_le_s, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("((int64_t)~s <= (int64_t)~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i64_le_u, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s <= ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i64_ge_s, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("((int64_t)~s >= (int64_t)~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(i64_ge_u, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s >= ~s) ? 1u : 0u", [A, B]) end, CG);

emit_instr(i32_clz, CG) -> emit_unop(i32, fun(A) -> io_lib:format("w2n_i32_clz(~s)", [A]) end, CG);
emit_instr(i32_ctz, CG) -> emit_unop(i32, fun(A) -> io_lib:format("w2n_i32_ctz(~s)", [A]) end, CG);
emit_instr(i32_popcnt, CG) -> emit_unop(i32, fun(A) -> io_lib:format("w2n_i32_popcnt(~s)", [A]) end, CG);
emit_instr(i32_add, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s + ~s)", [A, B]) end, CG);
emit_instr(i32_sub, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s - ~s)", [A, B]) end, CG);
emit_instr(i32_mul, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s * ~s)", [A, B]) end, CG);
emit_instr(i32_div_s, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("w2n_i32_div_s(&inst->rt, ~s, ~s)", [A, B]) end, CG);
emit_instr(i32_div_u, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("w2n_i32_div_u(&inst->rt, ~s, ~s)", [A, B]) end, CG);
emit_instr(i32_rem_s, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("w2n_i32_rem_s(&inst->rt, ~s, ~s)", [A, B]) end, CG);
emit_instr(i32_rem_u, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("w2n_i32_rem_u(&inst->rt, ~s, ~s)", [A, B]) end, CG);
emit_instr(i32_and, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s & ~s)", [A, B]) end, CG);
emit_instr(i32_or, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s | ~s)", [A, B]) end, CG);
emit_instr(i32_xor, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s ^ ~s)", [A, B]) end, CG);
emit_instr(i32_shl, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s << (~s & 31u))", [A, B]) end, CG);
emit_instr(i32_shr_s, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("w2n_i32_shr_s(~s, ~s)", [A, B]) end, CG);
emit_instr(i32_shr_u, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s >> (~s & 31u))", [A, B]) end, CG);
emit_instr(i32_rotl, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("w2n_i32_rotl(~s, ~s)", [A, B]) end, CG);
emit_instr(i32_rotr, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("w2n_i32_rotr(~s, ~s)", [A, B]) end, CG);

emit_instr(i64_clz, CG) -> emit_unop(i64, fun(A) -> io_lib:format("w2n_i64_clz(~s)", [A]) end, CG);
emit_instr(i64_ctz, CG) -> emit_unop(i64, fun(A) -> io_lib:format("w2n_i64_ctz(~s)", [A]) end, CG);
emit_instr(i64_popcnt, CG) -> emit_unop(i64, fun(A) -> io_lib:format("w2n_i64_popcnt(~s)", [A]) end, CG);
emit_instr(i64_add, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("(~s + ~s)", [A, B]) end, CG);
emit_instr(i64_sub, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("(~s - ~s)", [A, B]) end, CG);
emit_instr(i64_mul, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("(~s * ~s)", [A, B]) end, CG);
emit_instr(i64_div_s, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("w2n_i64_div_s(&inst->rt, ~s, ~s)", [A, B]) end, CG);
emit_instr(i64_div_u, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("w2n_i64_div_u(&inst->rt, ~s, ~s)", [A, B]) end, CG);
emit_instr(i64_rem_s, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("w2n_i64_rem_s(&inst->rt, ~s, ~s)", [A, B]) end, CG);
emit_instr(i64_rem_u, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("w2n_i64_rem_u(&inst->rt, ~s, ~s)", [A, B]) end, CG);
emit_instr(i64_and, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("(~s & ~s)", [A, B]) end, CG);
emit_instr(i64_or, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("(~s | ~s)", [A, B]) end, CG);
emit_instr(i64_xor, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("(~s ^ ~s)", [A, B]) end, CG);
emit_instr(i64_shl, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("(~s << (~s & 63u))", [A, B]) end, CG);
emit_instr(i64_shr_s, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("w2n_i64_shr_s(~s, ~s)", [A, B]) end, CG);
emit_instr(i64_shr_u, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("(~s >> (~s & 63u))", [A, B]) end, CG);
emit_instr(i64_rotl, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("w2n_i64_rotl(~s, ~s)", [A, B]) end, CG);
emit_instr(i64_rotr, CG) -> emit_binop(i64, fun(A, B) -> io_lib:format("w2n_i64_rotr(~s, ~s)", [A, B]) end, CG);

%%% ---------------------------------------------------------- f32/f64 ops ---

emit_instr(f32_eq, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s == ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(f32_ne, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s != ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(f32_lt, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s < ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(f32_gt, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s > ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(f32_le, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s <= ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(f32_ge, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s >= ~s) ? 1u : 0u", [A, B]) end, CG);

emit_instr(f64_eq, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s == ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(f64_ne, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s != ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(f64_lt, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s < ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(f64_gt, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s > ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(f64_le, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s <= ~s) ? 1u : 0u", [A, B]) end, CG);
emit_instr(f64_ge, CG) -> emit_binop(i32, fun(A, B) -> io_lib:format("(~s >= ~s) ? 1u : 0u", [A, B]) end, CG);

emit_instr(f32_abs, CG) -> emit_unop(f32, fun(A) -> io_lib:format("w2n_f32_abs(~s)", [A]) end, CG);
emit_instr(f32_neg, CG) -> emit_unop(f32, fun(A) -> io_lib:format("w2n_f32_neg(~s)", [A]) end, CG);
emit_instr(f32_ceil, CG) -> emit_unop(f32, fun(A) -> io_lib:format("ceilf(~s)", [A]) end, CG);
emit_instr(f32_floor, CG) -> emit_unop(f32, fun(A) -> io_lib:format("floorf(~s)", [A]) end, CG);
emit_instr(f32_trunc, CG) -> emit_unop(f32, fun(A) -> io_lib:format("truncf(~s)", [A]) end, CG);
emit_instr(f32_nearest, CG) -> emit_unop(f32, fun(A) -> io_lib:format("rintf(~s)", [A]) end, CG);
emit_instr(f32_sqrt, CG) -> emit_unop(f32, fun(A) -> io_lib:format("sqrtf(~s)", [A]) end, CG);
emit_instr(f32_add, CG) -> emit_binop(f32, fun(A, B) -> io_lib:format("(~s + ~s)", [A, B]) end, CG);
emit_instr(f32_sub, CG) -> emit_binop(f32, fun(A, B) -> io_lib:format("(~s - ~s)", [A, B]) end, CG);
emit_instr(f32_mul, CG) -> emit_binop(f32, fun(A, B) -> io_lib:format("(~s * ~s)", [A, B]) end, CG);
emit_instr(f32_div, CG) -> emit_binop(f32, fun(A, B) -> io_lib:format("(~s / ~s)", [A, B]) end, CG);
emit_instr(f32_min, CG) -> emit_binop(f32, fun(A, B) -> io_lib:format("w2n_f32_min(~s, ~s)", [A, B]) end, CG);
emit_instr(f32_max, CG) -> emit_binop(f32, fun(A, B) -> io_lib:format("w2n_f32_max(~s, ~s)", [A, B]) end, CG);
emit_instr(f32_copysign, CG) -> emit_binop(f32, fun(A, B) -> io_lib:format("w2n_f32_copysign(~s, ~s)", [A, B]) end, CG);

emit_instr(f64_abs, CG) -> emit_unop(f64, fun(A) -> io_lib:format("w2n_f64_abs(~s)", [A]) end, CG);
emit_instr(f64_neg, CG) -> emit_unop(f64, fun(A) -> io_lib:format("w2n_f64_neg(~s)", [A]) end, CG);
emit_instr(f64_ceil, CG) -> emit_unop(f64, fun(A) -> io_lib:format("ceil(~s)", [A]) end, CG);
emit_instr(f64_floor, CG) -> emit_unop(f64, fun(A) -> io_lib:format("floor(~s)", [A]) end, CG);
emit_instr(f64_trunc, CG) -> emit_unop(f64, fun(A) -> io_lib:format("trunc(~s)", [A]) end, CG);
emit_instr(f64_nearest, CG) -> emit_unop(f64, fun(A) -> io_lib:format("rint(~s)", [A]) end, CG);
emit_instr(f64_sqrt, CG) -> emit_unop(f64, fun(A) -> io_lib:format("sqrt(~s)", [A]) end, CG);
emit_instr(f64_add, CG) -> emit_binop(f64, fun(A, B) -> io_lib:format("(~s + ~s)", [A, B]) end, CG);
emit_instr(f64_sub, CG) -> emit_binop(f64, fun(A, B) -> io_lib:format("(~s - ~s)", [A, B]) end, CG);
emit_instr(f64_mul, CG) -> emit_binop(f64, fun(A, B) -> io_lib:format("(~s * ~s)", [A, B]) end, CG);
emit_instr(f64_div, CG) -> emit_binop(f64, fun(A, B) -> io_lib:format("(~s / ~s)", [A, B]) end, CG);
emit_instr(f64_min, CG) -> emit_binop(f64, fun(A, B) -> io_lib:format("w2n_f64_min(~s, ~s)", [A, B]) end, CG);
emit_instr(f64_max, CG) -> emit_binop(f64, fun(A, B) -> io_lib:format("w2n_f64_max(~s, ~s)", [A, B]) end, CG);
emit_instr(f64_copysign, CG) -> emit_binop(f64, fun(A, B) -> io_lib:format("w2n_f64_copysign(~s, ~s)", [A, B]) end, CG);

%%% ----------------------------------------------------------- conversions ---

emit_instr(i32_wrap_i64, CG) -> emit_unop(i32, fun(A) -> io_lib:format("(uint32_t)~s", [A]) end, CG);
emit_instr(i32_trunc_f32_s, CG) -> emit_unop(i32, fun(A) -> io_lib:format("w2n_i32_trunc_f32_s(&inst->rt, ~s)", [A]) end, CG);
emit_instr(i32_trunc_f32_u, CG) -> emit_unop(i32, fun(A) -> io_lib:format("w2n_i32_trunc_f32_u(&inst->rt, ~s)", [A]) end, CG);
emit_instr(i32_trunc_f64_s, CG) -> emit_unop(i32, fun(A) -> io_lib:format("w2n_i32_trunc_f64_s(&inst->rt, ~s)", [A]) end, CG);
emit_instr(i32_trunc_f64_u, CG) -> emit_unop(i32, fun(A) -> io_lib:format("w2n_i32_trunc_f64_u(&inst->rt, ~s)", [A]) end, CG);
emit_instr(i64_extend_i32_s, CG) -> emit_unop(i64, fun(A) -> io_lib:format("(uint64_t)(int64_t)(int32_t)~s", [A]) end, CG);
emit_instr(i64_extend_i32_u, CG) -> emit_unop(i64, fun(A) -> io_lib:format("(uint64_t)~s", [A]) end, CG);
emit_instr(i64_trunc_f32_s, CG) -> emit_unop(i64, fun(A) -> io_lib:format("w2n_i64_trunc_f32_s(&inst->rt, ~s)", [A]) end, CG);
emit_instr(i64_trunc_f32_u, CG) -> emit_unop(i64, fun(A) -> io_lib:format("w2n_i64_trunc_f32_u(&inst->rt, ~s)", [A]) end, CG);
emit_instr(i64_trunc_f64_s, CG) -> emit_unop(i64, fun(A) -> io_lib:format("w2n_i64_trunc_f64_s(&inst->rt, ~s)", [A]) end, CG);
emit_instr(i64_trunc_f64_u, CG) -> emit_unop(i64, fun(A) -> io_lib:format("w2n_i64_trunc_f64_u(&inst->rt, ~s)", [A]) end, CG);

emit_instr(i32_trunc_sat_f32_s, CG) -> emit_unop(i32, fun(A) -> io_lib:format("w2n_i32_trunc_sat_f32_s(~s)", [A]) end, CG);
emit_instr(i32_trunc_sat_f32_u, CG) -> emit_unop(i32, fun(A) -> io_lib:format("w2n_i32_trunc_sat_f32_u(~s)", [A]) end, CG);
emit_instr(i32_trunc_sat_f64_s, CG) -> emit_unop(i32, fun(A) -> io_lib:format("w2n_i32_trunc_sat_f64_s(~s)", [A]) end, CG);
emit_instr(i32_trunc_sat_f64_u, CG) -> emit_unop(i32, fun(A) -> io_lib:format("w2n_i32_trunc_sat_f64_u(~s)", [A]) end, CG);
emit_instr(i64_trunc_sat_f32_s, CG) -> emit_unop(i64, fun(A) -> io_lib:format("w2n_i64_trunc_sat_f32_s(~s)", [A]) end, CG);
emit_instr(i64_trunc_sat_f32_u, CG) -> emit_unop(i64, fun(A) -> io_lib:format("w2n_i64_trunc_sat_f32_u(~s)", [A]) end, CG);
emit_instr(i64_trunc_sat_f64_s, CG) -> emit_unop(i64, fun(A) -> io_lib:format("w2n_i64_trunc_sat_f64_s(~s)", [A]) end, CG);
emit_instr(i64_trunc_sat_f64_u, CG) -> emit_unop(i64, fun(A) -> io_lib:format("w2n_i64_trunc_sat_f64_u(~s)", [A]) end, CG);

emit_instr(f32_convert_i32_s, CG) -> emit_unop(f32, fun(A) -> io_lib:format("(float)(int32_t)~s", [A]) end, CG);
emit_instr(f32_convert_i32_u, CG) -> emit_unop(f32, fun(A) -> io_lib:format("(float)~s", [A]) end, CG);
emit_instr(f32_convert_i64_s, CG) -> emit_unop(f32, fun(A) -> io_lib:format("(float)(int64_t)~s", [A]) end, CG);
emit_instr(f32_convert_i64_u, CG) -> emit_unop(f32, fun(A) -> io_lib:format("(float)~s", [A]) end, CG);
emit_instr(f32_demote_f64, CG) -> emit_unop(f32, fun(A) -> io_lib:format("w2n_f32_norm((float)~s)", [A]) end, CG);
emit_instr(f64_convert_i32_s, CG) -> emit_unop(f64, fun(A) -> io_lib:format("(double)(int32_t)~s", [A]) end, CG);
emit_instr(f64_convert_i32_u, CG) -> emit_unop(f64, fun(A) -> io_lib:format("(double)~s", [A]) end, CG);
emit_instr(f64_convert_i64_s, CG) -> emit_unop(f64, fun(A) -> io_lib:format("(double)(int64_t)~s", [A]) end, CG);
emit_instr(f64_convert_i64_u, CG) -> emit_unop(f64, fun(A) -> io_lib:format("(double)~s", [A]) end, CG);
emit_instr(f64_promote_f32, CG) -> emit_unop(f64, fun(A) -> io_lib:format("w2n_f64_norm((double)~s)", [A]) end, CG);
emit_instr(i32_reinterpret_f32, CG) -> emit_unop(i32, fun(A) -> io_lib:format("w2n_f32_to_bits(~s)", [A]) end, CG);
emit_instr(i64_reinterpret_f64, CG) -> emit_unop(i64, fun(A) -> io_lib:format("w2n_f64_to_bits(~s)", [A]) end, CG);
emit_instr(f32_reinterpret_i32, CG) -> emit_unop(f32, fun(A) -> io_lib:format("w2n_f32_from_bits(~s)", [A]) end, CG);
emit_instr(f64_reinterpret_i64, CG) -> emit_unop(f64, fun(A) -> io_lib:format("w2n_f64_from_bits(~s)", [A]) end, CG);

emit_instr(i32_extend8_s, CG) -> emit_unop(i32, fun(A) -> io_lib:format("(uint32_t)(int32_t)(int8_t)(uint8_t)~s", [A]) end, CG);
emit_instr(i32_extend16_s, CG) -> emit_unop(i32, fun(A) -> io_lib:format("(uint32_t)(int32_t)(int16_t)(uint16_t)~s", [A]) end, CG);
emit_instr(i64_extend8_s, CG) -> emit_unop(i64, fun(A) -> io_lib:format("(uint64_t)(int64_t)(int8_t)(uint8_t)~s", [A]) end, CG);
emit_instr(i64_extend16_s, CG) -> emit_unop(i64, fun(A) -> io_lib:format("(uint64_t)(int64_t)(int16_t)(uint16_t)~s", [A]) end, CG);
emit_instr(i64_extend32_s, CG) -> emit_unop(i64, fun(A) -> io_lib:format("(uint64_t)(int64_t)(int32_t)(uint32_t)~s", [A]) end, CG);

%%% ------------------------------------------------------------ SIMD128 ops ---

emit_instr({v128_const, <<Lo:64/little, Hi:64/little>>}, CG0) ->
    {Dst, CG1} = push_val(v128, CG0),
    emit_line(CG1, io_lib:format("    ~s = ((w2n_v128_t){.u64 = {0x~16.16.0BULL, 0x~16.16.0BULL}});",
                                 [Dst, Lo, Hi]));

emit_instr({v128_load, {_, Off, M}}, CG) -> emit_load("w2n_load_v128", v128, M, Off, CG);
emit_instr({v128_store, {_, Off, M}}, CG) -> emit_store("w2n_store_v128", M, Off, "", CG);
emit_instr({v128_load8x8_s, {_, Off, M}}, CG) -> emit_load("w2n_v128_load8x8_s", v128, M, Off, CG);
emit_instr({v128_load8x8_u, {_, Off, M}}, CG) -> emit_load("w2n_v128_load8x8_u", v128, M, Off, CG);
emit_instr({v128_load16x4_s, {_, Off, M}}, CG) -> emit_load("w2n_v128_load16x4_s", v128, M, Off, CG);
emit_instr({v128_load16x4_u, {_, Off, M}}, CG) -> emit_load("w2n_v128_load16x4_u", v128, M, Off, CG);
emit_instr({v128_load32x2_s, {_, Off, M}}, CG) -> emit_load("w2n_v128_load32x2_s", v128, M, Off, CG);
emit_instr({v128_load32x2_u, {_, Off, M}}, CG) -> emit_load("w2n_v128_load32x2_u", v128, M, Off, CG);
emit_instr({v128_load8_splat, {_, Off, M}}, CG) -> emit_load("w2n_v128_load8_splat", v128, M, Off, CG);
emit_instr({v128_load16_splat, {_, Off, M}}, CG) -> emit_load("w2n_v128_load16_splat", v128, M, Off, CG);
emit_instr({v128_load32_splat, {_, Off, M}}, CG) -> emit_load("w2n_v128_load32_splat", v128, M, Off, CG);
emit_instr({v128_load64_splat, {_, Off, M}}, CG) -> emit_load("w2n_v128_load64_splat", v128, M, Off, CG);
emit_instr({v128_load32_zero, {_, Off, M}}, CG) -> emit_load("w2n_v128_load32_zero", v128, M, Off, CG);
emit_instr({v128_load64_zero, {_, Off, M}}, CG) -> emit_load("w2n_v128_load64_zero", v128, M, Off, CG);

emit_instr({v128_load8_lane, {_, Off, M}, L}, CG) -> emit_simd_load_lane("w2n_v128_load8_lane", M, Off, L, CG);
emit_instr({v128_load16_lane, {_, Off, M}, L}, CG) -> emit_simd_load_lane("w2n_v128_load16_lane", M, Off, L, CG);
emit_instr({v128_load32_lane, {_, Off, M}, L}, CG) -> emit_simd_load_lane("w2n_v128_load32_lane", M, Off, L, CG);
emit_instr({v128_load64_lane, {_, Off, M}, L}, CG) -> emit_simd_load_lane("w2n_v128_load64_lane", M, Off, L, CG);
emit_instr({v128_store8_lane, {_, Off, M}, L}, CG) -> emit_simd_store_lane("w2n_v128_store8_lane", M, Off, L, CG);
emit_instr({v128_store16_lane, {_, Off, M}, L}, CG) -> emit_simd_store_lane("w2n_v128_store16_lane", M, Off, L, CG);
emit_instr({v128_store32_lane, {_, Off, M}, L}, CG) -> emit_simd_store_lane("w2n_v128_store32_lane", M, Off, L, CG);
emit_instr({v128_store64_lane, {_, Off, M}, L}, CG) -> emit_simd_store_lane("w2n_v128_store64_lane", M, Off, L, CG);

emit_instr({i8x16_shuffle, Lanes}, CG0) ->
    {B, CG1} = pop_val(CG0),
    {A, CG2} = pop_val(CG1),
    {Dst, CG3} = push_val(v128, CG2),
    LArgs = lists:join(", ", [integer_to_list(L) || <<L:8>> <= Lanes]),
    emit_line(CG3, io_lib:format("    ~s = w2n_i8x16_shuffle(~s, ~s, ~s);", [Dst, A, B, LArgs]));

emit_instr(v128_bitselect, CG0) ->
    {C, CG1} = pop_val(CG0),
    {V2, CG2} = pop_val(CG1),
    {V1, CG3} = pop_val(CG2),
    {Dst, CG4} = push_val(v128, CG3),
    emit_line(CG4, io_lib:format("    ~s = w2n_v128_bitselect(~s, ~s, ~s);", [Dst, V1, V2, C]));

emit_instr({i8x16_extract_lane_s, L}, CG) -> emit_unop(i32, fun(A) -> io_lib:format("(uint32_t)(int32_t)~s.i8[~b]", [A, L]) end, CG);
emit_instr({i8x16_extract_lane_u, L}, CG) -> emit_unop(i32, fun(A) -> io_lib:format("(uint32_t)~s.u8[~b]", [A, L]) end, CG);
emit_instr({i16x8_extract_lane_s, L}, CG) -> emit_unop(i32, fun(A) -> io_lib:format("(uint32_t)(int32_t)~s.i16[~b]", [A, L]) end, CG);
emit_instr({i16x8_extract_lane_u, L}, CG) -> emit_unop(i32, fun(A) -> io_lib:format("(uint32_t)~s.u16[~b]", [A, L]) end, CG);
emit_instr({i32x4_extract_lane, L}, CG) -> emit_unop(i32, fun(A) -> io_lib:format("~s.u32[~b]", [A, L]) end, CG);
emit_instr({i64x2_extract_lane, L}, CG) -> emit_unop(i64, fun(A) -> io_lib:format("~s.u64[~b]", [A, L]) end, CG);
emit_instr({f32x4_extract_lane, L}, CG) -> emit_unop(f32, fun(A) -> io_lib:format("~s.f32[~b]", [A, L]) end, CG);
emit_instr({f64x2_extract_lane, L}, CG) -> emit_unop(f64, fun(A) -> io_lib:format("~s.f64[~b]", [A, L]) end, CG);

emit_instr({i8x16_replace_lane, L}, CG) -> emit_binop(v128, fun(V, X) -> io_lib:format("w2n_i8x16_replace_lane(~s, ~s, ~b)", [V, X, L]) end, CG);
emit_instr({i16x8_replace_lane, L}, CG) -> emit_binop(v128, fun(V, X) -> io_lib:format("w2n_i16x8_replace_lane(~s, ~s, ~b)", [V, X, L]) end, CG);
emit_instr({i32x4_replace_lane, L}, CG) -> emit_binop(v128, fun(V, X) -> io_lib:format("w2n_i32x4_replace_lane(~s, ~s, ~b)", [V, X, L]) end, CG);
emit_instr({i64x2_replace_lane, L}, CG) -> emit_binop(v128, fun(V, X) -> io_lib:format("w2n_i64x2_replace_lane(~s, ~s, ~b)", [V, X, L]) end, CG);
emit_instr({f32x4_replace_lane, L}, CG) -> emit_binop(v128, fun(V, X) -> io_lib:format("w2n_f32x4_replace_lane(~s, ~s, ~b)", [V, X, L]) end, CG);
emit_instr({f64x2_replace_lane, L}, CG) -> emit_binop(v128, fun(V, X) -> io_lib:format("w2n_f64x2_replace_lane(~s, ~s, ~b)", [V, X, L]) end, CG);

emit_instr(Op, CG) when is_atom(Op) ->
    case simd_op_kind(Op) of
        {unop, ResT} ->
            Fn = "w2n_" ++ atom_to_list(Op),
            emit_unop(ResT, fun(A) -> io_lib:format("~s(~s)", [Fn, A]) end, CG);
        {binop, ResT} ->
            Fn = "w2n_" ++ atom_to_list(Op),
            emit_binop(ResT, fun(A, B) -> io_lib:format("~s(~s, ~s)", [Fn, A, B]) end, CG);
        none ->
            throw({wasm2nif_unsupported, {instruction, Op}})
    end;

emit_instr(Other, _CG) ->
    throw({wasm2nif_unsupported, {instruction, Other}}).

emit_simd_load_lane(Helper, MemIdx, Off, Lane, CG0) ->
    {Vec, CG1} = pop_val(CG0),
    {Addr, CG2} = pop_val(CG1),
    {Dst, CG3} = push_val(v128, CG2),
    emit_line(CG3, io_lib:format("    ~s = ~s(&inst->rt, &inst->mems[~b], ~s, ~bULL, ~s, ~b);",
                                 [Dst, Helper, MemIdx, Addr, Off, Vec, Lane])).

emit_simd_store_lane(Helper, MemIdx, Off, Lane, CG0) ->
    {Vec, CG1} = pop_val(CG0),
    {Addr, CG2} = pop_val(CG1),
    emit_line(CG2, io_lib:format("    ~s(&inst->rt, &inst->mems[~b], ~s, ~bULL, ~s, ~b);",
                                 [Helper, MemIdx, Addr, Off, Vec, Lane])).

simd_op_kind(Op) ->
    case Op of
        %% Unary -> i32
        v128_any_true -> {unop, i32};
        i8x16_all_true -> {unop, i32};
        i8x16_bitmask -> {unop, i32};
        i16x8_all_true -> {unop, i32};
        i16x8_bitmask -> {unop, i32};
        i32x4_all_true -> {unop, i32};
        i32x4_bitmask -> {unop, i32};
        i64x2_all_true -> {unop, i32};
        i64x2_bitmask -> {unop, i32};
        %% Unary -> v128
        i8x16_splat -> {unop, v128};
        i16x8_splat -> {unop, v128};
        i32x4_splat -> {unop, v128};
        i64x2_splat -> {unop, v128};
        f32x4_splat -> {unop, v128};
        f64x2_splat -> {unop, v128};
        v128_not -> {unop, v128};
        f32x4_demote_f64x2_zero -> {unop, v128};
        f64x2_promote_low_f32x4 -> {unop, v128};
        i8x16_abs -> {unop, v128};
        i8x16_neg -> {unop, v128};
        i8x16_popcnt -> {unop, v128};
        f32x4_ceil -> {unop, v128};
        f32x4_floor -> {unop, v128};
        f32x4_trunc -> {unop, v128};
        f32x4_nearest -> {unop, v128};
        f32x4_abs -> {unop, v128};
        f32x4_neg -> {unop, v128};
        f32x4_sqrt -> {unop, v128};
        f64x2_ceil -> {unop, v128};
        f64x2_floor -> {unop, v128};
        f64x2_trunc -> {unop, v128};
        f64x2_nearest -> {unop, v128};
        f64x2_abs -> {unop, v128};
        f64x2_neg -> {unop, v128};
        f64x2_sqrt -> {unop, v128};
        i16x8_extadd_pairwise_i8x16_s -> {unop, v128};
        i16x8_extadd_pairwise_i8x16_u -> {unop, v128};
        i32x4_extadd_pairwise_i16x8_s -> {unop, v128};
        i32x4_extadd_pairwise_i16x8_u -> {unop, v128};
        i16x8_abs -> {unop, v128};
        i16x8_neg -> {unop, v128};
        i16x8_extend_low_i8x16_s -> {unop, v128};
        i16x8_extend_high_i8x16_s -> {unop, v128};
        i16x8_extend_low_i8x16_u -> {unop, v128};
        i16x8_extend_high_i8x16_u -> {unop, v128};
        i32x4_abs -> {unop, v128};
        i32x4_neg -> {unop, v128};
        i32x4_extend_low_i16x8_s -> {unop, v128};
        i32x4_extend_high_i16x8_s -> {unop, v128};
        i32x4_extend_low_i16x8_u -> {unop, v128};
        i32x4_extend_high_i16x8_u -> {unop, v128};
        i64x2_abs -> {unop, v128};
        i64x2_neg -> {unop, v128};
        i64x2_extend_low_i32x4_s -> {unop, v128};
        i64x2_extend_high_i32x4_s -> {unop, v128};
        i64x2_extend_low_i32x4_u -> {unop, v128};
        i64x2_extend_high_i32x4_u -> {unop, v128};
        i32x4_trunc_sat_f32x4_s -> {unop, v128};
        i32x4_trunc_sat_f32x4_u -> {unop, v128};
        f32x4_convert_i32x4_s -> {unop, v128};
        f32x4_convert_i32x4_u -> {unop, v128};
        i32x4_trunc_sat_f64x2_s_zero -> {unop, v128};
        i32x4_trunc_sat_f64x2_u_zero -> {unop, v128};
        f64x2_convert_low_i32x4_s -> {unop, v128};
        f64x2_convert_low_i32x4_u -> {unop, v128};
        %% Binary -> v128
        i8x16_swizzle -> {binop, v128};
        v128_and -> {binop, v128};
        v128_andnot -> {binop, v128};
        v128_or -> {binop, v128};
        v128_xor -> {binop, v128};
        i8x16_eq -> {binop, v128};
        i8x16_ne -> {binop, v128};
        i8x16_lt_s -> {binop, v128};
        i8x16_lt_u -> {binop, v128};
        i8x16_gt_s -> {binop, v128};
        i8x16_gt_u -> {binop, v128};
        i8x16_le_s -> {binop, v128};
        i8x16_le_u -> {binop, v128};
        i8x16_ge_s -> {binop, v128};
        i8x16_ge_u -> {binop, v128};
        i16x8_eq -> {binop, v128};
        i16x8_ne -> {binop, v128};
        i16x8_lt_s -> {binop, v128};
        i16x8_lt_u -> {binop, v128};
        i16x8_gt_s -> {binop, v128};
        i16x8_gt_u -> {binop, v128};
        i16x8_le_s -> {binop, v128};
        i16x8_le_u -> {binop, v128};
        i16x8_ge_s -> {binop, v128};
        i16x8_ge_u -> {binop, v128};
        i32x4_eq -> {binop, v128};
        i32x4_ne -> {binop, v128};
        i32x4_lt_s -> {binop, v128};
        i32x4_lt_u -> {binop, v128};
        i32x4_gt_s -> {binop, v128};
        i32x4_gt_u -> {binop, v128};
        i32x4_le_s -> {binop, v128};
        i32x4_le_u -> {binop, v128};
        i32x4_ge_s -> {binop, v128};
        i32x4_ge_u -> {binop, v128};
        i64x2_eq -> {binop, v128};
        i64x2_ne -> {binop, v128};
        i64x2_lt_s -> {binop, v128};
        i64x2_gt_s -> {binop, v128};
        i64x2_le_s -> {binop, v128};
        i64x2_ge_s -> {binop, v128};
        f32x4_eq -> {binop, v128};
        f32x4_ne -> {binop, v128};
        f32x4_lt -> {binop, v128};
        f32x4_gt -> {binop, v128};
        f32x4_le -> {binop, v128};
        f32x4_ge -> {binop, v128};
        f64x2_eq -> {binop, v128};
        f64x2_ne -> {binop, v128};
        f64x2_lt -> {binop, v128};
        f64x2_gt -> {binop, v128};
        f64x2_le -> {binop, v128};
        f64x2_ge -> {binop, v128};
        i8x16_narrow_i16x8_s -> {binop, v128};
        i8x16_narrow_i16x8_u -> {binop, v128};
        i8x16_shl -> {binop, v128};
        i8x16_shr_s -> {binop, v128};
        i8x16_shr_u -> {binop, v128};
        i8x16_add -> {binop, v128};
        i8x16_add_sat_s -> {binop, v128};
        i8x16_add_sat_u -> {binop, v128};
        i8x16_sub -> {binop, v128};
        i8x16_sub_sat_s -> {binop, v128};
        i8x16_sub_sat_u -> {binop, v128};
        i8x16_min_s -> {binop, v128};
        i8x16_min_u -> {binop, v128};
        i8x16_max_s -> {binop, v128};
        i8x16_max_u -> {binop, v128};
        i8x16_avgr_u -> {binop, v128};
        i16x8_q15mulr_sat_s -> {binop, v128};
        i16x8_narrow_i32x4_s -> {binop, v128};
        i16x8_narrow_i32x4_u -> {binop, v128};
        i16x8_shl -> {binop, v128};
        i16x8_shr_s -> {binop, v128};
        i16x8_shr_u -> {binop, v128};
        i16x8_add -> {binop, v128};
        i16x8_add_sat_s -> {binop, v128};
        i16x8_add_sat_u -> {binop, v128};
        i16x8_sub -> {binop, v128};
        i16x8_sub_sat_s -> {binop, v128};
        i16x8_sub_sat_u -> {binop, v128};
        i16x8_mul -> {binop, v128};
        i16x8_min_s -> {binop, v128};
        i16x8_min_u -> {binop, v128};
        i16x8_max_s -> {binop, v128};
        i16x8_max_u -> {binop, v128};
        i16x8_avgr_u -> {binop, v128};
        i16x8_extmul_low_i8x16_s -> {binop, v128};
        i16x8_extmul_high_i8x16_s -> {binop, v128};
        i16x8_extmul_low_i8x16_u -> {binop, v128};
        i16x8_extmul_high_i8x16_u -> {binop, v128};
        i32x4_shl -> {binop, v128};
        i32x4_shr_s -> {binop, v128};
        i32x4_shr_u -> {binop, v128};
        i32x4_add -> {binop, v128};
        i32x4_sub -> {binop, v128};
        i32x4_mul -> {binop, v128};
        i32x4_min_s -> {binop, v128};
        i32x4_min_u -> {binop, v128};
        i32x4_max_s -> {binop, v128};
        i32x4_max_u -> {binop, v128};
        i32x4_dot_i16x8_s -> {binop, v128};
        i32x4_extmul_low_i16x8_s -> {binop, v128};
        i32x4_extmul_high_i16x8_s -> {binop, v128};
        i32x4_extmul_low_i16x8_u -> {binop, v128};
        i32x4_extmul_high_i16x8_u -> {binop, v128};
        i64x2_shl -> {binop, v128};
        i64x2_shr_s -> {binop, v128};
        i64x2_shr_u -> {binop, v128};
        i64x2_add -> {binop, v128};
        i64x2_sub -> {binop, v128};
        i64x2_mul -> {binop, v128};
        i64x2_extmul_low_i32x4_s -> {binop, v128};
        i64x2_extmul_high_i32x4_s -> {binop, v128};
        i64x2_extmul_low_i32x4_u -> {binop, v128};
        i64x2_extmul_high_i32x4_u -> {binop, v128};
        f32x4_add -> {binop, v128};
        f32x4_sub -> {binop, v128};
        f32x4_mul -> {binop, v128};
        f32x4_div -> {binop, v128};
        f32x4_min -> {binop, v128};
        f32x4_max -> {binop, v128};
        f32x4_pmin -> {binop, v128};
        f32x4_pmax -> {binop, v128};
        f64x2_add -> {binop, v128};
        f64x2_sub -> {binop, v128};
        f64x2_mul -> {binop, v128};
        f64x2_div -> {binop, v128};
        f64x2_min -> {binop, v128};
        f64x2_max -> {binop, v128};
        f64x2_pmin -> {binop, v128};
        f64x2_pmax -> {binop, v128};
        _ -> none
    end.

%%% ------------------------------------------------------ codegen helpers ---

emit_load(Helper, ResT, MemIdx, Off, CG0) ->
    {Addr, CG1} = pop_val(CG0),
    {Dst, CG2} = push_val(ResT, CG1),
    emit_line(CG2, io_lib:format("    ~s = ~s(&inst->rt, &inst->mems[~b], ~s, ~bULL);",
                                 [Dst, Helper, MemIdx, Addr, Off])).

emit_store(Helper, MemIdx, Off, Cast, CG0) ->
    {Val, CG1} = pop_val(CG0),
    {Addr, CG2} = pop_val(CG1),
    emit_line(CG2, io_lib:format("    ~s(&inst->rt, &inst->mems[~b], ~s, ~bULL, ~s~s);",
                                 [Helper, MemIdx, Addr, Off, Cast, Val])).

emit_unop(ResT, ExprFun, CG0) ->
    {A, CG1} = pop_val(CG0),
    {Dst, CG2} = push_val(ResT, CG1),
    emit_line(CG2, io_lib:format("    ~s = ~s;", [Dst, ExprFun(A)])).

emit_binop(ResT, ExprFun, CG0) ->
    {B, CG1} = pop_val(CG0),
    {A, CG2} = pop_val(CG1),
    {Dst, CG3} = push_val(ResT, CG2),
    emit_line(CG3, io_lib:format("    ~s = ~s;", [Dst, ExprFun(A, B)])).

emit_branch(Depth, #cg{frames = Frames} = CG0) ->
    Frame = lists:nth(Depth + 1, Frames),
    case Frame#frame.kind of
        func ->
            emit_func_return(CG0);
        Kind ->
            BrTypes = Frame#frame.br_types,
            K = length(BrTypes),
            TargetBase = Frame#frame.base,
            Top = length(CG0#cg.stack),
            SrcStart = Top - K,
            {Copies, CG1} = copy_branch_vals(SrcStart, TargetBase, BrTypes, CG0),
            Tick = case Kind of
                       loop -> "    w2n_tick(&inst->rt);\n";
                       _ -> ""
                   end,
            LId = Frame#frame.label_id,
            Goto = io_lib:format("    goto L_~b;", [LId]),
            CG2 = emit_line(CG1, [Copies, Tick, Goto]),
            CG2#cg{used_labels = (CG2#cg.used_labels)#{LId => true}}
    end.

copy_branch_vals(SrcStart, TargetBase, BrTypes, CG0) ->
    lists:foldl(
        fun({I, T}, {Lines, C}) ->
                Tag = type_tag(T),
                SrcSlot = SrcStart + I,
                DstSlot = TargetBase + I,
                case SrcSlot =:= DstSlot of
                    true ->
                        {Lines, mark_var(DstSlot, Tag, C)};
                    false ->
                        Line = io_lib:format("    ~s = ~s;\n",
                                             [slot_name(DstSlot, Tag),
                                              slot_name(SrcSlot, Tag)]),
                        {[Lines, Line], mark_var(DstSlot, Tag, C)}
                end
        end, {[], CG0}, lists:enumerate(0, BrTypes)).

emit_func_return(#cg{func_res = [], is_leaf = IsLeaf} = CG0) ->
    emit_line(CG0, [leave_stmt(IsLeaf), "    return;"]);
emit_func_return(#cg{func_res = [T], is_leaf = IsLeaf, stack = [{Slot, _} | _]} = CG0) ->
    Var = slot_name(Slot, type_tag(T)),
    emit_line(CG0, [leave_stmt(IsLeaf), io_lib:format("    return ~s;", [Var])]);
emit_func_return(#cg{func_res = Results, is_leaf = IsLeaf, func_idx = FIdx, mi = MI,
                     stack = Stack} = CG0) ->
    TIdx = element(FIdx + 1, MI#mi.func_types),
    SigId = element(TIdx + 1, MI#mi.canon_ids),
    R = length(Results),
    TopSlice = lists:reverse(lists:sublist(Stack, R)),
    Vals = [slot_name(Slot, type_tag(T)) || {{Slot, _}, T} <- lists:zip(TopSlice, Results)],
    emit_line(CG0, [leave_stmt(IsLeaf),
                    io_lib:format("    return (w2n_mv_~b_t){ ~s };",
                                  [SigId, lists:join(", ", Vals)])]).

leave_stmt(true) -> "";
leave_stmt(false) -> "    w2n_leave(&inst->rt, _saved_d);\n".

emit_call_result(CallExpr, SigId, Results, #cg{mi = #mi{has_cross_tail = HasTail}} = CG0) ->
    case {Results, HasTail} of
        {[], false} ->
            emit_line(CG0, io_lib:format("    ~s;", [CallExpr]));
        {[], true} ->
            emit_line(CG0, io_lib:format(
                "    ~s;\n"
                "    if (W2N_UNLIKELY(inst->rt.has_tail)) w2n_run_tail_trampoline(inst);",
                [CallExpr]));
        {[T], false} ->
            {Dst, CG1} = push_val(T, CG0),
            emit_line(CG1, io_lib:format("    ~s = ~s;", [Dst, CallExpr]));
        {[T], true} ->
            {Dst, CG1} = push_val(T, CG0),
            emit_line(CG1, io_lib:format(
                "    ~s = ~s;\n"
                "    if (W2N_UNLIKELY(inst->rt.has_tail)) {\n"
                "        w2n_run_tail_trampoline(inst);\n"
                "        ~s\n"
                "    }",
                [Dst, CallExpr, unpack_tail_val(Dst, T, 0)]));
        {_, false} ->
            {Dsts, CG1} = push_list(Results, CG0),
            Assigns = [io_lib:format(" ~s = _mv.r~b;", [D, I])
                       || {I, D} <- lists:enumerate(0, Dsts)],
            emit_line(CG1, io_lib:format("    { w2n_mv_~b_t _mv = ~s;~s }",
                                         [SigId, CallExpr, Assigns]));
        {_, true} ->
            {Dsts, CG1} = push_list(Results, CG0),
            Assigns = [io_lib:format(" ~s = _mv.r~b;", [D, I])
                       || {I, D} <- lists:enumerate(0, Dsts)],
            Unpacks = unpack_tail_vals(Dsts, Results, 0),
            emit_line(CG1, io_lib:format(
                "    { w2n_mv_~b_t _mv = ~s;~s }\n"
                "    if (W2N_UNLIKELY(inst->rt.has_tail)) {\n"
                "        w2n_run_tail_trampoline(inst);\n"
                "        ~s\n"
                "    }",
                [SigId, CallExpr, Assigns, Unpacks]))
    end.

emit_cross_tail_return(TargetExpr, Params, ArgVars,
                       #cg{func_res = FuncRes, is_leaf = IsLeaf, func_idx = FIdx, mi = MI} = CG0) ->
    PackArgs = pack_tail_vals(ArgVars, Params, 0),
    TIdx = element(FIdx + 1, MI#mi.func_types),
    SigId = element(TIdx + 1, MI#mi.canon_ids),
    DummyRet = case FuncRes of
                   [] -> "return;";
                   [T] -> io_lib:format("return ~s;", [c_zero(T)]);
                   _ -> io_lib:format("return (w2n_mv_~b_t){0};", [SigId])
               end,
    CG1 = emit_line(CG0, [
        PackArgs,
        io_lib:format("    inst->rt.tail_fn = ~s;\n", [TargetExpr]),
        "    inst->rt.has_tail = 1;\n",
        leave_stmt(IsLeaf),
        "    ", DummyRet
    ]),
    CG1#cg{unreachable = true}.

pack_tail_vals([], [], _) -> [];
pack_tail_vals([V | Vs], [v128 | Ts], Off) ->
    [io_lib:format("    memcpy(&inst->rt.tail_buf[~b], ~s.u8, 16);\n", [Off, V])
     | pack_tail_vals(Vs, Ts, Off + 2)];
pack_tail_vals([V | Vs], [T | Ts], Off) ->
    [io_lib:format("    inst->rt.tail_buf[~b] = ~s;\n", [Off, to_u64_expr(V, T)])
     | pack_tail_vals(Vs, Ts, Off + 1)].

unpack_tail_vals([], [], _) -> [];
unpack_tail_vals([D | Ds], [v128 | Ts], Off) ->
    [io_lib:format("memcpy(~s.u8, &inst->rt.tail_buf[~b], 16); ", [D, Off])
     | unpack_tail_vals(Ds, Ts, Off + 2)];
unpack_tail_vals([D | Ds], [T | Ts], Off) ->
    [unpack_tail_val(D, T, Off), " " | unpack_tail_vals(Ds, Ts, Off + 1)].

unpack_tail_val(Dst, v128, Off) ->
    io_lib:format("memcpy(~s.u8, &inst->rt.tail_buf[~b], 16);", [Dst, Off]);
unpack_tail_val(Dst, T, Off) ->
    io_lib:format("~s = ~s;", [Dst, from_u64_expr(io_lib:format("inst->rt.tail_buf[~b]", [Off]), T)]).

to_u64_expr(V, i32) -> io_lib:format("(uint64_t)~s", [V]);
to_u64_expr(V, i64) -> V;
to_u64_expr(V, f32) -> io_lib:format("(uint64_t)w2n_f32_to_bits(~s)", [V]);
to_u64_expr(V, f64) -> io_lib:format("w2n_f64_to_bits(~s)", [V]);
to_u64_expr(V, funcref) -> io_lib:format("(uint64_t)~s", [V]);
to_u64_expr(V, externref) -> io_lib:format("(uint64_t)~s", [V]).

from_u64_expr(E, i32) -> io_lib:format("(uint32_t)(~s)", [E]);
from_u64_expr(E, i64) -> E;
from_u64_expr(E, f32) -> io_lib:format("w2n_f32_from_bits((uint32_t)(~s))", [E]);
from_u64_expr(E, f64) -> io_lib:format("w2n_f64_from_bits(~s)", [E]);
from_u64_expr(E, funcref) -> io_lib:format("(w2n_ref_t)(~s)", [E]);
from_u64_expr(E, externref) -> io_lib:format("(w2n_ref_t)(~s)", [E]).

emit_tail_trampoline(#mi{has_cross_tail = false}) -> "";
emit_tail_trampoline(#mi{func_types = FTs, types = Types, canon_ids = CIds,
                         linkage = Link}) ->
    Total = tuple_size(FTs),
    Cases = lists:map(
        fun(Idx) ->
                TIdx = element(Idx + 1, FTs),
                SigId = element(TIdx + 1, CIds),
                #functype{params = P0, results = R0} = element(TIdx + 1, Types),
                P = norm_types(P0),
                R = norm_types(R0),
                {ArgDecls, ArgNames} = trampoline_unpack_args(P, 0, 0),
                ArgStr = [io_lib:format(", ~s", [A]) || A <- ArgNames],
                Call = io_lib:format("w2n_fn_~b(inst~s)", [Idx, ArgStr]),
                CallAndPack = case R of
                    [] ->
                        [io_lib:format("            ~s;\n", [Call])];
                    [RT] ->
                        [io_lib:format("            ~s _r0 = ~s;\n", [c_type(RT), Call]),
                         "            if (!inst->rt.has_tail) {\n",
                         pack_tail_vals(["_r0"], [RT], 0),
                         "            }\n"];
                    _ ->
                        Fields = [io_lib:format("_mv.r~b", [I])
                                  || I <- lists:seq(0, length(R) - 1)],
                        [io_lib:format("            w2n_mv_~b_t _mv = ~s;\n", [SigId, Call]),
                         "            if (!inst->rt.has_tail) {\n",
                         pack_tail_vals(Fields, R, 0),
                         "            }\n"]
                end,
                [io_lib:format("        case ~bu: {\n", [Idx]),
                 ArgDecls,
                 CallAndPack,
                 "            break;\n        }\n"]
        end, lists:seq(0, Total - 1)),
    Unused = case Link of "static " -> "W2N_UNUSED "; _ -> "" end,
    [
        io_lib:format("~s~svoid w2n_run_tail_trampoline(w2n_inst_t *inst) {\n", [Link, Unused]),
        "    while (inst->rt.has_tail) {\n",
        "        uint32_t _fn = inst->rt.tail_fn;\n",
        "        inst->rt.has_tail = 0;\n",
        "        switch (_fn) {\n",
        Cases,
        "        default: w2n_trap(&inst->rt, W2N_TRAP_UNREACHABLE);\n",
        "        }\n",
        "    }\n",
        "}\n\n"
    ].

trampoline_unpack_args([], _, _) -> {[], []};
trampoline_unpack_args([v128 | Ts], ArgI, Off) ->
    Name = io_lib:format("_a~b", [ArgI]),
    Decl = io_lib:format("            w2n_v128_t ~s; memcpy(~s.u8, &inst->rt.tail_buf[~b], 16);\n",
                         [Name, Name, Off]),
    {Decls, Names} = trampoline_unpack_args(Ts, ArgI + 1, Off + 2),
    {[Decl | Decls], [Name | Names]};
trampoline_unpack_args([T | Ts], ArgI, Off) ->
    Name = io_lib:format("_a~b", [ArgI]),
    Expr = from_u64_expr(io_lib:format("inst->rt.tail_buf[~b]", [Off]), T),
    Decl = io_lib:format("            ~s ~s = ~s;\n", [c_type(T), Name, Expr]),
    {Decls, Names} = trampoline_unpack_args(Ts, ArgI + 1, Off + 1),
    {[Decl | Decls], [Name | Names]}.

group_br_table(Labels) ->
    Map = lists:foldl(
        fun({Idx, Target}, Acc) ->
                maps:update_with(Target, fun(L) -> [Idx | L] end, [Idx], Acc)
        end, #{}, lists:enumerate(0, Labels)),
    [{T, lists:reverse(Is)} || {T, Is} <- lists:sort(maps:to_list(Map))].

resolve_blocktype(empty, _MI) -> {[], []};
resolve_blocktype({valtype, T}, _MI) -> {[], [norm_type(T)]};
resolve_blocktype({typeidx, Idx}, #mi{types = Types}) ->
    #functype{params = P, results = R} = element(Idx + 1, Types),
    {norm_types(P), norm_types(R)}.

%%% ------------------------------------------------------ stack management ---

push_val(T, #cg{stack = Stack} = CG0) ->
    Slot = length(Stack),
    Tag = type_tag(T),
    CG1 = mark_var(Slot, Tag, CG0),
    {slot_name(Slot, Tag), CG1#cg{stack = [{Slot, T} | Stack]}}.

push_list([], CG) -> {[], CG};
push_list([T | Ts], CG0) ->
    {V, CG1} = push_val(T, CG0),
    {Vs, CG2} = push_list(Ts, CG1),
    {[V | Vs], CG2}.

push_types([], _Slot, Stack, CG) -> {Stack, CG};
push_types([T | Ts], Slot, Stack, CG0) ->
    Tag = type_tag(T),
    CG1 = mark_var(Slot, Tag, CG0),
    push_types(Ts, Slot + 1, [{Slot, T} | Stack], CG1).

pop_val(#cg{stack = [{Slot, T} | Rest]} = CG) ->
    {slot_name(Slot, type_tag(T)), CG#cg{stack = Rest}}.

pop_typed(#cg{stack = [{Slot, T} | Rest]} = CG) ->
    {slot_name(Slot, type_tag(T)), T, CG#cg{stack = Rest}}.

peek_typed(#cg{stack = [{Slot, T} | _]} = CG) ->
    {slot_name(Slot, type_tag(T)), T, CG}.

pop_n(N, CG0) ->
    pop_n(N, CG0, []).

pop_n(0, CG, Acc) -> {Acc, CG};
pop_n(N, CG0, Acc) ->
    {V, CG1} = pop_val(CG0),
    pop_n(N - 1, CG1, [V | Acc]).

mark_var(Slot, Tag, #cg{used_vars = UV} = CG) ->
    CG#cg{used_vars = UV#{{Slot, Tag} => true}}.

emit_line(#cg{out = Out} = CG, Line) ->
    CG#cg{out = [[Line, "\n"] | Out]}.

%%% ------------------------------------------------ instantiation & NIF API ---

emit_inst_lifecycle(#mi{mems = Mems, n_imp_mems = NImpMems, tables = Tables,
                        datas = Datas, elems = Elems, start = Start,
                        sha256 = Sha256, uses_wasi = UsesWasi,
                        uses_fibers = UsesFibers, host_init = HostInit} = MI, Mod) ->
    NMems = length(Mems),
    NTables = length(Tables),
    HashBytes = [io_lib:format("0x~2.16.0Bu", [B]) || <<B:8>> <= Sha256],

    MemInits = lists:map(
        fun({I, #memtype{limits = #limits{min = Min, max = Max}}}) ->
                MaxV = case Max of undefined -> 65536; V -> V end,
                case I < NImpMems of
                    true ->
                        io_lib:format(
                            "    { uint32_t _mp~b = 0u;\n"
                            "      if (w2n_resolve_mem_pages(env, opts, ~bu, ~bu, ~bu, max_pages, &_mp~b) != 0) return -1;\n"
                            "      if (w2n_mem_init(&inst->mems[~b], _mp~b, ~bu, max_pages) != 0) return -1; }\n",
                            [I, I, Min, MaxV, I, I, I, MaxV]);
                    false ->
                        io_lib:format(
                            "    if (w2n_mem_init(&inst->mems[~b], ~bu, ~bu, max_pages) != 0) return -1;\n",
                            [I, Min, MaxV])
                end
        end, lists:enumerate(0, Mems)),

    TableInits = lists:map(
        fun({I, #tabletype{limits = #limits{min = Min, max = Max}, init = Init}}) ->
                MaxV = case Max of undefined -> 16#FFFFFFFF; V -> V end,
                DefExpr = case Init of
                              undefined -> "W2N_NULL_REF";
                              Expr -> emit_const_expr(Expr, funcref)
                          end,
                io_lib:format(
                    "    if (w2n_table_init(&inst->tables[~b], ~bu, ~bu, ~s) != 0) return -1;\n",
                    [I, Min, MaxV, DefExpr])
        end, lists:enumerate(0, Tables)),

    GlobalInits = lists:map(
        fun({I, #global{type = #globaltype{valtype = VT}, init = Expr}}) ->
                io_lib:format("    inst->g.g~b = ~s;\n",
                              [I, emit_const_expr(Expr, norm_type(VT))])
        end, lists:enumerate(0, Mod#module.globals)),

    ActiveElems = lists:map(
        fun({I, #elem{mode = {active, TIdx, OffExpr}, init = Exprs}}) ->
                OffC = emit_const_expr(OffExpr, i32),
                SegPtr = case Exprs of [] -> "NULL"; _ -> io_lib:format("w2n_elem_~b", [I]) end,
                io_lib:format(
                    "    w2n_table_init_seg(&inst->rt, &inst->tables[~b], ~s, ~bu, 0, ~s, 0, ~bu);\n"
                    "    inst->dropped_elems[~b] = 1;\n",
                    [TIdx, SegPtr, length(Exprs), OffC, length(Exprs), I]);
           ({I, #elem{mode = declarative}}) ->
                io_lib:format("    inst->dropped_elems[~b] = 1;\n", [I]);
           (_) -> ""
        end, lists:enumerate(0, Elems)),

    ActiveDatas = lists:map(
        fun({I, #data{mode = {active, MIdx, OffExpr}, init = Bin}}) ->
                OffC = emit_const_expr(OffExpr, i32),
                SegPtr = case byte_size(Bin) of 0 -> "NULL"; _ -> io_lib:format("w2n_data_~b", [I]) end,
                io_lib:format(
                    "    w2n_mem_init_seg(&inst->rt, &inst->mems[~b], ~s, ~bu, 0, ~s, 0, ~bu);\n"
                    "    inst->dropped_datas[~b] = 1;\n",
                    [MIdx, SegPtr, byte_size(Bin), OffC, byte_size(Bin), I]);
           (_) -> ""
        end, lists:enumerate(0, Datas)),

    StartCall = case Start of
                    undefined -> "";
                    SF ->
                        [io_lib:format("    w2n_fn_~b(inst);\n", [SF]),
                         case MI#mi.has_cross_tail of
                             true ->
                                 "    if (W2N_UNLIKELY(inst->rt.has_tail)) w2n_run_tail_trampoline(inst);\n";
                             false -> ""
                         end]
                end,

    FiberInit = case UsesFibers of
                    true ->
                        "    if (w2n_fiber_table_init(&inst->rt, env, opts) != 0) return -1;\n";
                    false -> ""
                end,
    WasiInit = case UsesWasi of
                   true ->
                       "    if (w2n_wasi_init(&inst->rt, env, opts) != 0) return -2;\n";
                   false -> ""
               end,
    HostInitCode = case HostInit of
                       undefined -> "";
                       HFn ->
                           io_lib:format("    if (~s(&inst->rt, env, opts) != 0) return -3;\n",
                                         [HFn])
                   end,

    [
        "static const uint8_t W2N_MOD_HASH[32] = { ", lists:join(", ", HashBytes), " };\n",
        "static ErlNifResourceType *W2N_INST_RES = NULL;\n\n",
        "static void w2n_inst_cleanup(w2n_inst_t *inst) {\n",
        "    if (inst->rt.fibers && inst->rt.fibers_dtor) {\n",
        "        inst->rt.fibers_dtor(inst->rt.fibers);\n",
        "        inst->rt.fibers = NULL;\n",
        "    }\n",
        "    if (inst->rt.wasi && inst->rt.wasi_dtor) {\n",
        "        inst->rt.wasi_dtor(inst->rt.wasi);\n",
        "        inst->rt.wasi = NULL;\n",
        "    }\n",
        "    if (inst->rt.host && inst->rt.host_dtor) {\n",
        "        inst->rt.host_dtor(inst->rt.host);\n",
        "        inst->rt.host = NULL;\n",
        "    }\n",
        case NMems of
            0 -> "";
            _ -> io_lib:format("    for (uint32_t i = 0; i < ~bu; i++) w2n_mem_free(&inst->mems[i]);\n", [NMems])
        end,
        case NTables of
            0 -> "";
            _ -> io_lib:format("    for (uint32_t i = 0; i < ~bu; i++) w2n_table_free(&inst->tables[i]);\n", [NTables])
        end,
        "}\n\n",
        "static void w2n_inst_dtor(ErlNifEnv *env, void *obj) {\n",
        "    w2n_inst_t *inst = (w2n_inst_t *)obj;\n",
        "    (void)env;\n",
        "    (void)__atomic_load_n(&inst->rt.state, __ATOMIC_ACQUIRE);\n",
        "    w2n_inst_cleanup(inst);\n",
        "    if (inst->rt.mon_lock) {\n",
        "        enif_mutex_destroy(inst->rt.mon_lock);\n",
        "        inst->rt.mon_lock = NULL;\n",
        "    }\n",
        "}\n\n",
        "static int w2n_inst_alloc_state(ErlNifEnv *env, w2n_inst_t *inst, ERL_NIF_TERM opts, uint32_t max_pages) {\n",
        "    (void)env; (void)opts; (void)max_pages;\n",
        "    memset(inst, 0, sizeof(*inst));\n",
        "    if (w2n_rt_init(&inst->rt) != 0) return -1;\n",
        io_lib:format("    inst->rt.mems = inst->mems;\n    inst->rt.n_mems = ~bu;\n", [NMems]),
        io_lib:format("    inst->rt.tables = inst->tables;\n    inst->rt.n_tables = ~bu;\n", [NTables]),
        "    memset(inst->dropped_datas, 0, sizeof(inst->dropped_datas));\n",
        "    memset(inst->dropped_elems, 0, sizeof(inst->dropped_elems));\n",
        "    memset(&inst->g, 0, sizeof(inst->g));\n",
        GlobalInits,
        MemInits,
        TableInits,
        FiberInit,
        WasiInit,
        HostInitCode,
        "    return 0;\n",
        "}\n\n",
        "static void w2n_inst_run_inits(w2n_inst_t *inst) {\n",
        "    (void)inst;\n",
        ActiveElems,
        ActiveDatas,
        StartCall,
        "}\n\n"
    ].

emit_const_expr(Expr, _ExpectedT) ->
    eval_const_expr(Expr, []).

eval_const_expr([], [Top]) -> Top;
eval_const_expr([{i32_const, V} | R], S) ->
    eval_const_expr(R, [io_lib:format("0x~8.16.0Bu", [V band 16#FFFFFFFF]) | S]);
eval_const_expr([{i64_const, V} | R], S) ->
    eval_const_expr(R, [io_lib:format("0x~16.16.0BULL", [V band 16#FFFFFFFFFFFFFFFF]) | S]);
eval_const_expr([{f32_const, V} | R], S) ->
    eval_const_expr(R, [io_lib:format("w2n_f32_from_bits(0x~8.16.0Bu)", [wasm_num:f32_to_bits(V)]) | S]);
eval_const_expr([{f64_const, V} | R], S) ->
    eval_const_expr(R, [io_lib:format("w2n_f64_from_bits(0x~16.16.0BULL)", [wasm_num:f64_to_bits(V)]) | S]);
eval_const_expr([{v128_const, <<Lo:64/little, Hi:64/little>>} | R], S) ->
    eval_const_expr(R, [io_lib:format("((w2n_v128_t){.u64 = {0x~16.16.0BULL, 0x~16.16.0BULL}})", [Lo, Hi]) | S]);
eval_const_expr([{ref_null, _} | R], S) ->
    eval_const_expr(R, ["W2N_NULL_REF" | S]);
eval_const_expr([{ref_func, F} | R], S) ->
    eval_const_expr(R, [io_lib:format("(w2n_ref_t)~b", [F]) | S]);
eval_const_expr([{global_get, G} | R], S) ->
    eval_const_expr(R, [io_lib:format("inst->g.g~b", [G]) | S]);
eval_const_expr([i32_add | R], [B, A | S]) ->
    eval_const_expr(R, [io_lib:format("((uint32_t)(~s) + (uint32_t)(~s))", [A, B]) | S]);
eval_const_expr([i32_sub | R], [B, A | S]) ->
    eval_const_expr(R, [io_lib:format("((uint32_t)(~s) - (uint32_t)(~s))", [A, B]) | S]);
eval_const_expr([i32_mul | R], [B, A | S]) ->
    eval_const_expr(R, [io_lib:format("((uint32_t)(~s) * (uint32_t)(~s))", [A, B]) | S]);
eval_const_expr([i64_add | R], [B, A | S]) ->
    eval_const_expr(R, [io_lib:format("((uint64_t)(~s) + (uint64_t)(~s))", [A, B]) | S]);
eval_const_expr([i64_sub | R], [B, A | S]) ->
    eval_const_expr(R, [io_lib:format("((uint64_t)(~s) - (uint64_t)(~s))", [A, B]) | S]);
eval_const_expr([i64_mul | R], [B, A | S]) ->
    eval_const_expr(R, [io_lib:format("((uint64_t)(~s) * (uint64_t)(~s))", [A, B]) | S]);
eval_const_expr(Other, _) ->
    throw({wasm2nif_unsupported, {const_expr, Other}}).

%%% ------------------------------------------------------- NIF entrypoints ---

emit_nif_layer(#mi{mod_name = ModName, datas = Datas, elems = Elems,
                   global_types = GTs} = MI,
               #{funcs := FuncExports, globals := GlobalExports}) ->
    NDatas = length(Datas),
    NElems = length(Elems),
    GlobalsBytes = case tuple_size(GTs) of
                       0 -> "0u";
                       _ -> "(uint32_t)sizeof(inst->g)"
                   end,
    HasErlImps = map_size(MI#mi.erlang_imp_set) > 0,
    DirectNifs = [emit_direct_export_nif(MI, E)
                  || #{direct_nif := true} = E <- FuncExports],
    DirectEntries = [io_lib:format(
                         "    {\"nif_e~b\", ~b, nif_e~b, ERL_NIF_DIRTY_JOB_CPU_BOUND},\n",
                         [EIdx, length(P) + 3, EIdx])
                     || #{export_idx := EIdx, params := P, direct_nif := true} <- FuncExports],
    CallIdxCases = case HasErlImps of
                       true -> [];
                       false -> [emit_call_idx_case(MI, E) || E <- FuncExports]
                   end,
    GlobalCases = [emit_global_get_case(G) || G <- GlobalExports],

    [
        emit_common_nif_helpers(),
        DirectNifs,
        case HasErlImps of
            true -> "";
            false ->
                [
                    "static ERL_NIF_TERM nif_call_idx(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n",
                    "    w2n_inst_t *inst;\n",
                    "    unsigned int eidx;\n",
                    "    uint64_t fuel = 0;\n",
                    "    int fuel_inf = 1;\n",
                    "    int64_t timeout_us = 0;\n",
                    "    (void)argc;\n",
                    "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst)) return enif_make_badarg(env);\n",
                    "    if (!enif_get_uint(env, argv[1], &eidx)) return enif_make_badarg(env);\n",
                    "    if (!w2n_parse_budget(env, argv[3], argv[4], &fuel, &fuel_inf, &timeout_us)) return enif_make_badarg(env);\n",
                    "    int st = w2n_acquire(&inst->rt);\n",
                    "    if (st != W2N_IDLE) return w2n_state_error(env, st);\n",
                    "    volatile uint8_t sp_anchor = 0;\n",
                    "    ErlNifMonitor mon;\n",
                    "    int mon_ok = 0;\n",
                    "    w2n_begin_call(env, &inst->rt, fuel, fuel_inf, timeout_us, &mon, &mon_ok, (uintptr_t)&sp_anchor);\n",
                    "    ERL_NIF_TERM res = 0;\n",
                    "    int trapped = setjmp(inst->rt.jmp);\n",
                    "    if (trapped == 0) {\n",
                    "        switch (eidx) {\n",
                    CallIdxCases,
                    "        default: res = w2n_make_error_map(env, \"link\", \"unknown_export\", \"unknown export\"); break;\n",
                    "        }\n",
                    "    } else if (trapped == (int)W2N_TRAP_WASI_EXIT) {\n",
                    "        if (inst->rt.exit_code == 0) {\n",
                    "            res = enif_make_tuple2(env, enif_make_atom(env, \"ok\"), enif_make_list(env, 0));\n",
                    "        } else {\n",
                    "            res = enif_make_tuple2(env, enif_make_atom(env, \"error\"),\n",
                    "                enif_make_tuple2(env, enif_make_atom(env, \"exit\"), enif_make_int(env, inst->rt.exit_code)));\n",
                    "        }\n",
                    "    } else {\n",
                    "        res = w2n_make_trap_error(env, &inst->rt);\n",
                    "    }\n",
                    "    w2n_end_call(env, &inst->rt, &mon, mon_ok);\n",
                    "    w2n_release(&inst->rt);\n",
                    "    return res;\n",
                    "}\n\n"
                ]
        end,

        "static ERL_NIF_TERM nif_new(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n",
        "    (void)argc;\n",
        "    ERL_NIF_TERM opts = argv[0];\n",
        "    if (!enif_is_map(env, opts)) return enif_make_badarg(env);\n",
        "    uint32_t max_pages = W2N_MAX_PAGES_32;\n",
        "    uint32_t max_depth = W2N_DEFAULT_DEPTH;\n",
        "    uint32_t stack_bytes = W2N_DEFAULT_STACK;\n",
        "    int cancel_disabled = 0;\n",
        "    uint64_t fuel = 0; int fuel_inf = 1; int64_t timeout_us = 0;\n",
        "    w2n_parse_inst_opts(env, opts, &max_pages, &max_depth, &stack_bytes, &cancel_disabled, &fuel, &fuel_inf, &timeout_us);\n",
        "    w2n_inst_t *inst = (w2n_inst_t *)enif_alloc_resource(W2N_INST_RES, sizeof(w2n_inst_t));\n",
        "    if (!inst) return w2n_make_error_map(env, \"exhaustion\", \"enomem\", \"out of memory\");\n",
        "    int init_rc = w2n_inst_alloc_state(env, inst, opts, max_pages);\n",
        "    if (init_rc != 0) {\n",
        "        ERL_NIF_TERM err = w2n_alloc_state_error(env, &inst->rt, init_rc);\n",
        "        enif_release_resource(inst);\n",
        "        return err;\n",
        "    }\n",
        "    inst->rt.max_depth = max_depth;\n",
        "    inst->rt.stack_budget = stack_bytes;\n",
        "    inst->rt.cancel_disabled = cancel_disabled;\n",
        "    volatile uint8_t sp_anchor = 0;\n",
        "    ErlNifMonitor mon; int mon_ok = 0;\n",
        "    w2n_begin_call(env, &inst->rt, fuel, fuel_inf, timeout_us, &mon, &mon_ok, (uintptr_t)&sp_anchor);\n",
        "    int trapped = setjmp(inst->rt.jmp);\n",
        "    if (trapped == 0) {\n",
        "        w2n_inst_run_inits(inst);\n",
        "    }\n",
        "    w2n_end_call(env, &inst->rt, &mon, mon_ok);\n",
        "    if (trapped != 0) {\n",
        "        ERL_NIF_TERM err = w2n_make_trap_error(env, &inst->rt);\n",
        "        enif_release_resource(inst);\n",
        "        return err;\n",
        "    }\n",
        "    ERL_NIF_TERM term = enif_make_resource(env, inst);\n",
        "    enif_release_resource(inst);\n",
        "    return enif_make_tuple2(env, enif_make_atom(env, \"ok\"), term);\n",
        "}\n\n",

        "static ERL_NIF_TERM nif_destroy(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n",
        "    w2n_inst_t *inst;\n",
        "    (void)argc;\n",
        "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst)) return enif_make_badarg(env);\n",
        "    int expected = W2N_IDLE;\n",
        "    if (!__atomic_compare_exchange_n(&inst->rt.state, &expected, W2N_DESTROYED, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {\n",
        "        if (expected == W2N_DESTROYED) return enif_make_atom(env, \"ok\");\n",
        "        return w2n_make_error_map(env, \"trap\", \"busy\", \"instance is busy\");\n",
        "    }\n",
        "    w2n_inst_cleanup(inst);\n",
        "    return enif_make_atom(env, \"ok\");\n",
        "}\n\n",

        "static ERL_NIF_TERM nif_read_memory(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n",
        "    w2n_inst_t *inst;\n",
        "    unsigned int midx; ErlNifUInt64 off, len;\n",
        "    (void)argc;\n",
        "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst) ||\n",
        "        !enif_get_uint(env, argv[1], &midx) ||\n",
        "        !enif_get_uint64(env, argv[2], &off) ||\n",
        "        !enif_get_uint64(env, argv[3], &len)) return enif_make_badarg(env);\n",
        "    int st = w2n_acquire(&inst->rt);\n",
        "    if (st != W2N_IDLE) return w2n_state_error(env, st);\n",
        "    ERL_NIF_TERM res;\n",
        "    if (midx >= inst->rt.n_mems) {\n",
        "        res = w2n_make_error_map(env, \"trap\", \"unknown_memory\", \"unknown memory\");\n",
        "    } else {\n",
        "        const w2n_mem_t *m = &inst->mems[midx];\n",
        "        if (off > m->byte_len || len > m->byte_len - off) {\n",
        "            res = w2n_make_error_map(env, \"trap\", \"out_of_bounds_memory_access\", \"out of bounds memory access\");\n",
        "        } else {\n",
        "            ERL_NIF_TERM bin;\n",
        "            unsigned char *dst = enif_make_new_binary(env, (size_t)len, &bin);\n",
        "            if (len > 0) memcpy(dst, m->data + off, (size_t)len);\n",
        "            res = enif_make_tuple2(env, enif_make_atom(env, \"ok\"), bin);\n",
        "        }\n",
        "    }\n",
        "    w2n_release(&inst->rt);\n",
        "    return res;\n",
        "}\n\n",

        "static ERL_NIF_TERM nif_write_memory(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n",
        "    w2n_inst_t *inst;\n",
        "    unsigned int midx; ErlNifUInt64 off; ErlNifBinary bin;\n",
        "    (void)argc;\n",
        "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst) ||\n",
        "        !enif_get_uint(env, argv[1], &midx) ||\n",
        "        !enif_get_uint64(env, argv[2], &off) ||\n",
        "        !enif_inspect_iolist_as_binary(env, argv[3], &bin)) return enif_make_badarg(env);\n",
        "    int st = w2n_acquire(&inst->rt);\n",
        "    if (st != W2N_IDLE) return w2n_state_error(env, st);\n",
        "    ERL_NIF_TERM res;\n",
        "    if (midx >= inst->rt.n_mems) {\n",
        "        res = w2n_make_error_map(env, \"trap\", \"unknown_memory\", \"unknown memory\");\n",
        "    } else {\n",
        "        w2n_mem_t *m = &inst->mems[midx];\n",
        "        if (off > m->byte_len || (uint64_t)bin.size > m->byte_len - off) {\n",
        "            res = w2n_make_error_map(env, \"trap\", \"out_of_bounds_memory_access\", \"out of bounds memory access\");\n",
        "        } else {\n",
        "            if (bin.size > 0) memcpy(m->data + off, bin.data, bin.size);\n",
        "            res = enif_make_atom(env, \"ok\");\n",
        "        }\n",
        "    }\n",
        "    w2n_release(&inst->rt);\n",
        "    return res;\n",
        "}\n\n",

        "static ERL_NIF_TERM nif_memory_size(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n",
        "    w2n_inst_t *inst; unsigned int midx;\n",
        "    (void)argc;\n",
        "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst) ||\n",
        "        !enif_get_uint(env, argv[1], &midx)) return enif_make_badarg(env);\n",
        "    int st = w2n_acquire(&inst->rt);\n",
        "    if (st != W2N_IDLE) return w2n_state_error(env, st);\n",
        "    ERL_NIF_TERM res;\n",
        "    if (midx >= inst->rt.n_mems) {\n",
        "        res = w2n_make_error_map(env, \"trap\", \"unknown_memory\", \"unknown memory\");\n",
        "    } else {\n",
        "        res = enif_make_tuple2(env, enif_make_atom(env, \"ok\"), enif_make_uint(env, inst->mems[midx].pages));\n",
        "    }\n",
        "    w2n_release(&inst->rt);\n",
        "    return res;\n",
        "}\n\n",

        "static ERL_NIF_TERM nif_get_global(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n",
        "    w2n_inst_t *inst; unsigned int gidx;\n",
        "    (void)argc;\n",
        "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst) ||\n",
        "        !enif_get_uint(env, argv[1], &gidx)) return enif_make_badarg(env);\n",
        "    int st = w2n_acquire(&inst->rt);\n",
        "    if (st != W2N_IDLE) return w2n_state_error(env, st);\n",
        "    ERL_NIF_TERM res;\n",
        "    switch (gidx) {\n",
        GlobalCases,
        "    default: res = w2n_make_error_map(env, \"link\", \"unknown_global\", \"unknown global\"); break;\n",
        "    }\n",
        "    w2n_release(&inst->rt);\n",
        "    return res;\n",
        "}\n\n",

        "static ERL_NIF_TERM nif_snapshot(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n",
        "    w2n_inst_t *inst;\n",
        "    (void)argc;\n",
        "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst)) return enif_make_badarg(env);\n",
        "    int st = w2n_acquire(&inst->rt);\n",
        "    if (st != W2N_IDLE) return w2n_state_error(env, st);\n",
        io_lib:format(
            "    ERL_NIF_TERM res = w2n_snapshot_encode(env, &inst->rt, W2N_MOD_HASH, &inst->g, ~s, inst->dropped_datas, ~bu, inst->dropped_elems, ~bu);\n",
            [GlobalsBytes, NDatas, NElems]),
        "    w2n_release(&inst->rt);\n",
        "    return res;\n",
        "}\n\n",

        "static ERL_NIF_TERM nif_restore_into(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n",
        "    w2n_inst_t *inst; ErlNifBinary bin;\n",
        "    (void)argc;\n",
        "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst) ||\n",
        "        !enif_inspect_binary(env, argv[1], &bin)) return enif_make_badarg(env);\n",
        "    int st = w2n_acquire(&inst->rt);\n",
        "    if (st != W2N_IDLE) return w2n_state_error(env, st);\n",
        io_lib:format(
            "    int rc = w2n_snapshot_decode(bin.data, bin.size, &inst->rt, W2N_MOD_HASH, &inst->g, ~s, inst->dropped_datas, ~bu, inst->dropped_elems, ~bu);\n",
            [GlobalsBytes, NDatas, NElems]),
        "    w2n_release(&inst->rt);\n",
        "    if (rc == 0) return enif_make_atom(env, \"ok\");\n",
        "    if (rc == -2) return w2n_make_error_map(env, \"invalid\", \"snapshot_module_mismatch\", \"snapshot does not match this module\");\n",
        "    if (rc == -3) return w2n_make_error_map(env, \"exhaustion\", \"memory_limit\", \"snapshot exceeds memory limit\");\n",
        "    return w2n_make_error_map(env, \"malformed\", \"invalid_snapshot\", \"invalid snapshot binary\");\n",
        "}\n\n",

        "static ERL_NIF_TERM nif_restore_new(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n",
        "    ErlNifBinary bin;\n",
        "    (void)argc;\n",
        "    if (!enif_inspect_binary(env, argv[0], &bin) || !enif_is_map(env, argv[1])) return enif_make_badarg(env);\n",
        "    ERL_NIF_TERM opts = argv[1];\n",
        "    uint32_t max_pages = W2N_MAX_PAGES_32; uint32_t max_depth = W2N_DEFAULT_DEPTH;\n",
        "    uint32_t stack_bytes = W2N_DEFAULT_STACK; int cancel_disabled = 0;\n",
        "    uint64_t fuel = 0; int fuel_inf = 1; int64_t timeout_us = 0;\n",
        "    w2n_parse_inst_opts(env, opts, &max_pages, &max_depth, &stack_bytes, &cancel_disabled, &fuel, &fuel_inf, &timeout_us);\n",
        "    w2n_inst_t *inst = (w2n_inst_t *)enif_alloc_resource(W2N_INST_RES, sizeof(w2n_inst_t));\n",
        "    if (!inst) return w2n_make_error_map(env, \"exhaustion\", \"enomem\", \"out of memory\");\n",
        "    int init_rc = w2n_inst_alloc_state(env, inst, opts, max_pages);\n",
        "    if (init_rc != 0) {\n",
        "        ERL_NIF_TERM err = w2n_alloc_state_error(env, &inst->rt, init_rc);\n",
        "        enif_release_resource(inst);\n",
        "        return err;\n",
        "    }\n",
        "    inst->rt.max_depth = max_depth;\n",
        "    inst->rt.stack_budget = stack_bytes;\n",
        "    inst->rt.cancel_disabled = cancel_disabled;\n",
        io_lib:format(
            "    int rc = w2n_snapshot_decode(bin.data, bin.size, &inst->rt, W2N_MOD_HASH, &inst->g, ~s, inst->dropped_datas, ~bu, inst->dropped_elems, ~bu);\n",
            [GlobalsBytes, NDatas, NElems]),
        "    if (rc != 0) {\n",
        "        enif_release_resource(inst);\n",
        "        if (rc == -2) return w2n_make_error_map(env, \"invalid\", \"snapshot_module_mismatch\", \"snapshot does not match this module\");\n",
        "        if (rc == -3) return w2n_make_error_map(env, \"exhaustion\", \"memory_limit\", \"snapshot exceeds memory limit\");\n",
        "        return w2n_make_error_map(env, \"malformed\", \"invalid_snapshot\", \"invalid snapshot binary\");\n",
        "    }\n",
        "    ERL_NIF_TERM term = enif_make_resource(env, inst);\n",
        "    enif_release_resource(inst);\n",
        "    return enif_make_tuple2(env, enif_make_atom(env, \"ok\"), term);\n",
        "}\n\n",

        "static ERL_NIF_TERM nif_read_output(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n",
        "    w2n_inst_t *inst;\n",
        "    (void)argc;\n",
        "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst)) return enif_make_badarg(env);\n",
        "    int st = w2n_acquire(&inst->rt);\n",
        "    if (st != W2N_IDLE) return w2n_state_error(env, st);\n",
        case MI#mi.uses_wasi of
            true ->
                "    ERL_NIF_TERM res = w2n_wasi_read_output(&inst->rt, env);\n";
            false ->
                "    ERL_NIF_TERM b0, b1, keys[2], vals[2], map;\n"
                "    enif_make_new_binary(env, 0, &b0);\n"
                "    enif_make_new_binary(env, 0, &b1);\n"
                "    keys[0] = enif_make_atom(env, \"stdout\"); keys[1] = enif_make_atom(env, \"stderr\");\n"
                "    vals[0] = b0; vals[1] = b1;\n"
                "    enif_make_map_from_arrays(env, keys, vals, 2, &map);\n"
                "    ERL_NIF_TERM res = enif_make_tuple2(env, enif_make_atom(env, \"ok\"), map);\n"
        end,
        "    w2n_release(&inst->rt);\n",
        "    return res;\n",
        "}\n\n",

        "static ERL_NIF_TERM nif_host_call(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n",
        "    w2n_inst_t *inst;\n",
        "    (void)argc;\n",
        "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst)) return enif_make_badarg(env);\n",
        "    int st = w2n_acquire(&inst->rt);\n",
        "    if (st != W2N_IDLE) return w2n_state_error(env, st);\n",
        "    ERL_NIF_TERM res = inst->rt.host_call ? inst->rt.host_call(&inst->rt, env, argv[1])\n"
        "                                          : w2n_make_error_map(env, \"link\", \"no_host_call\", \"host_call not configured\");\n",
        "    w2n_release(&inst->rt);\n",
        "    return res;\n",
        "}\n\n",

        "static ERL_NIF_TERM nif_host_ctl(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n",
        "    (void)argc;\n",
        case MI#mi.host_ctl of
            undefined ->
                "    (void)argv;\n"
                "    return w2n_make_error_map(env, \"link\", \"no_host_ctl\", \"host_ctl not configured\");\n";
            CtlFn ->
                io_lib:format("    return ~s(env, enif_priv_data(env), argv[0]);\n", [CtlFn])
        end,
        "}\n\n",

        case MI#mi.uses_fibers of
            true -> emit_fiber_nif_layer(MI, FuncExports);
            false -> ""
        end,

        "static int w2n_on_load(ErlNifEnv *env, void **priv, ERL_NIF_TERM info) {\n",
        "    ErlNifResourceTypeInit init;\n",
        "    memset(&init, 0, sizeof(init));\n",
        "    init.dtor = w2n_inst_dtor;\n",
        "    init.down = w2n_rt_down;\n",
        "    init.members = 2;\n",
        "    W2N_INST_RES = enif_open_resource_type_x(env, \"w2n_inst\", &init, ERL_NIF_RT_CREATE, NULL);\n",
        "    if (!W2N_INST_RES) return -1;\n",
        case MI#mi.host_on_load of
            undefined ->
                "    (void)priv; (void)info;\n"
                "    return 0;\n";
            LoadFn ->
                io_lib:format("    return ~s(env, priv, info);\n", [LoadFn])
        end,
        "}\n\n",

        case MI#mi.host_unload of
            undefined -> "";
            UnloadFn ->
                io_lib:format(
                    "static void w2n_on_unload(ErlNifEnv *env, void *priv) {\n"
                    "    ~s(env, priv);\n"
                    "}\n\n", [UnloadFn])
        end,

        "static ErlNifFunc w2n_nif_funcs[] = {\n",
        "    {\"nif_new\", 1, nif_new, ERL_NIF_DIRTY_JOB_CPU_BOUND},\n",
        "    {\"nif_destroy\", 1, nif_destroy, 0},\n",
        case HasErlImps of
            true -> "";
            false -> "    {\"nif_call_idx\", 5, nif_call_idx, ERL_NIF_DIRTY_JOB_CPU_BOUND},\n"
        end,
        "    {\"nif_read_memory\", 4, nif_read_memory, 0},\n",
        "    {\"nif_write_memory\", 4, nif_write_memory, 0},\n",
        "    {\"nif_memory_size\", 2, nif_memory_size, 0},\n",
        "    {\"nif_get_global\", 2, nif_get_global, 0},\n",
        "    {\"nif_snapshot\", 1, nif_snapshot, ERL_NIF_DIRTY_JOB_CPU_BOUND},\n",
        "    {\"nif_restore_into\", 2, nif_restore_into, ERL_NIF_DIRTY_JOB_CPU_BOUND},\n",
        "    {\"nif_restore_new\", 2, nif_restore_new, ERL_NIF_DIRTY_JOB_CPU_BOUND},\n",
        "    {\"nif_read_output\", 1, nif_read_output, 0},\n",
        "    {\"nif_host_call\", 2, nif_host_call, 0},\n",
        "    {\"nif_host_ctl\", 1, nif_host_ctl, 0},\n",
        case MI#mi.uses_fibers of
            true ->
                "    {\"nif_start_fiber\", 5, nif_start_fiber, ERL_NIF_DIRTY_JOB_CPU_BOUND},\n"
                "    {\"nif_resume_fiber\", 6, nif_resume_fiber, ERL_NIF_DIRTY_JOB_CPU_BOUND},\n"
                "    {\"nif_drop_fiber\", 2, nif_drop_fiber, 0},\n";
            false -> ""
        end,
        DirectEntries,
        "};\n\n",
        io_lib:format("ERL_NIF_INIT(~s, w2n_nif_funcs, w2n_on_load, NULL, NULL, ~s)\n",
                      [ModName, case MI#mi.host_unload of
                                    undefined -> "NULL";
                                    _ -> "w2n_on_unload"
                                end])
    ].

emit_common_nif_helpers() ->
    "static ERL_NIF_TERM w2n_state_error(ErlNifEnv *env, int st) {\n"
    "    if (st == W2N_DESTROYED) return w2n_make_error_map(env, \"trap\", \"destroyed\", \"instance destroyed\");\n"
    "    return w2n_make_error_map(env, \"trap\", \"busy\", \"concurrent re-entry into unshared instance\");\n"
    "}\n\n"
    "static int w2n_parse_budget(ErlNifEnv *env, ERL_NIF_TERM fuel_t, ERL_NIF_TERM timeout_t,\n"
    "                            uint64_t *fuel, int *fuel_inf, int64_t *timeout_us) {\n"
    "    char atom[16];\n"
    "    ErlNifUInt64 f64 = 0;\n"
    "    ErlNifSInt64 t64 = 0;\n"
    "    if (enif_get_atom(env, fuel_t, atom, sizeof(atom), ERL_NIF_LATIN1) && strcmp(atom, \"infinity\") == 0) {\n"
    "        *fuel = 0; *fuel_inf = 1;\n"
    "    } else if (enif_get_uint64(env, fuel_t, &f64)) {\n"
    "        *fuel = (uint64_t)f64; *fuel_inf = 0;\n"
    "    } else {\n"
    "        return 0;\n"
    "    }\n"
    "    if (!enif_get_int64(env, timeout_t, &t64) || t64 < 0) return 0;\n"
    "    *timeout_us = (int64_t)t64;\n"
    "    return 1;\n"
    "}\n\n"
    "static void w2n_parse_inst_opts(ErlNifEnv *env, ERL_NIF_TERM opts,\n"
    "                                uint32_t *max_pages, uint32_t *max_depth,\n"
    "                                uint32_t *stack_bytes, int *cancel_disabled,\n"
    "                                uint64_t *fuel, int *fuel_inf, int64_t *timeout_us) {\n"
    "    ERL_NIF_TERM v;\n"
    "    unsigned int u;\n"
    "    ErlNifUInt64 u64;\n"
    "    char atom[16];\n"
    "    if (enif_get_map_value(env, opts, enif_make_atom(env, \"max_memory_pages\"), &v) && enif_get_uint(env, v, &u))\n"
    "        *max_pages = u;\n"
    "    if (enif_get_map_value(env, opts, enif_make_atom(env, \"max_call_depth\"), &v) && enif_get_uint(env, v, &u))\n"
    "        *max_depth = u;\n"
    "    if (enif_get_map_value(env, opts, enif_make_atom(env, \"max_stack_bytes\"), &v) && enif_get_uint(env, v, &u))\n"
    "        *stack_bytes = u;\n"
    "    if (enif_get_map_value(env, opts, enif_make_atom(env, \"check_cancel\"), &v) &&\n"
    "        enif_get_atom(env, v, atom, sizeof(atom), ERL_NIF_LATIN1) && strcmp(atom, \"false\") == 0)\n"
    "        *cancel_disabled = 1;\n"
    "    if (enif_get_map_value(env, opts, enif_make_atom(env, \"fuel\"), &v) && enif_get_uint64(env, v, &u64)) {\n"
    "        *fuel = (uint64_t)u64; *fuel_inf = 0;\n"
    "    }\n"
    "    if (enif_get_map_value(env, opts, enif_make_atom(env, \"timeout\"), &v) && enif_get_uint64(env, v, &u64)) {\n"
    "        *timeout_us = (int64_t)((uint64_t)u64 * 1000ULL);\n"
    "    }\n"
    "}\n\n".

emit_direct_export_nif(#mi{func_types = FTs, canon_ids = CIds,
                           has_cross_tail = HasTail},
                       #{export_idx := EIdx, func_idx := FIdx,
                         params := P, results := R}) ->
    NArgs = length(P),
    TIdx = element(FIdx + 1, FTs),
    SigId = element(TIdx + 1, CIds),
    ArgUnpacks = [emit_argv_unpack(I, T) || {I, T} <- lists:enumerate(0, P)],
    ArgNames = [io_lib:format(", _a~b", [I]) || I <- lists:seq(0, NArgs - 1)],
    CallBody = emit_nif_invoke(FIdx, SigId, ArgNames, R, HasTail),
    [
        io_lib:format("static ERL_NIF_TERM nif_e~b(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n", [EIdx]),
        "    w2n_inst_t *inst;\n",
        "    uint64_t fuel = 0; int fuel_inf = 1; int64_t timeout_us = 0;\n",
        "    (void)argc;\n",
        "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst)) return enif_make_badarg(env);\n",
        ArgUnpacks,
        io_lib:format("    if (!w2n_parse_budget(env, argv[~b], argv[~b], &fuel, &fuel_inf, &timeout_us)) return enif_make_badarg(env);\n",
                      [NArgs + 1, NArgs + 2]),
        "    int st = w2n_acquire(&inst->rt);\n",
        "    if (st != W2N_IDLE) return w2n_state_error(env, st);\n",
        "    volatile uint8_t sp_anchor = 0;\n",
        "    ErlNifMonitor mon; int mon_ok = 0;\n",
        "    w2n_begin_call(env, &inst->rt, fuel, fuel_inf, timeout_us, &mon, &mon_ok, (uintptr_t)&sp_anchor);\n",
        "    ERL_NIF_TERM res;\n",
        "    int trapped = setjmp(inst->rt.jmp);\n",
        "    if (trapped == 0) {\n",
        CallBody,
        "    } else if (trapped == (int)W2N_TRAP_WASI_EXIT) {\n",
        "        if (inst->rt.exit_code == 0) {\n",
        "            res = enif_make_tuple2(env, enif_make_atom(env, \"ok\"), enif_make_list(env, 0));\n",
        "        } else {\n",
        "            res = enif_make_tuple2(env, enif_make_atom(env, \"error\"),\n",
        "                enif_make_tuple2(env, enif_make_atom(env, \"exit\"), enif_make_int(env, inst->rt.exit_code)));\n",
        "        }\n",
        "    } else {\n",
        "        res = w2n_make_trap_error(env, &inst->rt);\n",
        "    }\n",
        "    w2n_end_call(env, &inst->rt, &mon, mon_ok);\n",
        "    w2n_release(&inst->rt);\n",
        "    return res;\n",
        "}\n\n"
    ].

emit_call_idx_case(#mi{func_types = FTs, canon_ids = CIds,
                       has_cross_tail = HasTail},
                   #{export_idx := EIdx, func_idx := FIdx,
                     params := P, results := R}) ->
    TIdx = element(FIdx + 1, FTs),
    SigId = element(TIdx + 1, CIds),
    ListUnpack = emit_list_unpack(P),
    ArgNames = [io_lib:format(", _a~b", [I]) || I <- lists:seq(0, length(P) - 1)],
    CallBody = emit_nif_invoke(FIdx, SigId, ArgNames, R, HasTail),
    [
        io_lib:format("        case ~bu: {\n", [EIdx]),
        "            ERL_NIF_TERM _cur = argv[2];\n",
        ListUnpack,
        "            if (!enif_is_empty_list(env, _cur)) { res = enif_make_badarg(env); break; }\n",
        CallBody,
        "            break;\n        }\n"
    ].

emit_argv_unpack(I, T) ->
    io_lib:format("    ~s _a~b; if (!~s(env, argv[~b], &_a~b)) return enif_make_badarg(env);\n",
                  [c_type(T), I, c_get_fn(T), I + 1, I]).

emit_list_unpack(P) ->
    lists:map(
        fun({I, T}) ->
                io_lib:format(
                    "            ERL_NIF_TERM _h~b; ~s _a~b;\n"
                    "            if (!enif_get_list_cell(env, _cur, &_h~b, &_cur) || !~s(env, _h~b, &_a~b)) { res = enif_make_badarg(env); break; }\n",
                    [I, c_type(T), I, I, c_get_fn(T), I, I])
        end, lists:enumerate(0, P)).

emit_nif_invoke(FIdx, SigId, ArgNames, Results, HasTail) ->
    Call = io_lib:format("w2n_fn_~b(inst~s)", [FIdx, ArgNames]),
    case Results of
        [] ->
            [
                io_lib:format("        ~s;\n", [Call]),
                case HasTail of
                    true -> "        if (W2N_UNLIKELY(inst->rt.has_tail)) w2n_run_tail_trampoline(inst);\n";
                    false -> ""
                end,
                "        res = enif_make_tuple2(env, enif_make_atom(env, \"ok\"), enif_make_list(env, 0));\n"
            ];
        [T] ->
            [
                io_lib:format("        ~s _r0 = ~s;\n", [c_type(T), Call]),
                case HasTail of
                    true ->
                        io_lib:format(
                            "        if (W2N_UNLIKELY(inst->rt.has_tail)) { w2n_run_tail_trampoline(inst); ~s }\n",
                            [unpack_tail_val("_r0", T, 0)]);
                    false -> ""
                end,
                io_lib:format(
                    "        res = enif_make_tuple2(env, enif_make_atom(env, \"ok\"), enif_make_list1(env, ~s(env, _r0)));\n",
                    [c_make_fn(T)])
            ];
        _ ->
            N = length(Results),
            MakeElems = [io_lib:format("~s(env, _mv.r~b)", [c_make_fn(T), I])
                         || {I, T} <- lists:enumerate(0, Results)],
            Fields = [io_lib:format("_mv.r~b", [I]) || I <- lists:seq(0, N - 1)],
            [
                io_lib:format("        w2n_mv_~b_t _mv = ~s;\n", [SigId, Call]),
                case HasTail of
                    true ->
                        io_lib:format(
                            "        if (W2N_UNLIKELY(inst->rt.has_tail)) { w2n_run_tail_trampoline(inst); ~s }\n",
                            [unpack_tail_vals(Fields, Results, 0)]);
                    false -> ""
                end,
                io_lib:format("        ERL_NIF_TERM _rs[~b] = { ~s };\n",
                              [N, lists:join(", ", MakeElems)]),
                io_lib:format("        res = enif_make_tuple2(env, enif_make_atom(env, \"ok\"), enif_make_list_from_array(env, _rs, ~b));\n",
                              [N])
            ]
    end.

emit_global_get_case(#{global_idx := GIdx, valtype := T}) ->
    io_lib:format(
        "    case ~bu: res = enif_make_tuple2(env, enif_make_atom(env, \"ok\"), ~s(env, inst->g.g~b)); break;\n",
        [GIdx, c_make_fn(T), GIdx]).

%%% -------------------------------------------------------- C type helpers ---

c_type(i32) -> "uint32_t";
c_type(i64) -> "uint64_t";
c_type(f32) -> "float";
c_type(f64) -> "double";
c_type(v128) -> "w2n_v128_t";
c_type(funcref) -> "w2n_ref_t";
c_type(externref) -> "w2n_ref_t".

c_zero(i32) -> "0u";
c_zero(i64) -> "0ULL";
c_zero(f32) -> "0.0f";
c_zero(f64) -> "0.0";
c_zero(v128) -> "((w2n_v128_t){.u64 = {0ULL, 0ULL}})";
c_zero(funcref) -> "W2N_NULL_REF";
c_zero(externref) -> "W2N_NULL_REF".

c_ret_type(_SigId, []) -> "void";
c_ret_type(_SigId, [T]) -> c_type(T);
c_ret_type(SigId, _) -> io_lib:format("w2n_mv_~b_t", [SigId]).

c_param_types([]) -> "";
c_param_types(Ps) -> [io_lib:format(", ~s", [c_type(T)]) || T <- Ps].

c_param_decls([]) -> "";
c_param_decls(Ps) ->
    [io_lib:format(", ~s l~b", [c_type(T), I]) || {I, T} <- lists:enumerate(0, Ps)].

type_tag(i32) -> i;
type_tag(i64) -> j;
type_tag(f32) -> f;
type_tag(f64) -> d;
type_tag(v128) -> v;
type_tag(funcref) -> r;
type_tag(externref) -> r.

tag_to_valtype(i) -> i32;
tag_to_valtype(j) -> i64;
tag_to_valtype(f) -> f32;
tag_to_valtype(d) -> f64;
tag_to_valtype(v) -> v128;
tag_to_valtype(r) -> funcref.

slot_name(Slot, Tag) ->
    io_lib:format("s~b_~s", [Slot, atom_to_list(Tag)]).

c_get_fn(i32) -> "w2n_get_i32";
c_get_fn(i64) -> "w2n_get_i64";
c_get_fn(f32) -> "w2n_get_f32";
c_get_fn(f64) -> "w2n_get_f64";
c_get_fn(v128) -> "w2n_get_v128";
c_get_fn(funcref) -> "w2n_get_ref";
c_get_fn(externref) -> "w2n_get_ref".

c_make_fn(i32) -> "w2n_make_i32";
c_make_fn(i64) -> "w2n_make_i64";
c_make_fn(f32) -> "w2n_make_f32";
c_make_fn(f64) -> "w2n_make_f64";
c_make_fn(v128) -> "w2n_make_v128";
c_make_fn(funcref) -> "w2n_make_funcref";
c_make_fn(externref) -> "w2n_make_externref".

c_val_field(i32) -> "i32";
c_val_field(i64) -> "i64";
c_val_field(f32) -> "f32";
c_val_field(f64) -> "f64";
c_val_field(v128) -> "v128";
c_val_field(funcref) -> "ref";
c_val_field(externref) -> "ref".

%%% --------------------------------------------------- fiber NIF codegen ---

emit_fiber_nif_layer(#mi{imp_funcs = ImpFuncs, types = Types,
                         func_types = FTs, canon_ids = CIds,
                         erlang_imp_set = ErlImpSet,
                         has_cross_tail = HasTail}, FuncExports) ->
    UnpackExpCases = [emit_fiber_unpack_exp_case(E) || E <- FuncExports],
    RunExpCases = [emit_fiber_run_exp_case(FTs, CIds, HasTail, E) || E <- FuncExports],
    PackExpCases = [emit_fiber_pack_exp_case(E) || E <- FuncExports],
    ErlImps = [{Idx, element(TIdx + 1, Types)}
               || {Idx, _, _, TIdx} <- ImpFuncs,
                  maps:is_key(Idx, ErlImpSet)],
    PackImpCases = [emit_fiber_pack_imp_case(Idx, FT) || {Idx, FT} <- ErlImps],
    UnpackImpCases = [emit_fiber_unpack_imp_case(Idx, FT) || {Idx, FT} <- ErlImps],
    [
        "static int w2n_fiber_unpack_exp_args(ErlNifEnv *env, uint32_t eidx,\n"
        "                                     ERL_NIF_TERM list, w2n_val_t *vals) {\n"
        "    (void)env; (void)list; (void)vals;\n"
        "    switch (eidx) {\n",
        UnpackExpCases,
        "    default: return -1;\n"
        "    }\n"
        "}\n\n",

        "static void w2n_fiber_run_export(w2n_fiber_t *f) {\n"
        "    w2n_inst_t *inst = (w2n_inst_t *)f->inst;\n"
        "    (void)inst;\n"
        "    switch (f->export_idx) {\n",
        RunExpCases,
        "    default: break;\n"
        "    }\n"
        "}\n\n",

        "static ERL_NIF_TERM w2n_fiber_pack_exp_results(ErlNifEnv *env, uint32_t eidx,\n"
        "                                               const w2n_val_t *vals) {\n"
        "    (void)vals;\n"
        "    switch (eidx) {\n",
        PackExpCases,
        "    default: return enif_make_tuple2(env, enif_make_atom(env, \"ok\"), enif_make_list(env, 0));\n"
        "    }\n"
        "}\n\n",

        "static ERL_NIF_TERM w2n_fiber_pack_imp_args(ErlNifEnv *env, uint32_t imp_idx,\n"
        "                                            const w2n_val_t *vals) {\n"
        "    (void)vals;\n"
        "    switch (imp_idx) {\n",
        PackImpCases,
        "    default: return enif_make_list(env, 0);\n"
        "    }\n"
        "}\n\n",

        "static int w2n_fiber_unpack_imp_results(ErlNifEnv *env, uint32_t imp_idx,\n"
        "                                        ERL_NIF_TERM list, w2n_val_t *vals) {\n"
        "    (void)env; (void)list; (void)vals;\n"
        "    switch (imp_idx) {\n",
        UnpackImpCases,
        "    default: return 0;\n"
        "    }\n"
        "}\n\n",

        "static ERL_NIF_TERM w2n_fiber_finish_slice(ErlNifEnv *env, w2n_inst_t *inst,\n"
        "                                           w2n_fiber_t *f) {\n"
        "    w2n_fiber_table_t *ft = (w2n_fiber_table_t *)inst->rt.fibers;\n"
        "    ERL_NIF_TERM res;\n"
        "    if (f->yield_kind == W2N_FY_HOST_CALL) {\n"
        "        ERL_NIF_TERM args = w2n_fiber_pack_imp_args(env, f->yield_imp_idx, f->io_vals);\n"
        "        return enif_make_tuple4(\n"
        "            env, enif_make_atom(env, \"host_call\"),\n"
        "            enif_make_uint64(env, f->id),\n"
        "            enif_make_uint(env, f->yield_imp_idx),\n"
        "            args);\n"
        "    }\n"
        "    if (f->yield_kind == W2N_FY_DONE) {\n"
        "        res = w2n_fiber_pack_exp_results(env, f->export_idx, f->io_vals);\n"
        "    } else if (f->yield_kind == W2N_FY_WASI_EXIT) {\n"
        "        if (inst->rt.exit_code == 0) {\n"
        "            res = enif_make_tuple2(env, enif_make_atom(env, \"ok\"), enif_make_list(env, 0));\n"
        "        } else {\n"
        "            res = enif_make_tuple2(env, enif_make_atom(env, \"error\"),\n"
        "                enif_make_tuple2(env, enif_make_atom(env, \"exit\"),\n"
        "                                 enif_make_int(env, inst->rt.exit_code)));\n"
        "        }\n"
        "    } else {\n"
        "        res = w2n_make_trap_error(env, &inst->rt);\n"
        "    }\n"
        "    w2n_fiber_remove(ft, f);\n"
        "    w2n_fiber_recycle_one(ft, f);\n"
        "    return res;\n"
        "}\n\n",

        "static ERL_NIF_TERM nif_start_fiber(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n"
        "    w2n_inst_t *inst;\n"
        "    unsigned int eidx = 0;\n"
        "    uint64_t fuel = 0; int fuel_inf = 1; int64_t timeout_us = 0;\n"
        "    (void)argc;\n"
        "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst) ||\n"
        "        !enif_get_uint(env, argv[1], &eidx) ||\n"
        "        !w2n_parse_budget(env, argv[3], argv[4], &fuel, &fuel_inf, &timeout_us))\n"
        "        return enif_make_badarg(env);\n"
        "    w2n_val_t args_buf[W2N_FIBER_MAX_VALS];\n"
        "    memset(args_buf, 0, sizeof(args_buf));\n"
        "    int urc = w2n_fiber_unpack_exp_args(env, eidx, argv[2], args_buf);\n"
        "    if (urc == -1) return w2n_make_error_map(env, \"link\", \"unknown_export\", \"unknown export\");\n"
        "    if (urc != 0) return enif_make_badarg(env);\n"
        "    int st = w2n_acquire(&inst->rt);\n"
        "    if (st != W2N_IDLE) return w2n_state_error(env, st);\n"
        "    w2n_fiber_t *f = w2n_fiber_alloc(&inst->rt, inst, eidx, w2n_fiber_run_export);\n"
        "    if (!f) {\n"
        "        w2n_release(&inst->rt);\n"
        "        return w2n_make_error_map(env, \"exhaustion\", \"max_fibers\", \"maximum fibers reached or out of memory\");\n"
        "    }\n"
        "    memcpy(f->io_vals, args_buf, sizeof(args_buf));\n"
        "    w2n_fiber_run_slice(env, &inst->rt, f, fuel, fuel_inf, timeout_us);\n"
        "    ERL_NIF_TERM res = w2n_fiber_finish_slice(env, inst, f);\n"
        "    w2n_release(&inst->rt);\n"
        "    return res;\n"
        "}\n\n",

        "static ERL_NIF_TERM nif_resume_fiber(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n"
        "    w2n_inst_t *inst;\n"
        "    ErlNifUInt64 fid = 0;\n"
        "    char status[16];\n"
        "    uint64_t fuel = 0; int fuel_inf = 1; int64_t timeout_us = 0;\n"
        "    (void)argc;\n"
        "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst) ||\n"
        "        !enif_get_uint64(env, argv[1], &fid) ||\n"
        "        !enif_get_atom(env, argv[2], status, sizeof(status), ERL_NIF_LATIN1) ||\n"
        "        !w2n_parse_budget(env, argv[4], argv[5], &fuel, &fuel_inf, &timeout_us))\n"
        "        return enif_make_badarg(env);\n"
        "    int is_trap = 0;\n"
        "    if (strcmp(status, \"ok\") == 0) { is_trap = 0; }\n"
        "    else if (strcmp(status, \"trap\") == 0) { is_trap = 1; }\n"
        "    else { return enif_make_badarg(env); }\n"
        "    int st = w2n_acquire(&inst->rt);\n"
        "    if (st != W2N_IDLE) return w2n_state_error(env, st);\n"
        "    w2n_fiber_table_t *ft = (w2n_fiber_table_t *)inst->rt.fibers;\n"
        "    w2n_fiber_t *f = ft ? w2n_fiber_find(ft, (uint64_t)fid) : NULL;\n"
        "    if (!f || f->state != W2N_FIBER_PARKED) {\n"
        "        w2n_release(&inst->rt);\n"
        "        return w2n_make_error_map(env, \"invalid\", \"unknown_fiber\", \"unknown fiber\");\n"
        "    }\n"
        "    if (is_trap) {\n"
        "        ErlNifBinary mb;\n"
        "        if (enif_inspect_iolist_as_binary(env, argv[3], &mb)) {\n"
        "            size_t n = mb.size < sizeof(inst->rt.host_err) - 1 ? mb.size : sizeof(inst->rt.host_err) - 1;\n"
        "            if (n > 0) memcpy(inst->rt.host_err, mb.data, n);\n"
        "            inst->rt.host_err[n] = '\\0';\n"
        "        } else {\n"
        "            w2n_set_host_err(&inst->rt, \"host error\");\n"
        "        }\n"
        "        f->resume_trap = 1;\n"
        "    } else {\n"
        "        if (!w2n_fiber_unpack_imp_results(env, f->yield_imp_idx, argv[3], f->io_vals)) {\n"
        "            w2n_fiber_remove(ft, f);\n"
        "            w2n_fiber_recycle_one(ft, f);\n"
        "            w2n_release(&inst->rt);\n"
        "            return w2n_make_error_map(env, \"trap\", \"host_error\", \"invalid host import return value\");\n"
        "        }\n"
        "        f->resume_trap = 0;\n"
        "    }\n"
        "    w2n_fiber_run_slice(env, &inst->rt, f, fuel, fuel_inf, timeout_us);\n"
        "    ERL_NIF_TERM res = w2n_fiber_finish_slice(env, inst, f);\n"
        "    w2n_release(&inst->rt);\n"
        "    return res;\n"
        "}\n\n",

        "static ERL_NIF_TERM nif_drop_fiber(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {\n"
        "    w2n_inst_t *inst;\n"
        "    ErlNifUInt64 fid = 0;\n"
        "    (void)argc;\n"
        "    if (!enif_get_resource(env, argv[0], W2N_INST_RES, (void **)&inst) ||\n"
        "        !enif_get_uint64(env, argv[1], &fid))\n"
        "        return enif_make_badarg(env);\n"
        "    int st = w2n_acquire(&inst->rt);\n"
        "    if (st != W2N_IDLE) return w2n_state_error(env, st);\n"
        "    w2n_fiber_table_t *ft = (w2n_fiber_table_t *)inst->rt.fibers;\n"
        "    w2n_fiber_t *f = ft ? w2n_fiber_find(ft, (uint64_t)fid) : NULL;\n"
        "    ERL_NIF_TERM res;\n"
        "    if (!f) {\n"
        "        res = w2n_make_error_map(env, \"invalid\", \"unknown_fiber\", \"unknown fiber\");\n"
        "    } else {\n"
        "        w2n_fiber_remove(ft, f);\n"
        "        w2n_fiber_recycle_one(ft, f);\n"
        "        res = enif_make_atom(env, \"ok\");\n"
        "    }\n"
        "    w2n_release(&inst->rt);\n"
        "    return res;\n"
        "}\n\n"
    ].

emit_fiber_unpack_exp_case(#{export_idx := EIdx, params := P}) ->
    Steps = [io_lib:format(
                 "        if (!enif_get_list_cell(env, _cur, &_h, &_cur) || !~s(env, _h, &vals[~b].~s)) return -2;\n",
                 [c_get_fn(T), I, c_val_field(T)])
             || {I, T} <- lists:enumerate(0, P)],
    [io_lib:format("    case ~bu: {\n        ERL_NIF_TERM _cur = list;\n", [EIdx]),
     case P of [] -> ""; _ -> "        ERL_NIF_TERM _h;\n" end,
     Steps,
     "        return enif_is_empty_list(env, _cur) ? 0 : -2;\n    }\n"].

emit_fiber_run_exp_case(FTs, CIds, HasTail, #{export_idx := EIdx, func_idx := FIdx,
                                              params := P, results := R}) ->
    TIdx = element(FIdx + 1, FTs),
    SigId = element(TIdx + 1, CIds),
    Args = [io_lib:format(", f->io_vals[~b].~s", [I, c_val_field(T)])
            || {I, T} <- lists:enumerate(0, P)],
    Call = io_lib:format("w2n_fn_~b(inst~s)", [FIdx, Args]),
    Body = case R of
               [] ->
                   [io_lib:format("        ~s;\n", [Call]),
                    case HasTail of
                        true -> "        if (W2N_UNLIKELY(inst->rt.has_tail)) w2n_run_tail_trampoline(inst);\n";
                        false -> ""
                    end];
               [T] ->
                   [io_lib:format("        ~s _r0 = ~s;\n", [c_type(T), Call]),
                    case HasTail of
                        true ->
                            io_lib:format(
                                "        if (W2N_UNLIKELY(inst->rt.has_tail)) { w2n_run_tail_trampoline(inst); ~s }\n",
                                [unpack_tail_val("_r0", T, 0)]);
                        false -> ""
                    end,
                    io_lib:format("        f->io_vals[0].~s = _r0;\n", [c_val_field(T)])];
               _ ->
                   N = length(R),
                   Fields = [io_lib:format("_mv.r~b", [I]) || I <- lists:seq(0, N - 1)],
                   Stores = [io_lib:format("        f->io_vals[~b].~s = _mv.r~b;\n",
                                           [I, c_val_field(T), I])
                             || {I, T} <- lists:enumerate(0, R)],
                   [io_lib:format("        w2n_mv_~b_t _mv = ~s;\n", [SigId, Call]),
                    case HasTail of
                        true ->
                            io_lib:format(
                                "        if (W2N_UNLIKELY(inst->rt.has_tail)) { w2n_run_tail_trampoline(inst); ~s }\n",
                                [unpack_tail_vals(Fields, R, 0)]);
                        false -> ""
                    end,
                    Stores]
           end,
    [io_lib:format("    case ~bu: {\n", [EIdx]), Body, "        break;\n    }\n"].

emit_fiber_pack_exp_case(#{export_idx := EIdx, results := R}) ->
    case R of
        [] ->
            io_lib:format(
                "    case ~bu: return enif_make_tuple2(env, enif_make_atom(env, \"ok\"), enif_make_list(env, 0));\n",
                [EIdx]);
        [T] ->
            io_lib:format(
                "    case ~bu: return enif_make_tuple2(env, enif_make_atom(env, \"ok\"), enif_make_list1(env, ~s(env, vals[0].~s)));\n",
                [EIdx, c_make_fn(T), c_val_field(T)]);
        _ ->
            N = length(R),
            Elems = [io_lib:format("~s(env, vals[~b].~s)", [c_make_fn(T), I, c_val_field(T)])
                     || {I, T} <- lists:enumerate(0, R)],
            io_lib:format(
                "    case ~bu: { ERL_NIF_TERM _rs[~b] = { ~s }; return enif_make_tuple2(env, enif_make_atom(env, \"ok\"), enif_make_list_from_array(env, _rs, ~b)); }\n",
                [EIdx, N, lists:join(", ", Elems), N])
    end.

emit_fiber_pack_imp_case(Idx, #functype{params = P0}) ->
    P = norm_types(P0),
    case P of
        [] ->
            io_lib:format("    case ~bu: return enif_make_list(env, 0);\n", [Idx]);
        [T] ->
            io_lib:format("    case ~bu: return enif_make_list1(env, ~s(env, vals[0].~s));\n",
                          [Idx, c_make_fn(T), c_val_field(T)]);
        _ ->
            N = length(P),
            Elems = [io_lib:format("~s(env, vals[~b].~s)", [c_make_fn(T), I, c_val_field(T)])
                     || {I, T} <- lists:enumerate(0, P)],
            io_lib:format(
                "    case ~bu: { ERL_NIF_TERM _as[~b] = { ~s }; return enif_make_list_from_array(env, _as, ~b); }\n",
                [Idx, N, lists:join(", ", Elems), N])
    end.

emit_fiber_unpack_imp_case(Idx, #functype{results = R0}) ->
    R = norm_types(R0),
    Steps = [io_lib:format(
                 "        if (!enif_get_list_cell(env, _cur, &_h, &_cur) || !~s(env, _h, &vals[~b].~s)) return 0;\n",
                 [c_get_fn(T), I, c_val_field(T)])
             || {I, T} <- lists:enumerate(0, R)],
    [io_lib:format("    case ~bu: {\n        ERL_NIF_TERM _cur = list;\n", [Idx]),
     case R of [] -> ""; _ -> "        ERL_NIF_TERM _h;\n" end,
     Steps,
     "        return enif_is_empty_list(env, _cur) ? 1 : 0;\n    }\n"].
