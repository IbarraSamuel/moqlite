"""RAII `Database` connection and auto-rollback `Transaction` guard."""

from std.collections import List, Span
from std.ffi import c_int
from std.memory import Pointer

from .constants import (
    OpenOptions,
    SQLITE_OK,
    TransactionMode,
)
from .ffi import _SqliteApi
from .statement import Statement


def _normalize_sqlite_path(database_url: StringSpan) -> String:
    """Strip `sqlite://` or `sqlite:` URL prefixes; map `sqlite::memory:` -> `:memory:`.
    """
    var s = database_url.strip()
    if s == "sqlite::memory:" or s == ":memory:":
        return String(":memory:")
    if s.startswith("sqlite://"):
        var stripped = s.removeprefix("sqlite://")
        if case .Some(q) = stripped.find("?"):
            stripped = stripped[byte=:q]
        return String(stripped)
    if s.startswith("sqlite:"):
        var stripped = s.removeprefix("sqlite:")
        if case .Some(q) = stripped.find("?"):
            stripped = stripped[byte=:q]
        return String(stripped)
    return String(s)


struct Transaction[origin: ImmOrigin](Movable):
    """RAII SQLite transaction guard that automatically rolls back on drop unless committed.

    Because `Transaction` borrows `Database._api` immutably, you can freely call
    `db.execute(...)`, `db.prepare(...)`, and `db.query_all[T](...)` while the
    transaction is active, then finish with `tx^.commit()`.
    """

    var _api: Pointer[_SqliteApi, Self.origin]
    var _db: Int
    var _active: Bool

    def __init__(
        out self,
        api: Pointer[_SqliteApi, Self.origin],
        db: Int,
        mode: TransactionMode,
    ) raises:
        self._api = api
        self._db = db
        self._active = False
        var sql_c = String(mode.begin_sql())
        var rc = api[].exec(
            db, sql_c.as_c_string_span().ptr(), Int(0), Int(0), Int(0)
        )
        if rc != SQLITE_OK:
            var msg = String(unsafe_from_utf8_ptr=api[].errmsg(db))
            raise Error(String(t"BEGIN transaction failed ({rc}): {msg}"))
        self._active = True

    def __deinit__(deinit self):
        if self._active:
            var sql_c = String("ROLLBACK;")
            _ = self._api[].exec(
                self._db, sql_c.as_c_string_span().ptr(), Int(0), Int(0), Int(0)
            )

    def commit(deinit self) raises:
        """Commit the transaction (`deinit self` skips `__deinit__` rollback).
        """
        if not self._active:
            return
        var sql_c = String("COMMIT;")
        var rc = self._api[].exec(
            self._db, sql_c.as_c_string_span().ptr(), Int(0), Int(0), Int(0)
        )
        if rc != SQLITE_OK:
            var msg = String(unsafe_from_utf8_ptr=self._api[].errmsg(self._db))
            raise Error(String(t"COMMIT transaction failed ({rc}): {msg}"))

    def rollback(deinit self) raises:
        """Explicitly roll back the transaction (`deinit self` skips `__deinit__`).
        """
        if not self._active:
            return
        var sql_c = String("ROLLBACK;")
        var rc = self._api[].exec(
            self._db, sql_c.as_c_string_span().ptr(), Int(0), Int(0), Int(0)
        )
        if rc != SQLITE_OK:
            var msg = String(unsafe_from_utf8_ptr=self._api[].errmsg(self._db))
            raise Error(String(t"ROLLBACK transaction failed ({rc}): {msg}"))

    @inline(.always)
    def prepare(self, sql: Span[Byte, _]) raises -> Statement[Self.origin]:
        """Prepare a statement within this transaction."""
        var stmt_handle: Int = 0
        var rc = self._api[].prepare_v2(
            self._db,
            sql.unsafe_ptr(),
            c_int(len(sql)),
            Pointer(to=stmt_handle),
            Int(0),
        )
        if rc != SQLITE_OK:
            var msg = String(unsafe_from_utf8_ptr=self._api[].errmsg(self._db))
            raise Error(String(t"sqlite3_prepare_v2 failed ({rc}): {msg}"))
        return Statement[Self.origin](self._api, self._db, stmt_handle)

    @inline(.always)
    def prepare(self, sql: StringSpan) raises -> Statement[Self.origin]:
        return self.prepare(sql.as_bytes())

    def execute[
        *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises -> Int64:
        """Prepare, bind `*args`, execute to completion inside this transaction, and return `changes()`.
        """
        var st = self.prepare(sql)
        st.bind_all(*args)
        st.run()
        return self.changes()

    def query_all[
        T: Copyable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises -> List[T]:
        var st = self.prepare(sql)
        st.bind_all(*args)
        return st.query_all[T]()

    def query_opt[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises -> Optional[T]:
        var st = self.prepare(sql)
        st.bind_all(*args)
        return st.query_opt[T]()

    def query_one[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises -> T:
        var st = self.prepare(sql)
        st.bind_all(*args)
        return st.query_one[T]()

    def query_scalar[
        T: Movable & Deinitable, *Ts: AnyType
    ](self, sql: StringSpan, *args: *Ts) raises -> T:
        return self.query_one[T](sql, *args)

    @inline(.always)
    def last_insert_rowid(self) -> Int64:
        return self._api[].last_insert_rowid(self._db)

    @inline(.always)
    def changes(self) -> Int64:
        return Int64(self._api[].changes(self._db))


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
        _ = Bool(self._api._lib)

    @staticmethod
    def open(
        database_url: StringSpan, options: OpenOptions = OpenOptions()
    ) raises -> Database:
        """Open a SQLite database (file path, `sqlite://...`, or `:memory:`)."""
        var api = _SqliteApi(options.library_path)
        var path = _normalize_sqlite_path(database_url)
        var db_handle: Int = 0
        var rc = api.open_v2(
            path.as_c_string_span().ptr(),
            Pointer(to=db_handle),
            options.flags(),
            Int(0),
        )
        if rc != SQLITE_OK or db_handle == 0:
            if db_handle != 0:
                _ = api.close_v2(db_handle)
            _ = Bool(api._lib)
            raise Error(
                String(t"sqlite3_open_v2('{path}') failed with code {rc}")
            )

        var db = Database(api^, db_handle)
        if options.busy_timeout_ms > 0:
            _ = db._api.busy_timeout(db._db, c_int(options.busy_timeout_ms))
        if not options.read_only:
            if case .Some(jm) = options.journal_mode:
                db.exec(jm.pragma_sql())
            if case .Some(sync) = options.synchronous:
                db.exec(sync.pragma_sql())
        if options.foreign_keys:
            db.exec("PRAGMA foreign_keys = ON;")
        return db^

    @staticmethod
    def open_in_memory() raises -> Database:
        """Open a fresh in-memory SQLite database with foreign keys enabled."""
        return Database.open(":memory:", OpenOptions.in_memory_defaults())

    # --- Diagnostics & Metadata ---

    @inline(.always)
    def errmsg(self) -> String:
        return String(unsafe_from_utf8_ptr=self._api.errmsg(self._db))

    @inline(.always)
    def errcode(self) -> Int32:
        return Int32(self._api.errcode(self._db))

    @inline(.always)
    def extended_errcode(self) -> Int32:
        return Int32(self._api.extended_errcode(self._db))

    @inline(.always)
    def sqlite_version(self) -> String:
        return String(unsafe_from_utf8_ptr=self._api.libversion())

    @inline(.always)
    def last_insert_rowid(self) -> Int64:
        return self._api.last_insert_rowid(self._db)

    @inline(.always)
    def changes(self) -> Int64:
        return Int64(self._api.changes(self._db))

    @inline(.always)
    def total_changes(self) -> Int64:
        return Int64(self._api.total_changes(self._db))

    @inline(.always)
    def in_transaction(self) -> Bool:
        return self._api.get_autocommit(self._db) == 0

    # --- Low-Level Execution & Prepared Statements ---

    def exec(self, sql: StringSpan) raises:
        """Execute one or more semicolon-separated SQL statements."""
        var sql_c = String(sql)
        var rc = self._api.exec(
            self._db,
            sql_c.as_c_string_span().ptr(),
            Int(0),
            Int(0),
            Int(0),
        )
        if rc != SQLITE_OK:
            raise Error(String(t"sqlite3_exec failed ({rc}): {self.errmsg()}"))

    @inline(.always)
    def prepare(
        ref self, sql: Span[Byte, _]
    ) raises -> Statement[origin_of(self._api)]:
        """Prepare a parameterized SQL statement directly from UTF-8 bytes (zero allocation).
        """
        var stmt_handle: Int = 0
        var rc = self._api.prepare_v2(
            self._db,
            sql.unsafe_ptr(),
            c_int(len(sql)),
            Pointer(to=stmt_handle),
            Int(0),
        )
        if rc != SQLITE_OK:
            raise Error(
                String(t"sqlite3_prepare_v2 failed ({rc}): {self.errmsg()}")
            )
        return Statement[origin_of(self._api)](
            Pointer(to=self._api), self._db, stmt_handle
        )

    @inline(.always)
    def prepare(
        ref self, sql: StringSpan
    ) raises -> Statement[origin_of(self._api)]:
        """Prepare a parameterized SQL statement from a `StringSpan` (zero allocation).
        """
        return self.prepare(sql.as_bytes())

    # --- Ergonomic Variadic Query & Execute Helpers ---

    def execute[
        *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises -> Int64:
        """Prepare, bind `*args`, execute to completion, and return `changes()`.
        """
        var st = self.prepare(sql)
        st.bind_all(*args)
        st.run()
        return self.changes()

    def query_all[
        T: Copyable & Deinitable, *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises -> List[T]:
        """Prepare, bind `*args`, and decode all rows positionally into `List[T]`.
        """
        var st = self.prepare(sql)
        st.bind_all(*args)
        return st.query_all[T]()

    def query_all_by_name[
        T: Copyable & Deinitable, *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises -> List[T]:
        """Prepare, bind `*args`, and decode all rows by SQL column name into `List[T]`.
        """
        var st = self.prepare(sql)
        st.bind_all(*args)
        return st.query_all_by_name[T]()

    def query_opt[
        T: Movable & Deinitable, *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises -> Optional[T]:
        """Prepare, bind `*args`, and decode the first row as `Optional[T]`."""
        var st = self.prepare(sql)
        st.bind_all(*args)
        return st.query_opt[T]()

    def query_one[
        T: Movable & Deinitable, *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises -> T:
        """Prepare, bind `*args`, and decode a required single row as `T`."""
        var st = self.prepare(sql)
        st.bind_all(*args)
        return st.query_one[T]()

    def query_scalar[
        T: Movable & Deinitable, *Ts: AnyType
    ](ref self, sql: StringSpan, *args: *Ts) raises -> T:
        """Alias for `query_one[T]` for single-column scalar queries like `SELECT COUNT(*)`.
        """
        return self.query_one[T](sql, *args)

    # --- Transactions (RAII + Manual) ---

    def transaction(
        ref self, mode: TransactionMode = TransactionMode.immediate
    ) raises -> Transaction[origin_of(self._api)]:
        """Start an RAII transaction that auto-rolls back on drop unless `tx^.commit()` is called.
        """
        return Transaction[origin_of(self._api)](
            Pointer(to=self._api), self._db, mode
        )

    def begin_immediate(self) raises:
        var st = self.prepare("BEGIN IMMEDIATE;")
        _ = st.step()

    def commit(self) raises:
        var st = self.prepare("COMMIT;")
        _ = st.step()

    def rollback(self):
        try:
            var st = self.prepare("ROLLBACK;")
            _ = st.step()
        except:
            pass
