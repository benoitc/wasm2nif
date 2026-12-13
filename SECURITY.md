# Security policy

This page says how to report a vulnerability in `wasm2nif`, and what counts as
one. For the threat model and how to run compiled guests safely, read
[docs/security.md](docs/security.md).

## Report a vulnerability privately

Use the repository's **Security** tab, then **Report a vulnerability**. The
report reaches the maintainer privately, as a draft security advisory, and
stays private until a fix is released.

Do not open a public issue, a pull request or a discussion for a
vulnerability: that publishes it before it is fixed.

Include:

- the version or commit you tested
- what a compiled guest module, its inputs or a WASI operation can do that it
  should not
- the smallest reproduction you have: the `.wasm` or `.wat` input, the
  compile options, the host setup and the calls

## Supported versions

Security fixes go to the latest release line. Upgrade to the newest release
before reporting, if you can.

## What counts

A vulnerability is something a validated WebAssembly guest or its inputs can
do against a host set up as [docs/security.md](docs/security.md) describes:

- read or write outside the guest's linear memory or tables, or trigger C
  undefined behaviour or memory corruption in generated C or `priv/c_src/`
- escape a WASI preopened directory (for example through `..`, symbolic links,
  NUL bytes or read-only grants)
- bypass `fuel`, `timeout`, `max_memory_pages`, `max_call_depth`,
  `max_stack_bytes` or caller cancellation (`exit(Pid, kill)`), or block normal
  BEAM schedulers
- make the node crash, corrupt another instance, leak atoms from guest-supplied
  inputs or raise an uncaught exception from a guest trap at the generated
  module boundary

What does not count:

- running out of memory or time under limits the embedder did not set (limits
  are configured per instance and per call, and
  [docs/security.md](docs/security.md) lists every one to set)
- invoking `wasm2nif:compile/3` or `wasm2nif:compile_file/3` at runtime on
  untrusted, attacker-supplied `.wasm` bytes or untrusted compiler options:
  `wasm2nif` is a build-time compiler for fixed guests; dynamic untrusted
  modules belong in `erlang_wasm`
- memory errors, missing bounds checks or blocking calls inside user-supplied
  pluggable C host headers (`host_headers`, `host_imports`, `host_init`)
- timing or microarchitectural side channels between tenants sharing one BEAM
  node
