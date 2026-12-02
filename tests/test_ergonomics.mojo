"""Ergonomic `moqlite` tests: variadic execute/query, `Row` iteration, struct reflection, and RAII `Transaction`."""

from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)

from moqlite import (
    Database,
    Null,
    SQLITE_MISMATCH,
    SQLITE_TOOBIG,
    TransactionMode,
    sql_attr,
)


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

    # Explicit rollback discards changes
    var tx2 = db.transaction(TransactionMode.immediate)
    _ = tx2.execute("INSERT INTO items (name) VALUES (?)", "discarded")
    tx2^.rollback()
    assert_false(db.in_transaction())
    assert_equal(db.query_scalar[Int64]("SELECT COUNT(*) FROM items"), Int64(1))


def test_transaction_commit_failure_rolls_back_cleanly() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE parents (id INTEGER PRIMARY KEY);"
        "CREATE TABLE children ("
        " id INTEGER PRIMARY KEY,"
        " pid INTEGER NOT NULL REFERENCES parents(id)"
        " DEFERRABLE INITIALLY DEFERRED"
        ");"
    )

    var caught_fk = False
    try:
        var tx = db.transaction(.immediate)
        # Deferred FK succeeds during INSERT and fails on COMMIT!
        _ = tx.execute("INSERT INTO children (pid) VALUES (?)", Int64(999))
        tx^.commit()
    except err:
        caught_fk = True
        assert_true(err.is_foreign_key_violation())
    assert_true(caught_fk)
    # Connection must NOT be stuck in an uncommitted transaction.
    assert_false(db.in_transaction())
    assert_equal(
        db.query_scalar[Int64]("SELECT COUNT(*) FROM children"), Int64(0)
    )

    # A subsequent transaction works immediately.
    var tx_ok = db.transaction(.immediate)
    _ = tx_ok.execute("INSERT INTO parents (id) VALUES (?)", Int64(1))
    _ = tx_ok.execute("INSERT INTO children (pid) VALUES (?)", Int64(1))
    tx_ok^.commit()
    assert_equal(
        db.query_scalar[Int64]("SELECT COUNT(*) FROM children"), Int64(1)
    )


def test_row_iter_error_capture_and_try_next() raises:
    var db = Database.open_in_memory()

    # Happy path with try_next()
    var ok_stmt = db.prepare(
        "SELECT 1 AS n UNION ALL SELECT 2 AS n UNION ALL SELECT 3 AS n"
    )
    var total: Int64 = 0
    while case .Some(row) = ok_stmt.try_next():
        total += row.get_int64(0)
    assert_equal(total, Int64(6))

    # Mid-iteration error: row 1 succeeds, row 2 triggers SQLITE_TOOBIG.
    comptime FAIL_SQL = (
        "SELECT CASE WHEN n = 2 THEN zeroblob(10000000000) ELSE n END"
        " FROM (SELECT 1 AS n UNION ALL SELECT 2 AS n)"
    )

    # 1. RowIter captures the error instead of silently returning StopIteration.
    var st1 = db.prepare(FAIL_SQL)
    var seen = 0
    var it = st1.rows()
    for row in it:
        assert_equal(row.get_int64(0), Int64(1))
        seen += 1
    assert_equal(seen, 1)
    assert_true(Bool(it.error()))
    var caught_iter_err = False
    try:
        it.check()
    except err:
        caught_iter_err = True
        assert_equal(err.code, Int32(SQLITE_TOOBIG))
    assert_true(caught_iter_err)

    # 2. try_next() raises the SqliteError directly.
    var st2 = db.prepare(FAIL_SQL)
    var seen2 = 0
    var first_val: Int64 = 0
    var caught_try_next = False
    try:
        while case .Some(row) = st2.try_next():
            first_val = row.get_int64(0)
            seen2 += 1
    except err:
        caught_try_next = True
        assert_equal(err.code, Int32(SQLITE_TOOBIG))
    assert_equal(first_val, Int64(1))
    assert_equal(seen2, 1)
    assert_true(caught_try_next)


def test_query_one_and_decode_validation() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE products ("
        " id INTEGER PRIMARY KEY,"
        " product_name TEXT,"
        " price REAL NOT NULL,"
        " note TEXT"
        ");"
    )
    _ = db.execute(
        "INSERT INTO products (product_name, price, note) VALUES (?, ?, ?)",
        "A",
        10.0,
        Null(),
    )
    _ = db.execute(
        "INSERT INTO products (product_name, price, note) VALUES (?, ?, ?)",
        "B",
        20.0,
        Null(),
    )

    # query_one raises on 0 rows and on >1 rows.
    with assert_raises():
        _ = db.query_one[Int64]("SELECT id FROM products WHERE id = 999")
    with assert_raises():
        _ = db.query_one[Int64]("SELECT id FROM products")

    # Positional decode raises SQLITE_MISMATCH if fewer columns than fields.
    var caught_cols = False
    try:
        _ = db.query_all[Product]("SELECT id, product_name FROM products")
    except err:
        caught_cols = True
        assert_equal(err.code, Int32(SQLITE_MISMATCH))
    assert_true(caught_cols)

    # Decoding SQL NULL into non-optional String field raises SQLITE_MISMATCH
    # and cleanly destroys already-initialized fields.
    _ = db.execute(
        "INSERT INTO products (product_name, price, note) VALUES (?, ?, ?)",
        Null(),
        30.0,
        Null(),
    )
    var caught_null = False
    try:
        _ = db.query_all[Product](
            "SELECT id, product_name, price, note FROM products ORDER BY id"
        )
    except err:
        caught_null = True
        assert_equal(err.code, Int32(SQLITE_MISMATCH))
    assert_true(caught_null)

    # By-name decode raises when a required column is missing.
    with assert_raises():
        _ = db.query_all_by_name[Product]("SELECT id, price FROM products")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
