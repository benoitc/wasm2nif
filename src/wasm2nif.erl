%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0

-module(wasm2nif).
-moduledoc """
Build-time WebAssembly to portable C11 BEAM NIF compiler.

Decodes and validates `.wasm` (or `{wat, Binary}`) in pure Erlang using
`erlang_wasm`, emits portable C11 sources + runtime headers + a thin Erlang
wrapper module, and optionally compiles the shared library (`.so`) using `cc`
with parallel compilation across shards.

The generated Erlang module and `.so` have zero runtime dependency on
`erlang_wasm` or `wasm2nif`.
""".

-export([compile_file/3, compile/3, compile/2, compile_file/2]).
-export([priv_c_src_dir/0, erts_include_dir/0]).

-define(DEFAULT_CC_TIMEOUT_MS, 120000).
-define(WORKER_STOP_GRACE_MS, 500).

-doc "Compile a `.wasm` file on disk with default options.".
-spec compile_file(file:filename_all(), atom()) -> {ok, map()} | {error, term()}.
compile_file(WasmPath, ModuleName) ->
    compile_file(WasmPath, ModuleName, #{}).

-doc "Compile a `.wasm` file on disk to C11 + Erlang wrapper (+ optional `.so`).".
-spec compile_file(file:filename_all(), atom(), map()) ->
          {ok, map()} | {error, term()}.
compile_file(WasmPath, ModuleName, Opts) when is_atom(ModuleName), is_map(Opts) ->
    case file:read_file(WasmPath) of
        {ok, Bytes} -> compile(Bytes, ModuleName, Opts);
        {error, Reason} -> {error, {read_failed, WasmPath, Reason}}
    end.

-doc "Compile raw `.wasm` bytes or `{wat, Binary}` with default options.".
-spec compile(binary() | {wat, binary()}, atom()) -> {ok, map()} | {error, term()}.
compile(Source, ModuleName) ->
    compile(Source, ModuleName, #{}).

-doc """
Compile raw `.wasm` bytes or `{wat, Binary}` into a self-contained Erlang module
and portable C11 NIF.

Options:
- `out_dir`: directory for emitted `.erl` (default `"."`)
- `c_dir`: directory for emitted `.c` and `.h` files (default `out_dir`)
- `so_dir`: directory for compiled `.so` (default `out_dir`)
- `so_name`: basename of `.so` without extension (default `atom_to_list(ModuleName)`)
- `nif_load_path`: `auto` (default) or explicit path string passed to `erlang:load_nif/2`
- `build_so`: boolean (default `true`)
- `build_beam`: boolean (default `false`)
- `load`: boolean (default `false`; implies `build_beam => true` and `build_so => true`)
- `shards`: `auto` (default) or positive integer `K`
- `jobs`: parallel `cc -c` worker count (default `erlang:system_info(schedulers_online)`)
- `cc`: C compiler executable (default `os:getenv("CC", "cc")`)
- `cc_timeout`: C compiler timeout in milliseconds or `infinity` (default `120000`)
- `opt_level`: optimization flag (default `"-O2"`)
- `cflags`: extra C compiler flags list (default `[]`)
- `include_dirs`: extra `-I` include directories for C compilation (default `[]`)
- `wasi`: `auto` (default) | `true` | `false`
- `fibers`: boolean (default `false`); enables cooperative fibers (`start_fiber/3,4`, `resume_fiber/3,4`, `drop_fiber/2`)
- `erlang_imports`: `none` (default) | `all` | `[{ModBin, NameBin}]`; routes matching imports to Erlang callbacks via fibers
- `keep_custom_sections`: `[NameBin]` (default `[]`); custom sections exposed by `custom_sections/0`
- `host_headers`: extra C header filenames/paths to `#include`
- `host_imports`: `#{{ModBin, NameBin} => CFuncName}`
- `host_init`: optional C init function name `int fn(w2n_rt_t *, ErlNifEnv *, ERL_NIF_TERM)`
- `host_on_load`: optional C NIF load hook `int fn(ErlNifEnv *, void **, ERL_NIF_TERM)`
- `host_unload`: optional C NIF unload hook `void fn(ErlNifEnv *, void *)`
- `host_ctl`: optional module-level C control function `ERL_NIF_TERM fn(ErlNifEnv *, void *, ERL_NIF_TERM)` exposed as `Mod:host_ctl/1`
- `emit_headers`: boolean (default `true`) copies runtime headers into `c_dir`
""".
-spec compile(binary() | {wat, binary()}, atom(), map()) ->
          {ok, map()} | {error, term()}.
compile({wat, Wat}, ModuleName, Opts) when is_binary(Wat), is_atom(ModuleName), is_map(Opts) ->
    case parse_cc_timeout(Opts) of
        {error, _} = Err -> Err;
        {ok, _} ->
            case wasm:encode({wat, Wat}) of
                {ok, Bytes} -> compile(Bytes, ModuleName, Opts);
                {error, _} = Err -> Err
            end
    end;
compile(Bytes, ModuleName, Opts) when is_binary(Bytes), is_atom(ModuleName), is_map(Opts) ->
    case parse_cc_timeout(Opts) of
        {error, _} = Err -> Err;
        {ok, CcTimeout} ->
            Sha256 = crypto:hash(sha256, Bytes),
            ShaHex = binary:encode_hex(Sha256, lowercase),
            case decode_and_validate(Bytes) of
                {error, _} = Err -> Err;
                {ok, ValidMod} ->
                    COpts = Opts#{sha256 => Sha256},
                    case wasm2nif_c:generate(ValidMod, ModuleName, COpts) of
                        {error, _} = Err -> Err;
                        {ok, CRes} ->
                            emit_and_build(ModuleName, ShaHex, CRes,
                                           Opts#{cc_timeout => CcTimeout})
                    end
            end
    end.

parse_cc_timeout(Opts) ->
    case maps:get(cc_timeout, Opts, ?DEFAULT_CC_TIMEOUT_MS) of
        infinity -> {ok, infinity};
        Ms when is_integer(Ms), Ms > 0 -> {ok, Ms};
        Bad -> {error, {invalid_option, cc_timeout, Bad}}
    end.

decode_and_validate(Bytes) ->
    case wasm_decode:module(Bytes) of
        {error, _} = Err -> Err;
        {ok, Decoded} -> wasm_validate:module(Decoded)
    end.

emit_and_build(ModuleName, ShaHex,
               #{files := CFilesSpec, exports := ExportMeta,
                 uses_simd := UsesSimd, uses_wasi := UsesWasi,
                 uses_fibers := UsesFibers, shards := Shards},
               Opts) ->
    OutDir = to_list(maps:get(out_dir, Opts, ".")),
    CDir = to_list(maps:get(c_dir, Opts, OutDir)),
    SoDir = to_list(maps:get(so_dir, Opts, OutDir)),
    SoName = to_list(maps:get(so_name, Opts, atom_to_list(ModuleName))),
    Load = maps:get(load, Opts, false),
    BuildSo = Load orelse maps:get(build_so, Opts, true),
    BuildBeam = Load orelse maps:get(build_beam, Opts, false),
    EmitHeaders = maps:get(emit_headers, Opts, true),

    ok = filelib:ensure_path(OutDir),
    ok = filelib:ensure_path(CDir),
    ok = filelib:ensure_path(SoDir),

    %% Copy runtime headers into c_dir so generated C is 100% self-contained.
    case EmitHeaders of
        true ->
            ok = copy_runtime_headers(CDir, UsesSimd, UsesWasi, UsesFibers);
        false ->
            ok
    end,

    %% Write generated C and header files.
    WrittenC = lists:map(
        fun({Name, Content}) ->
                Path = filename:join(CDir, Name),
                ok = file:write_file(Path, Content),
                Path
        end, CFilesSpec),
    CSourcePaths = [P || P <- WrittenC, filename:extension(P) =:= ".c"],

    %% Write generated Erlang wrapper module.
    NifLoadPath = case maps:get(nif_load_path, Opts, auto) of
                      auto when Load -> filename:join(SoDir, SoName);
                      Other -> Other
                  end,
    ErlOpts = Opts#{so_name => SoName, nif_load_path => NifLoadPath},
    ErlSrc = wasm2nif_erl:generate(ModuleName, ExportMeta, ErlOpts),
    ErlPath = filename:join(OutDir, atom_to_list(ModuleName) ++ ".erl"),
    ok = file:write_file(ErlPath, ErlSrc),

    %% Optionally compile .so (in parallel across shards).
    SoPath = filename:join(SoDir, SoName ++ ".so"),
    BuildSoRes = case BuildSo of
                     false -> {ok, undefined};
                     true -> compile_c_sources(CSourcePaths, CDir, SoPath, Opts)
                 end,
    case BuildSoRes of
        {error, _} = Err -> Err;
        {ok, BuiltSo} ->
            case BuildBeam of
                false ->
                    {ok, #{module => ModuleName,
                           erl => ErlPath,
                           c_files => WrittenC,
                           so => BuiltSo,
                           sha256 => ShaHex,
                           shards => Shards,
                           exports => ExportMeta}};
                true ->
                    case compile_and_maybe_load_erl(ErlPath, OutDir, ModuleName, Load) of
                        {error, _} = Err -> Err;
                        {ok, BeamPath} ->
                            {ok, #{module => ModuleName,
                                   erl => ErlPath,
                                   beam => BeamPath,
                                   c_files => WrittenC,
                                   so => BuiltSo,
                                   sha256 => ShaHex,
                                   shards => Shards,
                                   exports => ExportMeta}}
                    end
            end
    end.

%%% -------------------------------------------------------- C compilation ---

compile_c_sources(CSourcePaths, CDir, SoPath, Opts) ->
    CC = to_list(maps:get(cc, Opts, os:getenv("CC", "cc"))),
    OptLevel = to_list(maps:get(opt_level, Opts, "-O2")),
    ExtraCFlags = [to_list(F) || F <- maps:get(cflags, Opts, [])],
    ExtraIncDirs = [to_list(D) || D <- maps:get(include_dirs, Opts, [])],
    ErtsInc = erts_include_dir(),
    PrivCSrc = priv_c_src_dir(),
    {OsFamily, OsName} = os:type(),
    FeatureFlag = case {OsFamily, OsName} of
                      {unix, darwin} -> ["-D_DARWIN_C_SOURCE"];
                      {unix, linux} -> ["-D_DEFAULT_SOURCE"];
                      _ -> []
                  end,
    LdFlags = case {OsFamily, OsName} of
                  {unix, darwin} -> ["-dynamiclib", "-undefined", "dynamic_lookup"];
                  _ -> ["-shared"]
              end,
    SanFlags = case os:getenv("WASM2NIF_SANITIZE") of
                   false -> [];
                   "" -> [];
                   San -> ["-fsanitize=" ++ San, "-fno-omit-frame-pointer", "-g", "-O1"]
               end,
    OptFlags = case SanFlags of
                   [] -> [OptLevel];
                   _ -> []
               end,
    IncFlags = ["-I" ++ ErtsInc, "-I" ++ CDir, "-I" ++ PrivCSrc |
                ["-I" ++ D || D <- ExtraIncDirs]],
    BaseFlags = ["-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-infinite-recursion",
                 "-fPIC", "-ffp-contract=off", "-ftrapping-math"] ++
                FeatureFlag ++ OptFlags ++ SanFlags ++ ExtraCFlags ++ IncFlags,

    TimeoutMs = maps:get(cc_timeout, Opts, ?DEFAULT_CC_TIMEOUT_MS),
    Deadline = make_deadline(TimeoutMs),

    case CSourcePaths of
        [SingleC] ->
            %% Single-file fast path: one cc invocation directly to .so.
            TmpSo = SoPath ++ "." ++ integer_to_list(erlang:unique_integer([positive])) ++ ".tmp",
            Args = BaseFlags ++ LdFlags ++ ["-o", TmpSo, SingleC, "-lm"],
            case run_cc(CC, Args, TimeoutMs, Deadline, undefined) of
                ok ->
                    ok = file:rename(TmpSo, SoPath),
                    {ok, SoPath};
                {error, _} = Err ->
                    _ = file:delete(TmpSo),
                    Err
            end;
        ManyCs ->
            %% Sharded parallel compilation: compile each .c -> .o in parallel, then link.
            Jobs = maps:get(jobs, Opts, erlang:system_info(schedulers_online)),
            ObjPairs = [{C, filename:rootname(C) ++ ".o"} || C <- ManyCs],
            case compile_objects_parallel(CC, BaseFlags, ObjPairs, Jobs, TimeoutMs, Deadline) of
                {error, _} = Err ->
                    _ = [file:delete(O) || {_, O} <- ObjPairs],
                    Err;
                ok ->
                    Objs = [O || {_, O} <- ObjPairs],
                    TmpSo = SoPath ++ "." ++ integer_to_list(erlang:unique_integer([positive])) ++ ".tmp",
                    LinkArgs = SanFlags ++ LdFlags ++ ["-o", TmpSo] ++ Objs ++ ["-lm"],
                    LinkRes = run_cc(CC, LinkArgs, TimeoutMs, Deadline, undefined),
                    _ = [file:delete(O) || O <- Objs],
                    case LinkRes of
                        ok ->
                            ok = file:rename(TmpSo, SoPath),
                            {ok, SoPath};
                        {error, _} = Err ->
                            _ = file:delete(TmpSo),
                            Err
                    end
            end
    end.

compile_objects_parallel(CC, BaseFlags, ObjPairs, Jobs, TimeoutMs, Deadline) ->
    Parent = self(),
    Ref = make_ref(),
    MaxWorkers = max(1, min(Jobs, length(ObjPairs))),
    Res = run_pool(ObjPairs, #{}, MaxWorkers, Ref, TimeoutMs, Deadline,
                   fun({C, O}) ->
                       spawn_monitor(fun() ->
                           R = run_cc(CC, BaseFlags ++ ["-c", "-o", O, C],
                                      TimeoutMs, Deadline, Ref),
                           Parent ! {cc_done, Ref, self(), C, R}
                       end)
                   end),
    flush_cc_done(Ref),
    Res.

run_pool([], Running, _Max, _Ref, _TimeoutMs, _Deadline, _SpawnFun)
  when map_size(Running) =:= 0 ->
    ok;
run_pool([Task | Rest], Running, Max, Ref, TimeoutMs, Deadline, SpawnFun)
  when map_size(Running) < Max ->
    case remaining_ms(Deadline) of
        0 ->
            stop_workers(Running, Ref),
            {error, {cc_timeout, TimeoutMs, <<>>}};
        _ ->
            {Pid, MRef} = SpawnFun(Task),
            run_pool(Rest, Running#{Pid => MRef}, Max, Ref, TimeoutMs, Deadline, SpawnFun)
    end;
run_pool(Queue, Running, Max, Ref, TimeoutMs, Deadline, SpawnFun) ->
    Rem = remaining_ms(Deadline),
    receive
        {cc_done, Ref, Pid, _C, ok} when is_map_key(Pid, Running) ->
            {MRef, Running1} = maps:take(Pid, Running),
            erlang:demonitor(MRef, [flush]),
            run_pool(Queue, Running1, Max, Ref, TimeoutMs, Deadline, SpawnFun);
        {cc_done, Ref, Pid, _C, {error, {cc_timeout, _, _}} = Err}
          when is_map_key(Pid, Running) ->
            {MRef, Running1} = maps:take(Pid, Running),
            erlang:demonitor(MRef, [flush]),
            stop_workers(Running1, Ref),
            Err;
        {cc_done, Ref, Pid, C, {error, Reason}} when is_map_key(Pid, Running) ->
            {MRef, Running1} = maps:take(Pid, Running),
            erlang:demonitor(MRef, [flush]),
            stop_workers(Running1, Ref),
            {error, {compile_shard_failed, C, Reason}};
        {'DOWN', MRef, process, Pid, normal}
          when is_map_key(Pid, Running), map_get(Pid, Running) =:= MRef ->
            Running1 = maps:remove(Pid, Running),
            receive
                {cc_done, Ref, Pid, _C, ok} ->
                    run_pool(Queue, Running1, Max, Ref, TimeoutMs, Deadline, SpawnFun);
                {cc_done, Ref, Pid, _C, {error, {cc_timeout, _, _}} = Err} ->
                    stop_workers(Running1, Ref),
                    Err;
                {cc_done, Ref, Pid, C, {error, Reason}} ->
                    stop_workers(Running1, Ref),
                    {error, {compile_shard_failed, C, Reason}}
            after 100 ->
                stop_workers(Running1, Ref),
                {error, {cc_worker_crashed, normal}}
            end;
        {'DOWN', MRef, process, Pid, Reason}
          when is_map_key(Pid, Running), map_get(Pid, Running) =:= MRef ->
            Running1 = maps:remove(Pid, Running),
            stop_workers(Running1, Ref),
            {error, {cc_worker_crashed, Reason}}
    after Rem ->
        stop_workers(Running, Ref),
        {error, {cc_timeout, TimeoutMs, <<>>}}
    end.

stop_workers(Running, _Ref) when map_size(Running) =:= 0 ->
    ok;
stop_workers(Running, Ref) ->
    maps:foreach(fun(Pid, _MRef) -> Pid ! {cancel_cc, Ref} end, Running),
    GraceDeadline = erlang:monotonic_time(millisecond) + ?WORKER_STOP_GRACE_MS,
    Remaining = await_workers_down(Running, Ref, GraceDeadline),
    maps:foreach(fun(Pid, _MRef) -> exit(Pid, kill) end, Remaining),
    ok = await_workers_killed(Remaining, Ref),
    flush_cc_done(Ref).

await_workers_down(Running, _Ref, _Deadline) when map_size(Running) =:= 0 ->
    #{};
await_workers_down(Running, Ref, Deadline) ->
    Rem = remaining_ms(Deadline),
    receive
        {'DOWN', MRef, process, Pid, _Reason}
          when is_map_key(Pid, Running), map_get(Pid, Running) =:= MRef ->
            await_workers_down(maps:remove(Pid, Running), Ref, Deadline);
        {cc_done, Ref, _Pid, _C, _Res} ->
            await_workers_down(Running, Ref, Deadline)
    after Rem ->
        Running
    end.

await_workers_killed(Running, _Ref) when map_size(Running) =:= 0 ->
    ok;
await_workers_killed(Running, Ref) ->
    receive
        {'DOWN', MRef, process, Pid, _Reason}
          when is_map_key(Pid, Running), map_get(Pid, Running) =:= MRef ->
            await_workers_killed(maps:remove(Pid, Running), Ref);
        {cc_done, Ref, _Pid, _C, _Res} ->
            await_workers_killed(Running, Ref)
    after ?WORKER_STOP_GRACE_MS ->
        maps:foreach(fun(_Pid, MRef) -> erlang:demonitor(MRef, [flush]) end, Running),
        ok
    end.

flush_cc_done(Ref) ->
    receive
        {cc_done, Ref, _, _, _} -> flush_cc_done(Ref)
    after 0 ->
        ok
    end.

run_cc(CC, Args, TimeoutMs, Deadline, CancelRef) ->
    case check_cancelled(CancelRef) of
        true ->
            {error, cc_cancelled};
        false ->
            case remaining_ms(Deadline) of
                0 ->
                    {error, {cc_timeout, TimeoutMs, <<>>}};
                _ ->
                    Exec = case os:find_executable(CC) of
                               false -> CC;
                               Found -> Found
                           end,
                    try open_port({spawn_executable, Exec},
                                  [{args, Args}, binary, exit_status,
                                   stderr_to_stdout, hide]) of
                        Port ->
                            collect_port(Port, [], TimeoutMs, Deadline, CancelRef)
                    catch
                        error:Reason ->
                            {error, {cc_spawn_failed, CC, Reason}}
                    end
            end
    end.

check_cancelled(undefined) ->
    false;
check_cancelled(CancelRef) ->
    receive
        {cancel_cc, CancelRef} -> true
    after 0 ->
        false
    end.

collect_port(Port, Acc, TimeoutMs, Deadline, CancelRef) ->
    Rem = remaining_ms(Deadline),
    receive
        {Port, {data, Chunk}} ->
            collect_port(Port, [Chunk | Acc], TimeoutMs, Deadline, CancelRef);
        {Port, {exit_status, 0}} ->
            flush_port(Port),
            ok;
        {Port, {exit_status, Code}} ->
            flush_port(Port),
            Out = iolist_to_binary(lists:reverse(Acc)),
            {error, {cc_failed, Code, Out}};
        {cancel_cc, CancelRef} when CancelRef =/= undefined ->
            stop_port(Port),
            {error, cc_cancelled}
    after Rem ->
        stop_port(Port),
        Out = iolist_to_binary(lists:reverse(Acc)),
        {error, {cc_timeout, TimeoutMs, Out}}
    end.

stop_port(Port) ->
    OsPid = case erlang:port_info(Port, os_pid) of
                {os_pid, Pid} -> Pid;
                undefined -> undefined
            end,
    terminate_os_pid(Port, OsPid),
    try erlang:port_close(Port) catch _:_ -> ok end,
    flush_port(Port).

terminate_os_pid(_Port, undefined) ->
    ok;
terminate_os_pid(Port, OsPid) when is_integer(OsPid), OsPid > 0 ->
    case os:type() of
        {unix, _} ->
            case os:find_executable("kill") of
                false ->
                    ok;
                KillExe ->
                    PidStr = integer_to_list(OsPid),
                    _ = run_kill(KillExe, ["-TERM", PidStr]),
                    case await_port_exit(Port, 50) of
                        exited ->
                            ok;
                        still_open ->
                            _ = run_kill(KillExe, ["-KILL", PidStr]),
                            _ = await_port_exit(Port, 100),
                            ok
                    end
            end;
        _ ->
            ok
    end.

await_port_exit(Port, WaitMs) ->
    Deadline = erlang:monotonic_time(millisecond) + WaitMs,
    await_port_exit_loop(Port, Deadline).

await_port_exit_loop(Port, Deadline) ->
    Rem = remaining_ms(Deadline),
    receive
        {Port, {data, _}} ->
            await_port_exit_loop(Port, Deadline);
        {Port, {exit_status, _}} ->
            exited
    after Rem ->
        still_open
    end.

run_kill(KillExe, Args) ->
    try open_port({spawn_executable, KillExe},
                  [{args, Args}, binary, exit_status, stderr_to_stdout, hide]) of
        Port -> wait_kill_port(Port)
    catch
        _:_ -> ok
    end.

wait_kill_port(Port) ->
    receive
        {Port, {data, _}} ->
            wait_kill_port(Port);
        {Port, {exit_status, _}} ->
            flush_port(Port),
            ok
    after 1000 ->
        try erlang:port_close(Port) catch _:_ -> ok end,
        flush_port(Port),
        ok
    end.

flush_port(Port) ->
    receive
        {Port, _} -> flush_port(Port)
    after 0 ->
        ok
    end.

make_deadline(infinity) ->
    infinity;
make_deadline(Ms) ->
    erlang:monotonic_time(millisecond) + Ms.

remaining_ms(infinity) ->
    infinity;
remaining_ms(Deadline) ->
    max(0, Deadline - erlang:monotonic_time(millisecond)).

compile_and_maybe_load_erl(ErlPath, OutDir, ModuleName, Load) ->
    case compile:file(ErlPath, [{outdir, OutDir}, return_errors, binary]) of
        {ok, ModuleName, BeamBin} ->
            BeamPath = filename:join(OutDir, atom_to_list(ModuleName) ++ ".beam"),
            ok = file:write_file(BeamPath, BeamBin),
            case Load of
                false -> {ok, BeamPath};
                true ->
                    _ = code:purge(ModuleName),
                    _ = code:delete(ModuleName),
                    case code:load_binary(ModuleName, BeamPath, BeamBin) of
                        {module, ModuleName} -> {ok, BeamPath};
                        {error, Reason} -> {error, {load_failed, ModuleName, Reason}}
                    end
            end;
        {error, Errors, _Warnings} ->
            {error, {erl_compile_failed, Errors}}
    end.

%%% ------------------------------------------------------ runtime headers ---

copy_runtime_headers(CDir, UsesSimd, UsesWasi, UsesFibers) ->
    SrcDir = priv_c_src_dir(),
    Needed = ["wasm2nif_rt.h"] ++
             ["wasm2nif_simd.h" || UsesSimd] ++
             ["wasm2nif_wasi.h" || UsesWasi] ++
             ["wasm2nif_fiber.h" || UsesFibers],
    lists:foreach(
        fun(Hdr) ->
                Src = filename:join(SrcDir, Hdr),
                Dst = filename:join(CDir, Hdr),
                case file:read_file(Src) of
                    {ok, Bytes} ->
                        case file:read_file(Dst) of
                            {ok, Bytes} -> ok;
                            _ ->
                                Tmp = Dst ++ "." ++
                                      integer_to_list(erlang:unique_integer([positive])) ++ ".tmp",
                                ok = file:write_file(Tmp, Bytes),
                                ok = file:rename(Tmp, Dst)
                        end;
                    {error, _} ->
                        error({missing_runtime_header, Src})
                end
        end, Needed),
    ok.

-doc "Path to `wasm2nif`'s `priv/c_src` runtime headers directory.".
-spec priv_c_src_dir() -> file:filename().
priv_c_src_dir() ->
    case code:priv_dir(wasm2nif) of
        {error, _} ->
            %% Fallback when running straight out of a repo checkout before app load.
            case code:which(?MODULE) of
                Path when is_list(Path) ->
                    Base = filename:dirname(filename:dirname(Path)),
                    Cand = filename:join([Base, "priv", "c_src"]),
                    case filelib:is_dir(Cand) of
                        true -> Cand;
                        false -> filename:join(["priv", "c_src"])
                    end;
                _ ->
                    filename:join(["priv", "c_src"])
            end;
        Priv ->
            filename:join(Priv, "c_src")
    end.

-doc "Locate the ERTS C header directory containing `erl_nif.h`.".
-spec erts_include_dir() -> file:filename().
erts_include_dir() ->
    Root = code:root_dir(),
    ErtsDir = "erts-" ++ erlang:system_info(version),
    Exact = filename:join([Root, ErtsDir, "include"]),
    case filelib:is_dir(Exact) of
        true -> Exact;
        false ->
            case filelib:wildcard(filename:join([Root, "erts-*", "include"])) of
                [First | _] -> First;
                [] -> error({erts_include_not_found, Root})
            end
    end.

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L.
