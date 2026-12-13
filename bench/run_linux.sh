#!/usr/bin/env bash
# Copyright (c) 2026 Benoit Chesneau.
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

ROOT="${1:-/tmp/w2n_lab0}"
MODE="${2:-o2}"   # o2 | asan | ubsan
cd "$ROOT"

ERTS_INC="$(erl -noshell -eval 'io:format("~s/erts-~s/include", [code:root_dir(), erlang:system_info(version)]), halt(0).')"
JOBS="$(nproc)"
OUT="$ROOT/build_$MODE"
rm -rf "$OUT"
mkdir -p "$OUT"

BASE_FLAGS=(-std=c11 -Wall -Wextra -Werror -Wno-infinite-recursion -fPIC -ffp-contract=off -ftrapping-math -D_DEFAULT_SOURCE -I"$ERTS_INC" -I"$ROOT/hosts")

case "$MODE" in
  o2)
    OPT_FLAGS=(-O2)
    SAN_LD=()
    PRELOAD=""
    ;;
  asan)
    OPT_FLAGS=(-O1 -g -fno-omit-frame-pointer -fsanitize=address)
    SAN_LD=(-fsanitize=address)
    PRELOAD="$(gcc -print-file-name=libasan.so)"
    ;;
  ubsan)
    OPT_FLAGS=(-O1 -g -fno-omit-frame-pointer -fsanitize=undefined)
    SAN_LD=(-fsanitize=undefined)
    PRELOAD="$(gcc -print-file-name=libubsan.so)"
    ;;
  *)
    echo "Unknown mode: $MODE" >&2
    exit 1
    ;;
esac

echo "=== Building [$MODE] with $(gcc --version | head -n 1), jobs=$JOBS ==="

build_single() {
  local dir="$1"
  local mod="$2"
  erlc -o "$OUT" "$dir/$mod.erl"
  gcc "${BASE_FLAGS[@]}" "${OPT_FLAGS[@]}" -I"$dir" -shared -o "$OUT/$mod.so" "$dir/$mod.c" -lm
}

build_sharded() {
  local dir="$1"
  local mod="$2"
  local t0 t1
  t0="$(date +%s%3N)"
  erlc -o "$OUT" "$dir/$mod.erl"
  local objdir="$OUT/obj_$mod"
  mkdir -p "$objdir"
  local pids=()
  local objs=()
  for c in "$dir/${mod}"_*.c; do
    local base
    base="$(basename "$c" .c)"
    local obj="$objdir/$base.o"
    objs+=("$obj")
    gcc "${BASE_FLAGS[@]}" "${OPT_FLAGS[@]}" -I"$dir" -c -o "$obj" "$c" &
    pids+=($!)
    if (( ${#pids[@]} >= JOBS )); then
      wait "${pids[0]}"
      pids=("${pids[@]:1}")
    fi
  done
  for p in "${pids[@]}"; do
    wait "$p"
  done
  gcc "${SAN_LD[@]}" -shared -o "$OUT/$mod.so" "${objs[@]}" -lm
  rm -rf "$objdir"
  t1="$(date +%s%3N)"
  echo "  Built $mod ($MODE) in $((t1 - t0)) ms"
}

erlc -o "$OUT" "$ROOT/linux_verify.erl"

for m in w2n_lx_loop w2n_lx_fib w2n_lx_sieve w2n_lx_rmw w2n_lx_mandel w2n_lx_fnv w2n_lx_xorshift w2n_lx_indirect w2n_lx_brtable; do
  build_single "$ROOT/gap" "$m"
done
for m in w2n_lx_safety w2n_lx_simd w2n_lx_wasi; do
  build_single "$ROOT/tests" "$m"
done
build_sharded "$ROOT/tests" w2n_lx_sharded
build_sharded "$ROOT/guests/sqlite" w2n_lx_sqlite
build_sharded "$ROOT/guests/qjs" w2n_lx_qjs
build_sharded "$ROOT/guests/qjs_reactor" w2n_lx_qjs_reactor

# Build CPython in o2 mode (and optionally sanitizers if fast enough)
if [[ "$MODE" == "o2" && -d "$ROOT/guests/cpython" ]]; then
  build_sharded "$ROOT/guests/cpython" w2n_lx_cpython
fi

echo "=== Running [$MODE] verification ==="
WORK="$OUT/work"
mkdir -p "$WORK"
if [[ -d "$ROOT/py_reactor_lib" ]]; then
  ln -sfn "$ROOT/py_reactor_lib" "$WORK/py_reactor_lib"
fi

if [[ "$MODE" == "asan" ]]; then
  LD_PRELOAD="$PRELOAD" ASAN_OPTIONS="detect_leaks=0:abort_on_error=1:check_initialization_order=1" \
    erl -noshell -pa "$OUT" -eval "linux_verify:main([\"verify\", \"$WORK\"])" -s init stop
elif [[ "$MODE" == "ubsan" ]]; then
  LD_PRELOAD="$PRELOAD" UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1" \
    erl -noshell -pa "$OUT" -eval "linux_verify:main([\"verify\", \"$WORK\"])" -s init stop
else
  erl -noshell -pa "$OUT" -eval "linux_verify:main([\"verify\", \"$WORK\"])" -s init stop
  echo "=== Running [$MODE] +S 1:1 preemption gate ==="
  erl +S 1:1 -noshell -pa "$OUT" -eval 'linux_verify:main(["preempt"])' -s init stop
  echo "=== Running [$MODE] idle x86-64 benchmarks ==="
  erl -noshell -pa "$OUT" -eval "linux_verify:main([\"bench\", \"$WORK\"])" -s init stop
fi
