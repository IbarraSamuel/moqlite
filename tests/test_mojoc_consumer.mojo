"""Standalone consumer test against isolated precompiled `moqlite.mojoc`."""

from std.testing import assert_equal, assert_false, assert_true

from moqlite import (
    Database,
    FromSql,
    JournalMode,
    Null,
    OpenOptions,
    SQLITE_AUTH,
    SQLITE_CORRUPT,
    SQLITE_FORMAT,
    SQLITE_INTERRUPT,
    SQLITE_IOERR,
    SQLITE_MISMATCH,
    SQLITE_NOTADB,
    SQLITE_RANGE,
    SQLITE_SCHEMA,
    SqlValue,
    SqliteError,
    Synchronous,
    ToSql,
    sql_attr,
)


@fieldwise_init
struct Tag(Copyable, Equatable, FromSql, Movable, ToSql):
    var value: String

    def to_sql(self) raises SqliteError -> SqlValue:
        return SqlValue.text(self.value)

    @staticmethod
    def from_sql(val: SqlValue) raises SqliteError -> Self:
        if case .text(ref s) = val:
            return Tag(s)
        raise SqliteError.library(
            "Tag.from_sql", String("expected TEXT"), code=SQLITE_MISMATCH
        )


@fieldwise_init
struct Item(Copyable, Movable):
    var id: Int64

    @__annotation(sql_attr.column("item_name"))
    var name: String
    var tag: Tag

    @__annotation(sql_attr.skip)
    var transient: Int


def main() raises:
    # Verify new SQLITE_* constants and SqliteError predicates.
    assert_equal(SQLITE_IOERR, 10)
    assert_equal(SQLITE_SCHEMA, 17)
    assert_equal(SQLITE_AUTH, 23)
    assert_equal(SQLITE_FORMAT, 24)
    assert_equal(SQLITE_RANGE, 25)
    assert_equal(SQLITE_NOTADB, 26)
    assert_true(
        SqliteError.library(
            "t", String("i"), code=SQLITE_INTERRUPT
        ).is_interrupt()
    )
    assert_true(
        SqliteError.library("t", String("c"), code=SQLITE_CORRUPT).is_corrupt()
    )
    assert_true(
        SqliteError.library(
            "t", String("m"), code=SQLITE_MISMATCH
        ).is_mismatch()
    )
    assert_true(
        SqliteError.library("t", String("r"), code=SQLITE_RANGE).is_range()
    )

    var opts = OpenOptions(
        foreign_keys=True,
        busy_timeout_ms=1000,
        journal_mode=JournalMode.memory,
        synchronous=Synchronous.off,
    )
    var db = Database.open(":memory:", opts)
    db.set_busy_timeout(2000)
    assert_true(db.raw_handle() != 0)
    assert_true(db.interrupt_handle().is_valid())

    db.exec(
        "CREATE TABLE items ("
        " id INTEGER PRIMARY KEY,"
        " item_name TEXT NOT NULL,"
        " tag TEXT NOT NULL"
        ");"
    )

    var batch = List[Item]()
    batch.append(Item(1, String("alpha"), Tag(String("v1")), 99))
    batch.append(Item(2, String("beta"), Tag(String("v2")), 88))

    var tx = db.transaction()
    var inserted = tx.execute_many_structs(
        "INSERT INTO items (id, item_name, tag) VALUES (:id, :item_name, :tag)",
        Span(batch),
    )
    assert_equal(inserted, Int64(2))
    assert_equal(tx.changes64(), Int64(1))
    assert_equal(tx.total_changes64(), Int64(2))

    var sp = tx.savepoint("s1")
    _ = sp.execute_struct(
        "INSERT INTO items (id, item_name, tag) VALUES (:id, :item_name, :tag)",
        Item(3, String("gamma"), Tag(String("v3")), 77),
    )
    sp^.release()
    tx^.commit()

    var all_items = db.query_all[Item](
        "SELECT id, item_name, tag FROM items ORDER BY id"
    )
    assert_equal(len(all_items), 3)
    assert_equal(all_items[0].name, "alpha")
    assert_true(all_items[2].tag == Tag(String("v3")))

    var by_name = db.query_all_by_name[Item](
        "SELECT tag, item_name, id FROM items ORDER BY id"
    )
    assert_equal(len(by_name), 3)
    assert_equal(by_name[1].name, "beta")

    var one = db.query_one[Item](
        "SELECT id, item_name, tag FROM items WHERE id = ?", Int64(2)
    )
    assert_equal(one.id, Int64(2))
    var opt = db.query_opt[Item](
        "SELECT id, item_name, tag FROM items WHERE id = ?", Int64(99)
    )
    assert_false(Bool(opt))
    assert_equal(db.query_scalar[Int64]("SELECT COUNT(*) FROM items"), Int64(3))

    var st = db.prepare("SELECT id, item_name, tag FROM items ORDER BY id")
    assert_equal(st.sql(), "SELECT id, item_name, tag FROM items ORDER BY id")
    var iter_count = 0
    for r in st.rows():
        assert_equal(r.get[Int64]("id"), Int64(iter_count + 1))
        iter_count += 1
    st.check_error()
    assert_equal(iter_count, 3)

    st.reset()
    var reader = st.rows_by_name[Item]()
    assert_true(Bool(reader.try_next()))
    assert_true(Bool(reader.try_next()))
    assert_true(Bool(reader.try_next()))
    assert_false(Bool(reader.try_next()))

    # Tuple + column_optional_* checks.
    var tup = db.query_one[Tuple[Int64, String, Optional[Float64]]](
        "SELECT 7, 'ok', NULL"
    )
    assert_equal(tup[0], Int64(7))
    assert_equal(tup[1], "ok")
    assert_false(Bool(tup[2]))

    var opt_st = db.prepare("SELECT 1.5, 1, X'AA', NULL")
    assert_true(opt_st.step())
    assert_equal(opt_st.column_optional_float64(0).or_else(0.0), 1.5)
    assert_true(opt_st.column_optional_bool(1).or_else(False))
    assert_equal(len(opt_st.column_optional_blob(2).or_else(List[Byte]())), 1)
    assert_false(Bool(opt_st.column_optional_blob(3)))
    opt_st.reset()

    db.vacuum()
    db.optimize()
    var checks = db.integrity_check()
    assert_equal(len(checks), 1)
    assert_equal(checks[0], "ok")

    var backup_dst = Database.open_in_memory()
    db.backup_to(backup_dst, pages_per_step=1)
    assert_equal(
        backup_dst.query_scalar[Int64]("SELECT COUNT(*) FROM items"), Int64(3)
    )
    backup_dst^.close()
    _ = st^
    _ = opt_st^
    db^.close()

    print("OK: moqlite.mojoc consumer passed.")
