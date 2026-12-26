"""Zero-allocation verification tests using `LD_PRELOAD` / `DYLD_INSERT_LIBRARIES` `alloc_spy`."""

from std.benchmark import keep
from std.testing import TestSuite, assert_equal, assert_true
from support.alloc_spy_guard import AllocSpy

from moqlite import Database


def test_alloc_spy_sanity_detects_real_alloc() raises:
    var spy = AllocSpy()
    assert_true(spy.active)
    spy.reset()
    var probe = List[Byte](capacity=256)
    probe.append(Byte(1))
    keep(probe)
    var count = spy.count()
    var thread_count = spy.thread_count()
    _ = probe^
    assert_true(count >= 1)
    assert_true(thread_count >= 1)


def test_alloc_spy_sanity_detects_sqlite_open() raises:
    var spy = AllocSpy()
    assert_true(spy.active)
    spy.reset()
    var db = Database.open_in_memory()
    var thread_count = spy.thread_count()
    _ = db^
    assert_true(thread_count >= 1)


def test_alloc_spy_select_prepared_reuse_zero_alloc() raises:
    var spy = AllocSpy()
    assert_true(spy.active)

    var db = Database.open_in_memory()
    db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, k TEXT, v INTEGER);")
    _ = db.execute(
        "INSERT INTO items (id, k, v) VALUES (?, ?, ?)",
        Int64(1),
        "alpha",
        Int64(42),
    )

    var sel = db.prepare("SELECT id, k, v FROM items WHERE id = ? AND k = ?")
    var key = String("alpha")

    # Warm up statement cache / lookaside allocator before resetting counters.
    for _ in range(5):
        sel.reset()
        sel.bind_int64(1, Int64(1))
        sel.unsafe_bind_text_static(2, key)
        assert_true(sel.step())
        _ = sel.column_int64(0)
        _ = sel.column_str(1)
        _ = sel.column_int64(2)
        sel.reset()

    spy.reset()
    var total_v: Int64 = 0
    var total_bytes = 0
    for _ in range(1000):
        sel.reset()
        sel.bind_int64(1, Int64(1))
        sel.unsafe_bind_text_static(2, key)
        if sel.step():
            total_v += sel.column_int64(2)
            total_bytes += sel.column_str(1).byte_length()
        sel.reset()

    var thread_allocs = spy.thread_count()
    # Keep handles and static-bound buffer alive until after reading thread_count().
    _ = key^
    _ = sel^
    _ = db^

    if thread_allocs != 0:
        spy.dump_recent()
    assert_equal(total_v, Int64(42_000))
    assert_equal(total_bytes, 5_000)
    assert_equal(thread_allocs, UInt64(0))


def test_alloc_spy_generic_bind_256b_multirow_and_tx_insert_zero_alloc() raises:
    var spy = AllocSpy()
    assert_true(spy.active)

    var db = Database.open_in_memory()
    db.exec("CREATE TABLE rows (id INTEGER PRIMARY KEY, body TEXT);")
    var big_text = String("z" * 256)
    var tx = db.transaction()
    var ins = tx.prepare("INSERT INTO rows (id, body) VALUES (?, ?)")
    for i in range(10):
        ins.reset()
        ins.bind_int64(1, Int64(i + 1))
        ins.unsafe_bind_text_static(2, big_text)
        ins.run()
    # Pre-grow B-tree pages and return them to SQLite's freelist so steady-state
    # INSERT reuse measures moqlite + SQLite hot-path allocations, not page growth.
    for i in range(100):
        ins.reset()
        ins.bind_int64(1, Int64(1000 + i))
        ins.unsafe_bind_text_static(2, big_text)
        ins.run()
    ins.reset()
    _ = ins^
    tx.exec("DELETE FROM rows WHERE id >= 1000")
    tx^.commit()

    var sel_static = db.prepare(
        "SELECT id, body FROM rows WHERE body = ? LIMIT 1"
    )
    var body_static: StaticString = "zzz"
    var sel_big = db.prepare("SELECT id, body FROM rows ORDER BY id")

    # Warm up all statements before measurement.
    sel_static.bind(1, body_static)
    _ = sel_static.step()
    sel_static.reset()

    for _ in range(2):
        sel_big.reset()
        while sel_big.step():
            _ = sel_big.column_int64(0)
            _ = sel_big.column_str(1)
        sel_big.reset()

    # 3. INSERT inside a transaction (reusing prepared statement, small text stays in 1 page).
    db.exec("CREATE TABLE small (id INTEGER PRIMARY KEY, k TEXT);")
    var small_key = String("alpha")
    var tx2 = db.transaction()
    var ins2 = tx2.prepare("INSERT INTO small (id, k) VALUES (?, ?)")
    ins2.bind_int64(1, Int64(1))
    ins2.unsafe_bind_text_static(2, small_key)
    ins2.run()
    ins2.reset()

    var tx_upd = db.prepare("UPDATE rows SET body = ? WHERE id = ?")
    tx_upd.unsafe_bind_text_static(1, big_text)
    tx_upd.bind_int64(2, Int64(1))
    tx_upd.run()
    tx_upd.reset()

    spy.reset()

    # 1. Statement.bind(StaticString)
    for _ in range(100):
        sel_static.reset()
        sel_static.bind(1, body_static)
        _ = sel_static.step()
        sel_static.reset()

    # 2. Multi-row SELECT returning 256B TEXT via zero-copy column_str
    var seen_rows = 0
    var seen_bytes = 0
    for _ in range(40):
        sel_big.reset()
        while sel_big.step():
            seen_rows += 1
            seen_bytes += sel_big.column_str(1).byte_length()
        sel_big.reset()

    # 3. INSERT inside a transaction (100 rows, zero allocations)
    for i in range(100):
        ins2.reset()
        ins2.bind_int64(1, Int64(10 + i))
        ins2.unsafe_bind_text_static(2, small_key)
        ins2.run()
    ins2.reset()

    # 4. UPDATE 256B TEXT inside a transaction (100 updates, zero allocations)
    for i in range(100):
        tx_upd.reset()
        tx_upd.unsafe_bind_text_static(1, big_text)
        tx_upd.bind_int64(2, Int64((i % 10) + 1))
        tx_upd.run()
    tx_upd.reset()

    var thread_allocs = spy.thread_count()
    _ = tx_upd^
    _ = ins2^
    tx2^.commit()
    _ = sel_big^
    _ = sel_static^
    _ = small_key^
    _ = big_text^
    _ = db^

    if thread_allocs != 0:
        spy.dump_recent()
    assert_equal(seen_rows, 400)
    assert_equal(seen_bytes, 400 * 256)
    assert_equal(thread_allocs, UInt64(0))


def test_alloc_spy_transient_vs_static_4k_bind() raises:
    var spy = AllocSpy()
    assert_true(spy.active)

    var db = Database.open_in_memory()
    # Use `WHERE ? IS NOT NULL` so SQLite does not copy+NUL-terminate the 4096B
    # SQLITE_STATIC buffer inside `length()` / `sqlite3_column_text()`.
    var st = db.prepare("SELECT 1 WHERE ? IS NOT NULL")
    var long_key = String("A" * 4096)

    # Warm up SQLite execution path.
    st.bind_text(1, long_key)
    assert_true(st.step())
    assert_equal(st.column_int64(0), Int64(1))
    st.reset()

    # SQLITE_TRANSIENT on 4096B exceeds SQLite lookaside slots -> >= 1 malloc per bind.
    spy.reset()
    for _ in range(10):
        st.reset()
        st.bind_text(1, long_key)
        assert_true(st.step())
        assert_equal(st.column_int64(0), Int64(1))
        st.reset()
    var transient_allocs = spy.thread_count()
    if transient_allocs < UInt64(10):
        spy.dump_recent()

    # SQLITE_STATIC on 4096B is true zero-copy -> 0 mallocs.
    spy.reset()
    for _ in range(10):
        st.reset()
        st.unsafe_bind_text_static(1, long_key)
        assert_true(st.step())
        assert_equal(st.column_int64(0), Int64(1))
        st.reset()
    var static_allocs = spy.thread_count()

    _ = st^
    _ = long_key^
    _ = db^

    assert_true(
        transient_allocs >= UInt64(10),
        String(
            t"expected transient_allocs >= 10, got"
            t" transient={transient_allocs}, static={static_allocs}"
        ),
    )
    if static_allocs != 0:
        spy.dump_recent()
    assert_equal(static_allocs, UInt64(0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
