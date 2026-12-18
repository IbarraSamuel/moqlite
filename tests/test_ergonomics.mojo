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
    FromSql,
    Null,
    SQLITE_MISMATCH,
    SQLITE_TOOBIG,
    SqlValue,
    SqliteError,
    ToSql,
    sql_attr,
)


@fieldwise_init
struct Role(Copyable, Equatable, FromSql, Movable, ToSql, Writable):
    var name: String

    def to_sql(self) raises SqliteError -> SqlValue:
        return SqlValue.text(self.name.copy())

    @staticmethod
    def from_sql(val: SqlValue) raises SqliteError -> Role:
        if case .text(ref s) = val:
            if s == "admin" or s == "member":
                return Role(s.copy())
            raise SqliteError.library(
                "Role.from_sql",
                String(t"Unknown role: '{s}'"),
                code=SQLITE_MISMATCH,
            )
        raise SqliteError.library(
            "Role.from_sql",
            String("Expected TEXT for Role."),
            code=SQLITE_MISMATCH,
        )


@fieldwise_init
struct Account(Copyable, Equatable, Movable, Writable):
    var id: Int64
    var role: Role
    var backup_role: Optional[Role]


@fieldwise_init
struct Product(Copyable, Equatable, Movable, Writable):
    var id: Int64

    @__annotation(sql_attr.column("product_name"))
    var name: String
    var price: Float64
    var note: Optional[String]

    @__annotation(sql_attr.skip)
    var transient: Int


@fieldwise_init
struct MoveOnlyProduct(Movable):
    var id: Int64
    var name: String


def _failing_tx(ref db: Database) raises:
    var tx = db.transaction(.immediate)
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
    if case .some(ref p) = found:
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
    with assert_raises[Error]():
        _failing_tx(db)
    assert_false(db.in_transaction())
    assert_equal(db.query_scalar[Int64]("SELECT COUNT(*) FROM items"), Int64(0))

    # Explicit commit persists changes
    var tx = db.transaction(.immediate)
    assert_true(db.in_transaction())
    _ = db.execute("INSERT INTO items (name) VALUES (?)", "persisted")
    tx^.commit()
    assert_false(db.in_transaction())
    assert_equal(db.query_scalar[Int64]("SELECT COUNT(*) FROM items"), Int64(1))

    # Explicit rollback discards changes
    var tx2 = db.transaction(.immediate)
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
    while case .some(row) = ok_stmt.try_next():
        total += row.get_int64(0)
    assert_equal(total, Int64(6))

    # Mid-iteration error: row 1 succeeds, row 2 triggers SQLITE_TOOBIG.
    comptime fail_sql = (
        "SELECT CASE WHEN n = 2 THEN zeroblob(10000000000) ELSE n END"
        " FROM (SELECT 1 AS n UNION ALL SELECT 2 AS n)"
    )

    # 1. RowIter captures the error instead of silently returning StopIteration.
    var st1 = db.prepare(fail_sql)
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
    var st2 = db.prepare(fail_sql)
    var seen2 = 0
    var first_val: Int64 = 0
    var caught_try_next = False
    try:
        while case .some(row) = st2.try_next():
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
    with assert_raises[SqliteError]():
        _ = db.query_one[Int64]("SELECT id FROM products WHERE id = 999")
    with assert_raises[SqliteError]():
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
    with assert_raises[SqliteError]():
        _ = db.query_all_by_name[Product]("SELECT id, price FROM products")


def _failing_savepoint(ref db: Database) raises:
    var sp = db.savepoint("inner_fail")
    _ = sp.execute("INSERT INTO items (name) VALUES (?)", "rolled-back-sp")
    raise Error("sp boom")


def test_by_name_single_row_and_streaming_reader() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE products ("
        " id INTEGER PRIMARY KEY,"
        " product_name TEXT NOT NULL,"
        " price REAL NOT NULL,"
        " note TEXT"
        ");"
    )
    var tx = db.transaction()
    _ = tx.execute(
        "INSERT INTO products (product_name, price, note) VALUES (?, ?, ?)",
        "Alpha",
        10.0,
        "first",
    )
    _ = tx.execute(
        "INSERT INTO products (product_name, price, note) VALUES (?, ?, ?)",
        "Beta",
        25.0,
        Null(),
    )

    var tx_one = tx.query_one_by_name[Product](
        "SELECT note, price, product_name, id FROM products WHERE id = ?",
        Int64(1),
    )
    assert_equal(tx_one.name, "Alpha")
    var tx_all = tx.query_all_by_name[Product](
        "SELECT price, id, note, product_name FROM products ORDER BY id"
    )
    assert_equal(len(tx_all), 2)
    tx^.commit()

    var opt_found = db.query_opt_by_name[Product](
        "SELECT note, product_name, price, id FROM products WHERE id = ?",
        Int64(2),
    )
    assert_true(Bool(opt_found))
    if case .some(ref p) = opt_found:
        assert_equal(p.name, "Beta")
        assert_false(Bool(p.note))

    var opt_missing = db.query_opt_by_name[Product](
        "SELECT note, product_name, price, id FROM products WHERE id = ?",
        Int64(999),
    )
    assert_false(Bool(opt_missing))

    # Streaming positional & by-name struct readers
    var st_pos = db.prepare(
        "SELECT id, product_name, price, note FROM products ORDER BY id"
    )
    var pos_count = 0
    while case .some(p) = st_pos.try_next_as[Product]():
        pos_count += 1
        assert_true(p.price > 0.0)
    assert_equal(pos_count, 2)

    var st_named = db.prepare(
        "SELECT price, note, id, product_name FROM products ORDER BY id"
    )
    var reader = st_named.rows_by_name[Product]()
    var names_seen = List[String]()
    while case .some(p) = reader.try_next():
        names_seen.append(p.name.copy())
    assert_equal(len(names_seen), 2)
    assert_equal(names_seen[0], "Alpha")
    assert_equal(names_seen[1], "Beta")


def test_raii_savepoints_and_nesting() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL);")

    # Reject empty savepoint name.
    with assert_raises[SqliteError]():
        var _bad = db.savepoint("")

    # Outer transaction persists even when an inner savepoint rolls back on error.
    var tx = db.transaction(.immediate)
    _ = tx.execute("INSERT INTO items (name) VALUES (?)", "outer-kept")

    with assert_raises[Error]():
        _failing_savepoint(db)

    # Nested savepoint with quotes in name commits cleanly into outer tx.
    var sp1 = tx.savepoint("sp_outer")
    _ = sp1.execute("INSERT INTO items (name) VALUES (?)", "sp1-kept")
    var sp2 = sp1.savepoint('inner "quoted"')
    _ = sp2.execute("INSERT INTO items (name) VALUES (?)", "sp2-kept")
    sp2^.release()

    # Explicit savepoint rollback discards only its own writes.
    var sp3 = sp1.savepoint("sp_discard")
    _ = sp3.execute("INSERT INTO items (name) VALUES (?)", "sp3-discarded")
    sp3^.rollback()

    sp1^.commit()
    tx^.commit()

    var names = db.query_all[String]("SELECT name FROM items ORDER BY id")
    assert_equal(len(names), 3)
    assert_equal(names[0], "outer-kept")
    assert_equal(names[1], "sp1-kept")
    assert_equal(names[2], "sp2-kept")


def test_bind_struct_and_execute_many_structs() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE products ("
        " id INTEGER PRIMARY KEY,"
        " product_name TEXT NOT NULL,"
        " price REAL NOT NULL,"
        " note TEXT"
        ");"
    )

    # Single struct insert using mixed :, @, $ prefixes and sql_attr.column("product_name")
    var p1 = Product(0, String("Keyboard"), 149.0, String("tactile"), 99)
    var changed = db.execute_struct(
        (
            "INSERT INTO products (product_name, price, note)"
            " VALUES (:product_name, @price, $note)"
        ),
        p1,
    )
    assert_equal(changed, Int64(1))

    # strict=True raises because `id` field has no placeholder in SQL.
    with assert_raises[SqliteError]():
        _ = db.execute_struct(
            (
                "INSERT INTO products (product_name, price, note)"
                " VALUES (:product_name, :price, :note)"
            ),
            p1,
            strict=True,
        )

    # Batch struct execution inside a transaction (parameter map resolved once).
    var batch = List[Product]()
    batch.append(Product(0, String("Mouse"), 79.5, None, 1))
    batch.append(Product(0, String("Monitor"), 399.0, String("4K"), 2))
    var tx = db.transaction()
    var total_changed = tx.execute_many_structs(
        (
            "INSERT INTO products (product_name, price, note)"
            " VALUES (:product_name, :price, :note)"
        ),
        Span(batch),
    )
    tx^.commit()
    assert_equal(total_changed, Int64(2))

    var decoded = db.query_all_by_name[Product](
        "SELECT id, product_name, price, note FROM products ORDER BY id"
    )
    assert_equal(len(decoded), 3)
    assert_equal(decoded[0].name, "Keyboard")
    assert_equal(decoded[0].note.or_else(String("")), "tactile")
    assert_equal(decoded[1].name, "Mouse")
    assert_false(Bool(decoded[1].note))
    assert_equal(decoded[2].name, "Monitor")


def test_sql_value_custom_traits_and_tuple_decoding() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE dyn (v ANY);")

    # 1. Dynamic SqlValue round-trip across all 5 SQLite storage classes
    var blob_bytes: List[Byte] = [Byte(1), Byte(2), Byte(3)]
    _ = db.execute("INSERT INTO dyn (v) VALUES (?)", SqlValue.null())
    _ = db.execute("INSERT INTO dyn (v) VALUES (?)", SqlValue.integer(42))
    _ = db.execute("INSERT INTO dyn (v) VALUES (?)", SqlValue.float(3.5))
    _ = db.execute(
        "INSERT INTO dyn (v) VALUES (?)", SqlValue.text(String("hi"))
    )
    _ = db.execute("INSERT INTO dyn (v) VALUES (?)", SqlValue.blob(blob_bytes^))

    var vals = db.query_all[SqlValue]("SELECT v FROM dyn ORDER BY rowid")
    assert_equal(len(vals), 5)
    assert_true(vals[0].is_null())
    assert_equal(vals[1].as_int64().or_else(0), Int64(42))
    assert_equal(vals[2].as_float64().or_else(0.0), 3.5)
    assert_equal(vals[3].as_text().or_else(String("")), "hi")
    assert_true(vals[4].column_type() == .blob)

    var st_dyn = db.prepare("SELECT v FROM dyn WHERE rowid = 2")
    assert_true(st_dyn.step())
    assert_equal(st_dyn.column_value(0), SqlValue.integer(42))
    assert_equal(st_dyn.row().get_value("v"), SqlValue.integer(42))

    # 2. Custom ToSql / FromSql type (directly, in Optional, and inside structs)
    db.exec(
        "CREATE TABLE accounts ("
        " id INTEGER PRIMARY KEY,"
        " role TEXT NOT NULL,"
        " backup_role TEXT"
        ");"
    )
    var acc1 = Account(1, Role(String("admin")), Role(String("member")))
    var acc2 = Account(2, Role(String("member")), None)
    _ = db.execute_struct(
        (
            "INSERT INTO accounts (id, role, backup_role)"
            " VALUES (:id, :role, :backup_role)"
        ),
        acc1,
    )
    _ = db.execute_struct(
        (
            "INSERT INTO accounts (id, role, backup_role)"
            " VALUES (:id, :role, :backup_role)"
        ),
        acc2,
    )

    var loaded = db.query_all[Account](
        "SELECT id, role, backup_role FROM accounts ORDER BY id"
    )
    assert_equal(len(loaded), 2)
    assert_equal(loaded[0], acc1)
    assert_equal(loaded[1], acc2)

    var single_role = db.query_scalar[Role](
        "SELECT role FROM accounts WHERE id = ?", Int64(1)
    )
    assert_equal(single_role, Role(String("admin")))

    # Invalid custom value raises FromSql SqliteError
    _ = db.execute(
        "INSERT INTO accounts (id, role, backup_role) VALUES (?, ?, ?)",
        Int64(3),
        "supervillain",
        Null(),
    )
    var caught_bad_role = False
    try:
        _ = db.query_one[Account](
            "SELECT id, role, backup_role FROM accounts WHERE id = ?", Int64(3)
        )
    except err:
        caught_bad_role = True
        assert_equal(err.code, Int32(SQLITE_MISMATCH))
    assert_true(caught_bad_role)

    # 3. Tuple[...] positional decoding (query_all, query_one, query_opt, Row.as_tuple)
    var pairs = db.query_all[Tuple[Int64, String, Optional[String]]](
        "SELECT id, role, backup_role FROM accounts WHERE id <= 2 ORDER BY id"
    )
    assert_equal(len(pairs), 2)
    assert_equal(pairs[0][0], Int64(1))
    assert_equal(pairs[0][1], "admin")
    assert_equal(pairs[0][2].or_else(String("")), "member")
    assert_equal(pairs[1][0], Int64(2))
    assert_equal(pairs[1][1], "member")
    assert_false(Bool(pairs[1][2]))

    var one_tup = db.query_one[Tuple[Int64, Role]](
        "SELECT id, role FROM accounts WHERE id = ?", Int64(1)
    )
    assert_equal(one_tup[0], Int64(1))
    assert_equal(one_tup[1], Role(String("admin")))

    # Tuple column count mismatch raises SQLITE_MISMATCH
    with assert_raises[SqliteError]():
        _ = db.query_one[Tuple[Int64, String, String]](
            "SELECT id, role FROM accounts WHERE id = ?", Int64(1)
        )

    # Trivial Tuple[Int64, Float64] decoding + partial Tuple teardown on NULL
    var triv_tup = db.query_one[Tuple[Int64, Float64]]("SELECT 123, 4.5")
    assert_equal(triv_tup[0], Int64(123))
    assert_equal(triv_tup[1], 4.5)

    var caught_tup_null = False
    try:
        _ = db.query_one[Tuple[String, String]](
            "SELECT ?, ?",
            "a-heap-allocated-string-longer-than-inline-sso-capacity-for-teardown",
            None,
        )
    except err:
        caught_tup_null = True
        assert_equal(err.code, Int32(SQLITE_MISMATCH))
    assert_true(caught_tup_null)


def test_move_only_struct_and_accesses_contracts() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE things (id INTEGER PRIMARY KEY, name TEXT NOT NULL);")
    _ = db.execute("INSERT INTO things (name) VALUES (?)", "alpha")
    _ = db.execute("INSERT INTO things (name) VALUES (?)", "beta")

    # Move-only (non-Copyable) structs decode directly into List[T]
    var positional = db.query_all[MoveOnlyProduct](
        "SELECT id, name FROM things ORDER BY id"
    )
    assert_equal(len(positional), 2)
    assert_equal(positional[0].id, Int64(1))
    assert_equal(positional[0].name, "alpha")
    assert_equal(positional[1].name, "beta")

    var by_name = db.query_all_by_name[MoveOnlyProduct](
        "SELECT name, id FROM things ORDER BY id DESC"
    )
    assert_equal(len(by_name), 2)
    assert_equal(by_name[0].name, "beta")
    assert_equal(by_name[1].name, "alpha")

    # __accesses(imm Self.stmt_origin) on RowIter.error()/check() allows
    # reading the iterator's error status alongside immutable statement reads.
    var st = db.prepare("SELECT id, name FROM things ORDER BY id")
    var it = st.rows()
    var count = 0
    for _ in it:
        count += 1
    assert_equal(count, 2)
    assert_false(Bool(it.error()))
    assert_false(Bool(st.last_error()))
    it.check()
    st.check_error()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
