"""Standalone consumer test against isolated `moqlite.mojoc` + `moqlite_perno.mojoc` + `perno.mojoc`."""

from std.testing import assert_equal, assert_false, assert_true

from moqlite_perno import (
    AsyncDatabase,
    AsyncPool,
    AsyncPoolConfig,
    AsyncSqliteError,
    Database,
    OpenOptions,
    SQLITE_INTERRUPT,
    SQLITE_MISUSE,
    SendInterruptHandle,
    TransactionMode,
)
from perno import (
    Duration,
    FiberIo,
    Runtime,
    RuntimeConfig,
    StopSource,
    TimeoutStopGuard,
    sim_run,
)
from perno.spi import AnyIo, DefaultProactor, SimFaultConfig, SimProactor


def _run_with_any_io(mut aio: AnyIo) raises -> Int64:
    var db = AsyncDatabase.open_in_memory(aio)
    db.exec(aio, "CREATE TABLE kv (id INTEGER PRIMARY KEY, v INTEGER);")
    _ = db.execute(
        aio, "INSERT INTO kv (id, v) VALUES (?, ?)", Int64(1), Int64(21)
    )

    def tx_body(conn: Database) raises -> Int64:
        _ = conn.execute(
            "INSERT INTO kv (id, v) VALUES (?, ?)", Int64(2), Int64(21)
        )
        return conn.query_scalar[Int64]("SELECT SUM(v) FROM kv")

    var total = db.transaction(aio, TransactionMode.immediate, tx_body)

    def count_rows(conn: Database) raises -> Int64:
        return conn.query_scalar[Int64]("SELECT COUNT(*) FROM kv")

    var via_conn = db.with_connection(aio, count_rows)
    assert_equal(via_conn, Int64(2))
    db.close(aio)
    return total


def _sim_entry(mut io: FiberIo[SimProactor]) raises -> Int64:
    var aio = AnyIo.from_io(io)
    return _run_with_any_io(aio)


def _rt_entry(mut io: FiberIo[DefaultProactor]) raises -> None:
    var pool = AsyncPool.open(
        io, "sqlite:file::memory:", AsyncPoolConfig(reader_count=2)
    )
    assert_true(pool.is_memory())
    assert_equal(pool.reader_count(), 0)
    pool.exec(io, "CREATE TABLE t (x INTEGER);")

    def write_body(conn: Database) raises -> Int64:
        _ = conn.execute("INSERT INTO t (x) VALUES (?)", Int64(7))
        return conn.query_scalar[Int64]("SELECT SUM(x) FROM t")

    var v = pool.write_transaction(io, TransactionMode.immediate, write_body)
    assert_equal(v, Int64(7))

    var outer_src = StopSource()
    var guard_tok = TimeoutStopGuard()
    _ = guard_tok.arm(io.worker(), Duration.ms(500), outer_src.token())
    var got = pool.query_scalar[Int64](
        io, "SELECT SUM(x) FROM t", stop_token=guard_tok.token()
    )
    guard_tok.disarm(io.worker())
    _ = outer_src
    assert_equal(got, Int64(7))

    # Verify re-exported OpenOptions compiles cleanly.
    var _opts = OpenOptions.in_memory_defaults()
    pool.close(io)

    var closed_err = False
    try:
        pool.exec(io, "SELECT 1")
    except err:
        closed_err = True
        assert_true(err.is_sqlite())
        if case .some(ref se) = err.sqlite_error():
            assert_equal(se.code, Int32(SQLITE_MISUSE))
    assert_true(closed_err)


def main() raises:
    # Verify re-exported core constants and SendInterruptHandle.
    assert_equal(SQLITE_INTERRUPT, 9)
    assert_equal(SQLITE_MISUSE, 21)
    var empty_handle = SendInterruptHandle()
    assert_false(empty_handle.is_valid())

    # 1. Deterministic simulation via AnyIo.
    var sim_res = sim_run(
        _sim_entry,
        seed=42,
        faults=SimFaultConfig(sched_shuffle_pct=50),
    )
    assert_true(sim_res.zero_leaks)
    assert_equal(sim_res.open_fds, 0)
    assert_equal(sim_res.value, Int64(42))

    # 2. Real DefaultProactor runtime: AsyncPool + TimeoutStopGuard + write_transaction.
    var rt_cm = Runtime[DefaultProactor](RuntimeConfig(num_p_shards=2))
    with rt_cm as rt:
        rt.run_fiber(_rt_entry)

    print("OK: moqlite_perno.mojoc consumer passed.")
