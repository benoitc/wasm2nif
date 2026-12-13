%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0

-module(gap_bench).
-moduledoc """
Head-to-head benchmark of all 9 `gap.erl` kernels across:
  - `wasm2nif` (build-time Wasm -> C11 -O2 -> BEAM dirty NIF)
  - `erlang_wasm` compiled BEAM tier (`wasm_core`)
  - `erlang_wasm` native bytecode VM (`execution => native`)
  - `erlang-wasmtime` (Wasmtime 51 Cranelift JIT)

Measures minimum of 5 runs after 1 warm-up per arm, matching `gap.erl` units.
""".

-export([main/0, main/1]).

-define(M32, 16#FFFFFFFF).
-define(M64, 16#FFFFFFFFFFFFFFFF).
-define(EW_COMP_OPTS, #{compile => true, compile_after => 1,
                        compile_force => true, compile_sync => true,
                        fuel => infinity}).

main() -> main([]).

main(Args) ->
    {ok, _} = application:ensure_all_started(wasm),
    HasWasmtime = case code:ensure_loaded(wasmtime) of
                      {module, wasmtime} ->
                          _ = application:ensure_all_started(erlang_wasmtime),
                          true;
                      _ -> false
                  end,
    OutDir = "/tmp/w2n_gap_bench",
    ok = filelib:ensure_path(OutDir),
    Kernels = case Args of
                  [] -> [loop, fib, sieve, rmw, mandel, fnv, xorshift, indirect, brtable];
                  Ks -> [list_to_atom(K) || K <- Ks]
              end,
    Load = string:trim(os:cmd("uptime | sed 's/.*averages*: //'")),
    io:format("Host load: ~s~n~n", [Load]),
    io:format("~-10s | ~12s | ~12s | ~12s | ~12s | ~9s | ~9s~n",
              ["kernel", "wasm2nif", "wasmtime", "ew_engine", "ew_compiled",
               "vs wt", "vs comp"]),
    io:format("~s~n", [lists:duplicate(94, $-)]),
    lists:foreach(
        fun(K) -> run_kernel(K, OutDir, HasWasmtime) end,
        Kernels),
    halt(0).

run_kernel(K, OutDir, HasWasmtime) ->
    {Wat, Export, Args, UnitsFun} = kernel(K),
    ModName = list_to_atom("w2n_bench_" ++ atom_to_list(K)),
    {ok, _} = wasm2nif:compile({wat, Wat}, ModName, #{out_dir => OutDir, load => true}),

    {W2nNs, W2nRes} = bench_wasm2nif(ModName, Export, Args, UnitsFun),
    {WtNs, WtRes} = case HasWasmtime of
                        true -> bench_wasmtime(Wat, Export, Args, UnitsFun);
                        false -> {undefined, W2nRes}
                    end,
    {EngNs, EngRes} = bench_ew_engine(Wat, Export, Args, UnitsFun),
    {CompNs, CompRes} = bench_ew_compiled(Wat, Export, Args, UnitsFun),

    %% Bit-for-bit verification across every engine!
    W2nNorm = norm(W2nRes),
    true = (W2nNorm =:= norm(WtRes)),
    true = (W2nNorm =:= norm(EngRes)),
    true = (W2nNorm =:= norm(CompRes)),

    WtStr = case WtNs of undefined -> "n/a"; _ -> fmt_ns(WtNs) end,
    VsWt = case WtNs of
               undefined -> "n/a";
               _ -> io_lib:format("~.2fx", [W2nNs / WtNs])
           end,
    VsComp = io_lib:format("~.1fx", [CompNs / W2nNs]),
    io:format("~-10s | ~12s | ~12s | ~12s | ~12s | ~9s | ~9s~n",
              [K, fmt_ns(W2nNs), WtStr, fmt_ns(EngNs), fmt_ns(CompNs),
               VsWt, VsComp]).

fmt_ns(Ns) ->
    io_lib:format("~.2f ns", [Ns]).

bench_wasm2nif(Mod, Export, Args, UnitsFun) ->
    {ok, I} = Mod:new(),
    Reset = reset_w2n(Mod, I),
    F = fun() -> {ok, [V]} = Mod:call(I, Export, Args), V end,
    _ = F(),
    Rs = [begin Reset(), timer:tc(F) end || _ <- lists:seq(1, 5)],
    ok = Mod:destroy(I),
    pick_min(Rs, UnitsFun).

bench_wasmtime(Wat, Export, Args, UnitsFun) ->
    {ok, M} = wasmtime:compile({wat, Wat}),
    {ok, I0} = wasmtime:instantiate(M, #{}),
    _ = wasmtime:call(I0, Export, Args),
    ok = wasmtime:destroy(I0),
    Rs = [begin
              {ok, I} = wasmtime:instantiate(M, #{}),
              {T, {ok, [V]}} = timer:tc(fun() -> wasmtime:call(I, Export, Args) end),
              ok = wasmtime:destroy(I),
              {T, V}
          end || _ <- lists:seq(1, 5)],
    pick_min(Rs, UnitsFun).

bench_ew_engine(Wat, Export, Args, UnitsFun) ->
    {ok, M} = wasm:load({wat, Wat}),
    {ok, I} = wasm:instantiate(M, #{}, #{execution => native}),
    Reset = reset_ew(I),
    F = fun() -> {ok, [V]} = wasm:call(I, Export, Args), V end,
    _ = F(),
    Rs = [begin Reset(), timer:tc(F) end || _ <- lists:seq(1, 5)],
    ok = wasm:destroy(I),
    pick_min(Rs, UnitsFun).

bench_ew_compiled(Wat, Export, Args, UnitsFun) ->
    {ok, M} = wasm:compile({wat, Wat}),
    {ok, I} = wasm:instantiate(M, #{}, ?EW_COMP_OPTS),
    Reset = reset_ew(I),
    F = fun() -> {ok, [V]} = wasm:call(I, Export, Args, ?EW_COMP_OPTS), V end,
    _ = F(),
    _ = wasm_jit:await(I, 60000),
    Rs = [begin Reset(), timer:tc(F) end || _ <- lists:seq(1, 5)],
    ok = wasm:destroy(I),
    pick_min(Rs, UnitsFun).

pick_min(Rs, UnitsFun) ->
    MinUs = lists:min([T || {T, _} <- Rs]),
    V = element(2, hd(Rs)),
    U = UnitsFun(V),
    {MinUs * 1000 / U, V}.

reset_w2n(Mod, I) ->
    case Mod:memory_size(I) of
        {ok, 0} -> fun() -> ok end;
        {ok, Pages} ->
            Zeros = binary:copy(<<0>>, Pages * 65536),
            fun() -> ok = Mod:write_memory(I, 0, Zeros) end;
        {error, _} -> fun() -> ok end
    end.

reset_ew(I) ->
    case wasm:memory_size(I) of
        {ok, 0} -> fun() -> ok end;
        {ok, Pages} ->
            Zeros = binary:copy(<<0>>, Pages * 65536),
            fun() -> ok = wasm:write_memory(I, 0, Zeros) end;
        {error, _} -> fun() -> ok end
    end.

norm(V) when is_integer(V), V < 0, V >= -16#80000000 -> V band ?M32;
norm(V) when is_integer(V), V < 0 -> V band ?M64;
norm(V) -> V.

kernel(loop) ->
    {<<"(module
      (func (export \"bench\") (param $n i32) (result i32)
        (local $i i32) (local $acc i32)
        (block $done (loop $l
          (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
          (local.set $acc (i32.add (local.get $acc) (i32.mul (local.get $i) (i32.const 3))))
          (local.set $acc (i32.xor (local.get $acc) (i32.shr_u (local.get $acc) (i32.const 7))))
          (local.set $i (i32.add (local.get $i) (i32.const 1)))
          (br $l)))
        (local.get $acc)))">>,
     <<"bench">>, [4000000], fun(_) -> 4000000 end};
kernel(fib) ->
    {<<"(module
      (func $fib (export \"fib\") (param $n i32) (result i32)
        (if (result i32) (i32.lt_u (local.get $n) (i32.const 2))
          (then (local.get $n))
          (else (i32.add (call $fib (i32.sub (local.get $n) (i32.const 1)))
                         (call $fib (i32.sub (local.get $n) (i32.const 2))))))))">>,
     <<"fib">>, [27], fun(_) -> 2 * 317811 - 1 end};
kernel(sieve) ->
    {<<"(module (memory 16)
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
        (local.get $c)))">>,
     <<"sieve">>, [1000000], fun(_) -> 1000000 end};
kernel(rmw) ->
    {<<"(module (memory 1)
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
        (local.get $a)))">>,
     <<"rmw">>, [65536 * 32], fun(_) -> 65536 * 32 end};
kernel(mandel) ->
    {<<"(module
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
        (local.get $tot)))">>,
     <<"mandel">>, [200, 200, 64], fun(R) -> R band ?M32 end};
kernel(fnv) ->
    {<<"(module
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
        (local.get $h)))">>,
     <<"fnv">>, [1000000], fun(_) -> 1000000 end};
kernel(xorshift) ->
    {<<"(module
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
        (local.get $x)))">>,
     <<"xs">>, [1000000], fun(_) -> 1000000 end};
kernel(indirect) ->
    {<<"(module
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
        (local.get $a)))">>,
     <<"ind">>, [1000000], fun(_) -> 1000000 end};
kernel(brtable) ->
    {<<"(module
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
        (local.get $a)))">>,
     <<"brt">>, [1000000], fun(_) -> 1000000 end}.
