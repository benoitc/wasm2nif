%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0

-module(wasm2nif_rebar).
-moduledoc """
Rebar3 build plugin and SHA-256 cached builder (`rebar3 wasm2nif`).

Reads `{wasm2nif, [SpecMap, ...]}` from `rebar.config` and compiles each
configured `.wasm` file into a self-contained Erlang module + C11 `.so` NIF.
Each target writes a `.w2n.stamp` file recording the SHA-256 of the `.wasm`
bytes, options, runtime headers, host headers, ERTS version, and target
architecture, so unchanged `.wasm` guests skip recompilation completely.

Usage in an application's `rebar.config`:

```erlang
{plugins, [{wasm2nif, "~> 0.2.0"}]}.

{wasm2nif, [
    #{wasm => "priv/guest.wasm",
      module => my_guest_nif,
      out_dir => "src",
      c_dir => "_build/wasm2nif/c_src",
      so_dir => "priv"}
]}.

{provider_hooks, [
    {pre, [{compile, {wasm2nif, compile}}]}
]}.
```
""".

-export([init/1, do/1, format_error/1]).
-export([build_all/2, build_entry/2, cache_key/3]).

-dialyzer({nowarn_function, [init/1, do/1, app_entries/1]}).

-define(PROVIDER, compile).
-define(NAMESPACE, wasm2nif).
-define(DEPS, [{default, app_discovery}]).

%%% ------------------------------------------------------- rebar3 provider ---

-spec init(term()) -> {ok, term()}.
init(State) ->
    Provider = providers:create([
        {name, ?PROVIDER},
        {namespace, ?NAMESPACE},
        {module, ?MODULE},
        {bare, true},
        {deps, ?DEPS},
        {example, "rebar3 wasm2nif compile"},
        {opts, []},
        {short_desc, "Compile bundled .wasm guests into C11 BEAM NIFs"},
        {desc, "Compiles .wasm modules configured under {wasm2nif, [...]} "
               "with SHA-256 build caching."}
    ]),
    {ok, rebar_state:add_provider(State, Provider)}.

-spec do(term()) -> {ok, term()} | {error, {module(), term()}}.
do(State) ->
    {ok, _} = application:ensure_all_started(wasm),
    TopEntries = rebar_state:get(State, wasm2nif, []),
    AppEntries = lists:append([app_entries(App)
                               || App <- rebar_state:project_apps(State)]),
    case build_all(".", TopEntries) of
        {error, Reason} -> {error, {?MODULE, Reason}};
        {ok, _} ->
            case build_app_groups(AppEntries) of
                ok -> {ok, State};
                {error, Reason} -> {error, {?MODULE, Reason}}
            end
    end.

app_entries(App) ->
    Dir = rebar_app_info:dir(App),
    Opts = rebar_app_info:opts(App),
    case rebar_opts:get(Opts, wasm2nif, []) of
        [] -> [];
        Entries -> [{Dir, Entries}]
    end.

build_app_groups([]) -> ok;
build_app_groups([{Dir, Entries} | Rest]) ->
    case build_all(Dir, Entries) of
        {ok, _} -> build_app_groups(Rest);
        {error, _} = Err -> Err
    end.

-spec format_error(term()) -> iolist().
format_error(Reason) ->
    io_lib:format("wasm2nif build failed: ~p", [Reason]).

%%% ------------------------------------------------- SHA-256 cached builder ---

-doc "Build all configured `wasm2nif` entries rooted at `BaseDir`.".
-spec build_all(file:filename_all(), [map()]) ->
          {ok, [map()]} | {error, term()}.
build_all(BaseDir, Entries) when is_list(Entries) ->
    build_entries(BaseDir, Entries, []).

build_entries(_BaseDir, [], Acc) ->
    {ok, lists:reverse(Acc)};
build_entries(BaseDir, [Entry | Rest], Acc) ->
    case build_entry(BaseDir, Entry) of
        {ok, Res} -> build_entries(BaseDir, Rest, [Res | Acc]);
        {error, _} = Err -> Err
    end.

-doc """
Build a single `wasm2nif` entry with SHA-256 caching.

Returns `{ok, #{status => cached | built, ...}}` or `{error, Reason}`.
""".
-spec build_entry(file:filename_all(), map()) ->
          {ok, map()} | {error, term()}.
build_entry(BaseDir, #{wasm := WasmRel, module := ModName} = Entry)
  when is_atom(ModName) ->
    WasmPath = resolve_path(BaseDir, WasmRel),
    OutDir = resolve_path(BaseDir, maps:get(out_dir, Entry, "src")),
    CDir = resolve_path(BaseDir, maps:get(c_dir, Entry,
                                          filename:join(["_build", "wasm2nif",
                                                         atom_to_list(ModName)]))),
    SoDir = resolve_path(BaseDir, maps:get(so_dir, Entry, "priv")),
    SoName = to_list(maps:get(so_name, Entry, atom_to_list(ModName))),
    SoPath = filename:join(SoDir, SoName ++ ".so"),
    ErlPath = filename:join(OutDir, atom_to_list(ModName) ++ ".erl"),
    StampPath = filename:join(SoDir, SoName ++ ".w2n.stamp"),

    case file:read_file(WasmPath) of
        {error, Reason} ->
            {error, {read_failed, WasmPath, Reason}};
        {ok, WasmBytes} ->
            Key = cache_key(WasmBytes, BaseDir, Entry),
            case is_fresh(StampPath, Key, SoPath, ErlPath) of
                true ->
                    {ok, #{status => cached,
                           module => ModName,
                           erl => ErlPath,
                           so => SoPath,
                           cache_key => Key}};
                false ->
                    CompileOpts = Entry#{
                        out_dir => OutDir,
                        c_dir => CDir,
                        so_dir => SoDir,
                        so_name => SoName,
                        host_headers => [resolve_path(BaseDir, H)
                                         || H <- maps:get(host_headers, Entry, [])]
                    },
                    case wasm2nif:compile(WasmBytes, ModName, CompileOpts) of
                        {error, _} = Err -> Err;
                        {ok, Info} ->
                            ok = write_stamp(StampPath, Key, SoPath, ErlPath),
                            {ok, Info#{status => built, cache_key => Key}}
                    end
            end
    end;
build_entry(_BaseDir, Bad) ->
    {error, {invalid_wasm2nif_entry, Bad}}.

-doc "Compute deterministic SHA-256 build cache key for an entry.".
-spec cache_key(binary(), file:filename_all(), map()) -> binary().
cache_key(WasmBytes, BaseDir, Entry) ->
    Ctx0 = crypto:hash_init(sha256),
    Ctx1 = crypto:hash_update(Ctx0, <<"w2n-cache-v1\n">>),
    Ctx2 = crypto:hash_update(Ctx1, WasmBytes),
    Ctx3 = crypto:hash_update(Ctx2, term_to_binary({
        maps:get(module, Entry),
        maps:get(so_name, Entry, undefined),
        maps:get(shards, Entry, auto),
        maps:get(opt_level, Entry, "-O2"),
        maps:get(cflags, Entry, []),
        maps:get(wasi, Entry, auto),
        maps:get(fibers, Entry, false),
        maps:get(erlang_imports, Entry, none),
        maps:get(keep_custom_sections, Entry, []),
        maps:get(host_imports, Entry, #{}),
        maps:get(host_init, Entry, undefined),
        maps:get(host_on_load, Entry, undefined),
        maps:get(host_unload, Entry, undefined),
        maps:get(host_ctl, Entry, undefined),
        os:getenv("WASM2NIF_SANITIZE", ""),
        erlang:system_info(version),
        erlang:system_info(system_architecture)
    })),
    %% Hash runtime headers and any host headers so header edits invalidate cache.
    PrivDir = wasm2nif:priv_c_src_dir(),
    RtHdrs = [filename:join(PrivDir, H)
              || H <- ["wasm2nif_rt.h", "wasm2nif_simd.h",
                       "wasm2nif_wasi.h", "wasm2nif_fiber.h"]],
    HostHdrs = [resolve_path(BaseDir, H) || H <- maps:get(host_headers, Entry, [])],
    Ctx4 = lists:foldl(
        fun(P, C) ->
                case file:read_file(P) of
                    {ok, B} -> crypto:hash_update(C, B);
                    {error, _} -> C
                end
        end, Ctx3, RtHdrs ++ HostHdrs),
    binary:encode_hex(crypto:hash_final(Ctx4), lowercase).

is_fresh(StampPath, Key, SoPath, ErlPath) ->
    case {file:read_file(StampPath), file:read_file(SoPath), file:read_file(ErlPath)} of
        {{ok, StampBin}, {ok, SoBin}, {ok, ErlBin}} ->
            Expected = format_stamp(Key, SoBin, ErlBin),
            StampBin =:= Expected;
        _ ->
            false
    end.

write_stamp(StampPath, Key, SoPath, ErlPath) ->
    {ok, SoBin} = file:read_file(SoPath),
    {ok, ErlBin} = file:read_file(ErlPath),
    Tmp = StampPath ++ "." ++ integer_to_list(erlang:unique_integer([positive])) ++ ".tmp",
    ok = file:write_file(Tmp, format_stamp(Key, SoBin, ErlBin)),
    file:rename(Tmp, StampPath).

format_stamp(Key, SoBin, ErlBin) ->
    SoHash = binary:encode_hex(crypto:hash(sha256, SoBin), lowercase),
    ErlHash = binary:encode_hex(crypto:hash(sha256, ErlBin), lowercase),
    iolist_to_binary([<<"key=">>, Key, <<"\nso=">>, SoHash,
                      <<"\nerl=">>, ErlHash, <<"\n">>]).

resolve_path(BaseDir, Path0) ->
    Path = to_list(Path0),
    case filename:pathtype(Path) of
        absolute -> Path;
        _ -> filename:join(to_list(BaseDir), Path)
    end.

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L.
