"""Ergonomic `moqlite` tests: variadic execute/query, `Row` iteration, struct reflection, and RAII `Transaction`."""

from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)

from moqlite import Database, Null, TransactionMode, sql_attr


@fieldwise_init
struct Product(Copyable, Equatable, Movable, Writable):
    var id: Int64

    @__annotation(sql_attr.column("product_name"))
    var name: String
    var price: Float64
    var note: Optional[String]

    @__annotation(sql_attr.skip)
    var transient: Int


def _failing_tx(ref db: Database) raises:
    var tx = db.transaction(TransactionMode.immediate)
    assert_true(db.in_transaction())
    _ = tx.execute("INSERT INTO items (name) VALUES (?)", "rolled-back")
    # Exit without calling tx^.commit() -> __deinit__ auto-rolls back!
    raise Error("boom")


def test_variadic_execute_and_struct_reflection() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE products ("
        " id INTEGER PRIMARY KEY,"
        " product_name TEXT NOT NULL,"
        " price REAL NOT NULL,"
        " note TEXT"
        ");"
    )

    var note1 = Optional[String](String("Bestseller"))
    var note2 = Optional[String](None)
    _ = db.execute(
        "INSERT INTO products (product_name, price, note) VALUES (?, ?, ?)",
        "Oakley",
        149.25,
        note1,
    )
    _ = db.execute(
        "INSERT INTO products (product_name, price, note) VALUES (?, ?, ?)",
        "Persol",
        220.0,
        note2,
    )
    _ = db.execute(
        "INSERT INTO products (product_name, price, note) VALUES (?, ?, ?)",
        "Ray-Ban",
        180.5,
        Null(),
    )

    # 1. Zero-overhead positional struct decoding (column 0..3 -> non-skipped fields)
    var products = db.query_all[Product](
        "SELECT id, product_name, price, note FROM products ORDER BY id ASC"
    )
    assert_equal(len(products), 3)
    assert_equal(
        products[0],
        Product(1, String("Oakley"), 149.25, String("Bestseller"), 0),
    )
    assert_equal(products[1], Product(2, String("Persol"), 220.0, None, 0))
    assert_equal(products[2], Product(3, String("Ray-Ban"), 180.5, None, 0))

    # 2. By-name struct decoding (arbitrary column order + sql_attr.column)
    var by_name = db.query_all_by_name[Product](
        (
            "SELECT note, price, product_name, id FROM products WHERE price > ?"
            " ORDER BY id"
        ),
        150.0,
    )
    assert_equal(len(by_name), 2)
    assert_equal(by_name[0].name, "Persol")
    assert_equal(by_name[1].name, "Ray-Ban")

    # 3. query_opt & query_one
    var found = db.query_opt[Product](
        "SELECT id, product_name, price, note FROM products WHERE id = ?",
        Int64(1),
    )
    assert_true(Bool(found))
    if case .Some(ref p) = found:
        assert_equal(p.name, "Oakley")

    var missing = db.query_opt[Product](
        "SELECT id, product_name, price, note FROM products WHERE id = ?",
        Int64(999),
    )
    assert_false(Bool(missing))

    var single = db.query_one[Product](
        "SELECT id, product_name, price, note FROM products WHERE id = ?",
        Int64(2),
    )
    assert_equal(single.name, "Persol")


def test_row_iterator_and_zero_copy_row_view() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE nums (k TEXT, v INTEGER);")
    _ = db.execute("INSERT INTO nums VALUES (?, ?)", "a", Int64(10))
    _ = db.execute("INSERT INTO nums VALUES (?, ?)", "b", Int64(25))
    _ = db.execute("INSERT INTO nums VALUES (?, ?)", "c", Int64(15))

    var st = db.prepare("SELECT k, v FROM nums ORDER BY k")
    var sum: Int64 = 0
    var keys = String()
    for row in st.rows():
        keys += row.get_str(0)
        sum += row.get_int64(1)
        assert_equal(row.get[Int64]("v"), row.get_int64(1))
    assert_equal(keys, "abc")
    assert_equal(sum, Int64(50))


def test_raii_transaction_commit_and_auto_rollback() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL);")

    # Auto-rollback when raising inside transaction
    with assert_raises():
        _failing_tx(db)
    assert_false(db.in_transaction())
    assert_equal(db.query_scalar[Int64]("SELECT COUNT(*) FROM items"), Int64(0))

    # Explicit commit persists changes
    var tx = db.transaction(TransactionMode.immediate)
    assert_true(db.in_transaction())
    _ = db.execute("INSERT INTO items (name) VALUES (?)", "persisted")
    tx^.commit()
    assert_false(db.in_transaction())
    assert_equal(db.query_scalar[Int64]("SELECT COUNT(*) FROM items"), Int64(1))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
