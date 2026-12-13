%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0

-module(export_linux_bundle).
-moduledoc """
Exports a 100% self-contained C11 + Erlang verification and benchmark bundle
with ZERO dependency on `erlang_wasm` or `wasm2nif`, ready to compile with GCC
on Linux x86-64 (normal -O2, AddressSanitizer, UndefinedBehaviorSanitizer) under
OTP 27+.
""".

-export([main/1]).

-define(WS_IMPORTS, #{
    {<<"wasm_storage">>, <<"open">>}   => "w2n_ws_open",
    {<<"wasm_storage">>, <<"close">>}  => "w2n_ws_close",
    {<<"wasm_storage">>, <<"pread">>}  => "w2n_ws_pread",
    {<<"wasm_storage">>, <<"pwrite">>} => "w2n_ws_pwrite",
    {<<"wasm_storage">>, <<"size">>}   => "w2n_ws_size",
    {<<"wasm_storage">>, <<"resize">>} => "w2n_ws_resize",
    {<<"wasm_storage">>, <<"sync">>}   => "w2n_ws_sync",
    {<<"wasm_storage">>, <<"delete">>} => "w2n_ws_delete",
    {<<"wasm_storage">>, <<"exists">>} => "w2n_ws_exists",
    {<<"wsg">>, <<"now">>}             => "w2n_wsg_now",
    {<<"wsg">>, <<"random">>}          => "w2n_wsg_random"
}).

-define(WORKER_IMPORTS, #{
    {<<"worker">>, <<"result">>}       => "w2n_worker_result",
    {<<"worker">>, <<"context_size">>} => "w2n_worker_context_size",
    {<<"worker">>, <<"context">>}      => "w2n_worker_context"
}).

main([OutRoot]) ->
    {ok, _} = application:ensure_all_started(wasm),
    _ = os:cmd("rm -rf " ++ OutRoot),
    ok = filelib:ensure_path(OutRoot),
    HostInc = filename:absname("bench/hosts"),

    %% 1. Emit all 9 gap kernels
    GapDir = filename:join(OutRoot, "gap"),
    GapMods = [
        {w2n_lx_loop,     gap_wat(loop)},
        {w2n_lx_fib,      gap_wat(fib)},
        {w2n_lx_sieve,    gap_wat(sieve)},
        {w2n_lx_rmw,      gap_wat(rmw)},
        {w2n_lx_mandel,   gap_wat(mandel)},
        {w2n_lx_fnv,      gap_wat(fnv)},
        {w2n_lx_xorshift, gap_wat(xorshift)},
        {w2n_lx_indirect, gap_wat(indirect)},
        {w2n_lx_brtable,  gap_wat(brtable)}
    ],
    [emit_wat(Mod, Wat, GapDir, #{shards => 1}) || {Mod, Wat} <- GapMods],

    %% 2. Emit safety, sharded, SIMD128, and WASI test modules
    TestDir = filename:join(OutRoot, "tests"),
    emit_wat(w2n_lx_safety, safety_wat(), TestDir, #{shards => 1}),
    emit_wat(w2n_lx_sharded, sharded_wat(), TestDir, #{shards => 3}),
    emit_wat(w2n_lx_simd, simd_wat(), TestDir, #{shards => 1}),
    emit_wat(w2n_lx_wasi, wasi_wat(), TestDir, #{shards => 1, wasi => true}),

    %% 3. Emit real guests (SQLite, QuickJS, QuickJS reactor)
    GuestsDir = filename:join(OutRoot, "guests"),
    SqliteWasm = "/Users/benoitc/Projects/wasm_storage/apps/wasm_sqlite/priv/wasm_sqlite.wasm",
    QjsWasm = "/Users/benoitc/Projects/erlang_wasm/test/fixtures/lang/qjs.wasm",
    QjsReactorWasm = "/Users/benoitc/Projects/erlang_wasm/test/fixtures/lang/qjs_reactor.wasm",
    PyReactorWasm = "/Users/benoitc/Projects/erlang_wasm/test/fixtures/lang/py_reactor.wasm",

    emit_file(w2n_lx_sqlite, SqliteWasm, filename:join(GuestsDir, "sqlite"), #{
        shards => 8,
        host_headers => ["wasm_storage_host.h"],
        host_imports => ?WS_IMPORTS,
        host_init => "w2n_ws_init"
    }),
    emit_file(w2n_lx_qjs, QjsWasm, filename:join(GuestsDir, "qjs"), #{
        shards => 8,
        wasi => true
    }),
    emit_file(w2n_lx_qjs_reactor, QjsReactorWasm, filename:join(GuestsDir, "qjs_reactor"), #{
        shards => 8,
        wasi => true,
        host_headers => ["worker_host.h"],
        host_imports => ?WORKER_IMPORTS,
        host_init => "w2n_worker_init"
    }),
    emit_file(w2n_lx_cpython, PyReactorWasm, filename:join(GuestsDir, "cpython"), #{
        shards => 16,
        wasi => true,
        host_headers => ["worker_host.h"],
        host_imports => ?WORKER_IMPORTS,
        host_init => "w2n_worker_init"
    }),

    %% Copy host headers into OutRoot/hosts
    HostsDst = filename:join(OutRoot, "hosts"),
    ok = filelib:ensure_path(HostsDst),
    lists:foreach(
        fun(H) ->
            {ok, B} = file:read_file(filename:join(HostInc, H)),
            ok = file:write_file(filename:join(HostsDst, H), B)
        end, ["wasm_storage_host.h", "worker_host.h"]),

    io:format("Exported self-contained Linux C11+Erlang bundle to ~s~n", [OutRoot]),
    ok.

emit_wat(Mod, Wat, Dir, Extra) ->
    Opts = maps:merge(#{out_dir => Dir, build_so => false, build_beam => false,
                        nif_load_path => auto}, Extra),
    {ok, _} = wasm2nif:compile({wat, Wat}, Mod, Opts),
    ok.

emit_file(Mod, Path, Dir, Extra) ->
    case filelib:is_regular(Path) of
        false -> io:format("SKIP missing ~s~n", [Path]);
        true ->
            Opts = maps:merge(#{out_dir => Dir, build_so => false, build_beam => false,
                                nif_load_path => auto}, Extra),
            {ok, _} = wasm2nif:compile_file(Path, Mod, Opts),
            ok
    end.

gap_wat(loop) ->
    <<"(module (func (export \"run\") (param $n i32) (result i32) "
      "(local $i i32) (local $s i32) "
      "(block $b (loop $l "
      "  (br_if $b (i32.ge_u (local.get $i) (local.get $n))) "
      "  (local.set $s (i32.add (local.get $s) (local.get $i))) "
      "  (local.set $i (i32.add (local.get $i) (i32.const 1))) "
      "  (br $l))) (local.get $s)))">>;
gap_wat(fib) ->
    <<"(module (func $f (export \"run\") (param $n i32) (result i32) "
      "(if (result i32) (i32.le_s (local.get $n) (i32.const 1)) "
      "  (then (local.get $n)) "
      "  (else (i32.add (call $f (i32.sub (local.get $n) (i32.const 1))) "
      "                 (call $f (i32.sub (local.get $n) (i32.const 2))))))))">>;
gap_wat(sieve) ->
    <<"(module (memory 2) "
      "(func (export \"run\") (param $n i32) (result i32) "
      "(local $i i32) (local $j i32) (local $cnt i32) "
      "(memory.fill (i32.const 0) (i32.const 0) (local.get $n)) "
      "(local.set $i (i32.const 2)) "
      "(block $out (loop $l1 "
      "  (br_if $out (i32.ge_u (local.get $i) (local.get $n))) "
      "  (if (i32.eqz (i32.load8_u (local.get $i))) (then "
      "    (local.set $cnt (i32.add (local.get $cnt) (i32.const 1))) "
      "    (local.set $j (i32.add (local.get $i) (local.get $i))) "
      "    (block $in (loop $l2 "
      "      (br_if $in (i32.ge_u (local.get $j) (local.get $n))) "
      "      (i32.store8 (local.get $j) (i32.const 1)) "
      "      (local.set $j (i32.add (local.get $j) (local.get $i))) "
      "      (br $l2))))) "
      "  (local.set $i (i32.add (local.get $i) (i32.const 1))) "
      "  (br $l1))) (local.get $cnt)))">>;
gap_wat(rmw) ->
    <<"(module (memory 1) "
      "(func (export \"run\") (param $n i32) (result i32) "
      "(local $i i32) (local $a i32) "
      "(block $b (loop $l "
      "  (br_if $b (i32.ge_u (local.get $i) (local.get $n))) "
      "  (local.set $a (i32.shl (i32.and (local.get $i) (i32.const 1023)) (i32.const 2))) "
      "  (i32.store (local.get $a) (i32.add (i32.load (local.get $a)) (i32.const 1))) "
      "  (local.set $i (i32.add (local.get $i) (i32.const 1))) "
      "  (br $l))) (i32.load (i32.const 0))))">>;
gap_wat(mandel) ->
    <<"(module (func (export \"run\") (param $iters i32) (result i32) "
      "(local $i i32) (local $zr f64) (local $zi f64) (local $zr2 f64) (local $zi2 f64) "
      "(local $cr f64) (local $ci f64) "
      "(local.set $cr (f64.const -0.75)) (local.set $ci (f64.const 0.1)) "
      "(block $b (loop $l "
      "  (br_if $b (i32.ge_u (local.get $i) (local.get $iters))) "
      "  (local.set $zr2 (f64.mul (local.get $zr) (local.get $zr))) "
      "  (local.set $zi2 (f64.mul (local.get $zi) (local.get $zi))) "
      "  (br_if $b (f64.gt (f64.add (local.get $zr2) (local.get $zi2)) (f64.const 4.0))) "
      "  (local.set $zi (f64.add (f64.mul (f64.const 2.0) (f64.mul (local.get $zr) (local.get $zi))) (local.get $ci))) "
      "  (local.set $zr (f64.add (f64.sub (local.get $zr2) (local.get $zi2)) (local.get $cr))) "
      "  (local.set $i (i32.add (local.get $i) (i32.const 1))) "
      "  (br $l))) (local.get $i)))">>;
gap_wat(fnv) ->
    <<"(module (memory 1) "
      "(func (export \"run\") (param $n i32) (result i32) "
      "(local $i i32) (local $h i32) "
      "(local.set $h (i32.const -2128831035)) "
      "(block $b (loop $l "
      "  (br_if $b (i32.ge_u (local.get $i) (local.get $n))) "
      "  (local.set $h (i32.mul (i32.xor (local.get $h) (i32.load8_u (i32.and (local.get $i) (i32.const 4095)))) (i32.const 16777619))) "
      "  (local.set $i (i32.add (local.get $i) (i32.const 1))) "
      "  (br $l))) (local.get $h)))">>;
gap_wat(xorshift) ->
    <<"(module (func (export \"run\") (param $n i32) (result i64) "
      "(local $i i32) (local $x i64) "
      "(local.set $x (i64.const 88172645463325252)) "
      "(block $b (loop $l "
      "  (br_if $b (i32.ge_u (local.get $i) (local.get $n))) "
      "  (local.set $x (i64.xor (local.get $x) (i64.shl (local.get $x) (i64.const 13)))) "
      "  (local.set $x (i64.xor (local.get $x) (i64.shr_u (local.get $x) (i64.const 7)))) "
      "  (local.set $x (i64.xor (local.get $x) (i64.shl (local.get $x) (i64.const 17)))) "
      "  (local.set $i (i32.add (local.get $i) (i32.const 1))) "
      "  (br $l))) (local.get $x)))">>;
gap_wat(indirect) ->
    <<"(module (type $t (func (param i32) (result i32))) "
      "(table 4 funcref) (elem (i32.const 0) $f0 $f1 $f2 $f3) "
      "(func $f0 (type $t) (i32.add (local.get 0) (i32.const 1))) "
      "(func $f1 (type $t) (i32.add (local.get 0) (i32.const 2))) "
      "(func $f2 (type $t) (i32.add (local.get 0) (i32.const 3))) "
      "(func $f3 (type $t) (i32.add (local.get 0) (i32.const 4))) "
      "(func (export \"run\") (param $n i32) (result i32) "
      "(local $i i32) (local $s i32) "
      "(block $b (loop $l "
      "  (br_if $b (i32.ge_u (local.get $i) (local.get $n))) "
      "  (local.set $s (call_indirect (type $t) (local.get $s) (i32.and (local.get $i) (i32.const 3)))) "
      "  (local.set $i (i32.add (local.get $i) (i32.const 1))) "
      "  (br $l))) (local.get $s)))">>;
gap_wat(brtable) ->
    <<"(module (func (export \"run\") (param $n i32) (result i32) "
      "(local $i i32) (local $s i32) "
      "(block $b (loop $l "
      "  (br_if $b (i32.ge_u (local.get $i) (local.get $n))) "
      "  (block $d (block $c3 (block $c2 (block $c1 (block $c0 "
      "    (br_table $c0 $c1 $c2 $c3 $d (i32.and (local.get $i) (i32.const 3)))) "
      "    (local.set $s (i32.add (local.get $s) (i32.const 1))) (br $d)) "
      "    (local.set $s (i32.add (local.get $s) (i32.const 2))) (br $d)) "
      "    (local.set $s (i32.add (local.get $s) (i32.const 3))) (br $d)) "
      "    (local.set $s (i32.add (local.get $s) (i32.const 4)))) "
      "  (local.set $i (i32.add (local.get $i) (i32.const 1))) "
      "  (br $l))) (local.get $s)))">>.

safety_wat() ->
    <<
        "(module\n"
        "  (memory (export \"memory\") 1 4)\n"
        "  (global $g (mut i32) (i32.const 7))\n"
        "  (func (export \"ping\") (result i32) (i32.const 42))\n"
        "  (func (export \"forever\") (loop $l (br $l)))\n"
        "  (func (export \"div_s\") (param i32 i32) (result i32) (i32.div_s (local.get 0) (local.get 1)))\n"
        "  (func (export \"oob\") (param i32) (result i32) (i32.load (local.get 0)))\n"
        "  (func $rec (export \"rec\") (param i32) (result i32)\n"
        "    (if (result i32) (i32.eqz (local.get 0)) (then (i32.const 0))\n"
        "      (else (i32.add (i32.const 1) (call $rec (i32.sub (local.get 0) (i32.const 1)))))))\n"
        "  (func (export \"grow\") (param i32) (result i32) (memory.grow (local.get 0)))\n"
        "  (func (export \"bump\") (param i32) (result i32)\n"
        "    (global.set $g (i32.add (global.get $g) (local.get 0)))\n"
        "    (i32.store (i32.const 4096) (global.get $g))\n"
        "    (global.get $g))\n"
        "  (func (export \"swap\") (param i32 i64) (result i64 i32) (local.get 1) (local.get 0))\n"
        "  (func $even (export \"even\") (param i32) (result i32)\n"
        "    (if (result i32) (i32.eqz (local.get 0)) (then (i32.const 1))\n"
        "      (else (return_call $odd (i32.sub (local.get 0) (i32.const 1))))))\n"
        "  (func $odd (export \"odd\") (param i32) (result i32)\n"
        "    (if (result i32) (i32.eqz (local.get 0)) (then (i32.const 0))\n"
        "      (else (return_call $even (i32.sub (local.get 0) (i32.const 1))))))\n"
        ")\n"
    >>.

sharded_wat() ->
    <<
        "(module\n"
        "  (func $a (param i32) (result i32) (i32.add (local.get 0) (i32.const 10)))\n"
        "  (func $b (param i32) (result i32) (i32.mul (call $a (local.get 0)) (i32.const 2)))\n"
        "  (func $c (param i32) (result i32) (i32.sub (call $b (local.get 0)) (i32.const 5)))\n"
        "  (func (export \"calc\") (param i32) (result i32) (call $c (local.get 0)))\n"
        ")\n"
    >>.

simd_wat() ->
    <<
        "(module\n"
        "  (memory (export \"memory\") 1)\n"
        "  (data (i32.const 0) \"\\01\\02\\03\\04\\05\\06\\07\\08\\09\\0a\\0b\\0c\\0d\\0e\\0f\\10\")\n"
        "  (table 4 funcref)\n"
        "  (func (export \"vadd_i32\") (param v128 v128) (result v128)\n"
        "    (i32x4.add (local.get 0) (local.get 1)))\n"
        "  (func (export \"vmul_f32\") (param v128 v128) (result v128)\n"
        "    (f32x4.mul (local.get 0) (local.get 1)))\n"
        "  (func (export \"swizzle\") (param v128) (result v128)\n"
        "    (i8x16.swizzle (v128.load (i32.const 0)) (local.get 0)))\n"
        "  (func (export \"trunc_sat\") (param f64) (result i32)\n"
        "    (i32.trunc_sat_f64_s (local.get 0)))\n"
        "  (func (export \"mem_ops\") (result i32)\n"
        "    (memory.fill (i32.const 256) (i32.const 0x5A) (i32.const 32))\n"
        "    (memory.copy (i32.const 512) (i32.const 256) (i32.const 32))\n"
        "    (i32.load8_u (i32.const 543)))\n"
        "  (func (export \"tbl_ops\") (result i32)\n"
        "    (drop (table.grow (ref.null func) (i32.const 2)))\n"
        "    (table.size 0))\n"
        ")\n"
    >>.

wasi_wat() ->
    <<
        "(module\n"
        "  (import \"wasi_snapshot_preview1\" \"path_open\" (func $path_open (param i32 i32 i32 i32 i32 i64 i64 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_write\" (func $fd_write (param i32 i32 i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"fd_close\" (func $fd_close (param i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"random_get\" (func $random_get (param i32 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"clock_time_get\" (func $clock_time (param i32 i64 i32) (result i32)))\n"
        "  (import \"wasi_snapshot_preview1\" \"proc_exit\" (func $proc_exit (param i32)))\n"
        "  (memory (export \"memory\") 1)\n"
        "  (func (export \"path_open\") (param i32 i32 i32 i32 i32 i64 i64 i32 i32) (result i32)\n"
        "    (call $path_open (local.get 0) (local.get 1) (local.get 2) (local.get 3) (local.get 4) (local.get 5) (local.get 6) (local.get 7) (local.get 8)))\n"
        "  (func (export \"close\") (param i32) (result i32) (call $fd_close (local.get 0)))\n"
        "  (func (export \"say\") (param $p i32) (param $l i32) (result i32)\n"
        "    (i32.store (i32.const 16) (local.get $p))\n"
        "    (i32.store (i32.const 20) (local.get $l))\n"
        "    (call $fd_write (i32.const 1) (i32.const 16) (i32.const 1) (i32.const 24)))\n"
        "  (func (export \"rand\") (param i32 i32) (result i32) (call $random_get (local.get 0) (local.get 1)))\n"
        "  (func (export \"clock\") (result i64) (drop (call $clock_time (i32.const 1) (i64.const 1000) (i32.const 32))) (i64.load (i32.const 32)))\n"
        "  (func (export \"do_exit\") (param i32) (call $proc_exit (local.get 0)))\n"
        ")\n"
    >>.
