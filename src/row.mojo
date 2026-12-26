"""Lightweight `Row` view and compile-time reflection row-to-struct decoding."""

from ._compat import (
    EnumLike,
    TypeList,
    __TupleLike,
    downcast,
    is_stdlib_optional,
)
from std.collections import Array, ImmSpan, List
from std.ffi import CStringSpan, c_int
from std.memory import ImmPointer, MaybeUninit, Pointer, unsafe_memcpy
from std.sys import size_of

from .attr import _field_column_name, _field_is_skipped, _write_skipped_default
from .constants import (
    ColumnType,
    SQLITE_BLOB,
    SQLITE_FLOAT,
    SQLITE_INTEGER,
    SQLITE_MISMATCH,
    SQLITE_NULL,
    SQLITE_RANGE,
    SQLITE_TEXT,
)
from .error import SqliteError
from .ffi import _SqliteApi
from .value import FromSql, SqlValue


comptime _is_sql_scalar[T: AnyType]: Bool = (
    T == Int64
    or T == Int
    or T == Int32
    or T == Int16
    or T == Int8
    or T == UInt
    or T == UInt64
    or T == UInt32
    or T == UInt16
    or T == UInt8
    or T == Bool
    or T == Float64
    or T == Float32
    or T == String
    or T == List[Byte]
    or T == SqlValue
    or is_stdlib_optional[T]()
    or conforms_to(T, FromSql)
)


def _destroy_partial_row_struct[
    T: Movable
](mut storage: MaybeUninit[T], initialized_fields: Int):
    comptime r = reflect[T]
    comptime ftypes = r.field_types()
    comptime nfields = r.field_count()
    # SAFETY: `storage` holds initialized fields `[0, initialized_fields)`.
    var ptr = storage.unsafe_ptr()
    comptime for fi in reversed(range(nfields)):
        comptime FieldT = ftypes[fi]
        comptime assert conforms_to(FieldT, Deinitable)
        if initialized_fields > fi:
            ref f = r.field_ref[fi](ptr[])
            # SAFETY: Field `fi` was initialized before the error occurred.
            Pointer(to=f).unsafe_deinit_pointee()


@inline(.always)
def _clamp_col_index(col: Int) -> c_int:
    if col < 0 or col > Int(Int32.max):
        return c_int(-1)
    return c_int(col)


@inline(.always)
def _col_is_null(api: _SqliteApi, stmt: Int, col: Int) -> Bool:
    return api.column_type(stmt, _clamp_col_index(col)) == SQLITE_NULL


@inline(.always)
def _copy_blob(bytes: ImmSpan[Byte, _]) -> List[Byte]:
    var n = len(bytes)
    if n == 0:
        return List[Byte]()
    # SAFETY: Every byte in `[0, n)` is initialized by `unsafe_memcpy` before
    # `out` is returned.
    var out = List[Byte](unsafe_uninit_length=n)
    unsafe_memcpy(dest=out.unsafe_ptr(), src=bytes.unsafe_ptr(), count=n)
    return out^


@inline(.always)
def _col_bytes[
    origin: ImmOrigin
](api: _SqliteApi, stmt: Int, col: Int) -> ImmSpan[Byte, origin]:
    var c_col = _clamp_col_index(col)
    if api.column_type(stmt, c_col) == SQLITE_NULL:
        # SAFETY: Zero-length span never dereferences the dangling pointer.
        return ImmSpan[Byte, origin](
            unsafe_ptr=ImmPointer[Byte, origin].unsafe_dangling(),
            length=0,
        )
    guard case .some(ptr) = api.column_text(stmt, c_col) else:
        # SAFETY: Zero-length span never dereferences the dangling pointer.
        return ImmSpan[Byte, origin](
            unsafe_ptr=ImmPointer[Byte, origin].unsafe_dangling(),
            length=0,
        )
    var n = Int(api.column_bytes(stmt, c_col))
    if n <= 0:
        # SAFETY: Zero-length span never dereferences the dangling pointer.
        return ImmSpan[Byte, origin](
            unsafe_ptr=ImmPointer[Byte, origin].unsafe_dangling(),
            length=0,
        )
    # SAFETY: `sqlite3_column_text` returns `n` valid UTF-8 bytes tied to the
    # statement's current row borrow (`origin`).
    return ImmSpan[Byte, origin](
        unsafe_ptr=ptr.unsafe_origin_cast[origin](), length=n
    )


@inline(.always)
def _col_blob_bytes[
    origin: ImmOrigin
](api: _SqliteApi, stmt: Int, col: Int) -> ImmSpan[Byte, origin]:
    var c_col = _clamp_col_index(col)
    if api.column_type(stmt, c_col) == SQLITE_NULL:
        # SAFETY: Zero-length span never dereferences the dangling pointer.
        return ImmSpan[Byte, origin](
            unsafe_ptr=ImmPointer[Byte, origin].unsafe_dangling(),
            length=0,
        )
    guard case .some(ptr) = api.column_blob(stmt, c_col) else:
        # SAFETY: Zero-length span never dereferences the dangling pointer.
        return ImmSpan[Byte, origin](
            unsafe_ptr=ImmPointer[Byte, origin].unsafe_dangling(),
            length=0,
        )
    var n = Int(api.column_bytes(stmt, c_col))
    if n <= 0:
        # SAFETY: Zero-length span never dereferences the dangling pointer.
        return ImmSpan[Byte, origin](
            unsafe_ptr=ImmPointer[Byte, origin].unsafe_dangling(),
            length=0,
        )
    # SAFETY: `sqlite3_column_blob` returns `n` valid bytes tied to the
    # statement's current row borrow (`origin`).
    return ImmSpan[Byte, origin](
        unsafe_ptr=ptr.unsafe_origin_cast[origin](), length=n
    )


def _decode_sql_value(api: _SqliteApi, stmt: Int, col: Int) -> SqlValue:
    """Decode column `col` dynamically into a `SqlValue` matching its SQLite storage class.
    """
    var c_col = _clamp_col_index(col)
    var ctype = ColumnType.from_raw(api.column_type(stmt, c_col))
    match ctype:
        case .integer:
            return SqlValue.integer(api.column_int64(stmt, c_col))
        case .float:
            return SqlValue.float(api.column_double(stmt, c_col))
        case .text:
            var b = _col_bytes[ImmUntrackedOrigin](api, stmt, col)
            if len(b) == 0:
                return SqlValue.text(String(""))
            # SAFETY: `sqlite3_column_text` returns valid UTF-8 bytes.
            return SqlValue.text(String(StringSpan(unsafe_from_utf8=b)))
        case .blob:
            var b = _col_blob_bytes[ImmUntrackedOrigin](api, stmt, col)
            return SqlValue.blob(_copy_blob(b))
        case .null:
            return SqlValue.null()


@inline(.never)
def _type_mismatch(
    col: Int, expected: StaticString, actual_raw: c_int
) -> SqliteError:
    var actual = ColumnType.from_raw(actual_raw)
    return SqliteError.library(
        "column",
        String(
            t"Type mismatch in column {col}: expected {expected}, got {actual}."
        ),
        code=SQLITE_MISMATCH,
    )


@inline(.never)
def _int_range_error(
    col: Int, target: StaticString, value: Int64
) -> SqliteError:
    return SqliteError.library(
        "column",
        String(
            t"Integer value {value} in column {col} out of range for"
            t" '{target}'."
        ),
        code=SQLITE_MISMATCH,
    )


def _decode_column[
    T: Movable & Deinitable
](api: _SqliteApi, stmt: Int, col: Int) raises SqliteError -> T:
    """Decode SQLite column `col` into Mojo type `T` at compile time."""
    comptime r = reflect[T]

    var col_count = Int(api.column_count(stmt))
    if col < 0 or col >= col_count:
        raise SqliteError.library(
            "column",
            String(
                t"Column index {col} out of range (column count: {col_count})."
            ),
            code=SQLITE_RANGE,
        )

    comptime if T == SqlValue:
        var sv = _decode_sql_value(api, stmt, col)
        return rebind_var[T](sv^)

    var raw_type = api.column_type(stmt, c_int(col))

    comptime if is_stdlib_optional[T]():
        comptime assert conforms_to(T, EnumLike)
        comptime Case1 = TypeList[
            Trait=AnyType, downcast[T, EnumLike]._enum_case_types
        ]()[1]
        comptime assert conforms_to(Case1, __TupleLike)
        comptime Inner = TypeList[
            Trait=AnyType, downcast[Case1, __TupleLike].__element_types
        ]()[0]
        comptime assert conforms_to(Inner, Movable & Deinitable)
        comptime InnerMD = downcast[Inner, Movable & Deinitable]
        if raw_type == SQLITE_NULL:
            var none_val = Optional[InnerMD](None)
            return rebind_var[T](none_val^)
        var inner_val = _decode_column[InnerMD](api, stmt, col)
        var some_val = Optional[InnerMD](inner_val^)
        return rebind_var[T](some_val^)

    if raw_type == SQLITE_NULL:
        raise SqliteError.library(
            "column",
            String(
                t"Unexpected SQL NULL in column {col} for non-optional type"
                t" '{r.name()}'."
            ),
            code=SQLITE_MISMATCH,
        )

    comptime match T:
        case == Int64:
            if raw_type != SQLITE_INTEGER:
                raise _type_mismatch(col, "INTEGER", raw_type)
            return rebind_var[T](api.column_int64(stmt, c_int(col)))
        case == Int:
            if raw_type != SQLITE_INTEGER:
                raise _type_mismatch(col, "INTEGER", raw_type)
            var v = api.column_int64(stmt, c_int(col))
            comptime if size_of[Int]() < size_of[Int64]():
                if v < Int64(Int.min) or v > Int64(Int.max):
                    raise _int_range_error(col, "Int", v)
            return rebind_var[T](Int(v))
        case == Int32:
            if raw_type != SQLITE_INTEGER:
                raise _type_mismatch(col, "INTEGER", raw_type)
            var v = api.column_int64(stmt, c_int(col))
            if v < Int64(Int32.min) or v > Int64(Int32.max):
                raise _int_range_error(col, "Int32", v)
            return rebind_var[T](Int32(v))
        case == Int16:
            if raw_type != SQLITE_INTEGER:
                raise _type_mismatch(col, "INTEGER", raw_type)
            var v = api.column_int64(stmt, c_int(col))
            if v < Int64(Int16.min) or v > Int64(Int16.max):
                raise _int_range_error(col, "Int16", v)
            return rebind_var[T](Int16(v))
        case == Int8:
            if raw_type != SQLITE_INTEGER:
                raise _type_mismatch(col, "INTEGER", raw_type)
            var v = api.column_int64(stmt, c_int(col))
            if v < Int64(Int8.min) or v > Int64(Int8.max):
                raise _int_range_error(col, "Int8", v)
            return rebind_var[T](Int8(v))
        case == UInt:
            if raw_type != SQLITE_INTEGER:
                raise _type_mismatch(col, "INTEGER", raw_type)
            var v = api.column_int64(stmt, c_int(col))
            if v < 0:
                raise _int_range_error(col, "UInt", v)
            comptime if size_of[UInt]() < size_of[Int64]():
                if v > Int64(UInt.max):
                    raise _int_range_error(col, "UInt", v)
            return rebind_var[T](UInt(v))
        case == UInt64:
            if raw_type != SQLITE_INTEGER:
                raise _type_mismatch(col, "INTEGER", raw_type)
            var v = api.column_int64(stmt, c_int(col))
            if v < 0:
                raise _int_range_error(col, "UInt64", v)
            return rebind_var[T](UInt64(v))
        case == UInt32:
            if raw_type != SQLITE_INTEGER:
                raise _type_mismatch(col, "INTEGER", raw_type)
            var v = api.column_int64(stmt, c_int(col))
            if v < 0 or v > Int64(UInt32.max):
                raise _int_range_error(col, "UInt32", v)
            return rebind_var[T](UInt32(v))
        case == UInt16:
            if raw_type != SQLITE_INTEGER:
                raise _type_mismatch(col, "INTEGER", raw_type)
            var v = api.column_int64(stmt, c_int(col))
            if v < 0 or v > Int64(UInt16.max):
                raise _int_range_error(col, "UInt16", v)
            return rebind_var[T](UInt16(v))
        case == UInt8:
            if raw_type != SQLITE_INTEGER:
                raise _type_mismatch(col, "INTEGER", raw_type)
            var v = api.column_int64(stmt, c_int(col))
            if v < 0 or v > Int64(UInt8.max):
                raise _int_range_error(col, "UInt8", v)
            return rebind_var[T](UInt8(v))
        case == Bool:
            if raw_type != SQLITE_INTEGER:
                raise _type_mismatch(col, "INTEGER", raw_type)
            return rebind_var[T](api.column_int64(stmt, c_int(col)) != 0)
        case == Float64:
            if raw_type == SQLITE_FLOAT:
                return rebind_var[T](api.column_double(stmt, c_int(col)))
            if raw_type == SQLITE_INTEGER:
                return rebind_var[T](
                    Float64(api.column_int64(stmt, c_int(col)))
                )
            raise _type_mismatch(col, "REAL or INTEGER", raw_type)
        case == Float32:
            if raw_type == SQLITE_FLOAT:
                return rebind_var[T](
                    Float32(api.column_double(stmt, c_int(col)))
                )
            if raw_type == SQLITE_INTEGER:
                return rebind_var[T](
                    Float32(api.column_int64(stmt, c_int(col)))
                )
            raise _type_mismatch(col, "REAL or INTEGER", raw_type)
        case == String:
            if raw_type != SQLITE_TEXT:
                raise _type_mismatch(col, "TEXT", raw_type)
            var b = _col_bytes[ImmUntrackedOrigin](api, stmt, col)
            if len(b) == 0:
                var empty = String("")
                return rebind_var[T](empty^)
            # SAFETY: `sqlite3_column_text` returns valid UTF-8 bytes.
            var s = String(StringSpan(unsafe_from_utf8=b))
            return rebind_var[T](s^)
        case == List[Byte]:
            if raw_type != SQLITE_BLOB:
                raise _type_mismatch(col, "BLOB", raw_type)
            var b = _col_blob_bytes[ImmUntrackedOrigin](api, stmt, col)
            var out = _copy_blob(b)
            return rebind_var[T](out^)
        case _:
            comptime if conforms_to(T, FromSql):
                comptime FromT = downcast[T, FromSql]
                var sv = _decode_sql_value(api, stmt, col)
                return rebind_var[T](FromT.from_sql(sv))
            else:
                comptime assert (
                    False
                ), t"moqlite: unsupported column target type '{r.name()}'"


def _destroy_partial_tuple[
    T: Movable
](mut storage: MaybeUninit[T], initialized_elems: Int):
    comptime assert conforms_to(T, __TupleLike)
    comptime TupT = downcast[T, __TupleLike]
    comptime ET = TypeList[Trait=AnyType, TupT.__element_types]()
    # SAFETY: `storage` holds initialized elements `[0, initialized_elems)`.
    var ptr = storage.unsafe_ptr()
    comptime for ei in reversed(range(ET.length)):
        comptime ElemT = ET[ei]
        comptime assert conforms_to(ElemT, Deinitable)
        if initialized_elems > ei:
            ref elem = rebind[TupT](ptr[]).__getitem_param__[ei]()
            # SAFETY: Element `ei` was initialized before the error occurred.
            Pointer(to=elem).unsafe_deinit_pointee()


def _decode_tuple[
    T: Movable & Deinitable
](api: _SqliteApi, stmt: Int) raises SqliteError -> T:
    """Zero-overhead positional `Tuple[...]` decode directly into `MaybeUninit[T]`.
    """
    comptime assert conforms_to(T, __TupleLike)
    comptime TupT = downcast[T, __TupleLike]
    comptime ET = TypeList[Trait=AnyType, TupT.__element_types]()
    comptime expected_cols = ET.length

    var actual_cols = Int(api.column_count(stmt))
    if actual_cols < expected_cols:
        raise SqliteError.library(
            "decode",
            String(
                t"Column count mismatch for Tuple: expected at least"
                t" {expected_cols} columns, got {actual_cols}."
            ),
            code=SQLITE_MISMATCH,
        )

    var storage = MaybeUninit[T]()
    # SAFETY: Each tuple element is initialized in order before `unsafe_assume_init`,
    # and any error path destroys `[0, init_count)` before forgetting `storage`.
    var ptr = storage.unsafe_ptr()
    var init_count = 0

    try:
        comptime for ei in range(expected_cols):
            comptime ElemT = ET[ei]
            comptime assert conforms_to(ElemT, Movable & Deinitable)
            comptime ElemMD = downcast[ElemT, Movable & Deinitable]
            ref elem_ref = rebind[TupT](ptr[]).__getitem_param__[ei]()
            var eptr = Pointer(to=elem_ref).unsafe_bitcast[ElemMD]()
            var val = _decode_column[ElemMD](api, stmt, ei)
            eptr.unsafe_write(val^)
            init_count += 1
    except err:
        _destroy_partial_tuple(storage, init_count)
        storage^.unsafe_forget()
        raise err^

    return storage^.unsafe_assume_init()


def _non_skipped_field_count[T: AnyType]() -> Int:
    var count = 0
    comptime for fi in range(reflect[T].field_count()):
        comptime if not _field_is_skipped[T, fi]():
            count += 1
    return count


def _decode_struct_positional[
    T: Movable & Deinitable
](api: _SqliteApi, stmt: Int) raises SqliteError -> T:
    """Zero-overhead positional struct decode: SQL column 0..N-1 -> non-skipped fields 0..N-1.
    """
    comptime r = reflect[T]
    comptime assert (
        r.is_struct()
    ), t"moqlite: expected struct type, got '{r.name()}'"
    comptime nfields = r.field_count()
    comptime expected_cols = _non_skipped_field_count[T]()
    comptime ftypes = r.field_types()

    var actual_cols = Int(api.column_count(stmt))
    if actual_cols < expected_cols:
        raise SqliteError.library(
            "decode",
            String(
                t"Column count mismatch for struct '{r.name()}': expected at"
                t" least {expected_cols} columns, got {actual_cols}."
            ),
            code=SQLITE_MISMATCH,
        )

    var storage = MaybeUninit[T]()
    # SAFETY: Each field is initialized in order before `unsafe_assume_init`,
    # and any error path destroys `[0, init_count)` before forgetting `storage`.
    var struct_ptr = storage.unsafe_ptr()
    var init_count = 0
    var col = 0

    try:
        comptime for fi in range(nfields):
            comptime FieldT = ftypes[fi]
            comptime assert conforms_to(FieldT, Movable & Deinitable)
            comptime FieldMD = downcast[FieldT, Movable & Deinitable]
            ref field_ref = r.field_ref[fi](struct_ptr[])
            var fptr = Pointer(to=field_ref).unsafe_bitcast[FieldMD]()

            comptime if _field_is_skipped[T, fi]():
                _write_skipped_default[FieldMD](fptr)
            else:
                var val = _decode_column[FieldMD](api, stmt, col)
                fptr.unsafe_write(val^)
                col += 1
            init_count += 1
    except err:
        _destroy_partial_row_struct(storage, init_count)
        storage^.unsafe_forget()
        raise err^

    return storage^.unsafe_assume_init()


def _resolve_struct_column_map[
    T: AnyType
](api: _SqliteApi, stmt: Int) raises SqliteError -> Array[
    Int, reflect[T].field_count()
]:
    """Resolve column names ONCE per prepared statement into a stack `Array` of column indices.
    """
    comptime r = reflect[T]
    comptime nfields = r.field_count()
    var col_count = Int(api.column_count(stmt))

    var names = List[StringSpan[ImmUntrackedOrigin]](capacity=col_count)
    for c in range(col_count):
        if case .some(p) = api.column_name(stmt, c_int(c)):
            # SAFETY: `sqlite3_column_name` returns a NUL-terminated UTF-8
            # string valid until the statement is finalized.
            names.append(
                StringSpan[ImmUntrackedOrigin](
                    unsafe_from_utf8=CStringSpan[ImmUntrackedOrigin](
                        unsafe_from_ptr=p
                    )
                )
            )
        else:
            names.append(StringSpan[ImmUntrackedOrigin]())

    var mapping = Array[Int, nfields](fill=-1)
    comptime for fi in range(nfields):
        comptime if not _field_is_skipped[T, fi]():
            comptime target = _field_column_name[T, fi]()
            var target_s: StaticString = materialize[target]()
            var found = -1
            for c in range(col_count):
                if names[c] == target_s:
                    found = c
                    break
            if found < 0:
                raise SqliteError.library(
                    "decode",
                    String(
                        t"SQL result missing column '{target_s}' for struct"
                        t" '{r.name()}'."
                    ),
                )
            mapping[fi] = found
    return mapping^


def _decode_struct_mapped[
    T: Movable & Deinitable
](
    api: _SqliteApi,
    stmt: Int,
    ref col_map: Array[Int, reflect[T].field_count()],
) raises SqliteError -> T:
    """Decode a row into struct `T` using a pre-resolved column index map (O(1) per field).
    """
    comptime r = reflect[T]
    comptime nfields = r.field_count()
    comptime ftypes = r.field_types()

    var storage = MaybeUninit[T]()
    # SAFETY: Each field is initialized in order before `unsafe_assume_init`,
    # and any error path destroys `[0, init_count)` before forgetting `storage`.
    var struct_ptr = storage.unsafe_ptr()
    var init_count = 0

    try:
        comptime for fi in range(nfields):
            comptime FieldT = ftypes[fi]
            comptime assert conforms_to(FieldT, Movable & Deinitable)
            comptime FieldMD = downcast[FieldT, Movable & Deinitable]
            ref field_ref = r.field_ref[fi](struct_ptr[])
            var fptr = Pointer(to=field_ref).unsafe_bitcast[FieldMD]()

            comptime if _field_is_skipped[T, fi]():
                _write_skipped_default[FieldMD](fptr)
            else:
                var val = _decode_column[FieldMD](api, stmt, col_map[fi])
                fptr.unsafe_write(val^)
            init_count += 1
    except err:
        _destroy_partial_row_struct(storage, init_count)
        storage^.unsafe_forget()
        raise err^

    return storage^.unsafe_assume_init()


struct Row[origin: ImmOrigin](TrivialRegisterPassable):
    """Lightweight non-owning view over the current SQLite result row.

    Zero-copy accessors (`get_str`, `get_bytes`, `get_blob_bytes`) tie their
    returned spans to `Self.origin` (the statement's borrow) and remain valid
    until the next `step()`, `reset()`, or statement finalization.
    """

    var _api: ImmPointer[_SqliteApi, Self.origin]
    var _stmt: Int

    @inline(.always)
    def __init__(
        out self,
        api: ImmPointer[_SqliteApi, Self.origin],
        stmt: Int,
    ) __accesses(none Self.origin):
        self._api = api
        self._stmt = stmt

    @inline(.always)
    def column_count(self) -> Int:
        return Int(self._api[].column_count(self._stmt))

    @inline(.always)
    def column_type(self, col: Int) -> ColumnType:
        return ColumnType.from_raw(
            self._api[].column_type(self._stmt, _clamp_col_index(col))
        )

    @inline(.always)
    def column_name(self, col: Int) -> StringSpan[Self.origin]:
        if case .some(p) = self._api[].column_name(
            self._stmt, _clamp_col_index(col)
        ):
            # SAFETY: `sqlite3_column_name` returns a NUL-terminated UTF-8
            # string valid for `Self.origin` (the statement's borrow).
            return StringSpan[Self.origin](
                unsafe_from_utf8=CStringSpan[Self.origin](
                    unsafe_from_ptr=p.unsafe_origin_cast[Self.origin]()
                )
            )
        return StringSpan[Self.origin]()

    @inline(.always)
    def column_index(self, name: StringSpan) -> Optional[Int]:
        """Return the 0-based index of column `name`, or `None` if absent."""
        var n = self.column_count()
        for c in range(n):
            if self.column_name(c) == name:
                return c
        return None

    @inline(.always)
    def is_null(self, col: Int) -> Bool:
        return _col_is_null(self._api[], self._stmt, col)

    # --- Fast zero-copy & direct scalar accessors ---

    @inline(.always)
    def get_int64(self, col: Int) -> Int64:
        return self._api[].column_int64(self._stmt, _clamp_col_index(col))

    @inline(.always)
    def get_int(self, col: Int) -> Int:
        return Int(self.get_int64(col))

    @inline(.always)
    def get_optional_int64(self, col: Int) -> Optional[Int64]:
        if self.is_null(col):
            return None
        return self.get_int64(col)

    @inline(.always)
    def get_float64(self, col: Int) -> Float64:
        return self._api[].column_double(self._stmt, _clamp_col_index(col))

    @inline(.always)
    def get_optional_float64(self, col: Int) -> Optional[Float64]:
        if self.is_null(col):
            return None
        return self.get_float64(col)

    @inline(.always)
    def get_bool(self, col: Int) -> Bool:
        return self.get_int64(col) != 0

    @inline(.always)
    def get_optional_bool(self, col: Int) -> Optional[Bool]:
        if self.is_null(col):
            return None
        return self.get_bool(col)

    @inline(.always)
    def get_bytes(self, col: Int) -> ImmSpan[Byte, Self.origin]:
        """Borrow UTF-8 text column bytes zero-copy."""
        return _col_bytes[Self.origin](self._api[], self._stmt, col)

    @inline(.always)
    def get_str(self, col: Int) -> StringSpan[Self.origin]:
        """Borrow TEXT column zero-copy as a `StringSpan`."""
        # SAFETY: `get_bytes` returns valid UTF-8 from `sqlite3_column_text`.
        return StringSpan[Self.origin](unsafe_from_utf8=self.get_bytes(col))

    @inline(.always)
    def get_text(self, col: Int) -> String:
        """Read TEXT column as an owned `String`."""
        var b = self.get_bytes(col)
        if len(b) == 0:
            return String("")
        # SAFETY: `get_bytes` returns valid UTF-8 from `sqlite3_column_text`.
        return String(StringSpan(unsafe_from_utf8=b))

    @inline(.always)
    def get_optional_text(self, col: Int) -> Optional[String]:
        if self.is_null(col):
            return None
        return self.get_text(col)

    @inline(.always)
    def get_blob_bytes(self, col: Int) -> ImmSpan[Byte, Self.origin]:
        """Borrow BLOB column bytes zero-copy."""
        return _col_blob_bytes[Self.origin](self._api[], self._stmt, col)

    def get_blob(self, col: Int) -> List[Byte]:
        """Read BLOB column as an owned `List[Byte]`."""
        return _copy_blob(self.get_blob_bytes(col))

    # --- Ergonomic typed accessors & struct reflection ---

    @inline(.always)
    def get[T: Movable & Deinitable](self, col: Int) raises SqliteError -> T:
        """Read column `col` as `T` (supports ints, floats, `Bool`, `String`, `List[Byte]`, `Optional[T]`).
        """
        return _decode_column[T](self._api[], self._stmt, col)

    def get[
        T: Movable & Deinitable
    ](self, name: StringSpan) raises SqliteError -> T:
        """Read column by SQL name as `T`."""
        guard case .some(c) = self.column_index(name) else:
            raise SqliteError.library(
                "row.get",
                String(t"Column '{name}' not found in result row."),
            )
        return _decode_column[T](self._api[], self._stmt, c)

    @inline(.always)
    def get_value(self, col: Int) -> SqlValue:
        """Decode column `col` dynamically into a `SqlValue`."""
        return _decode_sql_value(self._api[], self._stmt, col)

    def get_value(self, name: StringSpan) raises SqliteError -> SqlValue:
        """Decode column by SQL name dynamically into a `SqlValue`."""
        guard case .some(c) = self.column_index(name) else:
            raise SqliteError.library(
                "row.get_value",
                String(t"Column '{name}' not found in result row."),
            )
        return _decode_sql_value(self._api[], self._stmt, c)

    @inline(.always)
    def as_tuple[T: Movable & Deinitable](self) raises SqliteError -> T:
        """Decode this row positionally into `Tuple[...]`."""
        return _decode_tuple[T](self._api[], self._stmt)

    @inline(.always)
    def as_struct[T: Movable & Deinitable](self) raises SqliteError -> T:
        """Decode this row positionally into struct `T` (zero runtime column-name lookup).
        """
        return _decode_struct_positional[T](self._api[], self._stmt)

    def as_struct_by_name[
        T: Movable & Deinitable
    ](self) raises SqliteError -> T:
        """Decode this row by SQL column name (respecting `sql_attr.column` & `sql_attr.skip`).
        """
        var col_map = _resolve_struct_column_map[T](self._api[], self._stmt)
        return _decode_struct_mapped[T](self._api[], self._stmt, col_map)
