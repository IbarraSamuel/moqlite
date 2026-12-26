"""RAII `Statement` wrapper with cached C-ABI calls, variadic binding, and row/struct iterators."""

from ._compat import (
    EnumLike,
    TypeList,
    __TupleLike,
    downcast,
    is_stdlib_optional,
    is_stdlib_string_literal,
    optional_payload_ref,
)
from std.collections import Array, ImmSpan, List, Span
from std.ffi import CStringSpan, c_int
from std.memory import ImmPointer, MutPointer, Pointer, unsafe_memcpy

from .attr import _field_column_name, _field_is_skipped
from .constants import (
    ColumnType,
    Null,
    SQLITE_DONE,
    SQLITE_MISMATCH,
    SQLITE_OK,
    SQLITE_RANGE,
    SQLITE_ROW,
    SQLITE_STATIC,
    SQLITE_TOOBIG,
    SQLITE_TRANSIENT,
)
from .error import SqliteError, _reject_interior_nul
from .ffi import _SqliteApi, _db_error
from .row import (
    Row,
    _clamp_col_index,
    _col_blob_bytes,
    _col_bytes,
    _col_is_null,
    _copy_blob,
    _decode_column,
    _decode_sql_value,
    _decode_struct_mapped,
    _decode_struct_positional,
    _decode_tuple,
    _is_sql_scalar,
    _resolve_struct_column_map,
)
from .value import SqlValue, ToSql


def _is_stdlib_span[T: AnyType]() -> Bool:
    return reflect[T].name().startswith("std.collections.span.Span[")


def _is_byte_span[T: AnyType]() -> Bool:
    comptime if _is_stdlib_span[T]():
        comptime if conforms_to(T, Iterable):
            comptime IterT = downcast[T, Iterable].IteratorType[ImmAnyOrigin]
            comptime if conforms_to(IterT, Iterator):
                return downcast[IterT, Iterator].Element == Byte
    return False


@inline(.always)
def _checked_bind_index(index: Int) raises SqliteError -> c_int:
    if index < 1 or index > Int(Int32.max):
        raise SqliteError.library(
            "bind",
            String(t"Bind parameter index {index} out of 32-bit range."),
            code=SQLITE_RANGE,
        )
    return c_int(index)


struct _ZeroCopyStringGrabber(Writer):
    """Extracts a byte span from `StringLiteral` without heap allocation."""

    var bytes: ImmSpan[Byte, ImmUntrackedOrigin]

    @inline(.always)
    def __init__(out self):
        # SAFETY: Zero-length span never dereferences the dangling pointer.
        self.bytes = ImmSpan[Byte, ImmUntrackedOrigin](
            unsafe_ptr=ImmPointer[Byte, ImmUntrackedOrigin].unsafe_dangling(),
            length=0,
        )

    @inline(.always)
    def write_string(mut self, string: StringSpan):
        var b = string.as_bytes()
        # SAFETY: `self.bytes` is only consumed within the caller's `bind()`
        # frame while the source string reference remains live.
        self.bytes = ImmSpan[Byte, ImmUntrackedOrigin](
            unsafe_ptr=b.unsafe_ptr().unsafe_origin_cast[ImmUntrackedOrigin](),
            length=len(b),
        )


struct RowIter[stmt_origin: MutOrigin, api_origin: ImmOrigin](
    Iterable,
    Iterator,
    TrivialRegisterPassable,
):
    """Streaming iterator yielding `Row` views from a `Statement`."""

    comptime Element = Row[ImmOrigin(Self.stmt_origin)]
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self

    var _stmt: MutPointer[Statement[Self.api_origin], Self.stmt_origin]

    @inline(.always)
    def __init__(
        out self,
        stmt: MutPointer[Statement[Self.api_origin], Self.stmt_origin],
    ) __accesses(none Self.stmt_origin, none Self.api_origin):
        self._stmt = stmt

    @inline(.always)
    def __iter__(
        self,
    ) -> Self __accesses(none Self.stmt_origin, none Self.api_origin):
        return self

    @inline(.always)
    def __next__(mut self) raises StopIteration -> Self.Element:
        var has_row: Bool
        try:
            has_row = self._stmt[].step()
        except err:
            self._stmt[]._last_iter_error = err^
            raise StopIteration()
        if not has_row:
            raise StopIteration()
        # SAFETY: `_api` outlives `stmt_origin`, so narrowing its origin to
        # `ImmOrigin(Self.stmt_origin)` ties the `Row` view to the statement.
        return Row[ImmOrigin(Self.stmt_origin)](
            self._stmt[]._api.unsafe_origin_cast[ImmOrigin(Self.stmt_origin)](),
            self._stmt[]._stmt,
        )

    @inline(.always)
    def error(
        self,
    ) -> Optional[SqliteError] __accesses(imm Self.stmt_origin):
        """Return the `SqliteError` that terminated iteration, if any."""
        return self._stmt[].last_error()

    @inline(.always)
    def check(self) raises SqliteError __accesses(imm Self.stmt_origin):
        """Raise the `SqliteError` captured during iteration, if any."""
        self._stmt[].check_error()


struct MappedRowReader[
    T: Movable & Deinitable,
    stmt_origin: MutOrigin,
    api_origin: ImmOrigin,
](Movable):
    """Streaming by-name struct reader that resolves SQL column indices once."""

    var _stmt: MutPointer[Statement[Self.api_origin], Self.stmt_origin]
    var _col_map: Optional[Array[Int, reflect[Self.T].field_count()]]

    def __init__(
        out self,
        stmt: MutPointer[Statement[Self.api_origin], Self.stmt_origin],
    ) __accesses(none Self.stmt_origin, none Self.api_origin):
        self._stmt = stmt
        self._col_map = None

    def try_next(mut self) raises SqliteError -> Optional[Self.T]:
        """Advance statement and decode the next row by column name, or `None` when done.
        """
        if not self._stmt[].step():
            return None
        if case .some(ref col_map) = self._col_map:
            return _decode_struct_mapped[Self.T](
                self._stmt[]._api[],
                self._stmt[]._stmt,
                col_map,
            )
        var resolved = _resolve_struct_column_map[Self.T](
            self._stmt[]._api[], self._stmt[]._stmt
        )
        var row_val = _decode_struct_mapped[Self.T](
            self._stmt[]._api[],
            self._stmt[]._stmt,
            resolved,
        )
        self._col_map = resolved^
        return row_val^


struct Statement[origin: ImmOrigin](Movable):
    """RAII wrapper around a prepared `sqlite3_stmt*` with cached C-ABI dispatch.

    Supports both:
    - **Ergonomic API**: `bind_all(a, b, c)`, `bind_named(":k", v)`, `rows()`,
      `query_all[T]()`, `query_all_by_name[T]()`, `query_one[T]()`, `query_opt[T]()`.
    - **Zero-overhead hot-loop API**: `prepare()` once, then `reset()`,
      `bind_int64()` / `unsafe_bind_text_static()` / `unsafe_bind_blob_static()`,
      `step()`, and `column_int64()` / `column_str()` / `column_bytes()`.
    """

    var _api: ImmPointer[_SqliteApi, Self.origin]
    var _db: Int
    var _stmt: Int
    var _last_iter_error: Optional[SqliteError]

    @inline(.always)
    def __init__(
        out self,
        api: ImmPointer[_SqliteApi, Self.origin],
        db: Int,
        stmt: Int,
    ) __accesses(none Self.origin):
        self._api = api
        self._db = db
        self._stmt = stmt
        self._last_iter_error = None

    def __deinit__(deinit self):
        if self._stmt != 0:
            _ = self._api[].finalize(self._stmt)

    @inline(.never)
    def _error(self, rc: c_int, operation: StaticString) -> SqliteError:
        return _db_error(self._api[], self._db, rc, operation)

    # --- Statement Lifecycle & Reuse ---

    @inline(.always)
    def reset(mut self) raises SqliteError:
        """Reset the prepared statement so it can be stepped again without re-preparing.
        """
        self._last_iter_error = None
        var rc = self._api[].reset(self._stmt)
        if rc != SQLITE_OK:
            raise self._error(rc, "reset")

    @inline(.always)
    def _reset_quiet(mut self):
        self._last_iter_error = None
        _ = self._api[].reset(self._stmt)

    @inline(.always)
    def clear_bindings(mut self) raises SqliteError:
        """Reset all bound parameters to SQL `NULL`."""
        var rc = self._api[].clear_bindings(self._stmt)
        if rc != SQLITE_OK:
            raise self._error(rc, "clear_bindings")

    @inline(.always)
    def parameter_count(self) -> Int:
        return Int(self._api[].bind_parameter_count(self._stmt))

    @inline(.always)
    def is_readonly(self) -> Bool:
        """Return `True` if this statement makes no direct database writes."""
        return self._api[].stmt_readonly(self._stmt) != 0

    @inline(.always)
    def is_busy(self) -> Bool:
        """Return `True` if this statement has been stepped and not yet reset/finished.
        """
        return self._api[].stmt_busy(self._stmt) != 0

    def expanded_sql(self) -> Optional[String]:
        """Return the SQL text with currently bound parameters expanded, or `None` on OOM.
        """
        if case .some(ptr) = self._api[].expanded_sql(self._stmt):
            # SAFETY: `sqlite3_expanded_sql` returns a heap-allocated
            # NUL-terminated UTF-8 string freed immediately via `sqlite3_free`.
            var s = String(
                StringSpan[ImmUntrackedOrigin](
                    unsafe_from_utf8=CStringSpan[ImmUntrackedOrigin](
                        unsafe_from_ptr=ptr
                    )
                )
            )
            self._api[].free(ptr)
            return s^
        return None

    def sql(self) -> String:
        """Return the original UTF-8 SQL text used to prepare this statement."""
        if case .some(ptr) = self._api[].sql(self._stmt):
            # SAFETY: `sqlite3_sql` returns a statement-owned NUL-terminated
            # UTF-8 string valid until finalization. MUST NOT be passed to
            # `sqlite3_free`.
            return String(
                StringSpan[ImmUntrackedOrigin](
                    unsafe_from_utf8=CStringSpan[ImmUntrackedOrigin](
                        unsafe_from_ptr=ptr
                    )
                )
            )
        return String("")

    def parameter_index(self, name: StringSpan) raises SqliteError -> Int:
        """Look up 1-based parameter index for a named placeholder (e.g. `:id`, `@name`, `$x`).
        """
        var bytes = name.as_bytes()
        _reject_interior_nul(bytes, "parameter_index", "Parameter name")
        var n = len(bytes)
        var idx: Int
        if n < 128:
            var buf = Array[Byte, 128](uninitialized=True)
            # SAFETY: `n < 128`, so `buf[0..n)` is copied and `buf[n]` is NUL-terminated.
            if n > 0:
                unsafe_memcpy(
                    dest=buf.unsafe_ptr(), src=bytes.unsafe_ptr(), count=n
                )
            buf[n] = Byte(0)
            idx = Int(
                self._api[].bind_parameter_index(self._stmt, buf.unsafe_ptr())
            )
        else:
            var name_c = String(name)
            idx = Int(
                self._api[].bind_parameter_index(
                    self._stmt, name_c.as_c_string_span().ptr()
                )
            )
            _ = name_c^
        if idx == 0:
            raise SqliteError.library(
                "parameter_index",
                String(t"Named parameter '{name}' not found in SQL."),
            )
        return idx

    # --- Direct Parameter Binding (1-based index) ---

    @inline(.always)
    def bind_int64(mut self, index: Int, value: Int64) raises SqliteError:
        """Bind a 64-bit integer to 1-based parameter `index`."""
        var c_idx = _checked_bind_index(index)
        var rc = self._api[].bind_int64(self._stmt, c_idx, value)
        if rc != SQLITE_OK:
            raise self._error(rc, "bind_int64")

    @inline(.always)
    def bind_int(mut self, index: Int, value: Int) raises SqliteError:
        self.bind_int64(index, Int64(value))

    @inline(.always)
    def bind_float64(mut self, index: Int, value: Float64) raises SqliteError:
        """Bind an IEEE-754 `Float64` to 1-based parameter `index`."""
        var c_idx = _checked_bind_index(index)
        var rc = self._api[].bind_double(self._stmt, c_idx, value)
        if rc != SQLITE_OK:
            raise self._error(rc, "bind_double")

    @inline(.always)
    def bind_bool(mut self, index: Int, value: Bool) raises SqliteError:
        self.bind_int64(index, Int64(1) if value else Int64(0))

    @inline(.always)
    def bind_null(mut self, index: Int) raises SqliteError:
        var c_idx = _checked_bind_index(index)
        var rc = self._api[].bind_null(self._stmt, c_idx)
        if rc != SQLITE_OK:
            raise self._error(rc, "bind_null")

    @inline(.always)
    def bind_optional_int64(
        mut self, index: Int, value: Optional[Int64]
    ) raises SqliteError:
        if case .some(v) = value:
            self.bind_int64(index, v)
        else:
            self.bind_null(index)

    @inline(.always)
    def bind_text(
        mut self, index: Int, bytes: ImmSpan[Byte, _]
    ) raises SqliteError:
        """Bind UTF-8 bytes directly (`SQLITE_TRANSIENT` — SQLite copies safely).
        """
        var c_idx = _checked_bind_index(index)
        var n = len(bytes)
        if n == 0:
            var empty: StaticString = ""
            # SAFETY: Passing length 0 with a valid static empty string pointer.
            var rc = self._api[].bind_text(
                self._stmt,
                c_idx,
                empty.unsafe_ptr(),
                c_int(0),
                SQLITE_STATIC,
            )
            if rc != SQLITE_OK:
                raise self._error(rc, "bind_text")
            return
        if n > Int(Int32.max):
            raise SqliteError.library(
                "bind_text",
                String("Text value exceeds SQLite 32-bit bind length limit."),
                code=SQLITE_TOOBIG,
            )
        # SAFETY: `bytes` points to `n` readable bytes and `SQLITE_TRANSIENT`
        # instructs SQLite to make its own copy before returning.
        var rc = self._api[].bind_text(
            self._stmt,
            c_idx,
            bytes.unsafe_ptr(),
            c_int(n),
            SQLITE_TRANSIENT,
        )
        if rc != SQLITE_OK:
            raise self._error(rc, "bind_text")

    @inline(.always)
    def bind_text(mut self, index: Int, value: StringSpan) raises SqliteError:
        """Bind a `StringSpan` to 1-based parameter `index` (`SQLITE_TRANSIENT`).
        """
        self.bind_text(index, value.as_bytes())

    @inline(.always)
    def unsafe_bind_text_static(
        mut self, index: Int, value: StringSpan
    ) raises SqliteError:
        """Zero-copy bind using `SQLITE_STATIC`.

        Safety:
            Caller must keep the backing storage of `value` alive until after
            `step()`/`run()` completes (beware Mojo ASAP destruction).
        """
        var c_idx = _checked_bind_index(index)
        var bytes = value.as_bytes()
        var n = len(bytes)
        if n == 0:
            var empty: StaticString = ""
            # SAFETY: Passing length 0 with a valid static empty string pointer.
            var rc = self._api[].bind_text(
                self._stmt,
                c_idx,
                empty.unsafe_ptr(),
                c_int(0),
                SQLITE_STATIC,
            )
            if rc != SQLITE_OK:
                raise self._error(rc, "bind_text_static")
            return
        if n > Int(Int32.max):
            raise SqliteError.library(
                "bind_text_static",
                String("Text value exceeds SQLite 32-bit bind length limit."),
                code=SQLITE_TOOBIG,
            )
        # SAFETY: Caller guarantees `value`'s storage outlives `step()`/`run()`.
        var rc = self._api[].bind_text(
            self._stmt,
            c_idx,
            bytes.unsafe_ptr(),
            c_int(n),
            SQLITE_STATIC,
        )
        if rc != SQLITE_OK:
            raise self._error(rc, "bind_text_static")

    @inline(.always)
    def bind_optional_text(
        mut self, index: Int, value: Optional[String]
    ) raises SqliteError:
        if case .some(ref v) = value:
            self.bind_text(index, v.as_bytes())
        else:
            self.bind_null(index)

    @inline(.always)
    def bind_blob(
        mut self, index: Int, bytes: ImmSpan[Byte, _]
    ) raises SqliteError:
        """Bind a raw binary BLOB (`SQLITE_TRANSIENT`)."""
        var c_idx = _checked_bind_index(index)
        var n = len(bytes)
        if n == 0:
            var empty: StaticString = ""
            # SAFETY: Passing length 0 with a valid static pointer.
            var rc = self._api[].bind_blob(
                self._stmt,
                c_idx,
                empty.unsafe_ptr(),
                c_int(0),
                SQLITE_STATIC,
            )
            if rc != SQLITE_OK:
                raise self._error(rc, "bind_blob")
            return
        if n > Int(Int32.max):
            raise SqliteError.library(
                "bind_blob",
                String("BLOB value exceeds SQLite 32-bit bind length limit."),
                code=SQLITE_TOOBIG,
            )
        # SAFETY: `bytes` points to `n` readable bytes and `SQLITE_TRANSIENT`
        # instructs SQLite to make its own copy before returning.
        var rc = self._api[].bind_blob(
            self._stmt,
            c_idx,
            bytes.unsafe_ptr(),
            c_int(n),
            SQLITE_TRANSIENT,
        )
        if rc != SQLITE_OK:
            raise self._error(rc, "bind_blob")

    @inline(.always)
    def unsafe_bind_blob_static(
        mut self, index: Int, bytes: ImmSpan[Byte, _]
    ) raises SqliteError:
        """Zero-copy BLOB bind using `SQLITE_STATIC`.

        Safety:
            Caller must keep the backing storage of `bytes` alive until after
            `step()`/`run()` completes (beware Mojo ASAP destruction).
        """
        var c_idx = _checked_bind_index(index)
        var n = len(bytes)
        if n == 0:
            var empty: StaticString = ""
            # SAFETY: Passing length 0 with a valid static pointer.
            var rc = self._api[].bind_blob(
                self._stmt,
                c_idx,
                empty.unsafe_ptr(),
                c_int(0),
                SQLITE_STATIC,
            )
            if rc != SQLITE_OK:
                raise self._error(rc, "bind_blob_static")
            return
        if n > Int(Int32.max):
            raise SqliteError.library(
                "bind_blob_static",
                String("BLOB value exceeds SQLite 32-bit bind length limit."),
                code=SQLITE_TOOBIG,
            )
        # SAFETY: Caller guarantees `bytes`'s storage outlives `step()`/`run()`.
        var rc = self._api[].bind_blob(
            self._stmt,
            c_idx,
            bytes.unsafe_ptr(),
            c_int(n),
            SQLITE_STATIC,
        )
        if rc != SQLITE_OK:
            raise self._error(rc, "bind_blob_static")

    # --- Generic & Variadic Compile-Time Parameter Binding ---

    @inline(.always)
    def bind[T: AnyType](mut self, index: Int, ref val: T) raises SqliteError:
        """Bind any supported Mojo value to 1-based parameter `index` at compile time (zero boxing).
        """
        comptime r = reflect[T]

        comptime match T:
            case == Int64:
                self.bind_int64(index, rebind[Int64](val))
            case == Int:
                self.bind_int64(index, Int64(rebind[Int](val)))
            case == Int32:
                self.bind_int64(index, Int64(rebind[Int32](val)))
            case == Int16:
                self.bind_int64(index, Int64(rebind[Int16](val)))
            case == Int8:
                self.bind_int64(index, Int64(rebind[Int8](val)))
            case == UInt:
                var u = UInt64(rebind[UInt](val))
                if u > UInt64(Int64.max):
                    raise SqliteError.library(
                        "bind",
                        String(
                            t"Unsigned integer {u} exceeds SQLite signed"
                            t" 64-bit INTEGER max ({Int64.max})."
                        ),
                        code=SQLITE_MISMATCH,
                    )
                self.bind_int64(index, Int64(u))
            case == UInt64:
                var u = rebind[UInt64](val)
                if u > UInt64(Int64.max):
                    raise SqliteError.library(
                        "bind",
                        String(
                            t"Unsigned integer {u} exceeds SQLite signed"
                            t" 64-bit INTEGER max ({Int64.max})."
                        ),
                        code=SQLITE_MISMATCH,
                    )
                self.bind_int64(index, Int64(u))
            case == UInt32:
                self.bind_int64(index, Int64(rebind[UInt32](val)))
            case == UInt16:
                self.bind_int64(index, Int64(rebind[UInt16](val)))
            case == UInt8:
                self.bind_int64(index, Int64(rebind[UInt8](val)))
            case == Bool:
                self.bind_bool(index, rebind[Bool](val))
            case == Float64:
                self.bind_float64(index, rebind[Float64](val))
            case == Float32:
                self.bind_float64(index, Float64(rebind[Float32](val)))
            case == String:
                self.bind_text(index, rebind[String](val).as_bytes())
            case == StringSpan[ImmAnyOrigin]:
                # SAFETY: `T` is verified to be stdlib `StringSpan[...]`
                # (including `StaticString`); `rebind` erases only the
                # compile-time origin parameter and `bind_text` copies the
                # bytes synchronously via `SQLITE_TRANSIENT` before returning.
                # `case == StaticString:` is intentionally avoided because Mojo
                # 1.3.0 erases origins in type equality, which would route
                # non-static `StringSpan` values into `SQLITE_STATIC` (UAF).
                self.bind_text(
                    index, rebind[StringSpan[ImmAnyOrigin]](val).as_bytes()
                )
            case == List[Byte]:
                self.bind_blob(index, Span(rebind[List[Byte]](val)))
            case == Span[Byte, MutAnyOrigin]:
                # SAFETY: `T` is verified to be stdlib `Span[Byte, ...]`
                # (generic address space); `rebind` erases only the
                # compile-time origin parameter and `bind_blob` copies the
                # bytes synchronously via `SQLITE_TRANSIENT` before returning.
                self.bind_blob(index, rebind[Span[Byte, MutAnyOrigin]](val))
            case == ImmSpan[Byte, ImmAnyOrigin]:
                # SAFETY: `T` is verified to be stdlib `ImmSpan[Byte, ...]`
                # (generic address space); `rebind` erases only the
                # compile-time origin parameter and `bind_blob` copies the
                # bytes synchronously via `SQLITE_TRANSIENT` before returning.
                self.bind_blob(index, rebind[ImmSpan[Byte, ImmAnyOrigin]](val))
            case == Null | == NoneType:
                self.bind_null(index)
            case == SqlValue:
                ref sv = rebind[SqlValue](val)
                match sv:
                    case .null():
                        self.bind_null(index)
                    case .integer(v):
                        self.bind_int64(index, v)
                    case .float(v):
                        self.bind_float64(index, v)
                    case .text(ref s):
                        self.bind_text(index, s.as_bytes())
                    case .blob(ref b):
                        self.bind_blob(index, Span(b))
            case _:
                comptime if is_stdlib_string_literal[T]():
                    comptime assert conforms_to(T, Writable)
                    var grab = _ZeroCopyStringGrabber()
                    rebind[downcast[T, Writable]](val).write_to(grab)
                    # SAFETY: `T` is verified to be stdlib `StringLiteral`,
                    # which points to immortal static UTF-8 storage.
                    self.unsafe_bind_text_static(
                        index, StringSpan(unsafe_from_utf8=grab.bytes)
                    )
                elif _is_stdlib_span[T]():
                    comptime assert _is_byte_span[T](), (
                        t"moqlite: only Span[Byte] is supported for BLOB"
                        t" binding, got '{r.name()}'"
                    )
                    comptime assert False, (
                        t"moqlite: only generic-address-space Span[Byte] is"
                        t" supported for BLOB binding, got '{r.name()}'"
                    )
                elif is_stdlib_optional[T]():
                    comptime assert conforms_to(T, Boolable & EnumLike)
                    ref opt = rebind[downcast[T, Boolable & EnumLike]](val)
                    if not Bool(opt):
                        self.bind_null(index)
                    else:
                        # SAFETY: `T` is verified to be stdlib `Optional[...]`
                        # and `Bool(opt)` is `True`, so discriminant 1 (`some`)
                        # is active.
                        ref pt = optional_payload_ref(opt)
                        comptime assert conforms_to(type_of(pt), __TupleLike)
                        self.bind(index, pt[0])
                elif conforms_to(T, ToSql):
                    var sv = rebind[downcast[T, ToSql]](val).to_sql()
                    self.bind(index, sv)
                else:
                    comptime assert (
                        False
                    ), t"moqlite: cannot bind unsupported type '{r.name()}'"

    @inline(.always)
    def bind_all[*Ts: AnyType](mut self, *args: *Ts) raises SqliteError:
        """Bind heterogeneous positional parameters `1..N` in a single unrolled call (zero boxing).
        """
        comptime for i in range(Ts.length):
            self.bind(i + 1, args[i])

    @inline(.always)
    def _lookup_prefixed_param(
        self, prefix: StaticString, name: StringSpan
    ) raises SqliteError -> Int:
        var prefix_bytes = prefix.as_bytes()
        var bytes = name.as_bytes()
        _reject_interior_nul(
            prefix_bytes, "parameter_index", "Parameter prefix"
        )
        _reject_interior_nul(bytes, "parameter_index", "Parameter name")
        var pn = len(prefix_bytes)
        var n = len(bytes)
        if pn == 1 and n + 1 < 128:
            var buf = Array[Byte, 128](uninitialized=True)
            buf[0] = prefix_bytes[0]
            # SAFETY: `n + 1 < 128`, so `buf[1..n+1)` fits and `buf[n+1]` is NUL-terminated.
            if n > 0:
                unsafe_memcpy(
                    dest=buf.unsafe_ptr().unsafe_offset(1),
                    src=bytes.unsafe_ptr(),
                    count=n,
                )
            buf[n + 1] = Byte(0)
            return Int(
                self._api[].bind_parameter_index(self._stmt, buf.unsafe_ptr())
            )
        var s = String(capacity_bytes=pn + n + 1)
        s += prefix
        s += name
        var idx = Int(
            self._api[].bind_parameter_index(
                self._stmt, s.as_c_string_span().ptr()
            )
        )
        _ = s^
        return idx

    def _resolve_struct_param_map[
        T: AnyType
    ](self, strict: Bool = False) raises SqliteError -> Array[
        Int, reflect[T].field_count()
    ]:
        comptime r = reflect[T]
        comptime assert (
            r.is_struct()
        ), t"moqlite: expected struct type for bind_struct, got '{r.name()}'"
        comptime nfields = r.field_count()
        var mapping = Array[Int, nfields](fill=0)
        comptime for fi in range(nfields):
            comptime if not _field_is_skipped[T, fi]():
                comptime col_name = _field_column_name[T, fi]()
                var col_s: StaticString = materialize[col_name]()
                var idx = self._lookup_prefixed_param(":", col_s)
                if idx == 0:
                    idx = self._lookup_prefixed_param("@", col_s)
                if idx == 0:
                    idx = self._lookup_prefixed_param("$", col_s)
                if idx == 0 and strict:
                    raise SqliteError.library(
                        "bind_struct",
                        String(
                            t"Named parameter ':{col_s}' not found in SQL for"
                            t" struct '{r.name()}'."
                        ),
                    )
                mapping[fi] = idx
        return mapping^

    def _bind_struct_mapped[
        T: AnyType
    ](
        mut self,
        ref val: T,
        ref param_map: Array[Int, reflect[T].field_count()],
    ) raises SqliteError:
        comptime r = reflect[T]
        comptime nfields = r.field_count()
        comptime for fi in range(nfields):
            comptime if not _field_is_skipped[T, fi]():
                var idx = param_map[fi]
                if idx > 0:
                    self.bind(idx, r.field_ref[fi](val))

    def bind_struct[
        T: AnyType
    ](mut self, ref val: T, *, strict: Bool = False) raises SqliteError:
        """Bind struct `val` fields to matching `:name` / `@name` / `$name` placeholders.

        Respects `@__annotation(sql_attr.column("..."))` and `@__annotation(sql_attr.skip)`.
        When `strict=False` (default), fields not referenced in the SQL (such as
        auto-generated primary keys on `INSERT`) are skipped; set `strict=True`
        to require every non-skipped field to match a placeholder.
        """
        var param_map = self._resolve_struct_param_map[T](strict=strict)
        self._bind_struct_mapped(val, param_map)

    def execute_many_structs[
        T: AnyType
    ](
        mut self, items: ImmSpan[T, _], *, strict: Bool = False
    ) raises SqliteError -> Int64:
        """Execute this statement once per struct in `items`, resolving parameter names ONCE.
        """
        if len(items) == 0:
            return Int64(0)
        var param_map = self._resolve_struct_param_map[T](strict=strict)
        var total_changes: Int64 = 0
        for i in range(len(items)):
            self.reset()
            self._bind_struct_mapped(items[i], param_map)
            self.run()
            total_changes += Int64(self._api[].changes(self._db))
        return total_changes

    @inline(.always)
    def bind_named[
        T: AnyType
    ](mut self, name: StringSpan, ref val: T) raises SqliteError:
        """Bind `val` to a named SQL placeholder (`:name`, `@name`, or `$name`).
        """
        var idx = self.parameter_index(name)
        self.bind(idx, val)

    # --- Execution & Low-Level Column Access ---

    @inline(.always)
    def step(mut self) raises SqliteError -> Bool:
        """Advance statement; returns True on `SQLITE_ROW`, False on `SQLITE_DONE`.
        """
        var rc = self._api[].step(self._stmt)
        match rc:
            case == SQLITE_ROW:
                return True
            case == SQLITE_DONE:
                return False
            case _:
                raise self._error(rc, "step")

    @inline(.always)
    def run(mut self) raises SqliteError:
        """Step a statement to completion (`SQLITE_DONE`), draining any yielded rows.
        """
        while self.step():
            pass

    @inline(.always)
    def row(self) -> Row[origin_of(self)] __accesses(none Self.origin):
        """Return a zero-cost `Row` view tied to this statement's lifetime."""
        # SAFETY: `self._api` outlives `self`, so narrowing to `origin_of(self)`
        # ties the `Row` view to this statement's borrow.
        return Row[origin_of(self)](
            self._api.unsafe_origin_cast[origin_of(self)](), self._stmt
        )

    @inline(.always)
    def try_next(
        mut self,
    ) raises SqliteError -> Optional[Row[ImmOrigin(origin_of(self))]]:
        """Advance statement and return the next `Row`, or `None` when done.

        Unlike `rows()`, SQLite errors during `step()` are raised directly.
        """
        if not self.step():
            return None
        # SAFETY: `self._api` outlives `self`, so narrowing to
        # `ImmOrigin(origin_of(self))` ties the `Row` view to this statement.
        return Row[ImmOrigin(origin_of(self))](
            self._api.unsafe_origin_cast[ImmOrigin(origin_of(self))](),
            self._stmt,
        )

    @inline(.always)
    def try_next_as[
        T: Movable & Deinitable
    ](mut self) raises SqliteError -> Optional[T]:
        """Advance statement and decode the next row positionally as `T`, or `None` when done.
        """
        if not self.step():
            return None
        comptime if _is_sql_scalar[T]:
            return _decode_column[T](self._api[], self._stmt, 0)
        elif conforms_to(T, __TupleLike):
            return _decode_tuple[T](self._api[], self._stmt)
        else:
            return _decode_struct_positional[T](self._api[], self._stmt)

    @inline(.always)
    def rows_by_name[
        T: Movable & Deinitable
    ](mut self) -> MappedRowReader[T, origin_of(self), Self.origin]:
        """Return a streaming by-name struct reader resolving column names once.
        """
        return MappedRowReader[T, origin_of(self), Self.origin](
            Pointer(to=self)
        )

    @inline(.always)
    def rows(mut self) -> RowIter[origin_of(self), Self.origin]:
        """Iterate over all remaining result rows as lightweight `Row` views.

        Call `stmt.check_error()` (or `it.check()`) after the loop to surface
        any `SqliteError` that terminated stepping, or use `try_next()`.
        """
        self._last_iter_error = None
        return RowIter[origin_of(self), Self.origin](Pointer(to=self))

    @inline(.always)
    def last_error(
        self,
    ) -> Optional[SqliteError] __accesses(none Self.origin):
        """Return the `SqliteError` captured by the most recent `rows()` iteration, if any.
        """
        return self._last_iter_error.copy()

    @inline(.always)
    def check_error(self) raises SqliteError __accesses(none Self.origin):
        """Raise any `SqliteError` captured during the most recent `rows()` iteration.
        """
        if case .some(ref err) = self._last_iter_error:
            raise err.copy()

    @inline(.always)
    def column_count(self) -> Int:
        return Int(self._api[].column_count(self._stmt))

    @inline(.always)
    def column_name(self, col: Int) -> StringSpan[origin_of(self)]:
        """Borrow the SQL name of result column `col` zero-copy."""
        if case .some(p) = self._api[].column_name(
            self._stmt, _clamp_col_index(col)
        ):
            # SAFETY: `sqlite3_column_name` returns a NUL-terminated UTF-8
            # string valid until the statement is finalized.
            return StringSpan[origin_of(self)](
                unsafe_from_utf8=CStringSpan[origin_of(self)](
                    unsafe_from_ptr=p.unsafe_origin_cast[origin_of(self)]()
                )
            )
        return StringSpan[origin_of(self)]()

    def column_names(self) -> List[String]:
        """Return owned names of all result columns in order."""
        var n = self.column_count()
        var names = List[String](capacity=n)
        for c in range(n):
            names.append(String(self.column_name(c)))
        return names^

    @inline(.always)
    def column_type(self, col: Int) -> ColumnType:
        return ColumnType.from_raw(
            self._api[].column_type(self._stmt, _clamp_col_index(col))
        )

    @inline(.always)
    def column_is_null(self, col: Int) -> Bool:
        return _col_is_null(self._api[], self._stmt, col)

    @inline(.always)
    def column_int64(self, col: Int) -> Int64:
        return self._api[].column_int64(self._stmt, _clamp_col_index(col))

    @inline(.always)
    def column_int(self, col: Int) -> Int:
        return Int(self.column_int64(col))

    @inline(.always)
    def column_optional_int64(self, col: Int) -> Optional[Int64]:
        if self.column_is_null(col):
            return None
        return self.column_int64(col)

    @inline(.always)
    def column_float64(self, col: Int) -> Float64:
        return self._api[].column_double(self._stmt, _clamp_col_index(col))

    @inline(.always)
    def column_optional_float64(self, col: Int) -> Optional[Float64]:
        if self.column_is_null(col):
            return None
        return self.column_float64(col)

    @inline(.always)
    def column_bool(self, col: Int) -> Bool:
        return self.column_int64(col) != 0

    @inline(.always)
    def column_optional_bool(self, col: Int) -> Optional[Bool]:
        if self.column_is_null(col):
            return None
        return self.column_bool(col)

    @inline(.always)
    def column_bytes(self, col: Int) -> ImmSpan[Byte, origin_of(self)]:
        """Borrow column UTF-8 bytes zero-copy until next `step()`/`reset()`/`__deinit__`.
        """
        return _col_bytes[origin_of(self)](self._api[], self._stmt, col)

    @inline(.always)
    def column_str(self, col: Int) -> StringSpan[origin_of(self)]:
        """Borrow column text zero-copy as `StringSpan` until next `step()`/`reset()`.
        """
        # SAFETY: `column_bytes` returns valid UTF-8 from `sqlite3_column_text`.
        return StringSpan[origin_of(self)](
            unsafe_from_utf8=self.column_bytes(col)
        )

    @inline(.always)
    def column_text(self, col: Int) -> String:
        var b = self.column_bytes(col)
        if len(b) == 0:
            return String("")
        # SAFETY: `column_bytes` returns valid UTF-8 from `sqlite3_column_text`.
        return String(StringSpan(unsafe_from_utf8=b))

    @inline(.always)
    def column_optional_text(self, col: Int) -> Optional[String]:
        if self.column_is_null(col):
            return None
        return self.column_text(col)

    @inline(.always)
    def column_blob_bytes(self, col: Int) -> ImmSpan[Byte, origin_of(self)]:
        """Borrow BLOB column bytes zero-copy until next `step()`/`reset()`."""
        return _col_blob_bytes[origin_of(self)](self._api[], self._stmt, col)

    def column_blob(self, col: Int) -> List[Byte]:
        return _copy_blob(self.column_blob_bytes(col))

    def column_optional_blob(self, col: Int) -> Optional[List[Byte]]:
        if self.column_is_null(col):
            return None
        return self.column_blob(col)

    @inline(.always)
    def column_value(self, col: Int) -> SqlValue:
        """Decode column `col` dynamically into a `SqlValue`."""
        return _decode_sql_value(self._api[], self._stmt, col)

    # --- High-Level Typed Query Extraction ---

    def query_all[
        T: Movable & Deinitable
    ](mut self) raises SqliteError -> List[T]:
        """Collect all rows into `List[T]` using zero-overhead positional decoding (scalar, `Tuple`, or struct).
        """
        try:
            var out = List[T]()
            while self.step():
                comptime if _is_sql_scalar[T]:
                    out.append(_decode_column[T](self._api[], self._stmt, 0))
                elif conforms_to(T, __TupleLike):
                    out.append(_decode_tuple[T](self._api[], self._stmt))
                else:
                    out.append(
                        _decode_struct_positional[T](self._api[], self._stmt)
                    )
            return out^
        finally:
            self._reset_quiet()

    def query_all_by_name[
        T: Movable & Deinitable
    ](mut self) raises SqliteError -> List[T]:
        """Collect all rows into `List[T]`, resolving column names ONCE per statement.
        """
        try:
            var out = List[T]()
            if not self.step():
                return out^
            var col_map = _resolve_struct_column_map[T](self._api[], self._stmt)
            out.append(
                _decode_struct_mapped[T](self._api[], self._stmt, col_map)
            )
            while self.step():
                out.append(
                    _decode_struct_mapped[T](self._api[], self._stmt, col_map)
                )
            return out^
        finally:
            self._reset_quiet()

    def _query_opt_no_reset[
        T: Movable & Deinitable
    ](mut self) raises SqliteError -> Optional[T]:
        if not self.step():
            return None
        comptime if _is_sql_scalar[T]:
            return _decode_column[T](self._api[], self._stmt, 0)
        elif conforms_to(T, __TupleLike):
            return _decode_tuple[T](self._api[], self._stmt)
        else:
            return _decode_struct_positional[T](self._api[], self._stmt)

    def _query_opt_by_name_no_reset[
        T: Movable & Deinitable
    ](mut self) raises SqliteError -> Optional[T]:
        if not self.step():
            return None
        var col_map = _resolve_struct_column_map[T](self._api[], self._stmt)
        return _decode_struct_mapped[T](self._api[], self._stmt, col_map)

    def query_opt[
        T: Movable & Deinitable
    ](mut self) raises SqliteError -> Optional[T]:
        """Fetch the first row decoded as `T` (scalar, `Tuple`, or struct), or `None` if no rows.
        """
        try:
            return self._query_opt_no_reset[T]()
        finally:
            self._reset_quiet()

    def query_opt_by_name[
        T: Movable & Deinitable
    ](mut self) raises SqliteError -> Optional[T]:
        """Fetch the first row decoded by SQL column name as `T`, or `None` if no rows.
        """
        try:
            return self._query_opt_by_name_no_reset[T]()
        finally:
            self._reset_quiet()

    def query_one[T: Movable & Deinitable](mut self) raises SqliteError -> T:
        """Fetch exactly one row decoded as `T`, raising if 0 or >1 rows are returned.
        """
        try:
            guard case .some(var val) = self._query_opt_no_reset[T]() else:
                raise SqliteError.library(
                    "query_one", String("Query returned no rows.")
                )
            if self.step():
                raise SqliteError.library(
                    "query_one", String("Query returned more than one row.")
                )
            return val^
        finally:
            self._reset_quiet()

    def query_one_by_name[
        T: Movable & Deinitable
    ](mut self) raises SqliteError -> T:
        """Fetch exactly one row decoded by SQL column name as `T`, raising if 0 or >1 rows.
        """
        try:
            var first = self._query_opt_by_name_no_reset[T]()
            guard case .some(var val) = first^ else:
                raise SqliteError.library(
                    "query_one_by_name", String("Query returned no rows.")
                )
            if self.step():
                raise SqliteError.library(
                    "query_one_by_name",
                    String("Query returned more than one row."),
                )
            return val^
        finally:
            self._reset_quiet()

    def query_scalar[T: Movable & Deinitable](mut self) raises SqliteError -> T:
        """Alias for `query_one[T]` for single-column scalar queries."""
        return self.query_one[T]()
