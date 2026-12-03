"""Dynamic `SqlValue` union and extensible `ToSql` / `FromSql` conversion traits."""

from std.collections import List

from .constants import ColumnType
from .error import SqliteError


__union SqlValue(Copyable, Equatable, Movable, Writable):
    """Dynamic SQLite value representing any of the 5 SQLite storage classes.

    Can be bound directly via `bind`/`bind_all`/`execute`, read dynamically via
    `Row.get_value` / `Statement.column_value` / `query_all[SqlValue]`, and
    used as the bridge type for custom `ToSql` / `FromSql` implementations.
    """

    case null()
    case integer(Int64)
    case float(Float64)
    case text(String)
    case blob(List[Byte])

    @inline(.always)
    def column_type(self) -> ColumnType:
        """Return the SQLite `ColumnType` storage class of this value."""
        match self:
            case .null():
                return .null
            case .integer(_):
                return .integer
            case .float(_):
                return .float
            case .text(_):
                return .text
            case .blob(_):
                return .blob

    @inline(.always)
    def is_null(self) -> Bool:
        """Return `True` if this value is SQL `NULL`."""
        if case .null() = self:
            return True
        return False

    def as_int64(self) -> Optional[Int64]:
        """Extract the `Int64` value if this is `.integer`, else `None`."""
        if case .integer(v) = self:
            return v
        return None

    def as_float64(self) -> Optional[Float64]:
        """Extract the `Float64` value if this is `.float` (or widen `.integer`), else `None`.
        """
        match self:
            case .float(v):
                return v
            case .integer(v):
                return Float64(v)
            case _:
                return None

    def as_text(self) -> Optional[String]:
        """Extract a copy of the `String` if this is `.text`, else `None`."""
        if case .text(ref s) = self:
            return s.copy()
        return None

    def as_blob(self) -> Optional[List[Byte]]:
        """Extract a copy of the `List[Byte]` if this is `.blob`, else `None`.
        """
        if case .blob(ref b) = self:
            return b.copy()
        return None

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .null():
                writer.write("NULL")
            case .integer(v):
                writer.write(v)
            case .float(v):
                writer.write(v)
            case .text(ref s):
                writer.write(s)
            case .blob(ref b):
                writer.write(t"BLOB({len(b)} bytes)")


trait ToSql:
    """Opt-in trait allowing custom Mojo types to be bound as SQLite parameters.

    Example:
    ```mojo
    struct Status(Copyable, FromSql, Movable, ToSql):
        var code: String

        def to_sql(self) raises SqliteError -> SqlValue:
            return SqlValue.text(self.code.copy())
    ```
    """

    def to_sql(self) raises SqliteError -> SqlValue:
        """Convert this value into a `SqlValue` for SQLite parameter binding."""
        ...


trait FromSql(Deinitable, Movable):
    """Opt-in trait allowing custom Mojo types to be decoded from SQLite columns.

    Works automatically in `query_*[T]`, `Row.get[T]`, struct fields, `Tuple`
    elements, and `Optional[T]` (where SQL `NULL` maps to `None` before
    `from_sql` is called).
    """

    @staticmethod
    def from_sql(val: SqlValue) raises SqliteError -> Self:
        """Decode a non-null `SqlValue` into `Self`."""
        ...
