"""Reflection, exception-safety, busy-reset, bind_struct edge-length, and streaming ergonomics tests."""

from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_true,
)

from moqlite import (
    Database,
    SQLITE_MISMATCH,
    SqliteError,
    sql_attr,
)


def _repeat_str(ch: StaticString, count: Int) -> String:
    var out = String(capacity_bytes=count * ch.byte_length())
    for _ in range(count):
        out += ch
    return out^


def _repeat_bytes(val: Byte, count: Int) -> List[Byte]:
    var out = List[Byte](capacity=count)
    for _ in range(count):
        out.append(val)
    return out^


struct HeapSkip(Copyable, Defaultable, Movable):
    var payload: String

    def __init__(out self):
        self.payload = _repeat_str("S", 256)


@fieldwise_init
struct PartialHeapRow(Copyable, Movable):
    var title: String
    var blob: List[Byte]

    @__annotation(sql_attr.skip)
    var skipped: HeapSkip
    var count: Int64


@fieldwise_init
struct FailFirstRow(Copyable, Movable):
    var bad_id: Int64
    var title: String

    @__annotation(sql_attr.skip)
    var skipped: HeapSkip
    var blob: List[Byte]


@fieldwise_init
struct MoveOnlyItem(Movable):
    var id: Int64
    var name: String


@fieldwise_init
struct EdgeLenParams(Copyable, Movable):
    @__annotation(
        sql_attr.column(
            "p126_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        )
    )
    var p126: Int64

    @__annotation(
        sql_attr.column(
            "p127_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
            "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        )
    )
    var p127: Int64

    @__annotation(
        sql_attr.column(
            "p128_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
            "ccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
        )
    )
    var p128: Int64

    @__annotation(
        sql_attr.column(
            "p200_dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
            "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
            "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
            "ddddddd"
        )
    )
    var p200: Int64

    @__annotation(sql_attr.skip)
    var ignored: HeapSkip


def test_partial_init_exception_safety() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE items ("
        " title TEXT NOT NULL,"
        " blob BLOB NOT NULL,"
        " count TEXT NOT NULL"
        ");"
    )
    var long_title = _repeat_str("T", 256)
    var long_blob = _repeat_bytes(Byte(0xAB), 256)
    _ = db.execute(
        "INSERT INTO items (title, blob, count) VALUES (?, ?, ?)",
        long_title,
        long_blob,
        "not-an-int",
    )

    var st_pos = db.prepare("SELECT title, blob, count FROM items")
    var st_name = db.prepare("SELECT count, blob, title FROM items")
    var st_first = db.prepare("SELECT count, title, blob FROM items")

    # 200x partial-init failures across all 6 query methods, Tuple, and MappedRowReader.
    # ASan+LSan verifies zero leaked heap String / List[Byte] / HeapSkip allocations.
    for _ in range(200):
        var caught = False
        try:
            _ = st_pos.query_all[PartialHeapRow]()
        except err:
            caught = err.is_mismatch()
        assert_true(caught)
        assert_false(st_pos.is_busy())

        caught = False
        try:
            _ = st_name.query_all_by_name[PartialHeapRow]()
        except err:
            caught = err.is_mismatch()
        assert_true(caught)
        assert_false(st_name.is_busy())

        caught = False
        try:
            _ = st_pos.query_opt[PartialHeapRow]()
        except err:
            caught = err.is_mismatch()
        assert_true(caught)
        assert_false(st_pos.is_busy())

        caught = False
        try:
            _ = st_name.query_opt_by_name[PartialHeapRow]()
        except err:
            caught = err.is_mismatch()
        assert_true(caught)
        assert_false(st_name.is_busy())

        caught = False
        try:
            _ = st_pos.query_one[PartialHeapRow]()
        except err:
            caught = err.is_mismatch()
        assert_true(caught)
        assert_false(st_pos.is_busy())

        caught = False
        try:
            _ = st_name.query_one_by_name[PartialHeapRow]()
        except err:
            caught = err.is_mismatch()
        assert_true(caught)
        assert_false(st_name.is_busy())

        # Fail at field 0 too.
        caught = False
        try:
            _ = st_first.query_one[FailFirstRow]()
        except err:
            caught = err.is_mismatch()
        assert_true(caught)
        assert_false(st_first.is_busy())

        # Tuple partial-init failure after heap String + List[Byte].
        caught = False
        try:
            _ = st_pos.query_one[Tuple[String, List[Byte], Int64]]()
        except err:
            caught = err.is_mismatch()
        assert_true(caught)
        assert_false(st_pos.is_busy())

        # MappedRowReader partial-init failure.
        st_name.reset()
        var reader = st_name.rows_by_name[PartialHeapRow]()
        caught = False
        try:
            _ = reader.try_next()
        except err:
            caught = err.is_mismatch()
        assert_true(caught)
        st_name.reset()
        assert_false(st_name.is_busy())


@fieldwise_init
struct SimpleRow(Copyable, Movable):
    var id: Int64
    var name: String


def test_busy_reset_across_query_methods() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE rows (id INTEGER PRIMARY KEY, name TEXT);")

    # 0-row case
    var q_zero = db.prepare("SELECT id, name FROM rows WHERE id > 999")
    assert_false(Bool(q_zero.query_opt[SimpleRow]()))
    assert_false(q_zero.is_busy())
    assert_false(Bool(q_zero.query_opt_by_name[SimpleRow]()))
    assert_false(q_zero.is_busy())
    assert_equal(len(q_zero.query_all[SimpleRow]()), 0)
    assert_false(q_zero.is_busy())
    assert_equal(len(q_zero.query_all_by_name[SimpleRow]()), 0)
    assert_false(q_zero.is_busy())
    var c0 = 0
    try:
        _ = q_zero.query_one[SimpleRow]()
    except:
        c0 += 1
    assert_false(q_zero.is_busy())
    try:
        _ = q_zero.query_one_by_name[SimpleRow]()
    except:
        c0 += 1
    assert_false(q_zero.is_busy())
    assert_equal(c0, 2)

    # 1-row and multi-row cases
    _ = db.execute("INSERT INTO rows (id, name) VALUES (1, 'a'), (2, 'b')")
    var q_one = db.prepare("SELECT id, name FROM rows WHERE id = 1")
    assert_equal(q_one.query_opt[SimpleRow]().value().id, Int64(1))
    assert_false(q_one.is_busy())
    assert_equal(q_one.query_opt_by_name[SimpleRow]().value().name, "a")
    assert_false(q_one.is_busy())
    assert_equal(q_one.query_one[SimpleRow]().id, Int64(1))
    assert_false(q_one.is_busy())
    assert_equal(q_one.query_one_by_name[SimpleRow]().name, "a")
    assert_false(q_one.is_busy())
    assert_equal(len(q_one.query_all[SimpleRow]()), 1)
    assert_false(q_one.is_busy())
    assert_equal(len(q_one.query_all_by_name[SimpleRow]()), 1)
    assert_false(q_one.is_busy())

    var q_multi = db.prepare("SELECT id, name FROM rows ORDER BY id")
    assert_equal(q_multi.query_opt[SimpleRow]().value().id, Int64(1))
    assert_false(q_multi.is_busy())
    assert_equal(q_multi.query_opt_by_name[SimpleRow]().value().id, Int64(1))
    assert_false(q_multi.is_busy())
    assert_equal(len(q_multi.query_all[SimpleRow]()), 2)
    assert_false(q_multi.is_busy())
    assert_equal(len(q_multi.query_all_by_name[SimpleRow]()), 2)
    assert_false(q_multi.is_busy())
    var cm = 0
    try:
        _ = q_multi.query_one[SimpleRow]()
    except:
        cm += 1
    assert_false(q_multi.is_busy())
    try:
        _ = q_multi.query_one_by_name[SimpleRow]()
    except:
        cm += 1
    assert_false(q_multi.is_busy())
    assert_equal(cm, 2)

    # Decode mismatch case
    var q_mis = db.prepare("SELECT 'bad' AS id, 'x' AS name")
    var mis = 0
    try:
        _ = q_mis.query_opt[SimpleRow]()
    except err:
        assert_equal(err.code, Int32(SQLITE_MISMATCH))
        mis += 1
    assert_false(q_mis.is_busy())
    try:
        _ = q_mis.query_opt_by_name[SimpleRow]()
    except err:
        assert_equal(err.code, Int32(SQLITE_MISMATCH))
        mis += 1
    assert_false(q_mis.is_busy())
    try:
        _ = q_mis.query_one[SimpleRow]()
    except err:
        assert_equal(err.code, Int32(SQLITE_MISMATCH))
        mis += 1
    assert_false(q_mis.is_busy())
    try:
        _ = q_mis.query_one_by_name[SimpleRow]()
    except err:
        assert_equal(err.code, Int32(SQLITE_MISMATCH))
        mis += 1
    assert_false(q_mis.is_busy())
    try:
        _ = q_mis.query_all[SimpleRow]()
    except err:
        assert_equal(err.code, Int32(SQLITE_MISMATCH))
        mis += 1
    assert_false(q_mis.is_busy())
    try:
        _ = q_mis.query_all_by_name[SimpleRow]()
    except err:
        assert_equal(err.code, Int32(SQLITE_MISMATCH))
        mis += 1
    assert_false(q_mis.is_busy())
    assert_equal(mis, 6)

    # Step-error case: invalid JSON passed to SQLite json().
    var q_err = db.prepare("SELECT json('{bad') AS id, 'x' AS name")
    var se = 0
    try:
        _ = q_err.query_opt[SimpleRow]()
    except:
        se += 1
    assert_false(q_err.is_busy())
    try:
        _ = q_err.query_opt_by_name[SimpleRow]()
    except:
        se += 1
    assert_false(q_err.is_busy())
    try:
        _ = q_err.query_one[SimpleRow]()
    except:
        se += 1
    assert_false(q_err.is_busy())
    try:
        _ = q_err.query_one_by_name[SimpleRow]()
    except:
        se += 1
    assert_false(q_err.is_busy())
    try:
        _ = q_err.query_all[SimpleRow]()
    except:
        se += 1
    assert_false(q_err.is_busy())
    try:
        _ = q_err.query_all_by_name[SimpleRow]()
    except:
        se += 1
    assert_false(q_err.is_busy())
    assert_equal(se, 6)


def test_bind_struct_edge_lengths_and_prefixes() raises:
    var db = Database.open_in_memory()
    var n126 = String(
        "p126_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    )
    var n127 = String(
        "p127_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    )
    var n128 = String(
        "p128_cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
        "ccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
    )
    var n200 = String(
        "p200_dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
        "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
        "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
        "ddddddd"
    )
    assert_equal(n126.byte_length(), 126)
    assert_equal(n127.byte_length(), 127)
    assert_equal(n128.byte_length(), 128)
    assert_equal(n200.byte_length(), 200)

    var sql = String(t"SELECT :{n126} + @{n127} + ${n128} + :{n200}")
    var st = db.prepare(sql)
    var params = EdgeLenParams(1, 20, 300, 4000, HeapSkip())
    st.bind_struct(params, strict=True)
    assert_true(st.step())
    assert_equal(st.column_int64(0), Int64(4321))
    st.reset()

    # strict=False ignores missing placeholders; strict=True raises.
    var st_partial = db.prepare(String(t"SELECT :{n126}"))
    st_partial.bind_struct(params, strict=False)
    assert_true(st_partial.step())
    assert_equal(st_partial.column_int64(0), Int64(1))
    st_partial.reset()

    var caught_strict = False
    try:
        st_partial.bind_struct(params, strict=True)
    except:
        caught_strict = True
    assert_true(caught_strict)

    # execute_many_structs with an empty slice returns 0 cleanly.
    db.exec("CREATE TABLE empty_t (id INTEGER PRIMARY KEY, name TEXT);")
    var empty_items = List[SimpleRow]()
    var changed = db.execute_many_structs(
        "INSERT INTO empty_t (id, name) VALUES (:id, :name)",
        Span(empty_items),
        strict=True,
    )
    assert_equal(changed, Int64(0))
    assert_equal(
        db.query_scalar[Int64]("SELECT COUNT(*) FROM empty_t"), Int64(0)
    )


def test_try_next_as_and_row_decoders() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE things (id INTEGER PRIMARY KEY, name TEXT);")
    _ = db.execute(
        "INSERT INTO things (id, name) VALUES (1, 'one'), (2, 'two')"
    )

    # try_next_as scalar
    var st_s = db.prepare("SELECT id FROM things ORDER BY id")
    assert_equal(st_s.try_next_as[Int64]().value(), Int64(1))
    assert_equal(st_s.try_next_as[Int64]().value(), Int64(2))
    assert_false(Bool(st_s.try_next_as[Int64]()))

    # try_next_as Tuple
    var st_t = db.prepare("SELECT id, name FROM things ORDER BY id")
    var t1 = st_t.try_next_as[Tuple[Int64, String]]().value()
    assert_equal(t1[0], Int64(1))
    assert_equal(t1[1], "one")
    st_t.reset()

    # try_next_as struct + mismatch
    var st_m = db.prepare("SELECT 'bad', 'two'")
    var caught_mis = False
    try:
        _ = st_m.try_next_as[SimpleRow]()
    except err:
        caught_mis = err.is_mismatch()
    assert_true(caught_mis)
    st_m.reset()

    # Row.as_tuple / as_struct / as_struct_by_name
    var st_r = db.prepare("SELECT name, id FROM things ORDER BY id")
    assert_true(st_r.step())
    var r = st_r.row()
    var rt = r.as_tuple[Tuple[String, Int64]]()
    assert_equal(rt[0], "one")
    assert_equal(rt[1], Int64(1))
    var rs = r.as_struct_by_name[SimpleRow]()
    assert_equal(rs.id, Int64(1))
    assert_equal(rs.name, "one")
    st_r.reset()

    var st_r2 = db.prepare("SELECT id, name FROM things ORDER BY id")
    assert_true(st_r2.step())
    var rs2 = st_r2.row().as_struct[SimpleRow]()
    assert_equal(rs2.id, Int64(1))
    assert_equal(rs2.name, "one")
    st_r2.reset()

    # MoveOnly query_one / query_opt / query_one_by_name / query_opt_by_name
    var mo1 = db.query_one[MoveOnlyItem](
        "SELECT id, name FROM things WHERE id = 1"
    )
    assert_equal(mo1.id, Int64(1))
    var mo2 = db.query_opt[MoveOnlyItem](
        "SELECT id, name FROM things WHERE id = 9"
    )
    assert_false(Bool(mo2))
    var mo3 = db.query_one_by_name[MoveOnlyItem](
        "SELECT name, id FROM things WHERE id = 2"
    )
    assert_equal(mo3.name, "two")
    var mo4 = db.query_opt_by_name[MoveOnlyItem](
        "SELECT name, id FROM things WHERE id = 2"
    )
    assert_true(Bool(mo4))

    # RowIter error clears after st.reset() (note: sqlite3_reset re-reports
    # the prior step error while still resetting the statement).
    var st_it = db.prepare("SELECT json('{bad')")
    for _ in st_it.rows():
        pass
    assert_true(Bool(st_it.last_error()))
    var reset_threw = False
    try:
        st_it.reset()
    except:
        reset_threw = True
    assert_true(reset_threw)
    assert_false(Bool(st_it.last_error()))
    assert_false(st_it.is_busy())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
