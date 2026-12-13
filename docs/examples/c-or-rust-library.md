# Example: Bundle a C or Rust library

This example shows how to compile a small C or Rust function into a `.wasm`
module, turn it into a BEAM NIF with `wasm2nif`, pass Erlang binaries in and
out through linear memory, and stop a runaway call cleanly. Use this pattern
when you want to reuse a C, Rust, or Zig parser, hash, or codec without writing
manual `erl_nif` glue code.

## Step 1: Write the guest library

Pick either C or Rust. Both export a `fnv1a_32(ptr, len)` hash function and a
`transform(ptr, len)` function that uppercases ASCII bytes in place.

### Option A: C

Save as `guest/codec.c`:

```c
#include <stdint.h>

uint32_t fnv1a_32(const uint8_t *ptr, uint32_t len) {
    uint32_t h = 2166136261u;
    for (uint32_t i = 0; i < len; i++) {
        h ^= (uint32_t)ptr[i];
        h *= 16777619u;
    }
    return h;
}

void uppercase_ascii(uint8_t *ptr, uint32_t len) {
    for (uint32_t i = 0; i < len; i++) {
        if (ptr[i] >= 'a' && ptr[i] <= 'z') {
            ptr[i] = (uint8_t)(ptr[i] - 32u);
        }
    }
}
```

Compile to WebAssembly (needs `clang` with `wasm32` target support or
`wasi-sdk`):

```sh
clang --target=wasm32 -O2 -nostdlib \
  -Wl,--no-entry -Wl,--export=fnv1a_32 -Wl,--export=uppercase_ascii \
  -o priv/codec.wasm guest/codec.c
```

### Option B: Rust

In a `cdylib` crate (`src/lib.rs`):

```rust
#[no_mangle]
pub unsafe extern "C" fn fnv1a_32(ptr: *const u8, len: u32) -> u32 {
    let slice = core::slice::from_raw_parts(ptr, len as usize);
    let mut h: u32 = 2166136261;
    for &b in slice {
        h ^= b as u32;
        h = h.wrapping_mul(16777619);
    }
    h
}

#[no_mangle]
pub unsafe extern "C" fn uppercase_ascii(ptr: *mut u8, len: u32) {
    let slice = core::slice::from_raw_parts_mut(ptr, len as usize);
    for b in slice {
        if b.is_ascii_lowercase() {
            *b -= 32;
        }
    }
}
```

Build with:

```sh
cargo build --target wasm32-unknown-unknown --release
cp target/wasm32-unknown-unknown/release/codec.wasm priv/codec.wasm
```

## Step 2: Compile the `.wasm` file into a NIF

Add it to `rebar.config` so `rebar3 compile` builds and caches it
automatically:

```erlang
{plugins, [
    {wasm2nif, "~> 0.2.0"}
]}.

{wasm2nif, [
    #{wasm    => "priv/codec.wasm",
      module  => codec_nif,
      out_dir => "src",
      c_dir   => "_build/wasm2nif/codec",
      so_dir  => "priv"}
]}.

{provider_hooks, [
    {pre, [{compile, {wasm2nif, compile}}]}
]}.
```

Or compile it directly from an Erlang shell:

```erlang
{ok, _Info} = wasm2nif:compile_file("priv/codec.wasm", codec_nif, #{
    out_dir => "_build/codec",
    load    => true
}).
```

## Step 3: Call it on Erlang binaries

Place your input binary at an offset above the guest's stack/data area (or
call an exported allocator if your guest provides one). Here we reserve an
offset at `4096` inside linear memory:

```erlang
Input = <<"hello wasm2nif">>,
Offset = 4096,
Len = byte_size(Input),

{ok, Inst} = codec_nif:new(#{max_memory_pages => 16}),

%% 1. Copy the Erlang binary into linear memory.
ok = codec_nif:write_memory(Inst, Offset, Input),

%% 2. Compute FNV-1a hash (mask to unsigned 32-bit if you want 0..2^32-1).
{ok, [SignedHash]} = codec_nif:fnv1a_32(Inst, Offset, Len, #{
    fuel    => 1_000_000,
    timeout => 50
}),
Hash = SignedHash band 16#FFFFFFFF,

%% 3. Uppercase in place and read the bytes back out.
{ok, []} = codec_nif:uppercase_ascii(Inst, Offset, Len, #{timeout => 50}),
{ok, <<"HELLO WASM2NIF">>} = codec_nif:read_memory(Inst, Offset, Len),

ok = codec_nif:destroy(Inst).
```

## Step 4: Stop a runaway call safely

Because every guest call runs on a dirty CPU scheduler with
`enif_monitor_process`, you can always bound untrusted inputs with either a
per-call `timeout` or a supervised worker process:

```erlang
Parent = self(),
Worker = spawn(fun() ->
    {ok, Inst} = codec_nif:new(#{max_memory_pages => 16}),
    Res = codec_nif:call(Inst, <<"heavy_parse">>, [Offset, Len], #{
        fuel    => 5_000_000,
        timeout => 200
    }),
    ok = codec_nif:destroy(Inst),
    Parent ! {done, self(), Res}
end),

receive
    {done, Worker, Res} ->
        Res
after 250 ->
    %% Aborts the in-flight dirty CPU call in microseconds without blocking
    %% normal BEAM schedulers.
    exit(Worker, kill),
    {error, killed}
end.
```

## Read next

- [Writing a pluggable C host](../host-bridges.md): expose native host
  functions to your C or Rust guest.
- [Reference](../reference.md): all compile options, runtime options, and
  error maps.
- [Security model](../security.md): checklist before exposing a guest to
  untrusted data.
