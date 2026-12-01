"""Zero-cost `@__annotation(sql_attr....)` schema annotations for `moqlite` struct mapping."""

from std.builtin.rebind import downcast
from std.memory import MutPointer


@fieldwise_init
struct _SqlColumn(Deinitable, ImplicitlyCopyable):
    var name: StaticString


@fieldwise_init
struct _SqlSkip(Deinitable, ImplicitlyCopyable):
    pass


struct sql_attr:
    """Compile-time annotations for SQLite row-to-struct reflection.

    Example:
    ```mojo
    from moqlite import sql_attr

    @fieldwise_init
    struct Brand(Copyable, Movable):
        var id: Int64
        @__annotation(sql_attr.column("brand_name"))
        var name: String
        @__annotation(sql_attr.skip)
        var cached_slug: String
    ```
    """

    comptime skip = _SqlSkip()

    @staticmethod
    def column(name: StaticString) -> _SqlColumn:
        """Map this struct field to SQL column `name` during by-name decoding.
        """
        return _SqlColumn(name)


def _field_is_skipped[T: AnyType, idx: Int]() -> Bool:
    comptime FT = type_of(reflect[T].field_annotations[idx]()).Ts
    var found = False
    comptime for i in range(FT.length):
        comptime if FT[i] == _SqlSkip:
            found = True
    return found


def _field_column_name[T: AnyType, idx: Int]() -> StaticString:
    comptime FT = type_of(reflect[T].field_annotations[idx]()).Ts
    comptime if FT.length > 0:
        var attrs = reflect[T].field_annotations[idx]()
        var renamed = Optional[StaticString](None)
        comptime for i in range(FT.length):
            comptime if FT[i] == _SqlColumn:
                renamed = rebind[_SqlColumn](attrs[i]).name
        if case .Some(col) = renamed:
            return col
    return reflect[T].field_names()[idx]


def _write_skipped_default[
    FieldT: Movable & Deinitable
](dst: MutPointer[FieldT, _]):
    comptime assert conforms_to(FieldT, Defaultable), String(
        t"Skipped SQL field of type '{reflect[FieldT].name()}' must be"
        t" Defaultable."
    )
    comptime DefT = downcast[FieldT, Defaultable & Movable]
    dst.unsafe_write(rebind_var[FieldT](DefT()))
