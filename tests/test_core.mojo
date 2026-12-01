"""Core `moqlite` tests: `Database`, `OpenOptions`, `Statement`, types, reuse, blobs, and named bindings."""

from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)

from moqlite import (
    ColumnType,
    Database,
    JournalMode,
    Null,
    OpenOptions,
    SQLITE_CONSTRAINT,
    Synchronous,
)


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
    assert_true(q.column_type(0) == ColumnType.integer)
    assert_true(q.column_type(1) == ColumnType.text)
    assert_true(q.column_type(2) == ColumnType.float)
    assert_true(q.column_type(4) == ColumnType.blob)
    assert_true(q.column_type(5) == ColumnType.null)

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
    with assert_raises():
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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
