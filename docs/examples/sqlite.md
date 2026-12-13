# Example: Run SQLite in a compiled NIF

This example shows how to compile upstream SQLite into a standalone WebAssembly
module, turn it into a self-contained C11 BEAM NIF with `wasm2nif`, and run SQL
queries from Erlang inside a sandboxed directory. Target machines need no
system SQLite library and no custom C host glue.

## What you need

- The [SQLite amalgamation](https://sqlite.org/download.html) (`sqlite3.c` and
  `sqlite3.h`)
- [`wasi-sdk`](https://github.com/WebAssembly/wasi-sdk) to compile SQLite to
  `wasm32-wasi`
- A C11 compiler (`cc`, `clang`, or `gcc`) to build the generated NIF

## Step 1: Compile SQLite to a WASI reactor module

Save a small C wrapper as `guest/sqlite_guest.c`. It shares a 64 KiB scratch
buffer with Erlang and opens SQLite with the built-in `"unix-none"` VFS, which
uses plain POSIX file calls without `fcntl` locks so it runs directly over WASI
Preview 1:

```c
#include "sqlite3.h"
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define IO_CAP 65536u

static uint8_t io_buf[IO_CAP];
static sqlite3 *g_db = NULL;

uint32_t buf_ptr(void) { return (uint32_t)(uintptr_t)io_buf; }
uint32_t buf_cap(void) { return IO_CAP; }

static int32_t write_err(const char *msg) {
    size_t n = msg ? strlen(msg) : 0u;
    if (n >= IO_CAP) n = IO_CAP - 1u;
    if (n > 0u) memcpy(io_buf, msg, n);
    io_buf[n] = '\0';
    return -(int32_t)n - 1;
}

int32_t db_open(uint32_t path_len) {
    if (path_len >= IO_CAP) return -1;
    io_buf[path_len] = '\0';
    if (g_db) {
        sqlite3_close(g_db);
        g_db = NULL;
    }
    int rc = sqlite3_open_v2(
        (const char *)io_buf, &g_db,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
        "unix-none");
    if (rc != SQLITE_OK) {
        int32_t err = write_err(g_db ? sqlite3_errmsg(g_db) : "open failed");
        if (g_db) {
            sqlite3_close(g_db);
            g_db = NULL;
        }
        return err;
    }
    return 0;
}

int32_t db_exec(uint32_t sql_len) {
    if (!g_db || sql_len >= IO_CAP) return -1;
    io_buf[sql_len] = '\0';
    char *errmsg = NULL;
    int rc = sqlite3_exec(g_db, (const char *)io_buf, NULL, NULL, &errmsg);
    if (rc != SQLITE_OK) {
        int32_t err = write_err(errmsg ? errmsg : sqlite3_errmsg(g_db));
        sqlite3_free(errmsg);
        return err;
    }
    return 0;
}

/* Runs one SELECT and writes tab-separated rows into io_buf.
 * Returns byte length (>= 0) on success, or negative on error. */
int32_t db_query(uint32_t sql_len) {
    if (!g_db || sql_len >= IO_CAP) return -1;
    io_buf[sql_len] = '\0';
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(g_db, (const char *)io_buf, -1, &stmt, NULL) !=
        SQLITE_OK) {
        return write_err(sqlite3_errmsg(g_db));
    }

    size_t pos = 0;
    int cols = sqlite3_column_count(stmt);
    int rc;
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
        for (int c = 0; c < cols; c++) {
            const char *txt = (const char *)sqlite3_column_text(stmt, c);
            if (!txt) txt = "NULL";
            int n = snprintf((char *)io_buf + pos, IO_CAP - pos, "%s%s",
                             c > 0 ? "\t" : "", txt);
            if (n < 0 || (size_t)n >= IO_CAP - pos) {
                sqlite3_finalize(stmt);
                return write_err("output buffer full");
            }
            pos += (size_t)n;
        }
        if (pos + 1u >= IO_CAP) {
            sqlite3_finalize(stmt);
            return write_err("output buffer full");
        }
        io_buf[pos++] = '\n';
    }

    sqlite3_finalize(stmt);
    if (rc != SQLITE_DONE) return write_err(sqlite3_errmsg(g_db));
    return (int32_t)pos;
}

int32_t db_close(void) {
    if (!g_db) return 0;
    int rc = sqlite3_close(g_db);
    g_db = NULL;
    return rc == SQLITE_OK ? 0 : -1;
}
```

Build `priv/sqlite_guest.wasm` with `wasi-sdk`:

```sh
/opt/wasi-sdk/bin/clang --target=wasm32-wasi -O2 -mexec-model=reactor \
  -DSQLITE_OS_UNIX=1 -DSQLITE_THREADSAFE=0 \
  -DSQLITE_OMIT_LOAD_EXTENSION=1 -DSQLITE_OMIT_WAL=1 \
  -DSQLITE_TEMP_STORE=3 -DSQLITE_DQS=0 \
  -Wl,--export=buf_ptr -Wl,--export=buf_cap \
  -Wl,--export=db_open -Wl,--export=db_exec \
  -Wl,--export=db_query -Wl,--export=db_close \
  -o priv/sqlite_guest.wasm guest/sqlite_guest.c guest/sqlite3.c
```

## Step 2: Compile the `.wasm` module into a BEAM NIF

Add it to `rebar.config` so `rebar3 compile` builds and caches the NIF
automatically:

```erlang
{plugins, [
    {wasm2nif, "~> 0.2.0"}
]}.

{wasm2nif, [
    #{wasm    => "priv/sqlite_guest.wasm",
      module  => my_sqlite_nif,
      out_dir => "src",
      c_dir   => "_build/wasm2nif/sqlite",
      so_dir  => "priv",
      shards  => 8,
      wasi    => auto}
]}.

{provider_hooks, [
    {pre, [{compile, {wasm2nif, compile}}]}
]}.
```

Or compile directly from Erlang:

```erlang
{ok, _Info} = wasm2nif:compile_file("priv/sqlite_guest.wasm", my_sqlite_nif, #{
    out_dir => "_build/sqlite_nif",
    shards  => 8,
    wasi    => auto,
    load    => true
}).
```

`shards => 8` splits SQLite across 8 `.c` files and compiles them in parallel
across your CPU cores. Because `wasi => auto` detects the WASI imports,
`wasm2nif` automatically links its built-in capability-scoped WASI Preview 1
shim.

## Step 3: Open a database and run SQL from Erlang

Mount one host directory under `/db` with `read_write`. SQLite can only read
and write files inside that directory; symlinks and `..` cannot escape it.

```erlang
DbDir = "/tmp/my_app_db",
ok = filelib:ensure_path(DbDir),

{ok, Inst} = my_sqlite_nif:new(#{
    max_memory_pages => 1024,
    max_call_depth   => 4096,
    max_stack_bytes  => 1024 * 1024,
    dirs             => [{<<"/db">>, DbDir, read_write}]
}),
{ok, []} = my_sqlite_nif:'_initialize'(Inst),
{ok, [BufPtr0]} = my_sqlite_nif:buf_ptr(Inst),
BufPtr = BufPtr0 band 16#FFFFFFFF,

%% 1. Open /db/app.sqlite inside the sandboxed directory.
Path = <<"/db/app.sqlite">>,
ok = my_sqlite_nif:write_memory(Inst, BufPtr, Path),
{ok, [0]} = my_sqlite_nif:db_open(Inst, byte_size(Path)),

%% 2. Create a table and insert two rows.
InitSql = <<
    "CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY, name TEXT);"
    "INSERT OR REPLACE INTO users VALUES (1, 'alice'), (2, 'bob');"
>>,
ok = my_sqlite_nif:write_memory(Inst, BufPtr, InitSql),
{ok, [0]} = my_sqlite_nif:db_exec(Inst, byte_size(InitSql), #{timeout => 500}),

%% 3. Run a query and read the formatted rows back from linear memory.
QuerySql = <<"SELECT id, name FROM users ORDER BY id">>,
ok = my_sqlite_nif:write_memory(Inst, BufPtr, QuerySql),
{ok, [Len]} = my_sqlite_nif:db_query(Inst, byte_size(QuerySql), #{
    fuel    => 10_000_000,
    timeout => 500
}),
true = Len > 0,
{ok, RowsBin} = my_sqlite_nif:read_memory(Inst, BufPtr, Len),
%% RowsBin = <<"1\talice\n2\tbob\n">>

%% 4. Close the database and release the NIF instance.
{ok, [0]} = my_sqlite_nif:db_close(Inst),
ok = my_sqlite_nif:destroy(Inst).
```

## Going further: custom C storage hosts

If you want custom storage instead of WASI files (for example, in-memory
databases or shared byte-range locks across concurrent reader instances), you
can bind your own C VFS imports via `host_imports` and share native resources
across instances with `host_on_load`, `host_unload`, and `host_ctl/1`. See
[Writing a pluggable C host](../host-bridges.md) for a complete example.
