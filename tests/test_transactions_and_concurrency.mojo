"""Transaction modes, error preservation, WAL concurrency, busy_timeout, and pure-Mojo pthread/TSan tests."""

from std.atomic import Atomic, Ordering
from std.collections import Array
from std.ffi import c_int, external_call
from std.memory import MutPointer
from std.os import getenv, remove
from std.os.path import exists
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_true,
)
from std.time import perf_counter_ns

from moqlite import (
    Database,
    InterruptHandle,
    JournalMode,
    OpenOptions,
    SQLITE_BUSY,
    SQLITE_CONSTRAINT,
    SQLITE_CONSTRAINT_FOREIGNKEY,
    SQLITE_CONSTRAINT_UNIQUE,
    SQLITE_INTERRUPT,
    SQLITE_LOCKED,
    SqliteError,
    Synchronous,
    ThreadMode,
    TransactionMode,
)


def _temp_dir_prefix() -> String:
    var raw = getenv("TMPDIR", "/tmp")
    if raw.byte_length() == 0:
        return String("/tmp")
    return String(raw.rstrip("/"))


def _temp_db_path(tag: StaticString) -> String:
    var tmp_dir = _temp_dir_prefix()
    var pid = Int(external_call["getpid", c_int]())
    return String(t"{tmp_dir}/moqlite_tx_{pid}_{tag}.db")


def _temp_so_path(tag: StaticString) -> String:
    var tmp_dir = _temp_dir_prefix()
    var pid = Int(external_call["getpid", c_int]())
    if exists("/System/Library/Frameworks"):
        return String(t"{tmp_dir}/moqlite_tx_{pid}_{tag}.dylib")
    return String(t"{tmp_dir}/moqlite_tx_{pid}_{tag}.so")


def _cleanup_file(path: String):
    if exists(path):
        try:
            remove(path)
        except:
            pass


def _cleanup_db_files(path: String):
    for suffix in ["", "-wal", "-shm"]:
        _cleanup_file(String(t"{path}{suffix}"))


def _find_conda_sqlite_lib() raises -> String:
    var prefix = getenv("CONDA_PREFIX", "")
    if prefix.byte_length() > 0:
        var linux_so = String(t"{prefix}/lib/libsqlite3.so.0")
        if exists(linux_so):
            return linux_so^
        var mac_dylib = String(t"{prefix}/lib/libsqlite3.dylib")
        if exists(mac_dylib):
            return mac_dylib^
    raise Error("CONDA_PREFIX libsqlite3 shared library not found")


def _copy_sqlite_lib(dest: String) raises:
    var src = _find_conda_sqlite_lib()
    _cleanup_file(dest)
    var data: List[Byte]
    with open(src, "r") as fin:
        data = fin.read_bytes()
    with open(dest, "w") as fout:
        fout.write_bytes(Span(data))
    if not exists(dest):
        raise Error(String(t"failed to copy {src} to {dest}"))


# --- 1. Transactions, OR ROLLBACK error preservation, FK commit rollback, quoted savepoints ---


def _or_rollback_in_tx(ref db: Database) raises SqliteError:
    var tx = db.transaction(.immediate)
    _ = tx.execute("INSERT OR ROLLBACK INTO uq (email) VALUES ('dup@x.com')")
    tx^.commit()


def _or_rollback_in_nested_sp(ref db: Database) raises SqliteError:
    var tx = db.transaction(.immediate)
    var sp = tx.savepoint("nested_or_rb")
    _ = sp.execute("INSERT OR ROLLBACK INTO uq (email) VALUES ('dup@x.com')")
    sp^.release()
    tx^.commit()


def _deferred_fk_fail(ref db: Database) raises SqliteError:
    var tx = db.transaction(.deferred)
    _ = tx.execute("INSERT INTO fk_child (pid) VALUES (999)")
    tx^.commit()


def test_transaction_modes_and_auto_rollback_error_preservation() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE uq (id INTEGER PRIMARY KEY, email TEXT UNIQUE NOT NULL);"
        "CREATE TABLE fk_parent (id INTEGER PRIMARY KEY);"
        "CREATE TABLE fk_child ("
        " id INTEGER PRIMARY KEY,"
        " pid INTEGER REFERENCES fk_parent(id) DEFERRABLE INITIALLY DEFERRED"
        ");"
        "CREATE TABLE keep (v TEXT);"
    )
    _ = db.execute("INSERT INTO uq (email) VALUES ('dup@x.com')")

    # Exercise deferred, immediate, and exclusive commit paths.
    var modes = List[TransactionMode]()
    modes.append(TransactionMode.deferred)
    modes.append(TransactionMode.immediate)
    modes.append(TransactionMode.exclusive)
    for m in modes:
        var tx = db.transaction(m)
        _ = tx.execute("INSERT INTO keep (v) VALUES ('ok')")
        tx^.commit()
        assert_false(db.in_transaction())
    assert_equal(db.query_scalar[Int64]("SELECT COUNT(*) FROM keep"), Int64(3))

    # INSERT OR ROLLBACK inside Transaction preserves error & leaves autocommit active.
    var caught_tx = False
    try:
        _or_rollback_in_tx(db)
    except err:
        caught_tx = True
        assert_equal(err.code, Int32(SQLITE_CONSTRAINT))
        assert_equal(err.extended_code, Int32(SQLITE_CONSTRAINT_UNIQUE))
        assert_true("UNIQUE constraint failed" in err.message)
    assert_true(caught_tx)
    assert_false(db.in_transaction())
    assert_equal(db.errcode(), Int32(SQLITE_CONSTRAINT))
    assert_true("UNIQUE constraint failed" in db.errmsg())

    # INSERT OR ROLLBACK inside nested Savepoint preserves error & rolls back outer tx cleanly.
    var caught_sp = False
    try:
        _or_rollback_in_nested_sp(db)
    except err:
        caught_sp = True
        assert_equal(err.code, Int32(SQLITE_CONSTRAINT))
        assert_equal(err.extended_code, Int32(SQLITE_CONSTRAINT_UNIQUE))
        assert_true("UNIQUE constraint failed" in err.message)
    assert_true(caught_sp)
    assert_false(db.in_transaction())
    assert_equal(db.errcode(), Int32(SQLITE_CONSTRAINT))
    assert_true("UNIQUE constraint failed" in db.errmsg())

    # Deferred FK failure at COMMIT rolls back cleanly.
    var caught_fk = False
    try:
        _deferred_fk_fail(db)
    except err:
        caught_fk = True
        assert_equal(err.code, Int32(SQLITE_CONSTRAINT))
        assert_equal(err.extended_code, Int32(SQLITE_CONSTRAINT_FOREIGNKEY))
    assert_true(caught_fk)
    assert_false(db.in_transaction())
    assert_equal(
        db.query_scalar[Int64]("SELECT COUNT(*) FROM fk_child"), Int64(0)
    )

    # Savepoint drop-rollback and quoted / SQL-injection-like name.
    var tx2 = db.transaction()
    _ = tx2.execute("INSERT INTO keep (v) VALUES ('outer')")
    var sp_bad = tx2.savepoint('a"b; DROP TABLE keep; --')
    _ = sp_bad.execute("INSERT INTO keep (v) VALUES ('dropped')")
    _ = sp_bad^  # drop without release() rolls back inner savepoint only
    tx2^.commit()
    assert_equal(db.query_scalar[Int64]("SELECT COUNT(*) FROM keep"), Int64(4))


# --- 2. WAL multi-connection snapshot + SQLITE_BUSY / busy_timeout ---


def _run_wal_rw_and_busy(db_path: String) raises:
    var w = Database.open(db_path)
    w.exec("CREATE TABLE log (id INTEGER PRIMARY KEY, v INTEGER);")
    _ = w.execute("INSERT INTO log (v) VALUES (10)")

    var r = Database.open(db_path)
    # Concurrent reader holds snapshot across writer commit.
    var rtx = r.transaction(.deferred)
    assert_equal(rtx.query_scalar[Int64]("SELECT SUM(v) FROM log"), Int64(10))

    var wtx = w.transaction(.immediate)
    _ = wtx.execute("INSERT INTO log (v) VALUES (20)")
    wtx^.commit()

    # Reader still sees old snapshot (10).
    assert_equal(rtx.query_scalar[Int64]("SELECT SUM(v) FROM log"), Int64(10))
    rtx^.commit()
    # After snapshot ends, reader sees committed write (30).
    assert_equal(r.query_scalar[Int64]("SELECT SUM(v) FROM log"), Int64(30))

    # Immediate SQLITE_BUSY with set_busy_timeout(0) and Int32.min - 1.
    var excl = w.transaction(.exclusive)
    _ = excl.execute("INSERT INTO log (v) VALUES (40)")

    r.set_busy_timeout(0)
    var t0 = perf_counter_ns()
    var caught_busy0 = False
    try:
        _ = r.execute("INSERT INTO log (v) VALUES (99)")
    except err:
        caught_busy0 = True
        assert_true(err.is_busy())
        assert_equal(err.code, Int32(SQLITE_BUSY))
    var elapsed_ms0 = (perf_counter_ns() - t0) / 1_000_000
    assert_true(caught_busy0)
    assert_true(elapsed_ms0 < 250)

    r.set_busy_timeout(Int(Int32.min) - 1)
    var t1 = perf_counter_ns()
    var caught_busy_neg = False
    try:
        _ = r.execute("INSERT INTO log (v) VALUES (100)")
    except err:
        caught_busy_neg = True
        assert_true(err.is_busy())
        assert_equal(err.code, Int32(SQLITE_BUSY))
    var elapsed_ms1 = (perf_counter_ns() - t1) / 1_000_000
    assert_true(caught_busy_neg)
    assert_true(elapsed_ms1 < 250)

    excl^.rollback()
    r^.close()
    w^.close()


def test_wal_multi_connection_reader_writer_and_busy_timeout() raises:
    var db_path = _temp_db_path("wal_rw_busy")
    _cleanup_db_files(db_path)
    try:
        _run_wal_rw_and_busy(db_path)
    finally:
        _cleanup_db_files(db_path)


# --- 3. 16-thread cold-start _SqliteApi barrier race (8 default + 8 RTLD.LOCAL alt.so) ---


struct _ColdStartArg:
    var barrier_ptr: Int
    var total_threads: Int
    var use_alt_lib: Int
    var alt_lib_path_ptr: Int
    var ok: Int

    def __init__(out self):
        self.barrier_ptr = 0
        self.total_threads = 0
        self.use_alt_lib = 0
        self.alt_lib_path_ptr = 0
        self.ok = 0


def _cold_start_worker(
    arg: MutPointer[_ColdStartArg, MutUntrackedOrigin],
) abi("C") -> Optional[MutPointer[Byte, MutUntrackedOrigin]]:
    var barrier = MutPointer[Atomic[Int], MutUntrackedOrigin](
        unsafe_from_address=arg[].barrier_ptr
    )
    _ = barrier[].fetch_add[ordering=Ordering.acquire_release](1)
    while barrier[].load[ordering=Ordering.acquire]() < arg[].total_threads:
        pass

    try:
        var opts = OpenOptions.in_memory_defaults()
        if arg[].use_alt_lib != 0:
            var p = MutPointer[String, MutUntrackedOrigin](
                unsafe_from_address=arg[].alt_lib_path_ptr
            )
            opts.library_path = p[].copy()

        var db = Database.open(":memory:", opts)
        db.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT);")
        var st = db.prepare("INSERT INTO t (v) VALUES (?)")
        if st.sql() != "INSERT INTO t (v) VALUES (?)":
            return None
        st.bind_all("hello")
        st.run()
        if db.changes64() != Int64(1) or db.total_changes64() != Int64(1):
            return None

        var dst = Database.open(
            ":memory:",
            OpenOptions(
                journal_mode=JournalMode.memory,
                synchronous=Synchronous.off,
                library_path=opts.library_path.copy(),
            ),
        )
        db.backup_to(dst, pages_per_step=1)
        if dst.query_scalar[Int64]("SELECT COUNT(*) FROM t") != Int64(1):
            return None
        _ = st^
        dst^.close()
        db^.close()
        arg[].ok = 1
    except:
        arg[].ok = 0
    return None


def _run_cold_start_race(alt_so: String) raises:
    comptime NTHREADS = 16
    var barrier = Atomic[Int](0)
    var tids = Array[UInt64, NTHREADS](fill=UInt64(0))
    var args = Array[_ColdStartArg, NTHREADS](uninitialized=True)
    var alt_copy = alt_so.copy()

    var barrier_addr = Int(
        Pointer(to=barrier).unsafe_origin_cast[MutUntrackedOrigin]()
    )
    var alt_addr = Int(
        Pointer(to=alt_copy).unsafe_origin_cast[MutUntrackedOrigin]()
    )

    for i in range(NTHREADS):
        args[i] = _ColdStartArg()
        args[i].barrier_ptr = barrier_addr
        args[i].total_threads = NTHREADS
        args[i].use_alt_lib = 1 if i >= 8 else 0
        args[i].alt_lib_path_ptr = alt_addr

    var fn_ptr = _cold_start_worker
    var null_attr = Optional[MutPointer[Byte, MutUntrackedOrigin]](None)
    var null_ret = Optional[
        MutPointer[
            Optional[MutPointer[Byte, MutUntrackedOrigin]], MutUntrackedOrigin
        ]
    ](None)

    for i in range(NTHREADS):
        var rc = external_call["pthread_create", c_int](
            tids.unsafe_ptr().unsafe_offset(i),
            null_attr,
            fn_ptr,
            args.unsafe_ptr()
            .unsafe_offset(i)
            .unsafe_origin_cast[MutUntrackedOrigin](),
        )
        assert_equal(Int(rc), 0)

    for i in range(NTHREADS):
        var rc = external_call["pthread_join", c_int](tids[i], null_ret)
        assert_equal(Int(rc), 0)

    # Anchor buffers past pthread_join and assert every thread succeeded.
    for i in range(NTHREADS):
        assert_equal(args[i].ok, 1)
    assert_equal(barrier.load[ordering=Ordering.acquire](), NTHREADS)
    _ = alt_copy


def test_tsan_16_thread_cold_start_api_race() raises:
    var alt_so = _temp_so_path("cold_start_alt")
    _copy_sqlite_lib(alt_so)
    try:
        _run_cold_start_race(alt_so)
    finally:
        _cleanup_file(alt_so)


# --- 4. 16-thread shared WAL file ---


struct _WalWorkerArg:
    var db_path_ptr: Int
    var barrier_ptr: Int
    var total_threads: Int
    var worker_id: Int
    var ok: Int

    def __init__(out self):
        self.db_path_ptr = 0
        self.barrier_ptr = 0
        self.total_threads = 0
        self.worker_id = 0
        self.ok = 0


def _wal_shared_worker(
    arg: MutPointer[_WalWorkerArg, MutUntrackedOrigin],
) abi("C") -> Optional[MutPointer[Byte, MutUntrackedOrigin]]:
    var barrier = MutPointer[Atomic[Int], MutUntrackedOrigin](
        unsafe_from_address=arg[].barrier_ptr
    )
    _ = barrier[].fetch_add[ordering=Ordering.acquire_release](1)
    while barrier[].load[ordering=Ordering.acquire]() < arg[].total_threads:
        pass

    var db_path = MutPointer[String, MutUntrackedOrigin](
        unsafe_from_address=arg[].db_path_ptr
    )
    try:
        var db = Database.open(db_path[], OpenOptions(busy_timeout_ms=10_000))
        for i in range(5):
            var tx = db.transaction(.immediate)
            var sp = tx.savepoint("sp_w")
            _ = sp.execute(
                "INSERT INTO shared (tid, seq) VALUES (?, ?)",
                Int64(arg[].worker_id),
                Int64(i),
            )
            sp^.release()
            tx^.commit()
            _ = db.query_scalar[Int64]("SELECT COUNT(*) FROM shared")
            try:
                _ = db.wal_checkpoint(.passive)
            except err:
                if err.code != Int32(SQLITE_BUSY) and err.code != Int32(
                    SQLITE_LOCKED
                ):
                    return None
        db^.close()
        arg[].ok = 1
    except:
        arg[].ok = 0
    return None


def _run_shared_wal_16_threads(db_path: String) raises:
    var init_db = Database.open(db_path)
    init_db.exec(
        "CREATE TABLE shared (id INTEGER PRIMARY KEY, tid INTEGER, seq"
        " INTEGER);"
    )
    init_db^.close()

    comptime NTHREADS = 16
    var barrier = Atomic[Int](0)
    var path_copy = db_path.copy()
    var tids = Array[UInt64, NTHREADS](fill=UInt64(0))
    var args = Array[_WalWorkerArg, NTHREADS](uninitialized=True)

    var barrier_addr = Int(
        Pointer(to=barrier).unsafe_origin_cast[MutUntrackedOrigin]()
    )
    var path_addr = Int(
        Pointer(to=path_copy).unsafe_origin_cast[MutUntrackedOrigin]()
    )

    for i in range(NTHREADS):
        args[i] = _WalWorkerArg()
        args[i].db_path_ptr = path_addr
        args[i].barrier_ptr = barrier_addr
        args[i].total_threads = NTHREADS
        args[i].worker_id = i

    var fn_ptr = _wal_shared_worker
    var null_attr = Optional[MutPointer[Byte, MutUntrackedOrigin]](None)
    var null_ret = Optional[
        MutPointer[
            Optional[MutPointer[Byte, MutUntrackedOrigin]], MutUntrackedOrigin
        ]
    ](None)

    for i in range(NTHREADS):
        var rc = external_call["pthread_create", c_int](
            tids.unsafe_ptr().unsafe_offset(i),
            null_attr,
            fn_ptr,
            args.unsafe_ptr()
            .unsafe_offset(i)
            .unsafe_origin_cast[MutUntrackedOrigin](),
        )
        assert_equal(Int(rc), 0)

    for i in range(NTHREADS):
        var rc = external_call["pthread_join", c_int](tids[i], null_ret)
        assert_equal(Int(rc), 0)

    for i in range(NTHREADS):
        assert_equal(args[i].ok, 1)
    _ = path_copy

    var verify_db = Database.open(db_path)
    assert_equal(
        verify_db.query_scalar[Int64]("SELECT COUNT(*) FROM shared"),
        Int64(NTHREADS * 5),
    )
    verify_db^.close()


def test_tsan_16_thread_shared_wal_file() raises:
    var db_path = _temp_db_path("shared_wal_16")
    _cleanup_db_files(db_path)
    try:
        _run_shared_wal_16_threads(db_path)
    finally:
        _cleanup_db_files(db_path)


# --- 5. Cross-thread InterruptHandle.interrupt() on recursive CTE ---


struct _InterruptArg:
    var handle: InterruptHandle
    var started_ptr: Int
    var done_ptr: Int

    def __init__(out self):
        self.handle = InterruptHandle()
        self.started_ptr = 0
        self.done_ptr = 0


def _interrupt_worker(
    arg: MutPointer[_InterruptArg, MutUntrackedOrigin],
) abi("C") -> Optional[MutPointer[Byte, MutUntrackedOrigin]]:
    var started = MutPointer[Atomic[Int], MutUntrackedOrigin](
        unsafe_from_address=arg[].started_ptr
    )
    var done = MutPointer[Atomic[Int], MutUntrackedOrigin](
        unsafe_from_address=arg[].done_ptr
    )
    while started[].load[ordering=Ordering.acquire]() == 0:
        _ = external_call["usleep", c_int](UInt32(1000))
    _ = external_call["usleep", c_int](UInt32(20_000))
    if done[].load[ordering=Ordering.acquire]() == 0:
        arg[].handle.interrupt()
    return None


def _run_cte_expect_interrupt(
    ref db: Database, mut started: Atomic[Int]
) raises -> Bool:
    try:
        return _run_cte_inner(db, started)
    except err:
        assert_equal(err.code, Int32(SQLITE_INTERRUPT))
        return err.is_interrupt()


def _run_cte_inner(
    ref db: Database, mut started: Atomic[Int]
) raises SqliteError -> Bool:
    started.store[ordering=Ordering.release](1)
    _ = db.query_scalar[Int64](
        "WITH RECURSIVE cnt(x) AS ("
        " SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 100000000"
        ") SELECT SUM(x) FROM cnt"
    )
    return False


def test_cross_thread_interrupt_handle_recursive_cte() raises:
    var modes = List[ThreadMode]()
    modes.append(ThreadMode.default)
    modes.append(ThreadMode.no_mutex)
    modes.append(ThreadMode.full_mutex)

    var null_attr = Optional[MutPointer[Byte, MutUntrackedOrigin]](None)
    var null_ret = Optional[
        MutPointer[
            Optional[MutPointer[Byte, MutUntrackedOrigin]], MutUntrackedOrigin
        ]
    ](None)

    for mode in modes:
        for _ in range(5):
            var db = Database.open(
                ":memory:",
                OpenOptions(
                    thread_mode=mode,
                    journal_mode=JournalMode.memory,
                    synchronous=Synchronous.off,
                ),
            )
            var started = Atomic[Int](0)
            var done = Atomic[Int](0)
            var arg = _InterruptArg()
            arg.handle = db.interrupt_handle()
            arg.started_ptr = Int(
                Pointer(to=started).unsafe_origin_cast[MutUntrackedOrigin]()
            )
            arg.done_ptr = Int(
                Pointer(to=done).unsafe_origin_cast[MutUntrackedOrigin]()
            )

            var tid: UInt64 = 0
            var fn_ptr = _interrupt_worker
            var rc = external_call["pthread_create", c_int](
                Pointer(to=tid),
                null_attr,
                fn_ptr,
                Pointer(to=arg).unsafe_origin_cast[MutUntrackedOrigin](),
            )
            assert_equal(Int(rc), 0)

            var interrupted = _run_cte_expect_interrupt(db, started)
            done.store[ordering=Ordering.release](1)

            # Strictly join background thread BEFORE db^.close()!
            var jrc = external_call["pthread_join", c_int](tid, null_ret)
            assert_equal(Int(jrc), 0)
            assert_true(interrupted)
            assert_equal(db.query_scalar[Int64]("SELECT 123"), Int64(123))
            _ = arg
            db^.close()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
