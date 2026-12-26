"""Hardening tests: interior NUL, trailing SQL comments, index clamping/bounds, RTLD.LOCAL backup_to, corrupt/readonly, and 10k leak soak."""

from std.collections import List
from std.ffi import c_int, external_call
from std.os import getenv, remove
from std.os.path import exists
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_true,
)

from moqlite import (
    ColumnType,
    Database,
    JournalMode,
    OpenOptions,
    SQLITE_BUSY,
    SQLITE_CANTOPEN,
    SQLITE_CONSTRAINT_UNIQUE,
    SQLITE_MISUSE,
    SQLITE_NOTADB,
    SQLITE_RANGE,
    SQLITE_READONLY,
    SqliteError,
    Synchronous,
    sql_attr,
)


def _temp_dir_prefix() -> String:
    var raw = getenv("TMPDIR", "/tmp")
    if raw.byte_length() == 0:
        return String("/tmp")
    return String(raw.rstrip("/"))


def _temp_db_path(tag: StaticString) -> String:
    var tmp_dir = _temp_dir_prefix()
    var pid = Int(external_call["getpid", c_int]())
    return String(t"{tmp_dir}/moqlite_hard_{pid}_{tag}.db")


def _temp_so_path(tag: StaticString) -> String:
    var tmp_dir = _temp_dir_prefix()
    var pid = Int(external_call["getpid", c_int]())
    if exists("/System/Library/Frameworks"):
        return String(t"{tmp_dir}/moqlite_hard_{pid}_{tag}.dylib")
    return String(t"{tmp_dir}/moqlite_hard_{pid}_{tag}.so")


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


def _make_str_with_nul_at(total_len: Int, nul_pos: Int) -> String:
    var buf = List[Byte](capacity=total_len)
    for i in range(total_len):
        if i == nul_pos:
            buf.append(Byte(0))
        else:
            buf.append(Byte(ord("a")))
    return String(StringSpan(unsafe_from_utf8=Span(buf)))


@fieldwise_init
struct _NulColParam(Copyable, Movable):
    @__annotation(sql_attr.column("a\0b"))
    var val: Int64


def test_interior_nul_rejections() raises:
    var db = Database.open_in_memory()
    var nul_sql = String("SELECT 1;\0SELECT 2;")
    var nul_name = String("a\0b")

    var rejects = 0
    # Database.exec / prepare / savepoint / wal_checkpoint / backup_to
    try:
        db.exec(nul_sql)
    except err:
        assert_equal(err.code, Int32(SQLITE_MISUSE))
        rejects += 1
    try:
        _ = db.prepare(nul_sql)
    except err:
        assert_equal(err.code, Int32(SQLITE_MISUSE))
        rejects += 1
    try:
        var _sp = db.savepoint(nul_name)
    except err:
        assert_equal(err.code, Int32(SQLITE_MISUSE))
        rejects += 1
    try:
        _ = db.wal_checkpoint(.passive, db_name=nul_name)
    except err:
        assert_equal(err.code, Int32(SQLITE_MISUSE))
        rejects += 1

    var dst = Database.open_in_memory()
    try:
        db.backup_to(dst, src_name=nul_name)
    except err:
        assert_equal(err.code, Int32(SQLITE_MISUSE))
        rejects += 1
    try:
        db.backup_to(dst, dest_name=nul_name)
    except err:
        assert_equal(err.code, Int32(SQLITE_MISUSE))
        rejects += 1
    dst^.close()

    # Transaction.exec & Savepoint.exec
    var tx = db.transaction()
    try:
        tx.exec(nul_sql)
    except err:
        assert_equal(err.code, Int32(SQLITE_MISUSE))
        rejects += 1
    var sp = tx.savepoint("clean_sp")
    try:
        sp.exec(nul_sql)
    except err:
        assert_equal(err.code, Int32(SQLITE_MISUSE))
        rejects += 1
    sp^.release()
    tx^.rollback()

    # Database.open path/URI & options.library_path
    try:
        var _bad = Database.open(String("file:foo\0bar.db"))
    except err:
        assert_equal(err.code, Int32(SQLITE_MISUSE))
        rejects += 1
    try:
        var _bad2 = Database.open(
            ":memory:",
            OpenOptions(library_path=String("/tmp/lib\0bad.so")),
        )
    except err:
        assert_equal(err.code, Int32(SQLITE_MISUSE))
        rejects += 1

    # parameter_index at NUL offsets 0, 126, 127, 150 (stack vs heap buffer paths).
    var st = db.prepare("SELECT :x")
    var offsets = List[Int]()
    offsets.append(0)
    offsets.append(126)
    offsets.append(127)
    offsets.append(150)
    for off in offsets:
        var bad_param = _make_str_with_nul_at(off + 10, off)
        try:
            _ = st.parameter_index(bad_param)
        except err:
            assert_equal(err.code, Int32(SQLITE_MISUSE))
            rejects += 1

    # _lookup_prefixed_param via bind_struct + sql_attr.column("a\0b")!
    try:
        st.bind_struct(_NulColParam(1))
    except err:
        assert_equal(err.code, Int32(SQLITE_MISUSE))
        rejects += 1

    assert_equal(rejects, 15)


def test_trailing_sql_and_unterminated_comments() raises:
    var db = Database.open_in_memory()

    var bad_sqls = List[String]()
    bad_sqls.append(String("SELECT 1; /*/"))
    bad_sqls.append(String("SELECT 1; /*"))
    bad_sqls.append(String("SELECT 1; /* unclosed"))
    bad_sqls.append(String("SELECT 1; /* * /"))
    bad_sqls.append(String("SELECT 1; /*a*/ /*/"))
    bad_sqls.append(String("SELECT 1; SELECT 2"))
    bad_sqls.append(String("SELECT 1; ; /* ok */ SELECT 2"))
    bad_sqls.append(String("SELECT 1;\0"))
    bad_sqls.append(String("SELECT 1; /* a \0 */"))
    bad_sqls.append(String("SELECT 1; -- a \0"))

    for bad in bad_sqls:
        var caught = False
        try:
            _ = db.prepare(bad)
        except:
            caught = True
        assert_true(caught)

    var good_sqls = List[String]()
    good_sqls.append(String("SELECT 1;; /* ok */"))
    good_sqls.append(String("SELECT 1; /*/ */"))
    good_sqls.append(String("SELECT 1; /* ok */ -- tail"))
    good_sqls.append(String("SELECT 1;   ; \t\n -- /* not a block comment"))
    good_sqls.append(String("SELECT 1; /* a */ /* b */ ;"))
    good_sqls.append(String("SELECT 1; /**/"))

    for good in good_sqls:
        var val = db.query_scalar[Int64](good)
        assert_equal(val, Int64(1))


def test_clamp_col_index_and_checked_bind_index() raises:
    var db = Database.open_in_memory()
    var st = db.prepare(
        "SELECT 11 AS c0, 2.5 AS c1, 'hello' AS c2, X'AABB' AS c3"
    )
    assert_true(st.step())

    var bad_cols = List[Int]()
    bad_cols.append(1 << 32)
    bad_cols.append((1 << 32) + 1)
    bad_cols.append((1 << 32) + 2)
    bad_cols.append((1 << 32) + 3)
    bad_cols.append(Int(Int32.max) + 1)
    bad_cols.append(Int(Int32.max))
    bad_cols.append(Int(Int32.min))
    bad_cols.append(Int(Int32.min) - 1)
    bad_cols.append(Int.min)
    bad_cols.append(Int.max)
    bad_cols.append(-1)
    bad_cols.append(-2)
    bad_cols.append(4)

    var r = st.row()
    for bad in bad_cols:
        # All 18 Statement.column_* accessors return safe sentinels.
        assert_equal(st.column_name(bad), "")
        assert_true(st.column_type(bad) == ColumnType.null)
        assert_true(st.column_is_null(bad))
        assert_equal(st.column_int64(bad), Int64(0))
        assert_equal(st.column_int(bad), 0)
        assert_false(Bool(st.column_optional_int64(bad)))
        assert_equal(st.column_float64(bad), 0.0)
        assert_false(Bool(st.column_optional_float64(bad)))
        assert_false(st.column_bool(bad))
        assert_false(Bool(st.column_optional_bool(bad)))
        assert_equal(len(st.column_bytes(bad)), 0)
        assert_equal(st.column_str(bad), "")
        assert_equal(st.column_text(bad), "")
        assert_false(Bool(st.column_optional_text(bad)))
        assert_equal(len(st.column_blob_bytes(bad)), 0)
        assert_equal(len(st.column_blob(bad)), 0)
        assert_false(Bool(st.column_optional_blob(bad)))
        assert_true(st.column_value(bad).is_null())

        # All 17 Row.* accessors return safe sentinels.
        assert_true(r.column_type(bad) == ColumnType.null)
        assert_equal(r.column_name(bad), "")
        assert_true(r.is_null(bad))
        assert_equal(r.get_int64(bad), Int64(0))
        assert_equal(r.get_int(bad), 0)
        assert_false(Bool(r.get_optional_int64(bad)))
        assert_equal(r.get_float64(bad), 0.0)
        assert_false(Bool(r.get_optional_float64(bad)))
        assert_false(r.get_bool(bad))
        assert_false(Bool(r.get_optional_bool(bad)))
        assert_equal(len(r.get_bytes(bad)), 0)
        assert_equal(r.get_str(bad), "")
        assert_equal(r.get_text(bad), "")
        assert_false(Bool(r.get_optional_text(bad)))
        assert_equal(len(r.get_blob_bytes(bad)), 0)
        assert_equal(len(r.get_blob(bad)), 0)
        assert_true(r.get_value(bad).is_null())

        # Row.get[T](bad) raises SQLITE_RANGE.
        var caught_rng = False
        try:
            _ = r.get[Int64](bad)
        except err:
            caught_rng = err.is_range() and err.code == Int32(SQLITE_RANGE)
        assert_true(caught_rng)

    # Alias-mutation check: valid columns 0..3 remain completely unmutated!
    assert_true(st.column_type(0) == ColumnType.integer)
    assert_equal(st.column_int64(0), Int64(11))
    assert_true(st.column_type(1) == ColumnType.float)
    assert_equal(st.column_float64(1), 2.5)
    assert_true(st.column_type(2) == ColumnType.text)
    assert_equal(st.column_str(2), "hello")
    assert_true(st.column_type(3) == ColumnType.blob)
    assert_equal(len(st.column_blob_bytes(3)), 2)

    # Missing and embedded-NUL column name lookup return None / raise.
    assert_false(Bool(r.column_index("nope")))
    assert_false(Bool(r.column_index(String("c0\0extra"))))
    var caught_name = False
    try:
        _ = r.get[Int64]("nope")
    except:
        caught_name = True
    assert_true(caught_name)

    # Drain to SQLITE_DONE and verify safe sentinel reads.
    assert_false(st.step())
    assert_true(st.column_type(0) == ColumnType.null)
    assert_true(st.column_is_null(0))

    # 0-column DDL statement.
    var ddl = db.prepare("CREATE TABLE z (id INTEGER)")
    assert_equal(ddl.column_count(), 0)
    assert_true(ddl.column_type(0) == ColumnType.null)
    assert_true(ddl.column_is_null(0))

    # Checked bind index across ALL 12 direct bind_* / unsafe_bind_* overloads + bind[UInt64].
    var bst = db.prepare("SELECT ?")
    bst.bind_int64(1, Int64(777))

    var bad_binds = List[Int]()
    bad_binds.append(0)
    bad_binds.append(-1)
    bad_binds.append(Int.min)
    bad_binds.append(Int(Int32.min) - 1)
    bad_binds.append(Int(Int32.max) + 1)
    bad_binds.append(1 << 32)
    bad_binds.append((1 << 32) + 1)
    bad_binds.append(Int.max)

    var txt = String("abc")
    var blob: List[Byte] = [Byte(1), Byte(2)]
    for bidx in bad_binds:
        var cnt = 0
        try:
            bst.bind_int64(bidx, 1)
        except err:
            assert_equal(err.code, Int32(SQLITE_RANGE))
            cnt += 1
        try:
            bst.bind_int(bidx, 1)
        except err:
            assert_equal(err.code, Int32(SQLITE_RANGE))
            cnt += 1
        try:
            bst.bind_float64(bidx, 1.0)
        except err:
            assert_equal(err.code, Int32(SQLITE_RANGE))
            cnt += 1
        try:
            bst.bind_bool(bidx, True)
        except err:
            assert_equal(err.code, Int32(SQLITE_RANGE))
            cnt += 1
        try:
            bst.bind_null(bidx)
        except err:
            assert_equal(err.code, Int32(SQLITE_RANGE))
            cnt += 1
        try:
            bst.bind_optional_int64(bidx, Optional[Int64](5))
        except err:
            assert_equal(err.code, Int32(SQLITE_RANGE))
            cnt += 1
        try:
            bst.bind_text(bidx, txt.as_bytes())
        except err:
            assert_equal(err.code, Int32(SQLITE_RANGE))
            cnt += 1
        try:
            bst.bind_text(bidx, StringSpan(txt))
        except err:
            assert_equal(err.code, Int32(SQLITE_RANGE))
            cnt += 1
        try:
            bst.unsafe_bind_text_static(bidx, txt)
        except err:
            assert_equal(err.code, Int32(SQLITE_RANGE))
            cnt += 1
        try:
            bst.bind_optional_text(bidx, Optional[String](txt.copy()))
        except err:
            assert_equal(err.code, Int32(SQLITE_RANGE))
            cnt += 1
        try:
            bst.bind_blob(bidx, Span(blob))
        except err:
            assert_equal(err.code, Int32(SQLITE_RANGE))
            cnt += 1
        try:
            bst.unsafe_bind_blob_static(bidx, Span(blob))
        except err:
            assert_equal(err.code, Int32(SQLITE_RANGE))
            cnt += 1
        try:
            bst.bind(bidx, UInt64(9))
        except err:
            assert_equal(err.code, Int32(SQLITE_RANGE))
            cnt += 1
        assert_equal(cnt, 13)

    # Param 1 must remain intact.
    assert_true(bst.step())
    assert_equal(bst.column_int64(0), Int64(777))
    bst.reset()


def _trigger_stale_unique(ref db: Database) raises:
    db.exec(
        "CREATE TEMP TABLE st_uq (id INTEGER PRIMARY KEY, k INTEGER UNIQUE);"
    )
    _ = db.execute("INSERT INTO st_uq (k) VALUES (1)")
    var caught = False
    try:
        _ = db.execute("INSERT INTO st_uq (k) VALUES (1)")
    except err:
        caught = err.extended_code == Int32(SQLITE_CONSTRAINT_UNIQUE)
    assert_true(caught)


def _capture_backup_error(
    ref src: Database,
    mut dst: Database,
    *,
    src_name: StringSpan = "main",
    dest_name: StringSpan = "main",
    pages_per_step: Int = -1,
) -> Optional[SqliteError]:
    try:
        src.backup_to(
            dst,
            src_name=src_name,
            dest_name=dest_name,
            pages_per_step=pages_per_step,
        )
        return None
    except err:
        return err^


def _run_rtld_and_backup_hardening(
    alt1_so: String,
    alt2_so: String,
    ro_wal_path: String,
    ro_del_path: String,
    lock_path: String,
) raises:
    # 1. Default + RTLD.LOCAL copied DSOs coexist cleanly with distinct interrupt function pointers.
    var db_def = Database.open_in_memory()
    var db_alt1 = Database.open(
        ":memory:",
        OpenOptions(
            journal_mode=JournalMode.memory,
            synchronous=Synchronous.off,
            library_path=alt1_so.copy(),
        ),
    )
    var db_alt2 = Database.open(
        ":memory:",
        OpenOptions(
            journal_mode=JournalMode.memory,
            synchronous=Synchronous.off,
            library_path=alt2_so.copy(),
        ),
    )
    assert_true(
        db_def.interrupt_handle()._interrupt_fn_addr
        != db_alt1.interrupt_handle()._interrupt_fn_addr
    )

    db_alt1.exec("CREATE TABLE b (id INTEGER PRIMARY KEY, v TEXT);")
    _ = db_alt1.execute("INSERT INTO b (id, v) VALUES (1, 'one'), (2, 'two')")

    # Cross-DSO backup_to rejected with SQLITE_MISUSE.
    var e_cross1 = _capture_backup_error(db_def, db_alt1)
    assert_true(Bool(e_cross1))
    assert_equal(e_cross1.value().code, Int32(SQLITE_MISUSE))
    var e_cross2 = _capture_backup_error(db_alt1, db_def)
    assert_true(Bool(e_cross2))
    assert_equal(e_cross2.value().code, Int32(SQLITE_MISUSE))

    # Same-DSO stepped backup succeeds (alt2 is a separate copy, so open dst on alt1).
    var db_alt1_dst = Database.open(
        ":memory:",
        OpenOptions(
            journal_mode=JournalMode.memory,
            synchronous=Synchronous.off,
            library_path=alt1_so.copy(),
        ),
    )
    db_alt1.backup_to(db_alt1_dst, pages_per_step=1)
    assert_equal(
        db_alt1_dst.query_scalar[Int64]("SELECT COUNT(*) FROM b"), Int64(2)
    )

    # pages_per_step=0 -> SQLITE_MISUSE; > Int32.max -> SQLITE_RANGE; missing db_name -> error 1.
    var e_zero = _capture_backup_error(db_alt1, db_alt1_dst, pages_per_step=0)
    assert_true(Bool(e_zero))
    assert_equal(e_zero.value().code, Int32(SQLITE_MISUSE))

    var e_rng = _capture_backup_error(
        db_alt1, db_alt1_dst, pages_per_step=Int(Int32.max) + 1
    )
    assert_true(Bool(e_rng))
    assert_true(e_rng.value().is_range())

    var e_src = _capture_backup_error(
        db_alt1, db_alt1_dst, src_name="no_such_schema"
    )
    assert_true(Bool(e_src))
    assert_equal(e_src.value().code, Int32(1))

    var e_dst = _capture_backup_error(
        db_alt1, db_alt1_dst, dest_name="no_such_schema"
    )
    assert_true(Bool(e_dst))
    assert_equal(e_dst.value().code, Int32(1))

    db_alt1_dst^.close()
    db_alt2^.close()
    db_alt1^.close()

    # 2. backup_to finish-before-error stale UNIQUE regression (read-only WAL & DELETE).
    db_def.exec("CREATE TABLE src_t (id INTEGER PRIMARY KEY, body TEXT);")
    _ = db_def.execute("INSERT INTO src_t (id, body) VALUES (1, 'payload')")

    for mode_idx in range(2):
        var p = ro_wal_path if mode_idx == 0 else ro_del_path
        var jm = JournalMode.wal if mode_idx == 0 else JournalMode.delete
        var init = Database.open(
            p,
            OpenOptions(journal_mode=jm),
        )
        init.exec("CREATE TABLE src_t (id INTEGER PRIMARY KEY, body TEXT);")
        init^.close()

        var ro_dst = Database.open(p, OpenOptions.read_only_defaults())
        _trigger_stale_unique(ro_dst)
        var caught_ro = False
        try:
            db_def.backup_to(ro_dst)
        except err:
            caught_ro = True
            assert_equal(err.code, Int32(SQLITE_READONLY))
            assert_equal(err.extended_code, Int32(SQLITE_READONLY))
            assert_true("attempt to write a readonly database" in err.message)
        assert_true(caught_ro)
        ro_dst^.close()

    # 3. Writable dest with stale UNIQUE + persistent BEGIN EXCLUSIVE on second conn -> SQLITE_BUSY.
    var l_init = Database.open(lock_path)
    l_init.exec("CREATE TABLE src_t (id INTEGER PRIMARY KEY, body TEXT);")
    l_init^.close()

    var locker = Database.open(lock_path, OpenOptions(busy_timeout_ms=0))
    var ltx = locker.transaction(.exclusive)
    _ = ltx.execute("INSERT INTO src_t (id, body) VALUES (1, 'lock')")

    var busy_dst = Database.open(lock_path, OpenOptions(busy_timeout_ms=0))
    _trigger_stale_unique(busy_dst)
    var caught_busy = False
    try:
        db_def.backup_to(busy_dst)
    except err:
        caught_busy = True
        assert_equal(err.code, Int32(SQLITE_BUSY))
        assert_equal(err.extended_code, Int32(SQLITE_BUSY))
        assert_true("database is locked" in err.message)
    assert_true(caught_busy)
    busy_dst^.close()
    ltx^.rollback()
    locker^.close()
    db_def^.close()


def test_rtld_local_copied_so_and_backup_to_hardening() raises:
    var alt1 = _temp_so_path("alt1")
    var alt2 = _temp_so_path("alt2")
    var ro_wal = _temp_db_path("ro_wal")
    var ro_del = _temp_db_path("ro_del")
    var lock_db = _temp_db_path("lock_dst")
    _copy_sqlite_lib(alt1)
    _copy_sqlite_lib(alt2)
    _cleanup_db_files(ro_wal)
    _cleanup_db_files(ro_del)
    _cleanup_db_files(lock_db)
    try:
        _run_rtld_and_backup_hardening(alt1, alt2, ro_wal, ro_del, lock_db)
    finally:
        _cleanup_file(alt1)
        _cleanup_file(alt2)
        _cleanup_db_files(ro_wal)
        _cleanup_db_files(ro_del)
        _cleanup_db_files(lock_db)


def _run_corrupt_and_readonly_test(
    corrupt_path: String, ro_path: String, missing_path: String
) raises:
    # Corrupt file header -> SQLITE_NOTADB (26).
    with open(corrupt_path, "w") as f:
        f.write("this is definitely not a valid sqlite database header bytes!")

    var caught_notadb = False
    try:
        var cdb = Database.open(corrupt_path)
        _ = cdb.query_scalar[Int64]("SELECT COUNT(*) FROM sqlite_master")
    except err:
        caught_notadb = (
            err.code == Int32(SQLITE_NOTADB) and not err.is_corrupt()
        )
    assert_true(caught_notadb)

    # Readonly write -> SQLITE_READONLY (8).
    var w = Database.open(ro_path)
    w.exec("CREATE TABLE t (x INTEGER);")
    w^.close()
    var r = Database.open(ro_path, OpenOptions.read_only_defaults())
    var caught_ro = False
    try:
        _ = r.execute("INSERT INTO t (x) VALUES (1)")
    except err:
        caught_ro = err.is_readonly() and err.code == Int32(SQLITE_READONLY)
    assert_true(caught_ro)
    r^.close()

    # Missing file with create=False -> SQLITE_CANTOPEN (14).
    var caught_missing = False
    try:
        var _m = Database.open(missing_path, OpenOptions(create=False))
    except err:
        caught_missing = err.code == Int32(SQLITE_CANTOPEN)
    assert_true(caught_missing)

    # Bad library_path -> SQLITE_CANTOPEN (14).
    var caught_lib = False
    try:
        var _l = Database.open(
            ":memory:",
            OpenOptions(
                library_path=String("/tmp/nonexistent_moqlite_libsqlite3.so")
            ),
        )
    except err:
        caught_lib = err.code == Int32(SQLITE_CANTOPEN)
    assert_true(caught_lib)

    # Note: closing a Database with an unfinalized live Statement is statically
    # rejected by Mojo's borrow checker (`fail_close_with_live_stmt.mojo` in
    # `tests/compile_fail/runner.mojo`).
    var clean = Database.open_in_memory()
    clean^.close()


def test_corrupt_notadb_readonly_and_unfinalized_close() raises:
    var corrupt_path = _temp_db_path("corrupt")
    var ro_path = _temp_db_path("readonly")
    var missing_path = _temp_db_path("missing")
    _cleanup_db_files(corrupt_path)
    _cleanup_db_files(ro_path)
    _cleanup_db_files(missing_path)
    try:
        _run_corrupt_and_readonly_test(corrupt_path, ro_path, missing_path)
    finally:
        _cleanup_db_files(corrupt_path)
        _cleanup_db_files(ro_path)
        _cleanup_db_files(missing_path)


def test_10k_cycle_leak_soak() raises:
    # Verified zero-byte leak under ASan+LSan.
    for i in range(10_000):
        var db = Database.open_in_memory()
        var st = db.prepare("SELECT ? + 1, ?")
        assert_equal(st.sql(), "SELECT ? + 1, ?")
        st.bind_all(Int64(i), "row")
        assert_true(st.step())
        assert_equal(st.column_int64(0), Int64(i + 1))
        assert_equal(st.column_str(1), "row")
        st.reset()

        if i % 500 == 0:
            try:
                _ = db.query_opt[Int64]("SELECT 'not-an-int'")
            except:
                pass
            try:
                _ = db.execute("INSERT INTO missing_tbl VALUES (?)", Int64(1))
            except:
                pass

        _ = st^
        db^.close()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
