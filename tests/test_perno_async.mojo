"""Comprehensive async `moqlite_perno` tests: `AsyncDatabase`, `AsyncPool`, URI collapse, 4-shard close race, `StopToken`/`TimeoutStopGuard` CTE interrupt, `AnyIo`, and `perno.sim_run` DST."""

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.memory import MutPointer, Pointer
from std.os import getenv, mkdir, remove, rmdir
from std.os.path import exists
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_true,
)

from moqlite_perno import (
    AsyncDatabase,
    AsyncPool,
    AsyncPoolConfig,
    AsyncSqliteError,
    Database,
    SQLITE_CANTOPEN,
    SQLITE_INTERRUPT,
    SQLITE_MISUSE,
    TransactionMode,
    sql_attr,
)
from perno import (
    Duration,
    FiberIo,
    IoError,
    IoGroup,
    Runtime,
    RuntimeConfig,
    StopSource,
    StopToken,
    TimeoutStopGuard,
    run,
    sim_run,
)
from perno.spi import AnyIo, DefaultProactor, SimFaultConfig, SimProactor


def _temp_dir_prefix() -> String:
    var raw = getenv("TMPDIR", "/tmp")
    if raw.byte_length() == 0:
        return String("/tmp")
    return String(raw.rstrip("/"))


def _temp_dir_path(tag: StaticString) -> String:
    var tmp_dir = _temp_dir_prefix()
    var pid = Int(external_call["getpid", c_int]())
    return String(t"{tmp_dir}/moqlite_perno_{pid}_{tag}")


def _cleanup_file(path: String):
    if exists(path):
        try:
            remove(path)
        except:
            pass


def _cleanup_db_files(path: String):
    for suffix in ["", "-wal", "-shm"]:
        _cleanup_file(String(t"{path}{suffix}"))


def _make_dir(path: String) raises:
    if not exists(path):
        mkdir(path)


def _cleanup_dir(path: String):
    if exists(path):
        try:
            rmdir(path)
        except:
            pass


@fieldwise_init
struct Widget(Copyable, Equatable, Movable):
    var id: Int64

    @__annotation(sql_attr.column("widget_name"))
    var name: String


# --- 1. AsyncDatabase CRUD, all 7 query_*, with_connection, transaction, close ---


def _run_async_db_crud(
    mut io: FiberIo[DefaultProactor], db_path: String
) raises:
    var urls = List[String]()
    urls.append(String(":memory:"))
    urls.append(db_path.copy())

    for idx in range(len(urls)):
        var db = AsyncDatabase.open_in_memory(
            io
        ) if idx == 0 else AsyncDatabase.open(io, urls[idx])
        assert_false(db.is_closed())
        db.exec(
            io,
            (
                "CREATE TABLE widgets ("
                " id INTEGER PRIMARY KEY,"
                " widget_name TEXT NOT NULL"
                ");"
            ),
        )
        assert_equal(
            db.execute(
                io,
                "INSERT INTO widgets (id, widget_name) VALUES (?, ?)",
                Int64(1),
                "w1",
            ),
            Int64(1),
        )
        assert_equal(
            db.execute_struct(
                io,
                (
                    "INSERT INTO widgets (id, widget_name) VALUES (:id,"
                    " :widget_name)"
                ),
                Widget(2, String("w2")),
            ),
            Int64(1),
        )
        var batch = List[Widget]()
        batch.append(Widget(3, String("w3")))
        batch.append(Widget(4, String("w4")))
        assert_equal(
            db.execute_many_structs(
                io,
                (
                    "INSERT INTO widgets (id, widget_name) VALUES (:id,"
                    " :widget_name)"
                ),
                Span(batch),
            ),
            Int64(2),
        )

        # All 7 query_* methods
        var all_w = db.query_all[Widget](
            io, "SELECT id, widget_name FROM widgets ORDER BY id"
        )
        assert_equal(len(all_w), 4)
        var all_n = db.query_all_by_name[Widget](
            io, "SELECT widget_name, id FROM widgets ORDER BY id"
        )
        assert_equal(len(all_n), 4)
        assert_equal(all_n[3].name, "w4")
        var one_w = db.query_one[Widget](
            io, "SELECT id, widget_name FROM widgets WHERE id = ?", Int64(2)
        )
        assert_equal(one_w.name, "w2")
        var one_n = db.query_one_by_name[Widget](
            io, "SELECT widget_name, id FROM widgets WHERE id = ?", Int64(3)
        )
        assert_equal(one_n.id, Int64(3))
        assert_true(
            Bool(
                db.query_opt[Widget](
                    io,
                    "SELECT id, widget_name FROM widgets WHERE id = ?",
                    Int64(1),
                )
            )
        )
        assert_false(
            Bool(
                db.query_opt_by_name[Widget](
                    io,
                    "SELECT widget_name, id FROM widgets WHERE id = ?",
                    Int64(99),
                )
            )
        )
        assert_equal(
            db.query_scalar[Int64](io, "SELECT COUNT(*) FROM widgets"), Int64(4)
        )

        # with_connection receives immutable Database.
        def inspect_conn(conn: Database) raises -> Int64:
            return conn.query_scalar[Int64]("SELECT MAX(id) FROM widgets")

        assert_equal(db.with_connection(io, inspect_conn), Int64(4))

        # Transaction commit and error rollback.
        def tx_commit(conn: Database) raises -> Int64:
            _ = conn.execute(
                "INSERT INTO widgets (id, widget_name) VALUES (5, 'w5')"
            )
            return conn.query_scalar[Int64]("SELECT COUNT(*) FROM widgets")

        assert_equal(
            db.transaction(io, TransactionMode.immediate, tx_commit), Int64(5)
        )

        def tx_fail(conn: Database) raises -> Int64:
            _ = conn.execute(
                "INSERT INTO widgets (id, widget_name) VALUES (6, 'rolled')"
            )
            raise Error("boom rollback")

        var rolled = False
        try:
            _ = db.transaction(io, TransactionMode.immediate, tx_fail)
        except:
            rolled = True
        assert_true(rolled)
        assert_equal(
            db.query_scalar[Int64](io, "SELECT COUNT(*) FROM widgets"),
            Int64(5),
        )

        var ckpt = db.wal_checkpoint(io, .passive)
        if idx == 0:
            assert_equal(ckpt.log_frames, Int32(-1))
            assert_equal(ckpt.checkpointed_frames, Int32(-1))
        else:
            assert_true(ckpt.log_frames >= Int32(0))
            assert_true(ckpt.checkpointed_frames >= Int32(0))

        # Idempotent double close + post-close SQLITE_MISUSE.
        db.close(io)
        assert_true(db.is_closed())
        db.close(io)
        var post_err = False
        try:
            db.exec(io, "SELECT 1")
        except err:
            post_err = True
            if case .some(ref se) = err.sqlite_error():
                assert_equal(se.code, Int32(SQLITE_MISUSE))
        assert_true(post_err)


def test_async_database_crud_and_tx() raises:
    var dir_path = _temp_dir_path("crud")
    var db_path = String(t"{dir_path}/async.db")
    _cleanup_db_files(db_path)
    _cleanup_dir(dir_path)
    _make_dir(dir_path)
    try:

        def entry(
            mut io: FiberIo[DefaultProactor],
        ) raises {imm db_path} -> None:
            _run_async_db_crud(io, db_path)

        run(entry)
    finally:
        _cleanup_db_files(db_path)
        _cleanup_dir(dir_path)


# --- 2. AsyncPool concurrent WAL readers, io.scope(), URI collapse matrix ---


def _run_pool_and_uri_matrix(
    mut io: FiberIo[DefaultProactor], dir_path: String
) raises:
    var db_path = String(t"{dir_path}/pool.db")
    var pool = AsyncPool.open(io, db_path, AsyncPoolConfig(reader_count=4))
    assert_false(pool.is_memory())
    assert_equal(pool.reader_count(), 4)

    pool.exec(io, "CREATE TABLE kv (k INTEGER PRIMARY KEY, v INTEGER);")
    _ = pool.execute(io, "INSERT INTO kv (k, v) VALUES (1, 100), (2, 200)")

    # Concurrent readers via IoGroup.for_io(io) passing pool.copy().
    var grp = IoGroup.for_io(io)

    def reader_task(
        mut cio: FiberIo[DefaultProactor], var p: AsyncPool
    ) raises -> None:
        var s = p.query_scalar[Int64](cio, "SELECT SUM(v) FROM kv")
        if s != Int64(300):
            raise Error("unexpected sum")

    for _ in range(8):
        grp.spawn(io, pool.copy(), reader_task)
    grp.join_all_raising(io)

    # Also test io.scope().
    with io.scope() as sgrp:
        for _ in range(4):
            sgrp[].spawn(io, pool.copy(), reader_task)
        sgrp[].join_all_raising(io)

    # Readers enforce PRAGMA query_only == 1 and reject writes.
    def check_reader_ro(conn: Database) raises -> Int64:
        var qo = conn.query_scalar[Int64]("PRAGMA query_only;")
        var failed = False
        try:
            _ = conn.execute("INSERT INTO kv (k, v) VALUES (9, 9)")
        except:
            failed = True
        if not failed:
            raise Error("reader allowed write")
        return qo

    assert_equal(pool.with_reader(io, check_reader_ro), Int64(1))

    # write_transaction commit & rollback.
    def wt_ok(conn: Database) raises -> Int64:
        _ = conn.execute("INSERT INTO kv (k, v) VALUES (3, 300)")
        return conn.query_scalar[Int64]("SELECT SUM(v) FROM kv")

    assert_equal(
        pool.write_transaction(io, TransactionMode.immediate, wt_ok), Int64(600)
    )

    def wt_fail(conn: Database) raises -> Int64:
        _ = conn.execute("INSERT INTO kv (k, v) VALUES (4, 400)")
        raise Error("abort")

    var caught_wt = False
    try:
        _ = pool.write_transaction(io, TransactionMode.immediate, wt_fail)
    except:
        caught_wt = True
    assert_true(caught_wt)
    assert_equal(
        pool.query_scalar[Int64](io, "SELECT SUM(v) FROM kv"), Int64(600)
    )

    var ckpt = pool.wal_checkpoint(io, .truncate)
    assert_true(ckpt.log_frames >= Int32(0))
    pool.close(io)

    # URI collapse matrix (PRAGMA database_list; authoritative check).
    var mem_uris = List[String]()
    mem_uris.append(String(":memory:"))
    mem_uris.append(String("sqlite::memory:"))
    mem_uris.append(String("file::memory:"))
    mem_uris.append(String("sqlite:file::memory:"))
    mem_uris.append(String(t"file:{dir_path}/m_nul?mode=memor%79%00"))
    for u in mem_uris:
        var mp = AsyncPool.open(io, u, AsyncPoolConfig(reader_count=3))
        assert_true(mp.is_memory())
        assert_equal(mp.reader_count(), 0)
        mp.close(io)

    # Last-wins: file:<dir>/m_rwc?mode=memory&mode=rwc -> NOT memory!
    var rwc_uri = String(t"file:{dir_path}/m_rwc?mode=memory&mode=rwc")
    var rwc_pool = AsyncPool.open(io, rwc_uri, AsyncPoolConfig(reader_count=2))
    assert_false(rwc_pool.is_memory())
    assert_equal(rwc_pool.reader_count(), 2)

    def check_qo(conn: Database) raises -> Int64:
        return conn.query_scalar[Int64]("PRAGMA query_only;")

    assert_equal(rwc_pool.with_reader(io, check_qo), Int64(1))
    rwc_pool.close(io)

    # file:///:memory: -> SQLITE_CANTOPEN (14).
    var bad_uri = False
    try:
        var _p = AsyncPool.open(
            io, "file:///:memory:", AsyncPoolConfig(reader_count=2)
        )
    except err:
        bad_uri = True
        if case .some(ref se) = err.sqlite_error():
            assert_equal(se.code, Int32(SQLITE_CANTOPEN))
    assert_true(bad_uri)

    # reader_count == 0 -> SQLITE_MISUSE (21).
    var bad_rc = False
    try:
        var _p2 = AsyncPool.open(
            io, ":memory:", AsyncPoolConfig(reader_count=0)
        )
    except err:
        bad_rc = True
        if case .some(ref se) = err.sqlite_error():
            assert_equal(se.code, Int32(SQLITE_MISUSE))
    assert_true(bad_rc)

    # Fake `main` / `database_list` tables must NOT fool PRAGMA database_list collapse.
    var trick_path = String(t"{dir_path}/main_trick.db")
    var trick_init = AsyncDatabase.open(io, trick_path)
    trick_init.exec(
        io,
        (
            "CREATE TABLE main (seq INTEGER, name TEXT, file TEXT);"
            "CREATE TABLE database_list (seq INTEGER, name TEXT, file TEXT);"
            "INSERT INTO database_list VALUES (0, 'main', '');"
        ),
    )
    trick_init.close(io)
    var trick_pool = AsyncPool.open(
        io, String(t"file:{trick_path}"), AsyncPoolConfig(reader_count=2)
    )
    assert_false(trick_pool.is_memory())
    assert_equal(trick_pool.reader_count(), 2)
    trick_pool.close(io)


def test_async_pool_wal_readers_and_uri_collapse() raises:
    var dir_path = _temp_dir_path("pool_uri")
    _cleanup_db_files(String(t"{dir_path}/pool.db"))
    _cleanup_db_files(String(t"{dir_path}/m_rwc"))
    _cleanup_db_files(String(t"{dir_path}/m_nul"))
    _cleanup_db_files(String(t"{dir_path}/main_trick.db"))
    _cleanup_dir(dir_path)
    _make_dir(dir_path)
    try:

        def entry(
            mut io: FiberIo[DefaultProactor],
        ) raises {imm dir_path} -> None:
            _run_pool_and_uri_matrix(io, dir_path)

        run(entry)
    finally:
        _cleanup_db_files(String(t"{dir_path}/pool.db"))
        _cleanup_db_files(String(t"{dir_path}/m_rwc"))
        _cleanup_db_files(String(t"{dir_path}/m_nul"))
        _cleanup_db_files(String(t"{dir_path}/main_trick.db"))
        _cleanup_dir(dir_path)


# --- 3. 4-shard close() race ---


def _run_4shard_close_race_for_url(url: String) raises:
    var raw_io_canceled_errs = Atomic[Int](0)
    var other_errs = Atomic[Int](0)

    var rt_cm = Runtime[DefaultProactor](RuntimeConfig(num_p_shards=4))
    with rt_cm as rt:
        # Open and seed schema on shard 0.
        var holder = List[AsyncPool]()
        var holder_ptr = Int(
            Pointer(to=holder).unsafe_origin_cast[MutUntrackedOrigin]()
        )
        var url_copy = url.copy()

        def init_fn(
            mut io: FiberIo[DefaultProactor],
        ) raises {imm url_copy, imm holder_ptr} -> None:
            var p = AsyncPool.open(
                io, url_copy, AsyncPoolConfig(reader_count=3)
            )
            p.exec(io, "CREATE TABLE race (id INTEGER PRIMARY KEY, v INTEGER);")
            var hp = MutPointer[List[AsyncPool], MutUntrackedOrigin](
                unsafe_from_address=holder_ptr
            )
            hp[].append(p.copy())
            _ = p

        rt.run_fiber(init_fn)

        var pool = holder[0].copy()
        var canceled_ptr = Int(
            Pointer(to=raw_io_canceled_errs).unsafe_origin_cast[
                MutUntrackedOrigin
            ]()
        )
        var other_ptr = Int(
            Pointer(to=other_errs).unsafe_origin_cast[MutUntrackedOrigin]()
        )

        def shard_fn(
            mut io: FiberIo[DefaultProactor],
            shard_idx: Int,
            stop: StopToken,
        ) raises {imm pool, imm canceled_ptr, imm other_ptr} -> None:
            var c_err = MutPointer[Atomic[Int], MutUntrackedOrigin](
                unsafe_from_address=canceled_ptr
            )
            var o_err = MutPointer[Atomic[Int], MutUntrackedOrigin](
                unsafe_from_address=other_ptr
            )
            if shard_idx < 3:
                for i in range(40):
                    try:
                        _ = pool.execute(
                            io,
                            "INSERT INTO race (v) VALUES (?)",
                            Int64(shard_idx * 100 + i),
                        )
                        _ = pool.query_scalar[Int64](
                            io, "SELECT COUNT(*) FROM race"
                        )
                    except err:
                        if case .some(io_e) = err.io_error():
                            if io_e == IoError.CANCELED:
                                _ = c_err[].fetch_add[
                                    ordering=Ordering.relaxed
                                ](1)
                            else:
                                _ = o_err[].fetch_add[
                                    ordering=Ordering.relaxed
                                ](1)
                        elif case .some(ref se) = err.sqlite_error():
                            if se.code != Int32(SQLITE_MISUSE):
                                _ = o_err[].fetch_add[
                                    ordering=Ordering.relaxed
                                ](1)
                        else:
                            _ = o_err[].fetch_add[ordering=Ordering.relaxed](1)
            else:
                var grp = IoGroup.for_io(io)

                def closer(
                    mut cio: FiberIo[DefaultProactor], var p: AsyncPool
                ) raises -> None:
                    p.close(cio)

                grp.spawn(io, pool.copy(), closer)
                grp.spawn(io, pool.copy(), closer)
                grp.join_all_raising(io)

        rt.run_on_all_shards(shard_fn)
        _ = pool
        _ = holder
        _ = url_copy

    assert_equal(raw_io_canceled_errs.load[ordering=Ordering.acquire](), 0)
    assert_equal(other_errs.load[ordering=Ordering.acquire](), 0)


def test_async_pool_4shard_close_race() raises:
    var dir_path = _temp_dir_path("close_race")
    var db_path = String(t"{dir_path}/race.db")
    _cleanup_db_files(db_path)
    _cleanup_dir(dir_path)
    _make_dir(dir_path)
    try:
        _run_4shard_close_race_for_url(String("sqlite:file::memory:"))
        _run_4shard_close_race_for_url(db_path)
    finally:
        _cleanup_db_files(db_path)
        _cleanup_dir(dir_path)


# --- 4. StopToken & TimeoutStopGuard CTE interrupt on DefaultProactor ---


def _interrupt_rt_entry(mut io: FiberIo[DefaultProactor]) raises -> None:
    var cte = String(
        "WITH RECURSIVE cnt(x) AS ("
        " SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 100000000"
        ") SELECT SUM(x) FROM cnt"
    )

    # AsyncDatabase: pre-cancelled StopSource + live TimeoutStopGuard CTE interrupt.
    var db = AsyncDatabase.open_in_memory(io)
    var stop_src = StopSource()
    var tok = stop_src.token()
    _ = stop_src.request_stop(io.worker())
    var pre_stopped = False
    try:
        db.exec(io, "SELECT 1", stop_token=tok)
    except err:
        pre_stopped = err.is_stopped()
    _ = stop_src
    assert_true(pre_stopped)

    var outer_src = StopSource()
    var guard_db = TimeoutStopGuard()
    _ = guard_db.arm(io.worker(), Duration.ms(30), outer_src.token())
    var db_interrupted = False
    try:
        _ = db.query_scalar[Int64](io, cte, stop_token=guard_db.token())
    except err:
        db_interrupted = err.is_interrupted()
    guard_db.disarm(io.worker())
    _ = outer_src
    assert_true(db_interrupted)
    assert_equal(db.query_scalar[Int64](io, "SELECT 123"), Int64(123))
    db.close(io)

    # AsyncPool: pre-cancelled StopSource + live TimeoutStopGuard CTE interrupt.
    var pool = AsyncPool.open(
        io, "sqlite:file::memory:", AsyncPoolConfig(reader_count=2)
    )
    var stop_src2 = StopSource()
    var tok2 = stop_src2.token()
    _ = stop_src2.request_stop(io.worker())
    var pre_stopped_pool = False
    try:
        pool.exec(io, "SELECT 1", stop_token=tok2)
    except err:
        pre_stopped_pool = err.is_stopped()
    _ = stop_src2
    assert_true(pre_stopped_pool)

    var outer_src2 = StopSource()
    var guard_pool = TimeoutStopGuard()
    _ = guard_pool.arm(io.worker(), Duration.ms(30), outer_src2.token())
    var pool_interrupted = False
    try:
        _ = pool.query_scalar[Int64](io, cte, stop_token=guard_pool.token())
    except err:
        pool_interrupted = err.is_interrupted()
    guard_pool.disarm(io.worker())
    _ = outer_src2
    assert_true(pool_interrupted)
    assert_equal(pool.query_scalar[Int64](io, "SELECT 123"), Int64(123))
    pool.close(io)


def test_stop_token_and_timeout_guard_cte_interrupt() raises:
    var rt_cm = Runtime[DefaultProactor](RuntimeConfig(num_p_shards=2))
    with rt_cm as rt:
        rt.run_fiber(_interrupt_rt_entry)


# --- 5. AnyIo + perno.sim_run DST ---


def _any_io_mem_workflow(mut aio: AnyIo) raises -> Int64:
    var db = AsyncDatabase.open_in_memory(aio)
    db.exec(aio, "CREATE TABLE sim_t (id INTEGER PRIMARY KEY, v INTEGER);")
    _ = db.execute(aio, "INSERT INTO sim_t (id, v) VALUES (1, 10), (2, 32)")
    var total = db.query_scalar[Int64](aio, "SELECT SUM(v) FROM sim_t")
    db.close(aio)
    return total


def _sim_mem_entry(mut io: FiberIo[SimProactor]) raises -> Int64:
    var aio = AnyIo.from_io(io)
    return _any_io_mem_workflow(aio)


def test_any_io_and_sim_run_dst() raises:
    var dir_path = _temp_dir_path("sim_dst")
    _cleanup_dir(dir_path)
    _make_dir(dir_path)
    try:
        var seeds = List[UInt64]()
        seeds.append(UInt64(1))
        seeds.append(UInt64(42))
        seeds.append(UInt64(1337))

        for seed in seeds:
            var res_mem = sim_run(
                _sim_mem_entry,
                seed=seed,
                faults=SimFaultConfig(sched_shuffle_pct=50),
            )
            assert_true(res_mem.zero_leaks)
            assert_equal(res_mem.open_fds, 0)
            assert_equal(res_mem.value, Int64(42))

            var db_path = String(t"{dir_path}/sim_{seed}.db")
            _cleanup_db_files(db_path)

            def sim_pool_entry(
                mut io: FiberIo[SimProactor],
            ) raises {imm db_path} -> Int64:
                var pool = AsyncPool.open(
                    io, db_path, AsyncPoolConfig(reader_count=3)
                )
                pool.exec(
                    io, "CREATE TABLE p (id INTEGER PRIMARY KEY, v INTEGER);"
                )
                _ = pool.execute(io, "INSERT INTO p (id, v) VALUES (1, 50)")

                # Pre-cancelled StopToken under DST.
                var stop_src = StopSource()
                var tok = stop_src.token()
                _ = stop_src.request_stop(io.worker())
                var stopped = False
                try:
                    _ = pool.query_scalar[Int64](
                        io, "SELECT SUM(v) FROM p", stop_token=tok
                    )
                except err:
                    stopped = err.is_stopped()
                _ = stop_src
                if not stopped:
                    raise Error("expected stopped under DST")

                var grp = IoGroup.for_io(io)

                def sim_reader(
                    mut cio: FiberIo[SimProactor], var p: AsyncPool
                ) raises -> None:
                    var aio = AnyIo.from_io(cio)
                    var v = p.query_scalar[Int64](aio, "SELECT SUM(v) FROM p")
                    if v != Int64(50):
                        raise Error("unexpected DST sum")

                for _ in range(4):
                    grp.spawn(io, pool.copy(), sim_reader)
                grp.join_all_raising(io)
                var got = pool.query_scalar[Int64](io, "SELECT SUM(v) FROM p")
                pool.close(io)
                return got

            try:
                var res_pool = sim_run(
                    sim_pool_entry,
                    seed=seed,
                    faults=SimFaultConfig(sched_shuffle_pct=50),
                )
                assert_true(res_pool.zero_leaks)
                assert_equal(res_pool.open_fds, 0)
                assert_equal(res_pool.value, Int64(50))
            finally:
                _cleanup_db_files(db_path)
    finally:
        _cleanup_dir(dir_path)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
