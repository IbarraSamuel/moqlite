# `moqlite-perno` (`moqlite_perno`)

Optional async SQLite3 companion package for [`moqlite`](../README.md), powered by [`perno`](https://github.com/IbarraSamuel/perno) (`v1.3.2`) `Io.io_blocking` offload and cooperative `StopToken` -> `sqlite3_interrupt` cancellation.

Core `moqlite` (`src/moqlite/`) has zero dependency on `perno`.

## Key Design Invariants

- **Zero extra runtime threads**: Every SQLite operation marshals through a stack-allocated request struct passed to a non-capturing `BlockingWorkFn` via `io.io_blocking`, working uniformly across `FiberIo[DefaultProactor]`, `FiberIo[SimProactor]` (`perno.sim_run`), and `AnyIo` (`perno-web`).
- **`ThreadMode.no_mutex` + pinned sync state**: Connections are opened with `ThreadMode.no_mutex` and serialized by heap-allocated, non-movable `perno.AsyncMutex` / `perno.AsyncSemaphore` primitives wrapped in atomic-refcounted `Send & Sync` handles (`AsyncDatabase`, `AsyncPool`).
- **UAF-free cooperative cancellation**: When a `StopToken` is passed, `moqlite_perno` registers a `StopCallbackNode` that sets an atomic stop flag before invoking `sqlite3_interrupt`. Even when stop fires mid-operation, the fiber waits unconditionally for `io.io_blocking` to finish and calls `unregister_callback` (spin-waiting for any concurrent foreign callback) before unwinding its stack frame or releasing its mutex/permit.
- **Closure-scoped transactions off the reactor thread**: `transaction` / `write_transaction` run `BEGIN`, your closure, and `COMMIT` (or error `ROLLBACK`) inside a single `io.io_blocking` call so `Transaction.__deinit__` never blocks a P-core shard. Do not call `db.commit()` or `db.rollback()` manually inside the closure.
- **WAL-optimized `AsyncPool`**: 1 serialized writer (`AsyncMutex`) + `N` read-only readers (`AsyncSemaphore`, `SQLITE_OPEN_READONLY`, `PRAGMA query_only = ON`). The writer opens first so file creation and WAL pragmas execute before readers connect.
- **`:memory:` collapse**: `AsyncPool` determines `:memory:` collapse authoritatively from SQLite's `PRAGMA database_list;` (`main` file `""` or `NULL`). For `:memory:`, `sqlite::memory:`, `file::memory:`, `file:<name>?mode=memory&cache=shared`, percent-encoded equivalents (e.g. `file:%3Amemory%3A`, `file:<name>?mode=memor%79`, `?%6dode=memory`), and empty-path private temporary databases (`""`, `"   "`, `file:`, `file:?cache=shared`), `AsyncPool` gracefully collapses to a single shared connection (`pool.is_memory() == True`, `pool.reader_count() == 0`) so readers and writers share the same schema. (Note: SQLite rejects `file:///:memory:` and `file://localhost/:memory:` with `SQLITE_CANTOPEN (14)` because it treats `/:memory:` as a literal root path, so those are not collapsed.)
- **Always call `close(io)`**: Dropping the last handle falls back to `Database.__deinit__` (`sqlite3_close_v2`), whereas `close(io)` explicitly drains active operations and closes all handles off the reactor thread (idempotent and never cancelled).

## Caveats

- **`PRAGMA query_only = ON`**: Read-only pool readers enforce `SQLITE_OPEN_READONLY` and `PRAGMA query_only = ON`, which rejects SQL writes, though SQLite's `sqlite3_backup_step` API is not blocked by `query_only`.
- **`EagerIo` limitation**: `EagerIo.async_op` rejects `StopAwareSender` (`AsyncMutex.lock` / `AsyncSemaphore.acquire_permit`) with `IoError.CONCURRENCY_UNAVAILABLE` when contended. `moqlite_perno` uses lock-free `try_lock_guard()` / `try_acquire_permit()` fast paths for uncontended ops, but full async contention requires a concurrent `Io` (`FiberIo[DefaultProactor]`, `FiberIo[SimProactor]`, or `AnyIo` wrapping one).
- **`SimProactor` vs `DefaultProactor`**: Under `perno.sim_run`, `SimProactor.submit_blocking` executes `work_fn` synchronously on the simulation fiber's thread (default 64 KiB stack; use `CoreShard[SimProactor]` + `FiberExecutor.run_fiber(..., usable_stack_bytes=FIBER_STACK_MEDIUM_BYTES)` for deeper SQLite CTE stacks). DST exercises async scheduling, virtual delays, contention, pre-cancelled `StopToken`s, and `AnyIo`; live mid-query preemption via `sqlite3_interrupt` requires `DefaultProactor`.
- **CRITICAL — Mojo `1.3.0` ASAP `StopSource` lifetime**: `StopToken` holds a non-owning pointer to `StopSource`'s internal state. Under Mojo `1.3.0`'s ASAP destroyer, a `StopSource` can be destroyed right after `var tok = src.token()`, causing a use-after-free segfault! Always anchor `_ = stop_source` *after* all calls using `tok` (and after `TimeoutStopGuard.disarm(io.worker())`) have completed.
- **CRITICAL — Mojo `1.3.0` + `perno.IoGroup.spawn` ASAP `db` / `pool` lifetime**: If a spawned closure captures `{imm db}` or `{imm pool}` and the parent does not touch `db`/`pool` *after* `grp.join_all_raising(io)`, Mojo `1.3.0`'s ASAP destroyer can drop the handle right after `grp.spawn(...)`, freeing `_AsyncDbState` / `_AsyncPoolState` and closing `sqlite3*` before child fibers execute (causing use-after-free / `SQLITE_MISUSE (21)`). Prefer passing `db.copy()` / `pool.copy()` as the `IoGroup.spawn` move argument (keeps refcount `>= 1` until the child finishes), or anchor `_ = db` / `_ = pool` after `grp.join_all_raising(io)`.

## Installation (Pixi)

Prebuilt `.mojoc` packages for `moqlite-perno` (along with `moqlite` and `perno`) are published on [`https://prefix.dev/mojo-forge`](https://prefix.dev/mojo-forge) for `osx-arm64`, `linux-64`, and `linux-aarch64`:

```toml
[workspace]
channels = ["https://prefix.dev/max", "https://prefix.dev/mojo-forge", "https://prefix.dev/conda-forge"]
platforms = ["osx-arm64", "linux-64", "linux-aarch64"]

[dependencies]
mojo = "==1.3.0"
moqlite-perno = ">=1.3.0,<1.4"
```

`pixi install` resolves `moqlite`, `perno`, and `libsqlite >=3.40` automatically.

## Examples

### Quickstart (`AsyncDatabase` + Closure Transaction)

```mojo
from moqlite_perno import AsyncDatabase, Database, TransactionMode
from perno import FiberIo, run
from perno.spi import DefaultProactor


def entry(mut io: FiberIo[DefaultProactor]) raises -> Int:
    var db = AsyncDatabase.open_in_memory(io)
    db.exec(io, "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT);")
    _ = db.execute(io, "INSERT INTO items (name) VALUES (?);", "alpha")

    var bonus: Int64 = 10

    def tx_body(conn: Database) raises {imm bonus} -> Int64:
        _ = conn.execute("INSERT INTO items (name) VALUES (?);", "beta")
        return conn.query_scalar[Int64]("SELECT COUNT(*) FROM items;") + bonus

    var total = db.transaction(io, TransactionMode.immediate, tx_body)
    db.close(io)
    return Int(total)


def main() raises:
    var total = run(entry)
    print("total:", total)
```

### WAL `AsyncPool` with Concurrent Readers (`IoGroup`)

```mojo
from std.tempfile import NamedTemporaryFile
from moqlite_perno import AsyncPool, AsyncPoolConfig
from perno import FiberIo, IoGroup, run
from perno.spi import DefaultProactor


def main() raises:
    var tmp = NamedTemporaryFile(suffix=".db")
    var path = tmp.name.copy()

    def entry(mut io: FiberIo[DefaultProactor]) raises {imm path} -> Int64:
        var cfg = AsyncPoolConfig(reader_count=2)
        var pool = AsyncPool.open(io, path, cfg)
        pool.exec(io, "CREATE TABLE kv (k INTEGER PRIMARY KEY, v INTEGER);")
        _ = pool.execute(io, "INSERT INTO kv (k, v) VALUES (?, ?);", 1, 42)

        var grp = IoGroup.for_io(io)

        def reader(
            mut cio: FiberIo[DefaultProactor], var p: AsyncPool
        ) raises -> None:
            var v = p.query_scalar[Int64](
                cio, "SELECT v FROM kv WHERE k = ?;", 1
            )
            if v != 42:
                raise Error("unexpected value")

        grp.spawn(io, pool.copy(), reader)
        grp.spawn(io, pool.copy(), reader)
        grp.join_all_raising(io)

        var count = pool.query_scalar[Int64](io, "SELECT COUNT(*) FROM kv;")
        pool.close(io)
        return count

    var count = run(entry)
    print("rows:", count)
    _ = tmp
```

### Cooperative Cancellation (`StopSource` + `TimeoutStopGuard`)

```mojo
from moqlite_perno import AsyncDatabase, AsyncSqliteError
from perno import Duration, FiberIo, StopSource, TimeoutStopGuard, run
from perno.spi import DefaultProactor


def entry(mut io: FiberIo[DefaultProactor]) raises -> Bool:
    var db = AsyncDatabase.open_in_memory(io)
    var stop_src = StopSource()
    var tok = stop_src.token()
    _ = stop_src.request_stop(io.worker())

    var cancelled = False
    try:
        db.exec(io, "SELECT 1;", stop_token=tok)
    except e:
        cancelled = e.is_stopped() or e.is_cancelled()

    var outer_src = StopSource()
    var timeout_guard = TimeoutStopGuard()
    _ = timeout_guard.arm(io.worker(), Duration.ms(25), outer_src.token())
    # Pass timeout_guard.token() (combined deadline + outer stop token).
    db.exec(io, "SELECT 1;", stop_token=timeout_guard.token())
    timeout_guard.disarm(io.worker())
    # CRITICAL: anchor StopSource past every use of its token!
    _ = outer_src
    _ = stop_src

    db.close(io)
    return cancelled


def main() raises:
    var cancelled = run(entry)
    print("cancelled:", cancelled)
```

### `AnyIo` & `perno.sim_run` Deterministic Simulation

```mojo
from moqlite_perno import AsyncDatabase
from perno import FiberIo, sim_run
from perno.spi import AnyIo, SimProactor


def fetch_answer(mut io: AnyIo, db: AsyncDatabase) raises -> Int64:
    return db.query_scalar[Int64](io, "SELECT 40 + 2;")


def sim_entry(mut io: FiberIo[SimProactor]) raises -> Int64:
    var aio = AnyIo.from_io(io)
    var db = AsyncDatabase.open_in_memory(aio)
    var ans = fetch_answer(aio, db)
    db.close(aio)
    return ans


def main() raises:
    var res = sim_run(sim_entry)
    print("answer:", res.value, "zero_leaks:", res.zero_leaks)
```
