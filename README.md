# moqlite

**High-performance, zero-`dlsym`-overhead SQLite3 library for Mojo.**

`moqlite` wraps `libsqlite3` directly over Mojo's C ABI with a pre-resolved function pointer table, deterministic RAII resource & transaction management, compile-time variadic parameter binding, compile-time struct reflection, and origin-tracked zero-copy column views.

---

## Table of Contents

- [Features](#features)
- [Requirements](#requirements)
- [Installation](#installation)
  - [Pixi (`pixi-build` Git Dependency)](#pixi-pixi-build-git-dependency)
  - [Conda (`prefix.dev/mojo-forge`)](#conda-prefixdevmojo-forge)
  - [Optional Async Companion (`moqlite-perno`)](#optional-async-companion-moqlite-perno)
  - [Local Path Dependency](#local-path-dependency)
  - [Build a `.mojoc` Package from Source](#build-a-mojoc-package-from-source)
  - [`libsqlite3` Resolution](#libsqlite3-resolution)
- [Quickstart](#quickstart)
- [Comprehensive Examples](#comprehensive-examples)
  - [1. Opening Databases & Configuration (`OpenOptions`)](#1-opening-databases--configuration-openoptions)
  - [2. Parameter Binding (Variadic, Named, `Optional`, `Null`, `BLOB`)](#2-parameter-binding-variadic-named-optional-null-blob)
  - [3. Querying, Struct Reflection, `Tuple` Decoding & Struct Binding](#3-querying-struct-reflection-tuple-decoding--struct-binding)
  - [4. Streaming Rows & Zero-Copy Views](#4-streaming-rows--zero-copy-views)
  - [5. RAII Transactions, Nested Savepoints & Error Handling](#5-raii-transactions-nested-savepoints--error-handling)
  - [6. Custom Types (`ToSql` / `FromSql`), Dynamic `SqlValue` & Maintenance](#6-custom-types-tosql--fromsql-dynamic-sqlvalue--maintenance)
  - [7. High-Throughput Hot Loops (Prepared Reuse & `SQLITE_STATIC`)](#7-high-throughput-hot-loops-prepared-reuse--sqlite_static)
- [Supported Type Mappings](#supported-type-mappings)
- [Benchmarks](#benchmarks)
  - [Why `moqlite` Is Fast](#why-moqlite-is-fast)
- [API Reference](#api-reference)
- [Development & Testing](#development--testing)
- [License](#license)

---

## Features

- **Zero per-call `dlsym` overhead**: All 46 `sqlite3_*` C-ABI symbols are resolved into an internal `_SqliteApi` function table using `RTLD.NOW | RTLD.LOCAL`. The default `libsqlite3` symbol table is cached **once per process** in a lock-free, zero-TLS atomic BSS slot (avoiding repeated `dlsym` calls on every `Database.open()`), while custom `library_path` connections retain their own `OwnedDLHandle`.
- **Deterministic RAII lifecycles**: `Database`, `Statement`, `Transaction`, and nested `Savepoint` clean up via `__deinit__` (closing handles, finalizing statements, and automatically rolling back uncommitted transactions/savepoints on scope exit, raised errors, or failed commits), plus explicit `db^.close()` for error-checked shutdown.
- **Structured `SqliteError` with extended codes**: Every fallible operation raises `SqliteError` capturing primary `code`, `extended_code` (e.g. `SQLITE_CONSTRAINT_UNIQUE`, `SQLITE_CONSTRAINT_FOREIGNKEY`), `operation`, and `message` at the point of failure—preserving error details even across RAII transaction rollbacks, while implicitly converting to Mojo's built-in `Error` in plain `raises` functions.
- **Compile-time variadic & struct parameter binding**: `db.execute(sql, a, b, c)`, `stmt.bind_all(...)`, `db.execute_struct(sql, val)`, and `db.execute_many_structs(sql, Span(items))` unroll heterogeneous bindings at compile time with zero boxing—including zero-copy `StaticString`/`StringLiteral` binding, allocation-free `StringSpan` binding, and direct `Span[Byte]` BLOB binding.
- **Compile-time struct & `Tuple` reflection**:
  - `query_all[T]` / `query_one[T]` / `query_opt[T]` decode SQL columns positionally directly into `MaybeUninit[T]` for structs and `Tuple[...]` with compile-time column-count checks and exception-safe partial teardown.
  - `query_all_by_name[T]` / `query_one_by_name[T]` / `query_opt_by_name[T]` and streaming `stmt.rows_by_name[T]()` resolve SQL column names **once per statement** into a stack-allocated `Array[Int, N]` and support `@__annotation(sql_attr.column("..."))` and `@__annotation(sql_attr.skip)`.
- **Extensible types & dynamic values**: Implement `ToSql` / `FromSql` for custom domain types (works inside structs, `Tuple`s, and `Optional[T]`), or use the `SqlValue` union for schema-less queries.
- **Origin-tracked zero-copy reads & SQLite maintenance**: Stream rows with `stmt.try_next()`, `stmt.try_next_as[T]()`, or `stmt.rows()` (with `stmt.check_error()`); inspect queries with `expanded_sql()`, `is_readonly()`, `is_busy()`, and `table_exists()`; run WAL checkpoints (`wal_checkpoint()`) and online backups (`backup_to()`).
- **Zero-abstraction fast paths**: Reuse prepared statements (`reset()` / `clear_bindings()`), bind static buffers zero-copy (`unsafe_bind_text_static` / `unsafe_bind_blob_static`), and read columns directly from `Statement`.

---

## Requirements

- **Mojo**: `1.3.0` (from `https://conda.modular.com/max/`)
- **SQLite**: `libsqlite >= 3.40` (bundled automatically when using Pixi)
- **Platforms**: `osx-arm64` (macOS Apple Silicon), `linux-64`, and `linux-aarch64`

---

## Installation

### Pixi (`pixi-build` Git Dependency)

`moqlite` is configured as a [`pixi-build-mojo`](https://pixi.sh) package. Add it directly from Git in your `pixi.toml`:

```toml
[workspace]
channels = ["https://conda.modular.com/max/", "conda-forge"]
platforms = ["osx-arm64", "linux-64", "linux-aarch64"]
preview = ["pixi-build"]

[dependencies]
mojo = "==1.3.0"
libsqlite = ">=3.40"
moqlite = { git = "https://github.com/IbarraSamuel/moqlite.git" }
```

Then install your environment:

```bash
pixi install
```

### Local Path Dependency

For local development or monorepos, point Pixi at a local checkout:

```toml
[dependencies]
moqlite = { path = "../moqlite" }
```

### Build a `.mojoc` Package from Source

If you prefer to precompile `moqlite` manually and pass `-I` to `mojo`:

```bash
git clone https://github.com/IbarraSamuel/moqlite.git
cd moqlite
pixi install
pixi run precompile   # outputs package/moqlite.mojoc
```

Then run your Mojo file against the compiled package:

```bash
mojo run -I /path/to/moqlite/package your_app.mojo
```

### Conda (`prefix.dev/mojo-forge`)

Prebuilt `.mojoc` conda packages for `osx-arm64`, `linux-64`, and `linux-aarch64` are configured to publish to [`https://prefix.dev/mojo-forge`](https://prefix.dev/mojo-forge) on release tags:

```toml
[workspace]
channels = ["https://conda.modular.com/max", "https://prefix.dev/mojo-forge", "conda-forge"]
platforms = ["osx-arm64", "linux-64", "linux-aarch64"]

[dependencies]
mojo-compiler = "==1.3.0"
moqlite = "==1.3.0"
libsqlite = ">=3.40"
```

### Optional Async Companion (`moqlite-perno`)

Core `moqlite` (`src/`) has zero dependency on `perno`. For async fiber offload (`Io.io_blocking`), WAL read/write pooling, and cooperative `StopToken` → `sqlite3_interrupt` cancellation, see the optional companion package [`moqlite-perno`](moqlite_perno/README.md).

### `libsqlite3` Resolution

When `Database.open()` is called without an explicit `library_path`, `moqlite` resolves the shared library in the following order:

1. `$CONDA_PREFIX/lib/libsqlite3.dylib` (macOS) or `$CONDA_PREFIX/lib/libsqlite3.so.0` (Linux), if `CONDA_PREFIX` is set.
2. System dynamic linker fallback (`libsqlite3.dylib` / `libsqlite3.so.0`).

To load a custom SQLite build (for example, a build with custom compile-time extensions or FTS5/JSON1 flags), pass `library_path` via `OpenOptions`:

<!-- doc-test: fragment -->
```mojo
var opts = OpenOptions(library_path=String("/custom/path/libsqlite3.so"))
var db = Database.open("app.db", opts)
```

---

## Quickstart

```mojo
from moqlite import Database

@fieldwise_init
struct User(Copyable, Movable):
    var id: Int64
    var name: String

def main() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL);")

    # RAII transaction: auto-rolls back unless `tx^.commit()` is called.
    var tx = db.transaction(.immediate)
    _ = db.execute("INSERT INTO users (name) VALUES (?)", "Alice")
    _ = db.execute("INSERT INTO users (name) VALUES (?)", "Bob")
    tx^.commit()

    # Decode rows straight into Mojo structs via compile-time reflection.
    var users = db.query_all[User]("SELECT id, name FROM users ORDER BY id")
    for u in users:
        print(u.id, u.name)
```

---

## Comprehensive Examples

### 1. Opening Databases & Configuration (`OpenOptions`)

`Database.open` accepts plain file paths, `:memory:`, native SQLite `file:...` URIs, or `sqlite://` / `sqlite:` URLs (`sqlite::memory:` maps to `:memory:`). Query parameters on `file:` or `sqlite:` URIs (such as `?mode=ro&cache=shared`) are preserved and automatically enable `SQLITE_OPEN_URI`, and connections opened read-only via URI skip write pragmas automatically.

By default, `OpenOptions()` enables:
- Read-write + create (`SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE`)
- `PRAGMA foreign_keys = ON;`
- `PRAGMA journal_mode = WAL;`
- `PRAGMA synchronous = NORMAL;`
- `busy_timeout_ms = 5000`
- `thread_mode = ThreadMode.default` (override with `.no_mutex` or `.full_mutex`)

```mojo
from moqlite import Database, JournalMode, OpenOptions, Synchronous, ThreadMode

def main() raises:
    # 1. In-memory database (foreign keys ON, skips file-only WAL pragma)
    var mem_db = Database.open_in_memory()
    print("SQLite version:", mem_db.sqlite_version())

    # 2. File-backed database with default WAL + NORMAL durability
    var app_db = Database.open("sqlite://app.db")

    # 3. Custom OpenOptions (including SQLite threading mode)
    var custom_opts = OpenOptions(
        read_only=False,
        create=True,
        thread_mode=ThreadMode.no_mutex,
        foreign_keys=True,
        busy_timeout_ms=10_000,
        journal_mode=JournalMode.wal,
        synchronous=Synchronous.full,
    )
    var strict_db = Database.open("analytics.db", custom_opts)

    # 4. Read-only preset or URI query parameter (?mode=ro)
    var ro_db = Database.open("app.db", OpenOptions.read_only_defaults())
    var ro_uri = Database.open("file:app.db?mode=ro")

    # Explicit error-checked close (or rely on __deinit__ on scope exit)
    ro_uri^.close()
    ro_db^.close()
    strict_db^.close()
    app_db^.close()
```

### 2. Parameter Binding (Variadic, Named, `Optional`, `Null`, `BLOB`)

`db.execute`, `tx.execute`, `db.query_*`, and `stmt.bind_all` accept any number of heterogeneous Mojo arguments and specialize every `sqlite3_bind_*` call at compile time.

```mojo
from std.collections import List
from moqlite import Database, Null

def main() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE assets ("
        " id INTEGER PRIMARY KEY,"
        " name TEXT NOT NULL,"
        " size REAL NOT NULL,"
        " active INTEGER NOT NULL,"
        " digest BLOB,"
        " tag TEXT"
        ");"
    )

    var digest: List[Byte] = [Byte(0xCA), Byte(0xFE), Byte(0xBA), Byte(0xBE)]
    var tag = Optional[String](String("release"))

    # Variadic positional binding (zero boxing)
    var changed = db.execute(
        "INSERT INTO assets (name, size, active, digest, tag)"
        " VALUES (?, ?, ?, ?, ?)",
        "weights.bin",
        128.5,
        True,
        digest,
        tag,
    )
    print("Inserted rows:", changed, "rowid:", db.last_insert_rowid())

    # Bind SQL NULL with Null(), NoneType(), or Optional[T](None)
    _ = db.execute(
        "INSERT INTO assets (name, size, active, digest, tag)"
        " VALUES (?, ?, ?, ?, ?)",
        "readme.md",
        4.2,
        False,
        Null(),
        Optional[String](None),
    )

    # Named parameters (:name, @name, or $name)
    var stmt = db.prepare(
        "INSERT INTO assets (name, size, active, tag)"
        " VALUES (:name, :size, :active, :tag)"
    )
    stmt.bind_named(":name", "config.toml")
    stmt.bind_named(":size", 1.5)
    stmt.bind_named(":active", True)
    stmt.bind_named(":tag", Null())
    stmt.run()

    print("Total assets:", db.query_scalar[Int64]("SELECT COUNT(*) FROM assets"))
```

### 3. Querying, Struct Reflection, `Tuple` Decoding & Struct Binding

`moqlite` inspects your Mojo struct fields and `Tuple[...]` element types at compile time and writes decoded columns directly into `MaybeUninit[T]`.

- **Positional decoding** (`query_all[T]`, `query_one[T]`, `query_opt[T]`) maps SQL columns `0..N-1` to non-skipped struct fields or `Tuple[...]` elements with zero runtime column-name lookup.
- **By-name decoding** (`query_all_by_name[T]`, `query_one_by_name[T]`, `query_opt_by_name[T]`, and streaming `stmt.rows_by_name[T]()`) supports arbitrary SQL column ordering and `@__annotation(sql_attr.column("..."))` renaming, resolving column indices **once per prepared statement**.
- **Struct binding** (`execute_struct`, `execute_many_structs`, `stmt.bind_struct`) binds struct fields to matching `:name` / `@name` / `$name` placeholders using the same `sql_attr.column` and `sql_attr.skip` annotations (and resolves parameter indices once per batch in `execute_many_structs`).
- Fields annotated with `@__annotation(sql_attr.skip)` are skipped during both decoding and binding, and default-initialized on decode (their type must conform to `Defaultable`).

```mojo
from moqlite import Database, Null, sql_attr

@fieldwise_init
struct Product(Copyable, Movable):
    var id: Int64

    @__annotation(sql_attr.column("product_name"))
    var name: String
    var price: Float64
    var note: Optional[String]

    @__annotation(sql_attr.skip)
    var cached_score: Int

def main() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE products ("
        " id INTEGER PRIMARY KEY,"
        " product_name TEXT NOT NULL,"
        " price REAL NOT NULL,"
        " note TEXT"
        ");"
    )
    _ = db.execute(
        "INSERT INTO products (product_name, price, note) VALUES (?, ?, ?)",
        "Mechanical Keyboard",
        179.99,
        Optional[String](String("In stock")),
    )
    _ = db.execute(
        "INSERT INTO products (product_name, price, note) VALUES (?, ?, ?)",
        "USB-C Cable",
        14.50,
        Null(),
    )

    # Bind structs by named placeholder (:product_name, :price, :note)
    var batch = List[Product]()
    batch.append(Product(0, String("Mouse"), 79.50, None, 0))
    batch.append(Product(0, String("Monitor"), 399.00, String("4K"), 0))
    _ = db.execute_many_structs(
        "INSERT INTO products (product_name, price, note)"
        " VALUES (:product_name, :price, :note)",
        Span(batch),
    )

    # Positional struct decoding (fastest — zero column-name lookup)
    var all_products = db.query_all[Product](
        "SELECT id, product_name, price, note FROM products ORDER BY id"
    )

    # By-name struct decoding (arbitrary column order + sql_attr.column)
    var premium = db.query_all_by_name[Product](
        "SELECT note, price, product_name, id FROM products WHERE price >= ?",
        100.0,
    )
    var by_name_one = db.query_one_by_name[Product](
        "SELECT price, id, note, product_name FROM products WHERE id = ?",
        Int64(1),
    )

    # Ad-hoc Tuple[...] decoding without defining a struct
    var names_and_prices = db.query_all[Tuple[String, Float64]](
        "SELECT product_name, price FROM products ORDER BY id"
    )

    # Single required row (raises if 0 or >1 rows)
    var one = db.query_one[Product](
        "SELECT id, product_name, price, note FROM products WHERE id = ?",
        Int64(1),
    )

    # Optional single row (returns None if 0 rows)
    var maybe = db.query_opt[Product](
        "SELECT id, product_name, price, note FROM products WHERE id = ?",
        Int64(999),
    )

    # Single scalar value
    var total = db.query_scalar[Int64]("SELECT COUNT(*) FROM products")
    print(
        len(all_products),
        len(premium),
        by_name_one.name,
        len(names_and_prices),
        one.name,
        Bool(maybe),
        total,
    )
```

> **Note on `NULL` safety:** Decoding a SQL `NULL` into a non-`Optional` field raises a descriptive `SqliteError` (`SQLITE_MISMATCH`) and automatically destroys any fields already initialized in the partial struct before unwinding.

### 4. Streaming Rows & Zero-Copy Views

When scanning large result sets where materializing a full `List[T]` isn't needed, stream rows lazily with either `stmt.try_next()` (recommended—raises `SqliteError` directly on mid-scan failures) or `stmt.rows()` (followed by `stmt.check_error()` / `it.check()`).

Zero-copy views (`row.get_str(col)`, `row.get_bytes(col)`, `row.get_blob_bytes(col)`) tie their returned spans to the statement's borrow origin (preventing them from outliving statement finalization) and stay valid until the next `step()`, `reset()`, or statement drop—avoiding per-row `String` or `List[Byte]` heap allocations.

```mojo
from std.collections import List
from moqlite import ColumnType, Database, Null

def main() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE events ("
        " id INTEGER PRIMARY KEY,"
        " kind TEXT NOT NULL,"
        " payload BLOB"
        ");"
    )
    var blob: List[Byte] = [Byte(1), Byte(2), Byte(3)]
    _ = db.execute("INSERT INTO events (kind, payload) VALUES (?, ?)", "click", blob)
    _ = db.execute("INSERT INTO events (kind, payload) VALUES (?, ?)", "view", Null())

    # Option A: Direct error-propagating streaming with `try_next()`
    var stmt = db.prepare("SELECT id, kind, payload FROM events ORDER BY id")
    while case .some(row) = stmt.try_next():
        var id = row.get_int64(0)
        var kind = row.get_str(1)  # Zero-copy StringSpan

        if not row.is_null(2):
            var payload = row.get_blob_bytes(2)  # Zero-copy Span[Byte]
            print(id, kind, "blob bytes:", len(payload))
        else:
            # Typed lookup by column name is also supported
            var kind_owned = row.get[String]("kind")
            print(id, kind_owned, "type:", row.column_type(2))

    # Option B: `for row in stmt.rows():` + `stmt.check_error()`
    stmt.reset()
    for row in stmt.rows():
        print("row:", row.get_int64(0), row.get_str(1))
    stmt.check_error()
```

### 5. RAII Transactions, Nested Savepoints & Error Handling

`db.transaction(mode)` returns a linear RAII `Transaction` guard supporting `.deferred`, `.immediate` (default), and `.exclusive`. For nested transactions (or composable helper functions that may run inside an existing transaction), use `tx.savepoint("name")` / `db.savepoint("name")` / `sp.savepoint("nested")`, which return an RAII `Savepoint` guard that rolls back and releases on scope exit unless `sp^.release()` (or `sp^.commit()`) is called.

- Calling `tx^.commit()` or `tx^.rollback()` consumes `tx` (`deinit self`) and executes `COMMIT;` or `ROLLBACK;`.
- If `tx` goes out of scope without committing (for example, on an early return or raised error), `__deinit__` automatically executes `ROLLBACK;`.
- If `tx^.commit()` itself fails while the transaction remains open (for example, on `SQLITE_BUSY` or a deferred foreign-key violation), `commit()` rolls back the open transaction before raising the original `SqliteError`, so the connection is never left stuck in an uncommitted transaction.
- Every fallible operation raises a typed `SqliteError` capturing primary `code`, `extended_code`, `operation`, and `message` at the point of failure—so constraint details remain intact even after an RAII rollback resets SQLite's connection-level `errcode()`.

```mojo
from moqlite import Database, SQLITE_CONSTRAINT_UNIQUE, SqliteError

def transfer_funds(
    ref db: Database, from_id: Int64, to_id: Int64, amount: Int64
) raises:
    var tx = db.transaction(.immediate)
    _ = tx.execute(
        "UPDATE accounts SET balance = balance - ? WHERE id = ?",
        amount,
        from_id,
    )
    var remaining = tx.query_scalar[Int64](
        "SELECT balance FROM accounts WHERE id = ?", from_id
    )
    if remaining < 0:
        # Raising here drops `tx` -> automatic ROLLBACK!
        raise Error("insufficient funds")

    _ = tx.execute(
        "UPDATE accounts SET balance = balance + ? WHERE id = ?",
        amount,
        to_id,
    )
    tx^.commit()

def main() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE accounts ("
        " id INTEGER PRIMARY KEY,"
        " email TEXT UNIQUE NOT NULL,"
        " balance INTEGER NOT NULL"
        ");"
    )
    _ = db.execute(
        "INSERT INTO accounts (id, email, balance) VALUES (?, ?, ?)",
        Int64(1), "alice@example.com", Int64(100),
    )
    _ = db.execute(
        "INSERT INTO accounts (id, email, balance) VALUES (?, ?, ?)",
        Int64(2), "bob@example.com", Int64(50),
    )

    try:
        transfer_funds(db, Int64(1), Int64(2), Int64(500))
    except err:
        print("Transfer aborted (auto-rolled back):", err)

    # Inspecting structured SqliteError codes on constraint violations
    try:
        _ = db.execute(
            "INSERT INTO accounts (id, email, balance) VALUES (?, ?, ?)",
            Int64(3), "alice@example.com", Int64(0),
        )
    except err:
        if err.is_unique_violation():
            print(
                "Duplicate email rejected (extended code",
                err.extended_code,
                "==",
                SQLITE_CONSTRAINT_UNIQUE,
                "):",
                err.message,
            )
```

### 6. Custom Types (`ToSql` / `FromSql`), Dynamic `SqlValue` & Maintenance

Implement `ToSql` and/or `FromSql` on custom domain types to bind and decode them seamlessly everywhere (standalone queries, `Optional[T]`, `Tuple[...]`, and struct reflection), or use `SqlValue` for dynamic schemas.

```mojo
from moqlite import (
    CheckpointMode,
    Database,
    FromSql,
    SQLITE_MISMATCH,
    SqlValue,
    SqliteError,
    ToSql,
)

@fieldwise_init
struct Role(Copyable, Equatable, FromSql, Movable, ToSql):
    var name: String

    def to_sql(self) raises SqliteError -> SqlValue:
        return SqlValue.text(self.name.copy())

    @staticmethod
    def from_sql(val: SqlValue) raises SqliteError -> Role:
        if case .text(ref s) = val:
            return Role(s.copy())
        raise SqliteError.library("Role", String("expected TEXT"), code=SQLITE_MISMATCH)

def main() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE staff (id INTEGER PRIMARY KEY, role TEXT NOT NULL);")
    _ = db.execute("INSERT INTO staff (role) VALUES (?)", Role(String("admin")))

    # Decode custom type or dynamic SqlValue
    var r = db.query_scalar[Role]("SELECT role FROM staff WHERE id = 1")
    var dyn = db.query_scalar[SqlValue]("SELECT role FROM staff WHERE id = 1")
    print(r.name, dyn)

    # Snapshot in-memory DB to another Database via SQLite's online Backup API
    var copy_db = Database.open_in_memory()
    db.backup_to(copy_db)
    print("Table exists in backup:", copy_db.table_exists("staff"))
```

### 7. High-Throughput Hot Loops (Prepared Reuse & `SQLITE_STATIC`)

For maximum write/read throughput, prepare a `Statement` once outside the loop, wrap batch writes in a single `Transaction`, reuse the statement via `reset()`, and optionally use `unsafe_bind_text_static` / `unsafe_bind_blob_static` (`SQLITE_STATIC`) to avoid SQLite copying input buffers.

```mojo
from moqlite import Database

def main() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE readings ("
        " id INTEGER PRIMARY KEY,"
        " sensor TEXT NOT NULL,"
        " value REAL NOT NULL"
        ");"
    )

    var sensor = String("temp-rack-01")
    var tx = db.transaction(.immediate)
    var ins = db.prepare("INSERT INTO readings (sensor, value) VALUES (?, ?)")

    for i in range(50_000):
        ins.reset()
        ins.unsafe_bind_text_static(1, sensor)
        ins.bind_float64(2, 20.0 + Float64(i) * 0.01)
        ins.run()

    # IMPORTANT: keep static-bound buffers alive past `ins.run()` (ASAP destruction).
    _ = sensor^
    tx^.commit()

    # Zero-copy manual scan
    var q = db.prepare("SELECT sensor, value FROM readings")
    var total_bytes = 0
    var sum = 0.0
    while q.step():
        total_bytes += q.column_str(0).byte_length()
        sum += q.column_float64(1)
    print("Scanned bytes:", total_bytes, "sum:", sum)
```

> **Safety note for `unsafe_bind_*_static`:** Mojo's ASAP (as-soon-as-possible) destruction may destroy a local buffer immediately after its last reference. When using `unsafe_bind_text_static` or `unsafe_bind_blob_static`, explicitly keep the backing buffer alive until after `step()` / `run()` completes (e.g., `_ = buf^`), or use the safe `bind_text` / `bind_blob` (`SQLITE_TRANSIENT`) methods.

---

## Supported Type Mappings

| Mojo Type | SQLite Storage Class | Bind (`bind` / `bind_all` / `execute`) | Decode (`query_*` / `row.get[T]`) |
| --- | --- | :---: | :---: |
| `Int`, `Int64`, `Int32`, `Int16`, `Int8` | `INTEGER` | Yes | Yes |
| `UInt`, `UInt64`, `UInt32`, `UInt16`, `UInt8` | `INTEGER` | Yes (`UInt`/`UInt64 <= Int64.max`; rejects overflow with `SQLITE_MISMATCH`) | Yes (`>= 0` and within width; `UInt`/`UInt64 <= Int64.max`) |
| `Bool` | `INTEGER` (`0` / `1`) | Yes | Yes |
| `Float64`, `Float32` | `REAL` (or `INTEGER` on decode) | Yes | Yes |
| `String` | `TEXT` | Yes | Yes |
| `StaticString`, `StringSpan`, `StringLiteral` | `TEXT` | Yes (zero-alloc; `SQLITE_STATIC` for `StringLiteral` only, `SQLITE_TRANSIENT` for `StringSpan`/`StaticString`) | Zero-copy via `get_str` / `column_str` |
| `List[Byte]`, `Span[Byte, _]`, `ImmSpan[Byte, _]` | `BLOB` | Yes | `List[Byte]` (zero-copy via `get_blob_bytes` / `column_blob_bytes`) |
| `Optional[T]` (any supported `T`) | `T` or `NULL` | Yes | Yes |
| `Null`, `NoneType` (bare literal `None` fails; use `Null()` or `NoneType()`) | `NULL` | Yes | — |
| `SqlValue` | Any of the 5 storage classes | Yes | Yes (`row.get_value`, `query_all[SqlValue]`) |
| Custom `ToSql` / `FromSql` types | Defined by `to_sql()` / `from_sql()` | Yes (`ToSql`) | Yes (`FromSql`) |
| `Tuple[T0, T1, ...]` | Multi-column positional row | — | Yes (`query_*[Tuple[...]]`, `row.as_tuple`) |

> **Strict decoding & binding:** Typed decoding (`query_*`, `row.get[T]`, `as_struct*`, `as_tuple`) strictly validates column bounds (`SQLITE_RANGE`), SQLite storage class, and exact numeric min/max bounds (`SQLITE_MISMATCH`)—no silent `"abc" -> 0` coercion, narrowing truncation, or negative-to-unsigned wrap. `Float64`/`Float32` accept both `REAL` and `INTEGER` storage classes; `String` requires `TEXT` and `List[Byte]` requires `BLOB`. Dynamic or permissive reads remain available via `SqlValue` and low-level `Row.get_*` / `Statement.column_*` accessors.

---

## Benchmarks

Benchmark suite: [`tests/bench_sqlite.mojo`](tests/bench_sqlite.mojo) — **50,000 rows** in an in-memory SQLite database (`id INTEGER PRIMARY KEY`, `serial INTEGER`, `name TEXT`, `price REAL`).

Single run via `pixi run bench` on **Linux x86_64** (Ubuntu 24.04.5 LTS, Mojo `1.3.0 (421b1046)`, `libsqlite 3.55.0`, `-O3`):

| Workload (50,000 rows) | Time | Throughput | Per-Row Latency |
| --- | ---: | ---: | ---: |
| **Insert** (prepared reuse + `SQLITE_STATIC` + RAII tx) | **14.27 ms** | **3.50M rows/s** | ~285 ns/row |
| **Manual scan** (`step()` + `column_int64` + zero-copy `column_str`) | **5.97 ms** | **8.38M rows/s** | ~119 ns/row |
| **Positional reflection** (`query_all[BenchRow]`, owned `List[BenchRow]`) | **15.56 ms** | **3.21M rows/s** | ~311 ns/row |
| **By-name reflection** (`query_all_by_name[BenchRow]`, reordered columns) | **14.25 ms** | **3.51M rows/s** | ~285 ns/row |

Reproduce locally:

```bash
pixi run bench
```

### Why `moqlite` Is Fast

1. **Cached C-ABI function table (`_SqliteApi`)**: All 46 `sqlite3_*` symbols are resolved once per process into a lock-free atomic BSS cache for the default `libsqlite3` (and once per connection for custom `library_path`), then invoked via direct C function pointers (`def(*a: *T) thin abi("C") -> Ret`), eliminating per-call `dlsym` + dynamic linker lock overhead.
2. **Compile-time unrolled binding & decoding**: `bind_all(*args)` and struct reflection use `comptime for` + `reflect[T]`, emitting straight-line typed C calls with zero runtime type dispatch or boxing.
3. **One-time column map for by-name queries**: `query_all_by_name[T]` resolves SQL column names into a stack-allocated `Array[Int, field_count]` once on the first row—matching positional decoding throughput across 50,000 rows.
4. **In-place `MaybeUninit[T]` struct construction**: Fields are written directly into uninitialized struct storage without intermediate dictionaries, tuples, or default-construction + overwrite passes.
5. **Origin-tracked zero-copy views & `__accesses(...)` contracts**: `column_str`, `column_bytes`, `column_blob_bytes`, and their `Row` equivalents wrap SQLite's internal pointers directly in `StringSpan` / `ImmSpan[Byte, origin]` with zero allocation, while `__accesses(...)` contracts refine read/no-access exclusivity on `Statement`, `Row`, `RowIter`, and `MappedRowReader`.

---

## API Reference

All public symbols are re-exported from the top-level `moqlite` module:

### Core Types

| Type | Key Methods |
| --- | --- |
| `Database` | `open(url, options)`, `open_in_memory()`, `close()`, `exec(sql)`, `prepare(sql)`, `execute(sql, *args)`, `execute_struct`, `execute_many_structs`, `query_all[T]`, `query_all_by_name[T]`, `query_one[T]`, `query_one_by_name[T]`, `query_opt[T]`, `query_opt_by_name[T]`, `query_scalar[T]`, `transaction(mode)`, `savepoint(name)`, `begin_immediate()`, `commit()`, `rollback()`, `set_busy_timeout(ms)`, `vacuum()`, `optimize()`, `integrity_check()`, `table_exists(name)`, `wal_checkpoint(mode, db_name)`, `backup_to(dest, *, src_name, dest_name, pages_per_step=-1)`, `raw_handle()`, `interrupt_handle()`, `interrupt()`, `last_insert_rowid()`, `changes()`, `total_changes()`, `changes64()`, `total_changes64()`, `in_transaction()`, `errcode()`, `extended_errcode()`, `errmsg()`, `sqlite_version()` |
| `InterruptHandle` | `is_valid()`, `interrupt()` (`Defaultable, Equatable, TrivialRegisterPassable` handle returned by `Database.interrupt_handle()` for cross-thread `sqlite3_interrupt`) |
| `Transaction[origin]` | `commit()`, `rollback()`, `savepoint(name)`, `exec(sql)`, `prepare(sql)`, `execute(sql, *args)`, `execute_struct`, `execute_many_structs`, `query_all[T]`, `query_all_by_name[T]`, `query_one[T]`, `query_one_by_name[T]`, `query_opt[T]`, `query_opt_by_name[T]`, `query_scalar[T]`, `last_insert_rowid()`, `changes()`, `total_changes()`, `changes64()`, `total_changes64()`, `errcode()`, `extended_errcode()`, `errmsg()` |
| `Savepoint[origin]` | `release()`, `commit()`, `rollback()`, `savepoint(name)`, `exec(sql)`, `prepare(sql)`, `execute(sql, *args)`, `execute_struct`, `execute_many_structs`, `query_*`, `last_insert_rowid()`, `changes()`, `total_changes()`, `changes64()`, `total_changes64()`, `errcode()`, `extended_errcode()`, `errmsg()` |
| `Statement[origin]` | `reset()`, `clear_bindings()`, `parameter_count()`, `parameter_index(name)`, `is_readonly()`, `is_busy()`, `expanded_sql()`, `sql()`, `bind[T](idx, val)`, `bind_all(*args)`, `bind_named(name, val)`, `bind_struct(val, strict)`, `execute_many_structs(items, strict)`, `bind_int64`, `bind_int`, `bind_float64`, `bind_bool`, `bind_null`, `bind_text`, `bind_blob`, `bind_optional_int64`, `bind_optional_text`, `unsafe_bind_text_static`, `unsafe_bind_blob_static`, `step()`, `run()`, `try_next()`, `try_next_as[T]()`, `row()`, `rows()`, `rows_by_name[T]()`, `last_error()`, `check_error()`, `column_count()`, `column_name(col)`, `column_names()`, `column_type(col)`, `column_is_null(col)`, `column_value(col)`, `column_int64`, `column_int`, `column_float64`, `column_bool`, `column_str`, `column_bytes`, `column_text`, `column_blob_bytes`, `column_blob`, `column_optional_int64`, `column_optional_float64`, `column_optional_bool`, `column_optional_text`, `column_optional_blob`, `query_all[T]`, `query_all_by_name[T]`, `query_one[T]`, `query_one_by_name[T]`, `query_opt[T]`, `query_opt_by_name[T]`, `query_scalar[T]` |
| `Row[origin]` | `column_count()`, `column_type(col)`, `column_name(col)`, `column_index(name)`, `is_null(col)`, `get_int64`, `get_int`, `get_float64`, `get_bool`, `get_str`, `get_text`, `get_bytes`, `get_blob_bytes`, `get_blob`, `get_optional_int64`, `get_optional_float64`, `get_optional_bool`, `get_optional_text`, `get_value(col\|name)`, `get[T](col\|name)`, `as_tuple[T]()`, `as_struct[T]()`, `as_struct_by_name[T]()` |
| `RowIter` / `MappedRowReader` | Streaming row iterator (`stmt.rows()`, with `error()` / `check()`) and one-time column-mapped struct reader (`stmt.rows_by_name[T]()`, with `try_next()`) |
| `SqlValue` / `ToSql` / `FromSql` | Dynamic 5-class SQLite union (`null`, `integer`, `float`, `text`, `blob`) and opt-in conversion traits for custom Mojo types |
| `SqliteError` | Structured error (`Copyable, Equatable, Movable, Writable`; `code`, `extended_code`, `operation`, `message`) with `is_constraint()`, `is_unique_violation()`, `is_foreign_key_violation()`, `is_not_null_violation()`, `is_busy()`, `is_readonly()`, `is_misuse()`, `is_interrupt()`, `is_corrupt()` (`SQLITE_CORRUPT` only), `is_mismatch()`, `is_range()` |

### Configuration, Annotations & Constants

- **`OpenOptions`**: `read_only`, `create`, `uri`, `thread_mode`, `foreign_keys`, `busy_timeout_ms`, `journal_mode`, `synchronous`, `library_path`; presets `OpenOptions.read_only_defaults()` and `OpenOptions.in_memory_defaults()`.
- **`CheckpointResult`**: `log_frames`, `checkpointed_frames` returned by `Database.wal_checkpoint()`.
- **Enums**:
  - `TransactionMode`: `.deferred`, `.immediate`, `.exclusive`
  - `ThreadMode`: `.default`, `.no_mutex`, `.full_mutex`
  - `CheckpointMode`: `.passive`, `.full`, `.restart`, `.truncate`
  - `JournalMode`: `.delete`, `.truncate`, `.persist`, `.memory`, `.wal`, `.off`
  - `Synchronous`: `.off`, `.normal`, `.full`, `.extra`
  - `ColumnType`: `.integer`, `.float`, `.text`, `.blob`, `.null`
- **Annotations (`sql_attr`)**:
  - `@__annotation(sql_attr.column("sql_col_name"))` — map a struct field to a different SQL column name during by-name decoding and struct binding
  - `@__annotation(sql_attr.skip)` — exclude a `Defaultable` field from SQL decoding and struct binding
- **Null sentinel**: `Null()`
- **Result code constants**: `SQLITE_OK`, `SQLITE_ERROR`, `SQLITE_PERM`, `SQLITE_ABORT`, `SQLITE_BUSY`, `SQLITE_LOCKED`, `SQLITE_NOMEM`, `SQLITE_READONLY`, `SQLITE_INTERRUPT`, `SQLITE_IOERR`, `SQLITE_CORRUPT`, `SQLITE_FULL`, `SQLITE_CANTOPEN`, `SQLITE_SCHEMA`, `SQLITE_TOOBIG`, `SQLITE_CONSTRAINT`, `SQLITE_MISMATCH`, `SQLITE_MISUSE`, `SQLITE_AUTH`, `SQLITE_FORMAT`, `SQLITE_RANGE`, `SQLITE_NOTADB`, `SQLITE_ROW`, `SQLITE_DONE`, plus extended codes (`SQLITE_CONSTRAINT_UNIQUE`, `SQLITE_CONSTRAINT_PRIMARYKEY`, `SQLITE_CONSTRAINT_FOREIGNKEY`, `SQLITE_CONSTRAINT_NOTNULL`, `SQLITE_CONSTRAINT_CHECK`, `SQLITE_CONSTRAINT_TRIGGER`, `SQLITE_CONSTRAINT_ROWID`, `SQLITE_BUSY_RECOVERY`, `SQLITE_BUSY_SNAPSHOT`, `SQLITE_READONLY_RECOVERY`, `SQLITE_READONLY_CANTLOCK`, `SQLITE_READONLY_DBMOVED`)

---

## Development & Testing

```bash
git clone https://github.com/IbarraSamuel/moqlite.git
cd moqlite
pixi install

# Precompile package/moqlite.mojoc
pixi run precompile

# Run full core verification (tests, alloc_spy, mojoc consumer, compat audit, compile-fail, doc tests)
pixi run test-all

# Run sanitizers & pixi-build verification
pixi run test-asan
pixi run test-tsan
pixi run test-pixi-build

# Run optional moqlite-perno companion suite (tests, docs, mojoc, pixi-build, ASan, TSan)
pixi run -e perno test-perno-all

# Run throughput benchmarks
pixi run bench

# Format Mojo source & tests
pixi run format
```

### Project Layout

```text
moqlite/
├── .github/workflows/
│   ├── ci.yml                               # Format, core/perno matrices, sanitizers & conda verification
│   └── release.yml                          # Version/tag check, 3-platform build & OIDC prefix.dev upload
├── conda.recipe/
│   └── recipe.yaml                          # Core moqlite conda recipe (rattler-build)
├── moqlite_perno/                           # Optional async companion package (moqlite-perno)
│   ├── README.md
│   ├── pixi.toml
│   ├── conda.recipe/
│   │   └── recipe.yaml
│   └── moqlite_perno/
│       ├── __init__.mojo
│       ├── cancel.mojo
│       ├── database.mojo
│       ├── error.mojo
│       └── pool.mojo
├── src/
│   ├── __init__.mojo                        # Public package exports
│   ├── _compat/
│   │   └── __init__.mojo                    # Isolated private stdlib/compiler & atomic BSS slot helpers
│   ├── attr.mojo                            # @__annotation(sql_attr.column / sql_attr.skip)
│   ├── constants.mojo                       # SQLite constants, enums, OpenOptions, CheckpointResult, Null
│   ├── database.mojo                        # Database, InterruptHandle, RAII Transaction & Savepoint
│   ├── error.mojo                           # Structured SqliteError with primary & extended codes
│   ├── ffi.mojo                             # Cached 46-symbol _SqliteApi table & libsqlite3 loader
│   ├── row.mojo                             # Strict decoding, Row zero-copy view, Tuple & struct reflection
│   ├── statement.mojo                       # Statement binding, bind_struct, stepping, try_next & readers
│   └── value.mojo                           # Dynamic SqlValue union & ToSql/FromSql traits
├── tests/
│   ├── bench_sqlite.mojo                    # 50,000-row insert/scan/reflection benchmark
│   ├── compile_fail/                        # Negative compile-time safety fixtures & runner.mojo
│   ├── support/                             # alloc_spy.c, alloc_spy_guard.mojo, spoofed_types.mojo
│   ├── test_alloc_spy.mojo                  # Zero-allocation hot-loop verification
│   ├── test_core.mojo                       # Core FFI, lifecycle, WAL, maintenance & backup tests
│   ├── test_docs.mojo                       # README.md & moqlite_perno/README.md fenced snippet compiler
│   ├── test_ergonomics.mojo                 # Variadic bind, reflection, RowIter, RAII rollback/commit
│   ├── test_hardening.mojo                  # NUL/comment/bounds/corruption/leak-soak hardening tests
│   ├── test_mojoc_consumer.mojo             # Standalone core moqlite.mojoc consumer test
│   ├── test_mojoc_perno_consumer.mojo       # Standalone moqlite_perno.mojoc consumer test
│   ├── test_perno_async.mojo                # AsyncDatabase, AsyncPool, StopToken interrupt & DST tests
│   ├── test_reflection_and_ergonomics.mojo  # Extended reflection, Tuple, bind_struct & reset tests
│   ├── test_transactions_and_concurrency.mojo # Savepoints, auto-rollback, WAL concurrency & TSan tests
│   └── test_types_and_codec.mojo            # Strict numeric/storage-class codec & UTF-8/BLOB tests
├── CHANGELOG.md
├── LICENSE
├── pixi.toml
└── pixi.lock
```

---

## License

MIT License — see [LICENSE](LICENSE) for details.
