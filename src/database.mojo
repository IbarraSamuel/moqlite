"""RAII `Database` connection and auto-rollback `Transaction` guard."""

from std.collections import ImmSpan, List
from std.ffi import c_int
from std.memory import ImmPointer, Pointer

from .constants import (
    CheckpointMode,
    CheckpointResult,
    OpenOptions,
    SQLITE_DONE,
    SQLITE_OK,
    SQLITE_TOOBIG,
    TransactionMode,
)
from .error import SqliteError
from .ffi import _SqliteApi, _db_error
from .statement import Statement


def _has_trailing_sql(sql: ImmSpan[Byte, _], tail_addr: Int) -> Bool:
    # SAFETY: Comparing `tail_addr` (returned by `sqlite3_prepare_v2`) against
    # the address range of `sql` does not dereference out-of-bounds memory.
    var start_addr = Int(sql.unsafe_ptr())
    var length = len(sql)
    var end_addr = start_addr + length
    if tail_addr <= start_addr or tail_addr >= end_addr:
        return False
    var idx = tail_addr - start_addr
    while idx < length:
        var b = sql[idx]
        match b:
            case 0x20 | 0x09 | 0x0A | 0x0D | 0x0C | 0x0B | 0x00:
                idx += 1
                continue
            case _:
                pass
        # Skip `-- ...` line comments
        if b == Byte(0x2D) and idx + 1 < length and sql[idx + 1] == Byte(0x2D):
            idx += 2
            while idx < length and sql[idx] != Byte(0x0A):
                idx += 1
            continue
        # Skip `/* ... */` block comments
        if b == Byte(0x2F) and idx + 1 < length and sql[idx + 1] == Byte(0x2A):
            idx += 2
            while idx + 1 < length and not (
                sql[idx] == Byte(0x2A) and sql[idx + 1] == Byte(0x2F)
            ):
                idx += 1
            idx = idx + 2 if idx + 1 < length else length
            continue
        return True
    return False


@inline(.always)
def _prepare_stmt[
    origin: ImmOrigin
](
    api: ImmPointer[_SqliteApi, origin], db: Int, sql: ImmSpan[Byte, _]
) raises SqliteError -> Statement[origin]:
    var n = len(sql)
    if n == 0:
        raise SqliteError.library("prepare", String("SQL string is empty."))
    if n > Int(Int32.max):
        raise SqliteError.library(
            "prepare",
            String("SQL string exceeds SQLite 32-bit length limit."),
            code=SQLITE_TOOBIG,
        )
    var stmt_handle: Int = 0
    var tail_addr: Int = 0
    # SAFETY: `sql` points to `n` valid UTF-8 bytes and `stmt_handle` /
    # `tail_addr` live for the duration of `sqlite3_prepare_v2`.
    var rc = api[].prepare_v2(
        db,
        sql.unsafe_ptr(),
        c_int(n),
        Pointer(to=stmt_handle),
        Pointer(to=tail_addr),
    )
    if rc != SQLITE_OK:
        raise _db_error(api[], db, rc, "prepare")
    if stmt_handle == 0:
        raise SqliteError.library(
            "prepare", String("SQL string contained no executable statement.")
        )
    if _has_trailing_sql(sql, tail_addr):
        _ = api[].finalize(stmt_handle)
        raise SqliteError.library(
            "prepare",
            String(
                "Multiple SQL statements are not supported by"
                " prepare()/execute(); use Database.exec() for"
                " multi-statement scripts."
            ),
        )
    return Statement[origin](api, db, stmt_handle)


@inline(.always)
def _exec_cstr_raw(api: _SqliteApi, db: Int, sql_c: StaticString) -> c_int:
    # SAFETY: Caller guarantees `sql_c` is a NUL-terminated static SQL string.
    return api.exec(db, sql_c.unsafe_ptr(), Int(0), Int(0), Int(0))


@inline(.always)
def _exec_cstr(
    api: _SqliteApi, db: Int, sql_c: StaticString, operation: StaticString
) raises SqliteError:
    var rc = _exec_cstr_raw(api, db, sql_c)
    if rc != SQLITE_OK:
        raise _db_error(api, db, rc, operation)


@inline(.always)
def _exec_string_raw(api: _SqliteApi, db: Int, mut sql_c: String) -> c_int:
    return api.exec(db, sql_c.as_c_string_span().ptr(), Int(0), Int(0), Int(0))


@inline(.always)
def _exec_string(
    api: _SqliteApi,
    db: Int,
    var sql_c: String,
    operation: StaticString,
) raises SqliteError:
    var rc = _exec_string_raw(api, db, sql_c)
    if rc != SQLITE_OK:
        raise _db_error(api, db, rc, operation)


@inline(.always)
def _exec_sql(
    api: _SqliteApi,
    db: Int,
    sql: StringSpan,
    operation: StaticString = "exec",
) raises SqliteError:
    _exec_string(api, db, String(sql), operation)


@inline(.always)
def _savepoint_rollback_sql(quoted_name: StringSpan) -> String:
    return String(
        t"ROLLBACK TO SAVEPOINT {quoted_name}; RELEASE SAVEPOINT {quoted_name};"
    )


@inline(.always)
def _conn_last_insert_rowid(api: _SqliteApi, db: Int) -> Int64:
    return api.last_insert_rowid(db)


@inline(.always)
def _conn_changes(api: _SqliteApi, db: Int) -> Int64:
    return Int64(api.changes(db))


@inline(.always)
def _conn_total_changes(api: _SqliteApi, db: Int) -> Int64:
    return Int64(api.total_changes(db))


@inline(.always)
def _conn_errmsg(api: _SqliteApi, db: Int) -> String:
    # SAFETY: `sqlite3_errmsg` returns a valid NUL-terminated UTF-8 string.
    return String(unsafe_from_utf8_ptr=api.errmsg(db))


@inline(.always)
def _conn_errcode(api: _SqliteApi, db: Int) -> Int32:
    return Int32(api.errcode(db))


@inline(.always)
def _conn_extended_errcode(api: _SqliteApi, db: Int) -> Int32:
    return Int32(api.extended_errcode(db))


@inline(.always)
def _conn_execute[
    *Ts: AnyType
](
    api: _SqliteApi, db: Int, sql: StringSpan, *args: *Ts
) raises SqliteError -> Int64:
    var st = _prepare_stmt(Pointer(to=api), db, sql.as_bytes())
    st.bind_all(*args)
    st.run()
    return _conn_changes(api, db)


@inline(.always)
def _conn_execute_struct[
    T: AnyType
](
    api: _SqliteApi,
    db: Int,
    sql: StringSpan,
    ref val: T,
    *,
    strict: Bool = False,
) raises SqliteError -> Int64:
    var st = _prepare_stmt(Pointer(to=api), db, sql.as_bytes())
    st.bind_struct(val, strict=strict)
    st.run()
    return _conn_changes(api, db)


@inline(.always)
def _conn_execute_many_structs[
    T: AnyType
](
    api: _SqliteApi,
    db: Int,
    sql: StringSpan,
    items: ImmSpan[T, _],
    *,
    strict: Bool = False,
) raises SqliteError -> Int64:
    var st = _prepare_stmt(Pointer(to=api), db, sql.as_bytes())
    return st.execute_many_structs(items, strict=strict)


@inline(.always)
def _conn_query_all[
    T: Movable & Deinitable, *Ts: AnyType
](
    api: _SqliteApi, db: Int, sql: StringSpan, *args: *Ts
) raises SqliteError -> List[T]:
    var st = _prepare_stmt(Pointer(to=api), db, sql.as_bytes())
    st.bind_all(*args)
    return st.query_all[T]()


@inline(.always)
def _conn_query_all_by_name[
    T: Movable & Deinitable, *Ts: AnyType
](
    api: _SqliteApi, db: Int, sql: StringSpan, *args: *Ts
) raises SqliteError -> List[T]:
    var st = _prepare_stmt(Pointer(to=api), db, sql.as_bytes())
    st.bind_all(*args)
    return st.query_all_by_name[T]()


@inline(.always)
def _conn_query_opt[
    T: Movable & Deinitable, *Ts: AnyType
](
    api: _SqliteApi, db: Int, sql: StringSpan, *args: *Ts
) raises SqliteError -> Optional[T]:
    var st = _prepare_stmt(Pointer(to=api), db, sql.as_bytes())
    st.bind_all(*args)
    return st.query_opt[T]()


@inline(.always)
def _conn_query_opt_by_name[
    T: Movable & Deinitable, *Ts: AnyType
](
    api: _SqliteApi, db: Int, sql: StringSpan, *args: *Ts
) raises SqliteError -> Optional[T]:
    var st = _prepare_stmt(Pointer(to=api), db, sql.as_bytes())
    st.bind_all(*args)
    return st.query_opt_by_name[T]()


@inline(.always)
def _conn_query_one[
    T: Movable & Deinitable, *Ts: AnyType
](
    api: _SqliteApi, db: Int, sql: StringSpan, *args: *Ts
) raises SqliteError -> T:
    var st = _prepare_stmt(Pointer(to=api), db, sql.as_bytes())
    st.bind_all(*args)
    return st.query_one[T]()


@inline(.always)
def _conn_query_one_by_name[
    T: Movable & Deinitable, *Ts: AnyType
](
    api: _SqliteApi, db: Int, sql: StringSpan, *args: *Ts
) raises SqliteError -> T:
    var st = _prepare_stmt(Pointer(to=api), db, sql.as_bytes())
    st.bind_all(*args)
    return st.query_one_by_name[T]()


def _normalize_sqlite_path(database_url: StringSpan) -> Tuple[String, Bool]:
    """Normalize `database_url` and report whether `SQLITE_OPEN_URI` is required.

    - `:memory:` / `sqlite::memory:` -> (`":memory:"`, `False`)
    - `file:...` -> preserved as a native SQLite URI (`True`)
    - `sqlite://path?query` / `sqlite:path?query` -> `file:path?query` (`True`)
    - `sqlite://path` / `sqlite:path` -> `path` (`False`)
    """
    var s = database_url.strip()
    if s == "sqlite::memory:" or s == ":memory:":
        return (String(":memory:"), False)
    if s.startswith("file:"):
        return (String(s), True)
    if s.startswith("sqlite://"):
        var stripped = s.removeprefix("sqlite://")
        if "?" in stripped:
            return (String(t"file:{stripped}"), True)
        return (String(stripped), False)
    if s.startswith("sqlite:"):
        var stripped = s.removeprefix("sqlite:")
        if "?" in stripped:
            return (String(t"file:{stripped}"), True)
        return (String(stripped), False)
    return (String(s), False)


def _quote_sql_ident(name: StringSpan) raises SqliteError -> String:
    """Validate and double-quote a SQLite identifier (escaping `"` as `""`)."""
    var bytes = name.as_bytes()
    if len(bytes) == 0:
        raise SqliteError.library(
            "savepoint", String("Savepoint name must not be empty.")
        )
    for b in bytes:
        if b == Byte(0):
            raise SqliteError.library(
                "savepoint",
                String("Savepoint name must not contain NUL bytes."),
            )
    var out = String('"')
    for cp in name.codepoint_slices():
        if cp == '"':
            out += '""'
        else:
            out += cp
    out += '"'
    return out^


struct Savepoint[origin: ImmOrigin](Movable):
    """RAII SQLite savepoint guard supporting nested transactions.

    Automatically executes `ROLLBACK TO SAVEPOINT ...; RELEASE SAVEPOINT ...;`
    on scope exit unless `sp^.release()` (or `sp^.commit()`) is called.
    """

    var _api: ImmPointer[_SqliteApi, Self.origin]
    var _db: Int
    var _quoted_name: String
    var _active: Bool

    def __init__(
        out self,
        api: ImmPointer[_SqliteApi, Self.origin],
        db: Int,
        name: StringSpan,
    ) raises SqliteError:
        self._api = api
        self._db = db
        self._quoted_name = _quote_sql_ident(name)
        self._active = False
        _exec_string(
            api[], db, String(t"SAVEPOINT {self._quoted_name};"), "savepoint"
        )
        self._active = True

    def __deinit__(deinit self):
        if self._active:
            var sql_c = _savepoint_rollback_sql(self._quoted_name)
            _ = _exec_string_raw(self._api[], self._db, sql_c)

    def release(deinit self) raises SqliteError:
        """Release (commit) this savepoint (`deinit self` skips `__deinit__` rollback).

        If `RELEASE SAVEPOINT` fails (for example, on a deferred constraint),
        rolls back and releases the savepoint before raising the original error.
        """
        if not self._active:
            return
        var sql_c = String(t"RELEASE SAVEPOINT {self._quoted_name};")
        var rc = _exec_string_raw(self._api[], self._db, sql_c)
        if rc != SQLITE_OK:
            var err = _db_error(self._api[], self._db, rc, "release")
            var rb_c = _savepoint_rollback_sql(self._quoted_name)
            _ = _exec_string_raw(self._api[], self._db, rb_c)
            raise err^

    def commit(deinit self) raises SqliteError:
        """Alias for `release()` for parity with `Transaction.commit()`."""
        self^.release()

    def rollback(deinit self) raises SqliteError:
        """Explicitly roll back to and release this savepoint."""
        if not self._active:
            return
        _exec_string(
            self._api[],
            self._db,
            _savepoint_rollback_sql(self._quoted_name),
            "rollback_savepoint",
        )

    def savepoint(
        self, name: StringSpan
    ) raises SqliteError -> Savepoint[Self.origin]:
        """Start a nested RAII savepoint inside this savepoint."""
        return Savepoint[Self.origin](self._api, self._db, name)

    def exec(self, sql: StringSpan) raises SqliteError:
        _exec_sql(self._api[], self._db, sql)

    @inline(.always)
    def prepare(
        self, sql: ImmSpan[Byte, _]
    ) raises SqliteError -> Statement[Self.origin]:
        return _prepare_stmt(self._api, self._db, sql)

    @inline(.always)
    def prepare(
        self, sql: StringSpan
    ) raises SqliteError -> Statement[Self.origin]:
        return self.prepare(sql.as_bytes())

    def execute[
        *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> Int64:
        return _conn_execute(self._api[], self._db, sql, *args)

    def execute_struct[
        T: AnyType
    ](
        self, sql: StringSpan, ref val: T, *, strict: Bool = False
    ) raises SqliteError -> Int64:
        return _conn_execute_struct(
            self._api[], self._db, sql, val, strict=strict
        )

    def execute_many_structs[
        T: AnyType
    ](
        self, sql: StringSpan, items: ImmSpan[T, _], *, strict: Bool = False
    ) raises SqliteError -> Int64:
        return _conn_execute_many_structs(
            self._api[], self._db, sql, items, strict=strict
        )

    def query_all[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> List[T]:
        return _conn_query_all[T](self._api[], self._db, sql, *args)

    def query_all_by_name[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> List[T]:
        return _conn_query_all_by_name[T](self._api[], self._db, sql, *args)

    def query_opt[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> Optional[T]:
        return _conn_query_opt[T](self._api[], self._db, sql, *args)

    def query_opt_by_name[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> Optional[T]:
        return _conn_query_opt_by_name[T](self._api[], self._db, sql, *args)

    def query_one[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> T:
        return _conn_query_one[T](self._api[], self._db, sql, *args)

    def query_one_by_name[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> T:
        return _conn_query_one_by_name[T](self._api[], self._db, sql, *args)

    def query_scalar[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> T:
        return self.query_one[T](sql, *args)

    @inline(.always)
    def last_insert_rowid(self) -> Int64:
        return _conn_last_insert_rowid(self._api[], self._db)

    @inline(.always)
    def changes(self) -> Int64:
        return _conn_changes(self._api[], self._db)

    @inline(.always)
    def total_changes(self) -> Int64:
        return _conn_total_changes(self._api[], self._db)

    @inline(.always)
    def errmsg(self) -> String:
        return _conn_errmsg(self._api[], self._db)

    @inline(.always)
    def errcode(self) -> Int32:
        return _conn_errcode(self._api[], self._db)

    @inline(.always)
    def extended_errcode(self) -> Int32:
        return _conn_extended_errcode(self._api[], self._db)


struct Transaction[origin: ImmOrigin](Movable):
    """RAII SQLite transaction guard that automatically rolls back on drop unless committed.

    Because `Transaction` borrows `Database._api` immutably, you can freely call
    `db.execute(...)`, `db.prepare(...)`, and `db.query_all[T](...)` while the
    transaction is active, then finish with `tx^.commit()`.
    """

    var _api: ImmPointer[_SqliteApi, Self.origin]
    var _db: Int
    var _active: Bool

    def __init__(
        out self,
        api: ImmPointer[_SqliteApi, Self.origin],
        db: Int,
        mode: TransactionMode,
    ) raises SqliteError:
        self._api = api
        self._db = db
        self._active = False
        _exec_cstr(api[], db, mode._begin_cstr(), "begin")
        self._active = True

    def __deinit__(deinit self):
        if self._active:
            _ = _exec_cstr_raw(self._api[], self._db, "ROLLBACK;\0")

    def commit(deinit self) raises SqliteError:
        """Commit the transaction (`deinit self` skips `__deinit__` rollback).

        If `COMMIT;` fails while the transaction remains open (for example, on
        `SQLITE_BUSY` or a deferred foreign-key violation), this method rolls
        back the open transaction before raising the original `SqliteError` so
        the connection is never left stuck in an uncommitted transaction.
        """
        if not self._active:
            return
        var rc = _exec_cstr_raw(self._api[], self._db, "COMMIT;\0")
        if rc != SQLITE_OK:
            var err = _db_error(self._api[], self._db, rc, "commit")
            if self._api[].get_autocommit(self._db) == 0:
                _ = _exec_cstr_raw(self._api[], self._db, "ROLLBACK;\0")
            raise err^

    def rollback(deinit self) raises SqliteError:
        """Explicitly roll back the transaction (`deinit self` skips `__deinit__`).
        """
        if not self._active:
            return
        _exec_cstr(self._api[], self._db, "ROLLBACK;\0", "rollback")

    def savepoint(
        self, name: StringSpan
    ) raises SqliteError -> Savepoint[Self.origin]:
        """Start a nested RAII savepoint inside this transaction."""
        return Savepoint[Self.origin](self._api, self._db, name)

    def exec(self, sql: StringSpan) raises SqliteError:
        """Execute one or more semicolon-separated SQL statements within this transaction.
        """
        _exec_sql(self._api[], self._db, sql)

    @inline(.always)
    def prepare(
        self, sql: ImmSpan[Byte, _]
    ) raises SqliteError -> Statement[Self.origin]:
        """Prepare a statement within this transaction."""
        return _prepare_stmt(self._api, self._db, sql)

    @inline(.always)
    def prepare(
        self, sql: StringSpan
    ) raises SqliteError -> Statement[Self.origin]:
        return self.prepare(sql.as_bytes())

    def execute[
        *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> Int64:
        """Prepare, bind `*args`, execute to completion inside this transaction, and return `changes()`.
        """
        return _conn_execute(self._api[], self._db, sql, *args)

    def execute_struct[
        T: AnyType
    ](
        self, sql: StringSpan, ref val: T, *, strict: Bool = False
    ) raises SqliteError -> Int64:
        """Prepare, bind struct fields by name (`:col`/`@col`/`$col`), execute, and return `changes()`.
        """
        return _conn_execute_struct(
            self._api[], self._db, sql, val, strict=strict
        )

    def execute_many_structs[
        T: AnyType
    ](
        self, sql: StringSpan, items: ImmSpan[T, _], *, strict: Bool = False
    ) raises SqliteError -> Int64:
        """Prepare once and execute for every struct in `items`, returning total rows changed.
        """
        return _conn_execute_many_structs(
            self._api[], self._db, sql, items, strict=strict
        )

    def query_all[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> List[T]:
        return _conn_query_all[T](self._api[], self._db, sql, *args)

    def query_all_by_name[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> List[T]:
        return _conn_query_all_by_name[T](self._api[], self._db, sql, *args)

    def query_opt[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> Optional[T]:
        return _conn_query_opt[T](self._api[], self._db, sql, *args)

    def query_opt_by_name[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> Optional[T]:
        return _conn_query_opt_by_name[T](self._api[], self._db, sql, *args)

    def query_one[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> T:
        return _conn_query_one[T](self._api[], self._db, sql, *args)

    def query_one_by_name[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> T:
        return _conn_query_one_by_name[T](self._api[], self._db, sql, *args)

    def query_scalar[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises SqliteError -> T:
        return self.query_one[T](sql, *args)

    @inline(.always)
    def last_insert_rowid(self) -> Int64:
        return _conn_last_insert_rowid(self._api[], self._db)

    @inline(.always)
    def changes(self) -> Int64:
        return _conn_changes(self._api[], self._db)

    @inline(.always)
    def total_changes(self) -> Int64:
        return _conn_total_changes(self._api[], self._db)

    @inline(.always)
    def errmsg(self) -> String:
        return _conn_errmsg(self._api[], self._db)

    @inline(.always)
    def errcode(self) -> Int32:
        return _conn_errcode(self._api[], self._db)

    @inline(.always)
    def extended_errcode(self) -> Int32:
        return _conn_extended_errcode(self._api[], self._db)


struct Database(Movable):
    """RAII wrapper around a `sqlite3*` connection with cached C-ABI dispatch.

    All `sqlite3_*` function pointers are resolved once on `open()`, eliminating
    per-call `dlsym` overhead in hot loops.
    """

    var _api: _SqliteApi
    var _db: Int

    def __init__(out self, var api: _SqliteApi, db: Int):
        self._api = api^
        self._db = db

    def __deinit__(deinit self):
        if self._db != 0:
            _ = self._api.close_v2(self._db)
        # Keep `libsqlite3` loaded until after `sqlite3_close_v2` returns.
        _ = Bool(self._api._lib)

    def close(deinit self) raises SqliteError:
        """Explicitly close the database connection and surface close errors.

        Unlike `__deinit__`, this uses `sqlite3_close()` first so unfinalized
        statements or busy locks are reported as a `SqliteError` (falling back
        to `sqlite3_close_v2()` before raising so the handle is never leaked).
        """
        if self._db != 0:
            var rc = self._api.close(self._db)
            if rc != SQLITE_OK:
                var err = _db_error(self._api, self._db, rc, "close")
                _ = self._api.close_v2(self._db)
                # Keep `libsqlite3` loaded until after `sqlite3_close_v2` returns.
                _ = Bool(self._api._lib)
                raise err^
        # Keep `libsqlite3` loaded until after `sqlite3_close` returns.
        _ = Bool(self._api._lib)

    @staticmethod
    def open(
        database_url: StringSpan, options: OpenOptions = OpenOptions()
    ) raises SqliteError -> Database:
        """Open a SQLite database (file path, `file:...` URI, `sqlite://...`, or `:memory:`).
        """
        var api = _SqliteApi(options.library_path)
        var (path, needs_uri) = _normalize_sqlite_path(database_url)
        var db_handle: Int = 0
        var rc = api.open_v2(
            path.as_c_string_span().ptr(),
            Pointer(to=db_handle),
            options.flags(force_uri=needs_uri),
            Int(0),
        )
        if rc != SQLITE_OK or db_handle == 0:
            var err = _db_error(api, db_handle, rc, "open")
            if db_handle != 0:
                _ = api.close_v2(db_handle)
            # Keep `libsqlite3` loaded until after `sqlite3_close_v2` returns.
            _ = Bool(api._lib)
            raise err^

        var db = Database(api^, db_handle)
        if options.busy_timeout_ms > 0:
            var brc = db._api.busy_timeout(
                db._db, c_int(options.busy_timeout_ms)
            )
            if brc != SQLITE_OK:
                raise _db_error(db._api, db._db, brc, "busy_timeout")
        var main_c: StaticString = "main\0"
        # SAFETY: `main_c` is a NUL-terminated static C string.
        var is_readonly = (
            options.read_only
            or db._api.db_readonly(db._db, main_c.unsafe_ptr()) == 1
        )
        if not is_readonly:
            if case .some(jm) = options.journal_mode:
                db.exec(jm.pragma_sql())
            if case .some(sync) = options.synchronous:
                db.exec(sync.pragma_sql())
        if options.foreign_keys:
            db.exec("PRAGMA foreign_keys = ON;")
        return db^

    @staticmethod
    def open_in_memory() raises SqliteError -> Database:
        """Open a fresh in-memory SQLite database with foreign keys enabled."""
        return Database.open(":memory:", OpenOptions.in_memory_defaults())

    # --- Diagnostics & Metadata ---

    @inline(.always)
    def errmsg(self) -> String:
        return _conn_errmsg(self._api, self._db)

    @inline(.always)
    def errcode(self) -> Int32:
        return _conn_errcode(self._api, self._db)

    @inline(.always)
    def extended_errcode(self) -> Int32:
        return _conn_extended_errcode(self._api, self._db)

    @inline(.always)
    def sqlite_version(self) -> String:
        # SAFETY: `sqlite3_libversion` returns a static NUL-terminated UTF-8 string.
        return String(unsafe_from_utf8_ptr=self._api.libversion())

    @inline(.always)
    def last_insert_rowid(self) -> Int64:
        return _conn_last_insert_rowid(self._api, self._db)

    @inline(.always)
    def changes(self) -> Int64:
        return _conn_changes(self._api, self._db)

    @inline(.always)
    def total_changes(self) -> Int64:
        return _conn_total_changes(self._api, self._db)

    @inline(.always)
    def in_transaction(self) -> Bool:
        return self._api.get_autocommit(self._db) == 0

    @inline(.always)
    def interrupt(self):
        """Request cancellation of any currently running operation on this connection.
        """
        self._api.interrupt(self._db)

    def table_exists(ref self, name: StringSpan) raises SqliteError -> Bool:
        """Return `True` if a table named `name` exists in `sqlite_master`."""
        return (
            self.query_scalar[Int64](
                (
                    "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type ="
                    " 'table' AND name = ?)"
                ),
                name,
            )
            != 0
        )

    def wal_checkpoint(
        self,
        mode: CheckpointMode = .passive,
        db_name: StringSpan = "main",
    ) raises SqliteError -> CheckpointResult:
        """Run `sqlite3_wal_checkpoint_v2` on `db_name` and return frame counts.
        """
        var db_c = String(db_name)
        var log_frames: c_int = 0
        var ckpt_frames: c_int = 0
        var rc = self._api.wal_checkpoint_v2(
            self._db,
            db_c.as_c_string_span().ptr(),
            mode.raw_code(),
            Pointer(to=log_frames),
            Pointer(to=ckpt_frames),
        )
        if rc != SQLITE_OK:
            raise _db_error(self._api, self._db, rc, "wal_checkpoint")
        return CheckpointResult(Int32(log_frames), Int32(ckpt_frames))

    def backup_to(
        self,
        mut dest: Database,
        *,
        src_name: StringSpan = "main",
        dest_name: StringSpan = "main",
    ) raises SqliteError:
        """Copy this database into `dest` using SQLite's online Backup API.

        Useful for snapshotting `:memory:` databases to disk or backing up live
        WAL databases safely without closing connections.
        """
        var src_c = String(src_name)
        var dest_c = String(dest_name)
        var backup = self._api.backup_init(
            dest._db,
            dest_c.as_c_string_span().ptr(),
            self._db,
            src_c.as_c_string_span().ptr(),
        )
        if backup == 0:
            var rc = dest._api.errcode(dest._db)
            raise _db_error(dest._api, dest._db, rc, "backup_init")

        var step_rc = self._api.backup_step(backup, c_int(-1))
        var finish_rc = self._api.backup_finish(backup)
        if step_rc != SQLITE_DONE:
            raise _db_error(dest._api, dest._db, step_rc, "backup_step")
        if finish_rc != SQLITE_OK:
            raise _db_error(dest._api, dest._db, finish_rc, "backup_finish")

    # --- Low-Level Execution & Prepared Statements ---

    def exec(self, sql: StringSpan) raises SqliteError:
        """Execute one or more semicolon-separated SQL statements."""
        _exec_sql(self._api, self._db, sql)

    @inline(.always)
    def prepare(
        ref self, sql: ImmSpan[Byte, _]
    ) raises SqliteError -> Statement[origin_of(self._api)]:
        """Prepare a parameterized SQL statement directly from UTF-8 bytes (zero allocation).
        """
        return _prepare_stmt(Pointer(to=self._api), self._db, sql)

    @inline(.always)
    def prepare(
        ref self, sql: StringSpan
    ) raises SqliteError -> Statement[origin_of(self._api)]:
        """Prepare a parameterized SQL statement from a `StringSpan` (zero allocation).
        """
        return self.prepare(sql.as_bytes())

    # --- Ergonomic Variadic Query & Execute Helpers ---

    def execute[
        *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises SqliteError -> Int64:
        """Prepare, bind `*args`, execute to completion, and return `changes()`.
        """
        return _conn_execute(self._api, self._db, sql, *args)

    def execute_struct[
        T: AnyType
    ](
        ref self, sql: StringSpan, ref val: T, *, strict: Bool = False
    ) raises SqliteError -> Int64:
        """Prepare, bind struct fields by name (`:col`/`@col`/`$col`), execute, and return `changes()`.
        """
        return _conn_execute_struct(
            self._api, self._db, sql, val, strict=strict
        )

    def execute_many_structs[
        T: AnyType
    ](
        ref self, sql: StringSpan, items: ImmSpan[T, _], *, strict: Bool = False
    ) raises SqliteError -> Int64:
        """Prepare once and execute for every struct in `items`, returning total rows changed.
        """
        return _conn_execute_many_structs(
            self._api, self._db, sql, items, strict=strict
        )

    def query_all[
        T: Movable & Deinitable, *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises SqliteError -> List[T]:
        """Prepare, bind `*args`, and decode all rows positionally into `List[T]`.
        """
        return _conn_query_all[T](self._api, self._db, sql, *args)

    def query_all_by_name[
        T: Movable & Deinitable, *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises SqliteError -> List[T]:
        """Prepare, bind `*args`, and decode all rows by SQL column name into `List[T]`.
        """
        return _conn_query_all_by_name[T](self._api, self._db, sql, *args)

    def query_opt[
        T: Movable & Deinitable, *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises SqliteError -> Optional[T]:
        """Prepare, bind `*args`, and decode the first row as `Optional[T]`."""
        return _conn_query_opt[T](self._api, self._db, sql, *args)

    def query_opt_by_name[
        T: Movable & Deinitable, *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises SqliteError -> Optional[T]:
        """Prepare, bind `*args`, and decode the first row by SQL column name as `Optional[T]`.
        """
        return _conn_query_opt_by_name[T](self._api, self._db, sql, *args)

    def query_one[
        T: Movable & Deinitable, *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises SqliteError -> T:
        """Prepare, bind `*args`, and decode a required single row as `T`."""
        return _conn_query_one[T](self._api, self._db, sql, *args)

    def query_one_by_name[
        T: Movable & Deinitable, *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises SqliteError -> T:
        """Prepare, bind `*args`, and decode a required single row by SQL column name as `T`.
        """
        return _conn_query_one_by_name[T](self._api, self._db, sql, *args)

    def query_scalar[
        T: Movable & Deinitable, *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises SqliteError -> T:
        """Alias for `query_one[T]` for single-column scalar queries like `SELECT COUNT(*)`.
        """
        return self.query_one[T](sql, *args)

    # --- Transactions (RAII + Manual) ---

    def transaction(
        ref self, mode: TransactionMode = .immediate
    ) raises SqliteError -> Transaction[origin_of(self._api)]:
        """Start an RAII transaction that auto-rolls back on drop unless `tx^.commit()` is called.
        """
        return Transaction[origin_of(self._api)](
            Pointer(to=self._api), self._db, mode
        )

    def savepoint(
        ref self, name: StringSpan
    ) raises SqliteError -> Savepoint[origin_of(self._api)]:
        """Start an RAII savepoint (safe both outside and inside an active transaction).
        """
        return Savepoint[origin_of(self._api)](
            Pointer(to=self._api), self._db, name
        )

    def begin_immediate(self) raises SqliteError:
        var st = self.prepare("BEGIN IMMEDIATE;")
        _ = st.step()

    def commit(self) raises SqliteError:
        var st = self.prepare("COMMIT;")
        _ = st.step()

    def rollback(self):
        try:
            var st = self.prepare("ROLLBACK;")
            _ = st.step()
        except:
            pass
