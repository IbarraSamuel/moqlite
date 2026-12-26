"""Core `moqlite` tests: `Database`, `OpenOptions`, `Statement`, types, reuse, blobs, and named bindings."""

from std.ffi import c_int, external_call
from std.os import getenv, remove
from std.os.path import exists, realpath
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)

from moqlite import (
    Database,
    JournalMode,
    Null,
    OpenOptions,
    SQLITE_AUTH,
    SQLITE_CANTOPEN,
    SQLITE_CONSTRAINT,
    SQLITE_CONSTRAINT_FOREIGNKEY,
    SQLITE_CONSTRAINT_NOTNULL,
    SQLITE_CONSTRAINT_UNIQUE,
    SQLITE_CORRUPT,
    SQLITE_FORMAT,
    SQLITE_INTERRUPT,
    SQLITE_IOERR,
    SQLITE_MISMATCH,
    SQLITE_MISUSE,
    SQLITE_NOTADB,
    SQLITE_RANGE,
    SQLITE_READONLY,
    SQLITE_SCHEMA,
    SqliteError,
    Synchronous,
)


def _temp_dir_prefix() -> String:
    var raw = getenv("TMPDIR", "/tmp")
    if raw.byte_length() == 0:
        return String("/tmp")
    return String(raw.rstrip("/"))


def _temp_db_path(tag: StaticString) -> String:
    var tmp_dir = _temp_dir_prefix()
    var pid = Int(external_call["getpid", c_int]())
    return String(t"{tmp_dir}/moqlite_{pid}_{tag}.db")


def _cleanup_db_files(path: String):
    for suffix in ["", "-wal", "-shm"]:
        try:
            remove(String(t"{path}{suffix}"))
        except:
            pass


def test_open_options_and_version() raises:
    var db = Database.open_in_memory()
    assert_true(db.sqlite_version().byte_length() > 0)
    assert_false(db.in_transaction())

    var opts = OpenOptions(
        foreign_keys=True,
        busy_timeout_ms=2000,
        journal_mode=JournalMode.memory,
        synchronous=Synchronous.off,
    )
    var db2 = Database.open("sqlite::memory:", opts)
    var fk = db2.query_scalar[Int64]("PRAGMA foreign_keys;")
    assert_equal(fk, Int64(1))


def test_types_blobs_and_zero_copy_reads() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE items ("
        " id INTEGER PRIMARY KEY,"
        " title TEXT NOT NULL,"
        " price REAL NOT NULL,"
        " active INTEGER NOT NULL,"
        " payload BLOB,"
        " note TEXT"
        ");"
    )

    var raw_blob: List[Byte] = [Byte(0xDE), Byte(0xAD), Byte(0xBE), Byte(0xEF)]
    var ins = db.prepare(
        "INSERT INTO items (title, price, active, payload, note)"
        " VALUES (?, ?, ?, ?, ?)"
    )
    var title = String("Ray-Ban")
    ins.unsafe_bind_text_static(1, title)
    ins.bind_float64(2, 199.5)
    ins.bind_bool(3, True)
    ins.unsafe_bind_blob_static(4, Span(raw_blob))
    ins.bind_null(5)
    ins.run()
    # Keep static-bound buffers alive until after `ins.run()` completes.
    _ = title^
    _ = raw_blob^

    var q = db.prepare(
        "SELECT id, title, price, active, payload, note FROM items"
    )
    assert_true(q.step())
    assert_equal(q.column_count(), 6)
    assert_true(q.column_type(0) == .integer)
    assert_true(q.column_type(1) == .text)
    assert_true(q.column_type(2) == .float)
    assert_true(q.column_type(4) == .blob)
    assert_true(q.column_type(5) == .null)

    assert_equal(q.column_int64(0), Int64(1))
    assert_equal(q.column_str(1), "Ray-Ban")
    assert_equal(q.column_float64(2), 199.5)
    assert_true(q.column_bool(3))

    var blob_view = q.column_blob_bytes(4)
    assert_equal(len(blob_view), 4)
    assert_equal(blob_view[0], Byte(0xDE))
    assert_equal(blob_view[3], Byte(0xEF))

    var blob_owned = q.column_blob(4)
    assert_equal(len(blob_owned), 4)
    assert_equal(blob_owned[1], Byte(0xAD))
    assert_true(q.column_is_null(5))
    assert_false(Bool(q.column_optional_text(5)))
    assert_false(q.step())


def test_prepared_statement_reuse_and_named_params() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE kv (k TEXT PRIMARY KEY, v INTEGER);")

    var ins = db.prepare("INSERT INTO kv (k, v) VALUES (:key, :val)")
    assert_equal(ins.parameter_count(), 2)
    for i in range(5):
        ins.reset()
        ins.clear_bindings()
        var k = String(t"k{i}")
        ins.bind_named(":key", k)
        ins.bind_named(":val", Int64(i * 100))
        ins.run()

    assert_equal(db.total_changes(), Int64(5))
    var total = db.query_scalar[Int64]("SELECT SUM(v) FROM kv")
    assert_equal(total, Int64(1000))

    # Constraint error check
    with assert_raises[SqliteError]():
        _ = db.execute("INSERT INTO kv (k, v) VALUES (?, ?)", "k0", Int64(99))
    assert_equal(db.errcode(), Int32(SQLITE_CONSTRAINT))


def test_foreign_key_cascade() raises:
    var db = Database.open(":memory:")
    db.exec(
        "CREATE TABLE parents (id INTEGER PRIMARY KEY);"
        "CREATE TABLE children (id INTEGER PRIMARY KEY, pid INTEGER NOT NULL"
        " REFERENCES parents(id) ON DELETE CASCADE);"
    )
    _ = db.execute("INSERT INTO parents (id) VALUES (?)", Int64(1))
    _ = db.execute("INSERT INTO children (pid) VALUES (?)", Int64(1))
    _ = db.execute("INSERT INTO children (pid) VALUES (?)", Int64(1))

    var deleted = db.execute("DELETE FROM parents WHERE id = ?", Int64(1))
    assert_equal(deleted, Int64(1))
    assert_equal(
        db.query_scalar[Int64]("SELECT COUNT(*) FROM children"), Int64(0)
    )


def _insert_dup_in_tx(ref db: Database) raises SqliteError:
    var tx = db.transaction()
    _ = tx.execute("INSERT INTO uq (email) VALUES (?)", "a@example.com")
    tx^.commit()


def test_structured_sqlite_error_and_extended_codes() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE parents (id INTEGER PRIMARY KEY);"
        "CREATE TABLE uq ("
        " id INTEGER PRIMARY KEY,"
        " email TEXT UNIQUE NOT NULL,"
        " pid INTEGER REFERENCES parents(id)"
        ");"
    )
    _ = db.execute("INSERT INTO uq (email) VALUES (?)", "a@example.com")

    # UNIQUE violation inside RAII transaction: SqliteError survives auto-ROLLBACK!
    var caught_unique = False
    try:
        _insert_dup_in_tx(db)
    except err:
        caught_unique = True
        assert_true(err.is_constraint())
        assert_true(err.is_unique_violation())
        assert_equal(err.code, Int32(SQLITE_CONSTRAINT))
        assert_equal(err.extended_code, Int32(SQLITE_CONSTRAINT_UNIQUE))
    assert_true(caught_unique)
    assert_false(db.in_transaction())

    # NOT NULL violation
    var caught_nn = False
    try:
        _ = db.execute("INSERT INTO uq (email) VALUES (?)", Null())
    except err:
        caught_nn = True
        assert_true(err.is_not_null_violation())
        assert_equal(err.extended_code, Int32(SQLITE_CONSTRAINT_NOTNULL))
    assert_true(caught_nn)

    # FOREIGN KEY violation
    var caught_fk = False
    try:
        _ = db.execute(
            "INSERT INTO uq (email, pid) VALUES (?, ?)",
            "b@example.com",
            Int64(999),
        )
    except err:
        caught_fk = True
        assert_true(err.is_foreign_key_violation())
        assert_equal(err.extended_code, Int32(SQLITE_CONSTRAINT_FOREIGNKEY))
    assert_true(caught_fk)


def test_prepare_rejects_empty_comment_and_multi_statement() raises:
    var db = Database.open_in_memory()
    with assert_raises[SqliteError]():
        _ = db.prepare("")
    with assert_raises[SqliteError]():
        _ = db.prepare("   \n\t  ")
    with assert_raises[SqliteError]():
        _ = db.prepare("-- only a comment")
    with assert_raises[SqliteError]():
        _ = db.prepare("SELECT 1; SELECT 2;")

    # Trailing whitespace and SQL comments after a single statement are valid.
    var val = db.query_scalar[Int64]("SELECT 42; -- trailing\n /* ok */")
    assert_equal(val, Int64(42))


def test_empty_string_empty_blob_and_span_binding() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE raw (t TEXT, b BLOB);")

    var empty_blob = List[Byte]()
    var span_src: List[Byte] = [Byte(0x01), Byte(0x00), Byte(0xFF)]
    var slice_str = String("hello-span")
    var span_view = StringSpan(slice_str)
    var static_val: StaticString = "static-val"

    _ = db.execute("INSERT INTO raw (t, b) VALUES (?, ?)", "", empty_blob)
    _ = db.execute(
        "INSERT INTO raw (t, b) VALUES (?, ?)", span_view, Span(span_src)
    )
    _ = db.execute("INSERT INTO raw (t, b) VALUES (?, ?)", static_val, Null())
    _ = slice_str^
    _ = span_src^

    var st = db.prepare("SELECT t, b FROM raw ORDER BY rowid")
    assert_true(st.step())
    assert_true(st.column_type(0) == .text)
    assert_equal(st.column_str(0), "")
    assert_true(st.column_type(1) == .blob)
    assert_equal(len(st.column_blob_bytes(1)), 0)

    assert_true(st.step())
    assert_equal(st.column_str(0), "hello-span")
    var b = st.column_blob_bytes(1)
    assert_equal(len(b), 3)
    assert_equal(b[0], Byte(0x01))
    assert_equal(b[1], Byte(0x00))
    assert_equal(b[2], Byte(0xFF))

    assert_true(st.step())
    assert_equal(st.column_str(0), "static-val")
    assert_true(st.column_is_null(1))
    assert_false(st.step())


def _run_uri_readonly_test(db_path: String, missing_path: String) raises:
    # Create file DB, write a row, and close explicitly.
    var db = Database.open(db_path, OpenOptions(thread_mode=.no_mutex))
    db.exec("CREATE TABLE t (x INTEGER);")
    _ = db.execute("INSERT INTO t (x) VALUES (?)", Int64(7))
    db^.close()

    # Open via sqlite:// URI with ?mode=ro (query param must be honored!).
    var ro_db = Database.open(String(t"sqlite://{db_path}?mode=ro"))
    assert_equal(ro_db.query_scalar[Int64]("SELECT x FROM t"), Int64(7))
    var caught_ro = False
    try:
        _ = ro_db.execute("INSERT INTO t (x) VALUES (?)", Int64(8))
    except err:
        caught_ro = True
        assert_true(err.is_readonly())
        assert_equal(err.code, Int32(SQLITE_READONLY))
    assert_true(caught_ro)
    ro_db^.close()

    # Open via native file: URI with ?mode=ro.
    var ro_file = Database.open(String(t"file:{db_path}?mode=ro"))
    assert_equal(ro_file.query_scalar[Int64]("SELECT x FROM t"), Int64(7))
    ro_file^.close()

    # Non-existent file with create=False raises SQLITE_CANTOPEN with message.
    var caught_open = False
    try:
        var _bad = Database.open(
            missing_path,
            OpenOptions(create=False),
        )
    except err:
        caught_open = True
        assert_equal(err.code, Int32(SQLITE_CANTOPEN))
        assert_true(err.message.byte_length() > 0)
    assert_true(caught_open)


def test_uri_readonly_thread_mode_and_explicit_close() raises:
    var db_path = _temp_db_path("phase1_uri_test")
    var missing_path = _temp_db_path("does_not_exist")
    _cleanup_db_files(db_path)
    _cleanup_db_files(missing_path)
    try:
        _run_uri_readonly_test(db_path, missing_path)
    finally:
        _cleanup_db_files(db_path)
        _cleanup_db_files(missing_path)


def test_run_drains_returning_rows() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT);")
    var st = db.prepare("INSERT INTO t (v) VALUES (?) RETURNING id")
    st.bind_all("a")
    st.run()
    # Statement reached SQLITE_DONE cleanly and can be reset & reused.
    st.reset()
    st.bind_all("b")
    st.run()
    assert_equal(db.query_scalar[Int64]("SELECT COUNT(*) FROM t"), Int64(2))


def test_statement_inspection_and_row_helpers() raises:
    var db = Database.open_in_memory()
    assert_false(db.table_exists("metrics"))
    db.exec(
        "CREATE TABLE metrics ("
        " id INTEGER PRIMARY KEY,"
        " label TEXT,"
        " score REAL,"
        " active INTEGER,"
        " data BLOB"
        ");"
    )
    assert_true(db.table_exists("metrics"))

    var ins = db.prepare(
        "INSERT INTO metrics (label, score, active, data) VALUES (?, ?, ?, ?)"
    )
    assert_false(ins.is_readonly())
    assert_false(ins.is_busy())
    var blob_in: List[Byte] = [Byte(0xAB), Byte(0xCD)]
    ins.bind_all("cpu", 98.5, True, blob_in)
    var expanded = ins.expanded_sql()
    assert_true(Bool(expanded))
    if case .some(ref sql_txt) = expanded:
        assert_true("'cpu'" in sql_txt)
    ins.run()
    ins.reset()
    ins.bind_all(Null(), Null(), Null(), Null())
    ins.run()

    var q = db.prepare(
        "SELECT id, label, score, active, data FROM metrics ORDER BY id"
    )
    assert_true(q.is_readonly())
    assert_false(q.is_busy())
    assert_equal(q.column_name(1), "label")
    var names = q.column_names()
    assert_equal(len(names), 5)
    assert_equal(names[0], "id")
    assert_equal(names[4], "data")

    assert_true(q.step())
    assert_true(q.is_busy())
    var r = q.row()
    assert_equal(r.column_index("score").or_else(-1), 2)
    assert_false(Bool(r.column_index("nonexistent")))
    assert_equal(r.get_text(1), "cpu")
    assert_equal(r.get_optional_text(1).or_else(String("")), "cpu")
    assert_equal(r.get_optional_float64(2).or_else(0.0), 98.5)
    assert_true(r.get_optional_bool(3).or_else(False))
    var blob_out = r.get_blob(4)
    assert_equal(len(blob_out), 2)
    assert_equal(blob_out[0], Byte(0xAB))
    assert_equal(blob_out[1], Byte(0xCD))

    assert_true(q.step())
    var r2 = q.row()
    assert_false(Bool(r2.get_optional_text(1)))
    assert_false(Bool(r2.get_optional_float64(2)))
    assert_false(Bool(r2.get_optional_bool(3)))
    q.reset()
    assert_false(q.is_busy())


def _run_wal_checkpoint_test(db_path: String) raises:
    # File-backed WAL DB + checkpoint
    var disk_db = Database.open(db_path)
    disk_db.exec("CREATE TABLE logs (id INTEGER PRIMARY KEY, msg TEXT);")
    _ = disk_db.execute("INSERT INTO logs (msg) VALUES (?)", "one")
    _ = disk_db.execute("INSERT INTO logs (msg) VALUES (?)", "two")
    var ckpt = disk_db.wal_checkpoint(.truncate)
    assert_true(ckpt.log_frames >= Int32(0))
    assert_true(ckpt.checkpointed_frames >= Int32(0))

    # Backup disk DB -> in-memory DB
    var mem_copy = Database.open_in_memory()
    disk_db.backup_to(mem_copy)
    assert_equal(
        mem_copy.query_scalar[Int64]("SELECT COUNT(*) FROM logs"), Int64(2)
    )

    # Backup in-memory DB -> another in-memory DB
    var mem_copy2 = Database.open_in_memory()
    mem_copy.backup_to(mem_copy2)
    assert_equal(
        mem_copy2.query_scalar[String](
            "SELECT msg FROM logs WHERE id = ?", Int64(2)
        ),
        "two",
    )

    disk_db^.close()


def test_wal_checkpoint_and_online_backup() raises:
    var db_path = _temp_db_path("phase2_ckpt")
    _cleanup_db_files(db_path)
    try:
        _run_wal_checkpoint_test(db_path)
    finally:
        _cleanup_db_files(db_path)


def _parse_uint_part(part: String) raises -> Int:
    assert_true(part.byte_length() > 0)
    var val = 0
    for b in part.as_bytes():
        assert_true(b >= Byte(ord("0")) and b <= Byte(ord("9")))
        assert_true(val < 1_000_000)
        val = val * 10 + Int(b - Byte(ord("0")))
    return val


def test_database_new_apis() raises:
    var db = Database.open_in_memory()
    var ver = db.sqlite_version()
    var ver_parts = ver.split(".")
    assert_true(
        len(ver_parts) >= 2,
        String(t"expected major.minor SQLite version, got '{ver}'"),
    )
    var major = _parse_uint_part(String(ver_parts[0]))
    var minor = _parse_uint_part(String(ver_parts[1]))
    assert_true(
        (major > 3) or (major == 3 and minor >= 40),
        String(t"expected SQLite >= 3.40, got '{ver}'"),
    )
    assert_true(db.raw_handle() != 0)
    assert_true(db.interrupt_handle().is_valid())

    # set_busy_timeout clamps <= 0 to 0 and rejects > Int32.max with SQLITE_RANGE.
    db.set_busy_timeout(250)
    db.set_busy_timeout(0)
    db.set_busy_timeout(-10)
    db.set_busy_timeout(Int(Int32.min) - 1)
    db.set_busy_timeout(123)
    var caught_range = False
    try:
        db.set_busy_timeout(Int(Int32.max) + 1)
    except err:
        caught_range = True
        assert_true(err.is_range())
        assert_equal(err.code, Int32(SQLITE_RANGE))
    assert_true(caught_range)
    assert_equal(db.query_scalar[Int64]("PRAGMA busy_timeout;"), Int64(123))

    # changes64 / total_changes64 across Database, Transaction, and Savepoint.
    db.exec("CREATE TABLE nums (id INTEGER PRIMARY KEY, v INTEGER);")
    _ = db.execute("INSERT INTO nums (v) VALUES (?)", Int64(1))
    assert_equal(db.changes64(), Int64(1))
    assert_equal(db.total_changes64(), Int64(1))

    var tx = db.transaction()
    _ = tx.execute("INSERT INTO nums (v) VALUES (?)", Int64(2))
    assert_equal(tx.changes64(), Int64(1))
    assert_equal(tx.total_changes64(), Int64(2))
    var sp = tx.savepoint("sp_chg")
    _ = sp.execute("INSERT INTO nums (v) VALUES (?)", Int64(3))
    _ = sp.execute("INSERT INTO nums (v) VALUES (?)", Int64(4))
    assert_equal(sp.changes64(), Int64(1))
    assert_equal(sp.total_changes64(), Int64(4))
    sp^.release()
    tx^.commit()

    assert_equal(db.total_changes64(), Int64(4))

    # Maintenance APIs: vacuum, optimize, integrity_check.
    db.vacuum()
    db.optimize()
    var checks = db.integrity_check()
    assert_equal(len(checks), 1)
    assert_equal(checks[0], "ok")

    # Statement.sql() must NOT pass sqlite3_sql() pointer to sqlite3_free().
    var st = db.prepare("SELECT id, v FROM nums WHERE v > ? ORDER BY id")
    for _ in range(200):
        assert_equal(st.sql(), "SELECT id, v FROM nums WHERE v > ? ORDER BY id")

    # Statement.column_optional_float64 / bool / blob (value and NULL rows).
    db.exec("CREATE TABLE opts (f REAL, b INTEGER, bl BLOB);")
    var payload: List[Byte] = [Byte(0x01), Byte(0x02), Byte(0x7F)]
    _ = db.execute(
        "INSERT INTO opts (f, b, bl) VALUES (?, ?, ?)", 3.5, True, payload
    )
    _ = db.execute(
        "INSERT INTO opts (f, b, bl) VALUES (?, ?, ?)", Null(), Null(), Null()
    )

    var oq = db.prepare("SELECT f, b, bl FROM opts ORDER BY rowid")
    assert_true(oq.step())
    assert_equal(oq.column_optional_float64(0).or_else(0.0), 3.5)
    assert_true(oq.column_optional_bool(1).or_else(False))
    var opt_blob = oq.column_optional_blob(2)
    assert_true(Bool(opt_blob))
    if case .some(ref b) = opt_blob:
        assert_equal(len(b), 3)
        assert_equal(b[0], Byte(0x01))
        assert_equal(b[2], Byte(0x7F))

    assert_true(oq.step())
    assert_false(Bool(oq.column_optional_float64(0)))
    assert_false(Bool(oq.column_optional_bool(1)))
    assert_false(Bool(oq.column_optional_blob(2)))
    assert_false(oq.step())


def _run_stepped_backup_and_wal_skip_test(db_path: String) raises:
    # Default file DB uses WAL journal mode.
    var file_db = Database.open(db_path)
    assert_equal(file_db.query_scalar[String]("PRAGMA journal_mode;"), "wal")
    file_db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, body TEXT);")
    var tx = file_db.transaction()
    var body = String("x" * 200)
    for i in range(40):
        _ = tx.execute(
            "INSERT INTO items (id, body) VALUES (?, ?)", Int64(i + 1), body
        )
    tx^.commit()

    # Stepped backup (pages_per_step=1), full (-1), and clamped negative (<0 -> -1).
    var dst1 = Database.open_in_memory()
    file_db.backup_to(dst1, pages_per_step=1)
    assert_equal(
        dst1.query_scalar[Int64]("SELECT COUNT(*) FROM items"), Int64(40)
    )

    var dst2 = Database.open_in_memory()
    file_db.backup_to(dst2, pages_per_step=-1)
    assert_equal(
        dst2.query_scalar[Int64]("SELECT COUNT(*) FROM items"), Int64(40)
    )

    var dst3 = Database.open_in_memory()
    file_db.backup_to(dst3, pages_per_step=Int(Int32.min) - 1)
    assert_equal(
        dst3.query_scalar[Int64]("SELECT COUNT(*) FROM items"), Int64(40)
    )

    file_db^.close()


def test_stepped_backup_and_memory_wal_skip() raises:
    # All in-memory URL spellings skip file-only WAL pragma (remain "memory").
    var mem_urls = List[String]()
    mem_urls.append(String(":memory:"))
    mem_urls.append(String("sqlite::memory:"))
    mem_urls.append(String("file::memory:?cache=shared"))
    mem_urls.append(String("file:m4mem?mode=memory&cache=shared"))
    for url in mem_urls:
        var mdb = Database.open(url)
        assert_equal(mdb.query_scalar[String]("PRAGMA journal_mode;"), "memory")
        mdb^.close()

    # Explicit non-WAL journal mode + synchronous=off are honored on :memory:.
    var explicit_db = Database.open(
        ":memory:",
        OpenOptions(journal_mode=JournalMode.off, synchronous=Synchronous.off),
    )
    assert_equal(
        explicit_db.query_scalar[String]("PRAGMA journal_mode;"), "off"
    )
    assert_equal(
        explicit_db.query_scalar[Int64]("PRAGMA synchronous;"), Int64(0)
    )
    explicit_db^.close()

    var db_path = _temp_db_path("stepped_backup")
    _cleanup_db_files(db_path)
    try:
        _run_stepped_backup_and_wal_skip_test(db_path)
    finally:
        _cleanup_db_files(db_path)


def test_sqlite_error_new_constants_and_predicates() raises:
    assert_equal(SQLITE_IOERR, 10)
    assert_equal(SQLITE_SCHEMA, 17)
    assert_equal(SQLITE_AUTH, 23)
    assert_equal(SQLITE_FORMAT, 24)
    assert_equal(SQLITE_RANGE, 25)
    assert_equal(SQLITE_NOTADB, 26)

    # SqliteError is Copyable, Movable (explicit .copy(), not ImplicitlyCopyable).
    var e1 = SqliteError.library(
        "op", String("interrupted"), code=SQLITE_INTERRUPT
    )
    var e2 = e1.copy()
    assert_equal(e1, e2)
    assert_true(e1.is_interrupt())
    assert_false(e1.is_corrupt())
    assert_false(e1.is_mismatch())
    assert_false(e1.is_range())

    # Extended code masking: 267 = SQLITE_CORRUPT_VTAB (267 & 0xFF == 11 == SQLITE_CORRUPT).
    var e_corrupt = SqliteError.library("op", String("corrupt vtab"), code=267)
    assert_equal(e_corrupt.code, Int32(SQLITE_CORRUPT))
    assert_equal(e_corrupt.extended_code, Int32(267))
    assert_true(e_corrupt.is_corrupt())

    var e_notadb = SqliteError.library(
        "op", String("not a db"), code=SQLITE_NOTADB
    )
    assert_equal(e_notadb.code, Int32(SQLITE_NOTADB))
    assert_false(e_notadb.is_corrupt())

    var e_mismatch = SqliteError.library(
        "op", String("bad type"), code=SQLITE_MISMATCH
    )
    assert_true(e_mismatch.is_mismatch())

    var e_range = SqliteError.library(
        "op", String("bad range"), code=SQLITE_RANGE
    )
    assert_true(e_range.is_range())

    # Verify close() vs implicit __deinit__ leave no error.
    var db_close = Database.open_in_memory()
    db_close^.close()
    var db_drop = Database.open_in_memory()
    assert_equal(db_drop.query_scalar[Int64]("SELECT 1"), Int64(1))


def _main_db_file(db: Database) raises -> String:
    var rows = db.query_all[Tuple[Int64, String, Optional[String]]](
        "PRAGMA database_list;"
    )
    for i in range(len(rows)):
        if rows[i][1] == "main":
            if case .some(ref file_path) = rows[i][2]:
                return String(file_path)
            return String("")
    raise Error("PRAGMA database_list missing 'main' entry")


def test_sqlite_file_uri_normalization() raises:
    var y1 = _temp_db_path("uri_y1")
    var y2 = _temp_db_path("uri_y2")
    var y3 = _temp_db_path("uri_y3")
    var y4 = _temp_db_path("uri_y4")
    _cleanup_db_files(y1)
    _cleanup_db_files(y2)
    _cleanup_db_files(y3)
    _cleanup_db_files(y4)
    try:
        var mem_urls = List[String]()
        mem_urls.append(String("sqlite:file::memory:"))
        mem_urls.append(String("sqlite://file::memory:"))
        mem_urls.append(String("sqlite:file:x.db?mode=memory"))
        mem_urls.append(String("sqlite::memory:?cache=shared"))
        mem_urls.append(String("sqlite://:memory:?cache=shared"))
        for url in mem_urls:
            var mdb = Database.open(url)
            assert_equal(_main_db_file(mdb), "")
            assert_equal(
                mdb.query_scalar[String]("PRAGMA journal_mode;"), "memory"
            )
            mdb^.close()
        assert_false(exists("file::memory:"))
        assert_false(exists("file:x.db"))

        var db1 = Database.open(String(t"sqlite:file:{y1}?mode=rwc"))
        var y1_real = realpath(y1)
        assert_equal(_main_db_file(db1), y1_real)
        db1^.close()

        var db1_plain = Database.open(String(t"sqlite:file:{y1}"))
        assert_equal(_main_db_file(db1_plain), y1_real)
        db1_plain^.close()

        var db2 = Database.open(String(t"sqlite://file:{y2}?mode=rwc"))
        assert_equal(_main_db_file(db2), realpath(y2))
        db2^.close()

        var db3 = Database.open(String(t"sqlite:file://{y3}?mode=rwc"))
        assert_equal(_main_db_file(db3), realpath(y3))
        db3^.close()

        var db4_q = Database.open(String(t"sqlite://{y4}?mode=rwc"))
        var y4_real = realpath(y4)
        assert_equal(_main_db_file(db4_q), y4_real)
        db4_q^.close()

        var db4 = Database.open(String(t"sqlite://{y4}"))
        assert_equal(_main_db_file(db4), y4_real)
        db4^.close()

        assert_false(exists(String(t"file:{y1}")))
        assert_false(exists(String(t"file:{y2}")))
        assert_false(exists(String(t"file:{y3}")))

        var rejected_nul = False
        try:
            var _bad = Database.open(String("sqlite:file:with_nul\0.db"))
            _bad^.close()
        except err:
            assert_equal(err.code, Int32(SQLITE_MISUSE))
            rejected_nul = True
        assert_true(rejected_nul)
    finally:
        _cleanup_db_files(y1)
        _cleanup_db_files(y2)
        _cleanup_db_files(y3)
        _cleanup_db_files(y4)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
