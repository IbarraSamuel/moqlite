"""RAII `Statement` wrapper with cached C-ABI calls, variadic binding, and row/struct iterators."""

from std.builtin.enum_like import EnumLike
from std.builtin.rebind import downcast
from std.builtin.tuple import __TupleLike
from std.builtin.variadics import TypeList
from std.collections import Array, List, Span
from std.ffi import c_int
from std.memory import ImmPointer, Pointer, unsafe_memcpy

from .constants import (
    ColumnType,
    Null,
    SQLITE_DONE,
    SQLITE_OK,
    SQLITE_ROW,
    SQLITE_STATIC,
    SQLITE_TRANSIENT,
)
from .ffi import _SqliteApi
from .row import (
    Row,
    _col_blob_bytes,
    _col_bytes,
    _col_is_null,
    _decode_column,
    _decode_struct_mapped,
    _decode_struct_positional,
    _is_sql_scalar,
    _resolve_struct_column_map,
)


struct RowIter[stmt_origin: MutOrigin, api_origin: ImmOrigin](
    Copyable,
    ImplicitlyCopyable,
    Iterable,
    Iterator,
    Movable,
    TrivialRegisterPassable,
):
    """Streaming iterator yielding `Row` views from a `Statement`."""

    comptime Element = Row[Self.api_origin]
    comptime IteratorType[
        iterable_mut: Bool, //, iterable_origin: Origin[mut=iterable_mut]
    ]: Iterator = Self

    var _stmt: Pointer[Statement[Self.api_origin], Self.stmt_origin]

    @inline(.always)
    def __init__(
        out self,
        stmt: Pointer[Statement[Self.api_origin], Self.stmt_origin],
    ):
        self._stmt = stmt

    @inline(.always)
    def __iter__(self) -> Self:
        return self

    @inline(.always)
    def __next__(mut self) raises StopIteration -> Self.Element:
        try:
            if not self._stmt[].step():
                raise StopIteration()
        except:
            raise StopIteration()
        return self._stmt[].row()


struct Statement[origin: ImmOrigin](Movable):
    """RAII wrapper around a prepared `sqlite3_stmt*` with cached C-ABI dispatch.

    Supports both:
    - **Ergonomic API**: `bind_all(a, b, c)`, `bind_named(":k", v)`, `rows()`,
      `query_all[T]()`, `query_all_by_name[T]()`, `query_one[T]()`, `query_opt[T]()`.
    - **Zero-overhead hot-loop API**: `prepare()` once, then `reset()`,
      `bind_int64()` / `bind_text_static()` / `bind_blob_static()`, `step()`,
      and `column_int64()` / `column_str()` / `column_bytes()`.
    """

    var _api: Pointer[_SqliteApi, Self.origin]
    var _db: Int
    var _stmt: Int

    @inline(.always)
    def __init__(
        out self,
        api: Pointer[_SqliteApi, Self.origin],
        db: Int,
        stmt: Int,
    ):
        self._api = api
        self._db = db
        self._stmt = stmt

    def __deinit__(deinit self):
        if self._stmt != 0:
            _ = self._api[].finalize(self._stmt)

    @inline(.never)
    def _errmsg(self) -> String:
        var ptr = self._api[].errmsg(self._db)
        return String(unsafe_from_utf8_ptr=ptr)

    # --- Statement Lifecycle & Reuse ---

    @inline(.always)
    def reset(mut self) raises:
        """Reset the prepared statement so it can be stepped again without re-preparing.
        """
        var rc = self._api[].reset(self._stmt)
        if rc != SQLITE_OK:
            raise Error(
                String(t"sqlite3_reset failed ({rc}): {self._errmsg()}")
            )

    @inline(.always)
    def clear_bindings(mut self) raises:
        """Reset all bound parameters to SQL `NULL`."""
        var rc = self._api[].clear_bindings(self._stmt)
        if rc != SQLITE_OK:
            raise Error(
                String(
                    t"sqlite3_clear_bindings failed ({rc}): {self._errmsg()}"
                )
            )

    @inline(.always)
    def parameter_count(self) -> Int:
        return Int(self._api[].bind_parameter_count(self._stmt))

    def parameter_index(self, name: StringSpan) raises -> Int:
        """Look up 1-based parameter index for a named placeholder (e.g. `:id`, `@name`, `$x`).
        """
        var name_c = String(name)
        var idx = Int(
            self._api[].bind_parameter_index(
                self._stmt, name_c.as_c_string_span().ptr()
            )
        )
        if idx == 0:
            raise Error(
                String(t"moqlite: named parameter '{name}' not found in SQL.")
            )
        return idx

    # --- Direct Parameter Binding (1-based index) ---

    @inline(.always)
    def bind_int64(mut self, index: Int, value: Int64) raises:
        """Bind a 64-bit integer to 1-based parameter `index`."""
        var rc = self._api[].bind_int64(self._stmt, c_int(index), value)
        if rc != SQLITE_OK:
            raise Error(
                String(
                    t"sqlite3_bind_int64({index}) failed ({rc}):"
                    t" {self._errmsg()}"
                )
            )

    @inline(.always)
    def bind_int(mut self, index: Int, value: Int) raises:
        self.bind_int64(index, Int64(value))

    @inline(.always)
    def bind_float64(mut self, index: Int, value: Float64) raises:
        """Bind an IEEE-754 `Float64` to 1-based parameter `index`."""
        var rc = self._api[].bind_double(self._stmt, c_int(index), value)
        if rc != SQLITE_OK:
            raise Error(
                String(
                    t"sqlite3_bind_double({index}) failed ({rc}):"
                    t" {self._errmsg()}"
                )
            )

    @inline(.always)
    def bind_bool(mut self, index: Int, value: Bool) raises:
        self.bind_int64(index, Int64(1) if value else Int64(0))

    @inline(.always)
    def bind_null(mut self, index: Int) raises:
        var rc = self._api[].bind_null(self._stmt, c_int(index))
        if rc != SQLITE_OK:
            raise Error(
                String(
                    t"sqlite3_bind_null({index}) failed ({rc}):"
                    t" {self._errmsg()}"
                )
            )

    @inline(.always)
    def bind_optional_int64(
        mut self, index: Int, value: Optional[Int64]
    ) raises:
        if case .Some(v) = value:
            self.bind_int64(index, v)
        else:
            self.bind_null(index)

    @inline(.always)
    def bind_text(mut self, index: Int, bytes: Span[Byte, _]) raises:
        """Bind UTF-8 bytes directly (`SQLITE_TRANSIENT` — SQLite copies safely).
        """
        var rc = self._api[].bind_text(
            self._stmt,
            c_int(index),
            bytes.unsafe_ptr(),
            c_int(len(bytes)),
            SQLITE_TRANSIENT,
        )
        if rc != SQLITE_OK:
            raise Error(
                String(
                    t"sqlite3_bind_text({index}) failed ({rc}):"
                    t" {self._errmsg()}"
                )
            )

    @inline(.always)
    def bind_text(mut self, index: Int, value: StringSpan) raises:
        """Bind a `StringSpan` to 1-based parameter `index` (`SQLITE_TRANSIENT`).
        """
        self.bind_text(index, value.as_bytes())

    @inline(.always)
    def unsafe_bind_text_static(mut self, index: Int, value: StringSpan) raises:
        """Zero-copy bind using `SQLITE_STATIC`.

        Safety:
            Caller must keep the backing storage of `value` alive until after
            `step()`/`run()` completes (beware Mojo ASAP destruction).
        """
        var bytes = value.as_bytes()
        var rc = self._api[].bind_text(
            self._stmt,
            c_int(index),
            bytes.unsafe_ptr(),
            c_int(len(bytes)),
            SQLITE_STATIC,
        )
        if rc != SQLITE_OK:
            raise Error(
                String(
                    t"sqlite3_bind_text_static({index}) failed ({rc}):"
                    t" {self._errmsg()}"
                )
            )

    @inline(.always)
    def bind_optional_text(
        mut self, index: Int, value: Optional[String]
    ) raises:
        if case .Some(ref v) = value:
            self.bind_text(index, v.as_bytes())
        else:
            self.bind_null(index)

    @inline(.always)
    def bind_blob(mut self, index: Int, bytes: Span[Byte, _]) raises:
        """Bind a raw binary BLOB (`SQLITE_TRANSIENT`)."""
        var rc = self._api[].bind_blob(
            self._stmt,
            c_int(index),
            bytes.unsafe_ptr(),
            c_int(len(bytes)),
            SQLITE_TRANSIENT,
        )
        if rc != SQLITE_OK:
            raise Error(
                String(
                    t"sqlite3_bind_blob({index}) failed ({rc}):"
                    t" {self._errmsg()}"
                )
            )

    @inline(.always)
    def unsafe_bind_blob_static(
        mut self, index: Int, bytes: Span[Byte, _]
    ) raises:
        """Zero-copy BLOB bind using `SQLITE_STATIC`.

        Safety:
            Caller must keep the backing storage of `bytes` alive until after
            `step()`/`run()` completes (beware Mojo ASAP destruction).
        """
        var rc = self._api[].bind_blob(
            self._stmt,
            c_int(index),
            bytes.unsafe_ptr(),
            c_int(len(bytes)),
            SQLITE_STATIC,
        )
        if rc != SQLITE_OK:
            raise Error(
                String(
                    t"sqlite3_bind_blob_static({index}) failed ({rc}):"
                    t" {self._errmsg()}"
                )
            )

    # --- Generic & Variadic Compile-Time Parameter Binding ---

    @inline(.always)
    def bind[T: AnyType](mut self, index: Int, ref val: T) raises:
        """Bind any supported Mojo value to 1-based parameter `index` at compile time (zero boxing).
        """
        comptime r = reflect[T]
        comptime bname = r.base_name()

        comptime if T == Int64:
            self.bind_int64(index, rebind[Int64](val))
        elif T == Int:
            self.bind_int64(index, Int64(rebind[Int](val)))
        elif T == Int32:
            self.bind_int64(index, Int64(rebind[Int32](val)))
        elif T == Int16:
            self.bind_int64(index, Int64(rebind[Int16](val)))
        elif T == Int8:
            self.bind_int64(index, Int64(rebind[Int8](val)))
        elif T == UInt:
            self.bind_int64(index, Int64(rebind[UInt](val)))
        elif T == UInt64:
            self.bind_int64(index, Int64(rebind[UInt64](val)))
        elif T == UInt32:
            self.bind_int64(index, Int64(rebind[UInt32](val)))
        elif T == UInt16:
            self.bind_int64(index, Int64(rebind[UInt16](val)))
        elif T == UInt8:
            self.bind_int64(index, Int64(rebind[UInt8](val)))
        elif T == Bool:
            self.bind_bool(index, rebind[Bool](val))
        elif T == Float64:
            self.bind_float64(index, rebind[Float64](val))
        elif T == Float32:
            self.bind_float64(index, Float64(rebind[Float32](val)))
        elif T == String:
            self.bind_text(index, rebind[String](val).as_bytes())
        elif T == StaticString:
            self.bind_text(index, rebind[StaticString](val).as_bytes())
        elif bname == "StringSpan" or bname == "StringLiteral":
            comptime assert conforms_to(T, Writable)
            var s = String(rebind[downcast[T, Writable]](val))
            self.bind_text(index, s.as_bytes())
        elif T == List[Byte]:
            self.bind_blob(index, Span(rebind[List[Byte]](val)))
        elif T == Null or T == NoneType:
            self.bind_null(index)
        elif bname == "Optional":
            comptime assert conforms_to(T, Boolable & EnumLike)
            ref opt = rebind[downcast[T, Boolable & EnumLike]](val)
            if not Bool(opt):
                self.bind_null(index)
            else:
                ref pt = opt._unsafe_get_enum_payload[1]()
                comptime assert conforms_to(type_of(pt), __TupleLike)
                self.bind(index, pt[0])
        else:
            comptime assert False, String(
                t"moqlite: cannot bind unsupported type '{r.name()}'"
            )

    @inline(.always)
    def bind_all[*Ts: AnyType](mut self, *args: *Ts) raises:
        """Bind heterogeneous positional parameters `1..N` in a single unrolled call (zero boxing).
        """
        comptime for i in range(Ts.length):
            self.bind(i + 1, args[i])

    @inline(.always)
    def bind_named[T: AnyType](mut self, name: StringSpan, ref val: T) raises:
        """Bind `val` to a named SQL placeholder (`:name`, `@name`, or `$name`).
        """
        var idx = self.parameter_index(name)
        self.bind(idx, val)

    # --- Execution & Low-Level Column Access ---

    @inline(.always)
    def step(mut self) raises -> Bool:
        """Advance statement; returns True on `SQLITE_ROW`, False on `SQLITE_DONE`.
        """
        var rc = self._api[].step(self._stmt)
        if rc == SQLITE_ROW:
            return True
        if rc == SQLITE_DONE:
            return False
        raise Error(String(t"sqlite3_step failed ({rc}): {self._errmsg()}"))

    @inline(.always)
    def run(mut self) raises:
        """Step a non-query statement (INSERT/UPDATE/DELETE) to completion."""
        _ = self.step()

    @inline(.always)
    def row(self) -> Row[Self.origin]:
        """Return a zero-cost `Row` view over the current stepped row."""
        return Row[Self.origin](self._api, self._stmt)

    @inline(.always)
    def rows(mut self) -> RowIter[origin_of(self), Self.origin]:
        """Iterate over all remaining result rows as lightweight `Row` views."""
        return RowIter[origin_of(self), Self.origin](Pointer(to=self))

    @inline(.always)
    def column_count(self) -> Int:
        return Int(self._api[].column_count(self._stmt))

    @inline(.always)
    def column_type(self, col: Int) -> ColumnType:
        return ColumnType.from_raw(
            self._api[].column_type(self._stmt, c_int(col))
        )

    @inline(.always)
    def column_is_null(self, col: Int) -> Bool:
        return _col_is_null(self._api[], self._stmt, col)

    @inline(.always)
    def column_int64(self, col: Int) -> Int64:
        return self._api[].column_int64(self._stmt, c_int(col))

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
        return self._api[].column_double(self._stmt, c_int(col))

    @inline(.always)
    def column_bool(self, col: Int) -> Bool:
        return self.column_int64(col) != 0

    @inline(.always)
    def column_bytes(self, col: Int) -> Span[Byte, Self.origin]:
        """Borrow column UTF-8 bytes zero-copy until next `step()`/`reset()`/`__deinit__`.
        """
        return _col_bytes[Self.origin](self._api[], self._stmt, col)

    @inline(.always)
    def column_str(self, col: Int) -> StringSpan[Self.origin]:
        """Borrow column text zero-copy as `StringSpan` until next `step()`/`reset()`.
        """
        return StringSpan[Self.origin](unsafe_from_utf8=self.column_bytes(col))

    @inline(.always)
    def column_text(self, col: Int) -> String:
        var b = self.column_bytes(col)
        if len(b) == 0:
            return String("")
        return String(StringSpan(unsafe_from_utf8=b))

    @inline(.always)
    def column_optional_text(self, col: Int) -> Optional[String]:
        if self.column_is_null(col):
            return None
        return self.column_text(col)

    @inline(.always)
    def column_blob_bytes(self, col: Int) -> Span[Byte, Self.origin]:
        """Borrow BLOB column bytes zero-copy until next `step()`/`reset()`."""
        return _col_blob_bytes[Self.origin](self._api[], self._stmt, col)

    def column_blob(self, col: Int) -> List[Byte]:
        var b = self.column_blob_bytes(col)
        var n = len(b)
        var out = List[Byte](capacity=n)
        if n > 0:
            out.resize(unsafe_uninit_length=n)
            unsafe_memcpy(dest=out.unsafe_ptr(), src=b.unsafe_ptr(), count=n)
        return out^

    # --- High-Level Typed Query Extraction ---

    def query_all[T: Copyable & Deinitable](mut self) raises -> List[T]:
        """Collect all rows into `List[T]` using zero-overhead positional struct decoding.
        """
        var out = List[T]()
        while self.step():
            comptime if _is_sql_scalar[T]:
                out.append(_decode_column[T](self._api[], self._stmt, 0))
            else:
                out.append(
                    _decode_struct_positional[T](self._api[], self._stmt)
                )
        return out^

    def query_all_by_name[T: Copyable & Deinitable](mut self) raises -> List[T]:
        """Collect all rows into `List[T]`, resolving column names ONCE per statement.
        """
        var out = List[T]()
        if not self.step():
            return out^
        var col_map = _resolve_struct_column_map[T](self._api[], self._stmt)
        out.append(_decode_struct_mapped[T](self._api[], self._stmt, col_map))
        while self.step():
            out.append(
                _decode_struct_mapped[T](self._api[], self._stmt, col_map)
            )
        return out^

    def query_opt[T: Movable & Deinitable](mut self) raises -> Optional[T]:
        """Fetch the first row decoded as `T`, or `None` if no rows."""
        if not self.step():
            return None
        comptime if _is_sql_scalar[T]:
            return _decode_column[T](self._api[], self._stmt, 0)
        else:
            return _decode_struct_positional[T](self._api[], self._stmt)

    def query_one[T: Movable & Deinitable](mut self) raises -> T:
        """Fetch exactly one row decoded as `T`, raising if no row is returned.
        """
        guard case .Some(var val) = self.query_opt[T]() else:
            raise Error("moqlite: query_one returned no rows.")
        return val^
