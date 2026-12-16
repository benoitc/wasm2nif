%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0

-module(fiber_stack_bench).
-moduledoc """
Benchmark and verification harness for guarded fiber stack reuse.

Measures:
  - First-call and warmed per-call latency for an empty export and an export
    making one Erlang callback (uninstrumented, default `-O2` flags).
  - Exact OS `mmap`, `mprotect`, and `munmap` counts via a separate
    instrumented build.
  - Virtual address space (`vsz`), resident memory (`rss`), and physical
    footprint across many idle instances before creation, after `new/1`,
    after warming one call per instance, and after `destroy/1` + GC.
""".

-export([main/1]).
-export([stack_probe_header/0]).

-define(WARMUP_CALLS, 2000).
-define(TIMED_CALLS, 10000).
-define(WARM_ROUNDS, 7).
-define(FIRST_WARMUP, 2).
-define(FIRST_SAMPLES, 32).

main(["compile", OutDir]) ->
    {ok, _} = application:ensure_all_started(wasm),
    ok = filelib:ensure_path(OutDir),
    Wat = guest_wat(),
    {ok, _} = wasm2nif:compile({wat, Wat}, w2n_fb_guest, #{
        out_dir => OutDir,
        shards => 1,
        wasi => false,
        erlang_imports => all,
        build_so => true,
        build_beam => true
    }),
    ProbeHdr = filename:join(OutDir, "w2n_fb_probe.h"),
    ok = file:write_file(ProbeHdr, stack_probe_header()),
    {ok, _} = wasm2nif:compile({wat, Wat}, w2n_fb_probe, #{
        out_dir => OutDir,
        shards => 1,
        wasi => false,
        erlang_imports => all,
        host_headers => [ProbeHdr],
        host_on_load => "w2n_fb_probe_on_load",
        host_unload => "w2n_fb_probe_unload",
        host_ctl => "w2n_fb_probe_ctl",
        build_so => true,
        build_beam => true
    }),
    io:format("COMPILED,~s~n", [OutDir]),
    halt(0);

main(["synth", OutDir, ArmStr]) ->
    true = code:add_patha(OutDir),
    Arm = list_to_atom(ArmStr),
    Imps = #{
        {<<"h">>, <<"inc">>} => fun(_Inst, [X]) -> {ok, [X + 1]} end
    },
    First1 = measure_first(Arm, Imps),
    _ = [measure_first(Arm, Imps) || _ <- lists:seq(1, ?FIRST_WARMUP)],
    FirstSamples = [measure_first(Arm, Imps)
                    || _ <- lists:seq(1, ?FIRST_SAMPLES)],
    FirstMed = median(FirstSamples),

    {ok, Inst} = w2n_fb_guest:new(#{max_fibers => 1, imports => Imps}),
    ok = run_calls(w2n_fb_guest, Inst, Arm, ?WARMUP_CALLS),
    Rounds = [begin
                  T0 = erlang:monotonic_time(nanosecond),
                  ok = run_calls(w2n_fb_guest, Inst, Arm, ?TIMED_CALLS),
                  T1 = erlang:monotonic_time(nanosecond),
                  (T1 - T0) / ?TIMED_CALLS
              end || _ <- lists:seq(1, ?WARM_ROUNDS)],
    ok = w2n_fb_guest:destroy(Inst),
    WarmNs = lists:min(Rounds),
    io:format("SYNTH,~s,~.2f,~.2f,~.2f~n",
              [ArmStr, First1 * 1.0, FirstMed * 1.0, WarmNs]),
    halt(0);

main(["counts", OutDir]) ->
    true = code:add_patha(OutDir),
    Imps = #{
        {<<"h">>, <<"inc">>} => fun(_Inst, [X]) -> {ok, [X + 1]} end
    },
    lists:foreach(
        fun(Arm) ->
            ok = w2n_fb_probe:host_ctl(reset),
            {ok, Inst} = w2n_fb_probe:new(#{max_fibers => 1, imports => Imps}),
            print_counts(Arm, "after_new"),
            ok = run_calls(w2n_fb_probe, Inst, Arm, 1),
            print_counts(Arm, "after_1"),
            ok = run_calls(w2n_fb_probe, Inst, Arm, 1023),
            print_counts(Arm, "after_1024"),
            ok = w2n_fb_probe:destroy(Inst),
            print_counts(Arm, "after_destroy")
        end, [empty, callback]),
    halt(0);

main(["idle_mem", OutDir, NStr, StackStr]) ->
    true = code:add_patha(OutDir),
    N = list_to_integer(NStr),
    StackBytes = list_to_integer(StackStr),
    Imps = #{
        {<<"h">>, <<"inc">>} => fun(_Inst, [X]) -> {ok, [X + 1]} end
    },
    ok = w2n_fb_probe:host_ctl(reset),
    erlang:garbage_collect(),
    print_mem(N, StackBytes, "init"),
    Insts = [begin
                 {ok, I} = w2n_fb_probe:new(#{
                     max_fibers => 1,
                     fiber_stack_bytes => StackBytes,
                     imports => Imps
                 }),
                 I
             end || _ <- lists:seq(1, N)],
    erlang:garbage_collect(),
    print_mem(N, StackBytes, "after_new"),
    lists:foreach(
        fun(I) ->
            {ok, [42]} = w2n_fb_probe:call(I, <<"empty">>, [])
        end, Insts),
    erlang:garbage_collect(),
    print_mem(N, StackBytes, "after_warm"),
    lists:foreach(fun(I) -> ok = w2n_fb_probe:destroy(I) end, Insts),
    erlang:garbage_collect(),
    print_mem(N, StackBytes, "after_destroy"),
    halt(0);

main(Args) ->
    io:format(standard_error, "usage: fiber_stack_bench compile|synth|counts|idle_mem ... (got ~p)~n",
              [Args]),
    halt(1).

measure_first(Arm, Imps) ->
    {ok, Inst} = w2n_fb_guest:new(#{max_fibers => 1, imports => Imps}),
    T0 = erlang:monotonic_time(nanosecond),
    ok = run_calls(w2n_fb_guest, Inst, Arm, 1),
    T1 = erlang:monotonic_time(nanosecond),
    ok = w2n_fb_guest:destroy(Inst),
    T1 - T0.

run_calls(_Mod, _Inst, _Arm, 0) ->
    ok;
run_calls(Mod, Inst, empty, N) ->
    {ok, [42]} = Mod:call(Inst, <<"empty">>, []),
    run_calls(Mod, Inst, empty, N - 1);
run_calls(Mod, Inst, callback, N) ->
    {ok, [43]} = Mod:call(Inst, <<"cb_once">>, [42]),
    run_calls(Mod, Inst, callback, N - 1).

print_counts(Arm, Stage) ->
    #{maps := Maps, mprotects := Mprots, unmaps := Unmaps, active := Act} =
        w2n_fb_probe:host_ctl(stats),
    io:format("COUNTS,~p,~s,~b,~b,~b,~b~n",
              [Arm, Stage, Maps, Mprots, Unmaps, Act]).

print_mem(N, StackBytes, Stage) ->
    #{maps := Maps, unmaps := Unmaps, active := Act,
      vsz := Vsz, rss := Rss, footprint := Foot, page_size := Ps} =
        w2n_fb_probe:host_ctl(mem_stats),
    io:format("MEM,~b,~b,~s,~b,~b,~b,~b,~b,~b,~b~n",
              [N, StackBytes, Stage, Vsz, Rss, Foot, Maps, Unmaps, Act, Ps]).

median(List) ->
    Sorted = lists:sort(List),
    Len = length(Sorted),
    Mid = Len div 2,
    case Len rem 2 of
        1 -> lists:nth(Mid + 1, Sorted);
        0 -> (lists:nth(Mid, Sorted) + lists:nth(Mid + 1, Sorted)) / 2
    end.

guest_wat() ->
    <<
        "(module\n"
        "  (import \"h\" \"inc\" (func $inc (param i32) (result i32)))\n"
        "  (func (export \"empty\") (result i32)\n"
        "    (i32.const 42))\n"
        "  (func (export \"cb_once\") (param i32) (result i32)\n"
        "    (call $inc (local.get 0)))\n"
        ")\n"
    >>.

stack_probe_header() ->
    <<
        "#ifndef W2N_FB_PROBE_H\n"
        "#define W2N_FB_PROBE_H\n"
        "#include <sys/mman.h>\n"
        "#include <unistd.h>\n"
        "#include <stdlib.h>\n"
        "#include <string.h>\n"
        "#include <stdio.h>\n"
        "#if defined(__APPLE__)\n"
        "#include <mach/mach.h>\n"
        "#endif\n"
        "static W2N_UNUSED ErlNifMutex *w2n_fbp_lock = NULL;\n"
        "static W2N_UNUSED uint64_t w2n_fbp_maps = 0;\n"
        "static W2N_UNUSED uint64_t w2n_fbp_unmaps = 0;\n"
        "static W2N_UNUSED uint64_t w2n_fbp_mprots = 0;\n"
        "static W2N_UNUSED uint64_t w2n_fbp_active = 0;\n"
        "static W2N_UNUSED size_t w2n_fbp_page_size(void) {\n"
        "    long ps = sysconf(_SC_PAGESIZE);\n"
        "    return (ps > 0 && (ps & (ps - 1)) == 0) ? (size_t)ps : 4096u;\n"
        "}\n"
        "static W2N_UNUSED int w2n_fb_probe_on_load(ErlNifEnv *env, void **priv, ERL_NIF_TERM info) {\n"
        "    (void)env; (void)priv; (void)info;\n"
        "    w2n_fbp_lock = enif_mutex_create(\"w2n_fbp\");\n"
        "    return w2n_fbp_lock ? 0 : -1;\n"
        "}\n"
        "static W2N_UNUSED void w2n_fb_probe_unload(ErlNifEnv *env, void *priv) {\n"
        "    (void)env; (void)priv;\n"
        "    if (w2n_fbp_lock) {\n"
        "        enif_mutex_destroy(w2n_fbp_lock);\n"
        "        w2n_fbp_lock = NULL;\n"
        "    }\n"
        "}\n"
        "static W2N_UNUSED void *w2n_fbp_mmap(void *addr, size_t len, int prot,\n"
        "                                     int flags, int fd, off_t off) {\n"
        "    void *p = mmap(addr, len, prot, flags, fd, off);\n"
        "    if (p != MAP_FAILED) {\n"
        "        if (w2n_fbp_lock) enif_mutex_lock(w2n_fbp_lock);\n"
        "        w2n_fbp_maps++;\n"
        "        w2n_fbp_active++;\n"
        "        if (w2n_fbp_lock) enif_mutex_unlock(w2n_fbp_lock);\n"
        "    }\n"
        "    return p;\n"
        "}\n"
        "static W2N_UNUSED int w2n_fbp_mprotect(void *addr, size_t len, int prot) {\n"
        "    int rc = mprotect(addr, len, prot);\n"
        "    if (rc == 0 && prot == PROT_NONE) {\n"
        "        if (w2n_fbp_lock) enif_mutex_lock(w2n_fbp_lock);\n"
        "        w2n_fbp_mprots++;\n"
        "        if (w2n_fbp_lock) enif_mutex_unlock(w2n_fbp_lock);\n"
        "    }\n"
        "    return rc;\n"
        "}\n"
        "static W2N_UNUSED int w2n_fbp_munmap(void *addr, size_t len) {\n"
        "    int rc = munmap(addr, len);\n"
        "    if (w2n_fbp_lock) enif_mutex_lock(w2n_fbp_lock);\n"
        "    w2n_fbp_unmaps++;\n"
        "    if (w2n_fbp_active > 0) w2n_fbp_active--;\n"
        "    if (w2n_fbp_lock) enif_mutex_unlock(w2n_fbp_lock);\n"
        "    return rc;\n"
        "}\n"
        "static W2N_UNUSED void w2n_fbp_read_proc_mem(uint64_t *vsz, uint64_t *rss, uint64_t *foot) {\n"
        "    *vsz = 0; *rss = 0; *foot = 0;\n"
        "#if defined(__APPLE__)\n"
        "    task_vm_info_data_t info;\n"
        "    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;\n"
        "    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {\n"
        "        *vsz = (uint64_t)info.virtual_size;\n"
        "        *rss = (uint64_t)info.resident_size;\n"
        "        *foot = (uint64_t)info.phys_footprint;\n"
        "    }\n"
        "#elif defined(__linux__)\n"
        "    FILE *fp = fopen(\"/proc/self/status\", \"r\");\n"
        "    if (fp) {\n"
        "        char line[256];\n"
        "        while (fgets(line, sizeof(line), fp)) {\n"
        "            unsigned long long kb = 0;\n"
        "            if (sscanf(line, \"VmSize: %llu kB\", &kb) == 1) *vsz = (uint64_t)kb * 1024ULL;\n"
        "            else if (sscanf(line, \"VmRSS: %llu kB\", &kb) == 1) *rss = (uint64_t)kb * 1024ULL;\n"
        "            else if (sscanf(line, \"RssAnon: %llu kB\", &kb) == 1) *foot = (uint64_t)kb * 1024ULL;\n"
        "        }\n"
        "        fclose(fp);\n"
        "    }\n"
        "#endif\n"
        "}\n"
        "static W2N_UNUSED ERL_NIF_TERM w2n_fb_probe_ctl(ErlNifEnv *env, void *priv, ERL_NIF_TERM arg) {\n"
        "    char atom[32];\n"
        "    (void)priv;\n"
        "    if (!enif_get_atom(env, arg, atom, sizeof(atom), ERL_NIF_LATIN1))\n"
        "        return enif_make_badarg(env);\n"
        "    if (strcmp(atom, \"reset\") == 0) {\n"
        "        if (w2n_fbp_lock) enif_mutex_lock(w2n_fbp_lock);\n"
        "        w2n_fbp_maps = 0; w2n_fbp_unmaps = 0; w2n_fbp_mprots = 0;\n"
        "        if (w2n_fbp_lock) enif_mutex_unlock(w2n_fbp_lock);\n"
        "        return enif_make_atom(env, \"ok\");\n"
        "    }\n"
        "    if (w2n_fbp_lock) enif_mutex_lock(w2n_fbp_lock);\n"
        "    uint64_t maps = w2n_fbp_maps, unmaps = w2n_fbp_unmaps;\n"
        "    uint64_t mprots = w2n_fbp_mprots, active = w2n_fbp_active;\n"
        "    if (w2n_fbp_lock) enif_mutex_unlock(w2n_fbp_lock);\n"
        "    if (strcmp(atom, \"stats\") == 0) {\n"
        "        ERL_NIF_TERM ks[4] = {\n"
        "            enif_make_atom(env, \"maps\"), enif_make_atom(env, \"unmaps\"),\n"
        "            enif_make_atom(env, \"mprotects\"), enif_make_atom(env, \"active\")\n"
        "        };\n"
        "        ERL_NIF_TERM vs[4] = {\n"
        "            enif_make_uint64(env, maps), enif_make_uint64(env, unmaps),\n"
        "            enif_make_uint64(env, mprots), enif_make_uint64(env, active)\n"
        "        };\n"
        "        ERL_NIF_TERM m;\n"
        "        enif_make_map_from_arrays(env, ks, vs, 4, &m);\n"
        "        return m;\n"
        "    }\n"
        "    if (strcmp(atom, \"mem_stats\") == 0) {\n"
        "        uint64_t vsz = 0, rss = 0, foot = 0;\n"
        "        w2n_fbp_read_proc_mem(&vsz, &rss, &foot);\n"
        "        ERL_NIF_TERM ks[7] = {\n"
        "            enif_make_atom(env, \"maps\"), enif_make_atom(env, \"unmaps\"),\n"
        "            enif_make_atom(env, \"active\"), enif_make_atom(env, \"vsz\"),\n"
        "            enif_make_atom(env, \"rss\"), enif_make_atom(env, \"footprint\"),\n"
        "            enif_make_atom(env, \"page_size\")\n"
        "        };\n"
        "        ERL_NIF_TERM vs[7] = {\n"
        "            enif_make_uint64(env, maps), enif_make_uint64(env, unmaps),\n"
        "            enif_make_uint64(env, active), enif_make_uint64(env, vsz),\n"
        "            enif_make_uint64(env, rss), enif_make_uint64(env, foot),\n"
        "            enif_make_uint64(env, (ErlNifUInt64)w2n_fbp_page_size())\n"
        "        };\n"
        "        ERL_NIF_TERM m;\n"
        "        enif_make_map_from_arrays(env, ks, vs, 7, &m);\n"
        "        return m;\n"
        "    }\n"
        "    return enif_make_badarg(env);\n"
        "}\n"
        "#define mmap(a, l, p, f, fd, o) w2n_fbp_mmap((a), (l), (p), (f), (fd), (o))\n"
        "#define munmap(a, l)            w2n_fbp_munmap((a), (l))\n"
        "#define mprotect(a, l, p)       w2n_fbp_mprotect((a), (l), (p))\n"
        "#endif\n"
    >>.
