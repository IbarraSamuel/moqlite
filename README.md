# moqlite

High-performance, zero-`dlsym`-overhead SQLite3 library for Mojo with RAII transactions, variadic parameter binding, and compile-time struct reflection.

## Features

- **Zero per-call `dlsym` overhead**: All `sqlite3_*` C-ABI function pointers are resolved once on `Database.open()` into an internal function table (`_SqliteApi`), eliminating dynamic linker lock & lookup overhead in tight loops.
- **Ergonomic Mojo 1.3 APIs**:
  - **RAII Transactions**: `var tx = db.transaction(.immediate)` automatically rolls back on drop/error unless `tx^.commit()` is called.
  - **Variadic compile-time binding**: `db.execute(sql, a, b, c)` and `stmt.bind_all(a, b, c)` unroll heterogeneous parameter bindings at compile time with zero boxing (supports ints, floats, `Bool`, `String`, `StringSpan`, `List[Byte]`, `Optional[T]`, `Null`).
  - **Compile-time struct reflection**:
    - `db.query_all[T](sql, *args)` / `query_one[T]` / `query_opt[T]` decode rows positionally straight into `MaybeUninit[T]` with zero runtime column-name lookup.
    - `db.query_all_by_name[T](sql, *args)` resolves SQL column names once per prepared statement and supports `@__annotation(sql_attr.column("..."), sql_attr.skip)`.
  - **Streaming `Row` iterator**: `for row in stmt.rows():` with origin-tracked zero-copy `row.get_str(col)` / `row.get_bytes(col)` and typed `row.get[T](col)`.
- **Zero-abstraction fast paths**:
  - Reuse prepared statements via `stmt.reset()` + `stmt.clear_bindings()`.
  - Zero-copy `SQLITE_STATIC` bindings (`stmt.unsafe_bind_text_static`, `stmt.unsafe_bind_blob_static`).
  - Origin-bound zero-copy column reads (`stmt.column_str`, `stmt.column_bytes`, `stmt.column_blob_bytes`).

## Quickstart

```mojo
from moqlite import Database, TransactionMode

@fieldwise_init
struct User(Copyable, Movable):
    var id: Int64
    var name: String

def main() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL);")

    var tx = db.transaction(TransactionMode.immediate)
    _ = db.execute("INSERT INTO users (name) VALUES (?)", "Alice")
    _ = db.execute("INSERT INTO users (name) VALUES (?)", "Bob")
    tx^.commit()

    var users = db.query_all[User]("SELECT id, name FROM users ORDER BY id")
    for u in users:
        print(u.id, u.name)
```

## Running Tests & Benchmarks

```bash
pixi run tests
pixi run bench
```
