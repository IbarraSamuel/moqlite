"""User-defined spoofed types shadowing stdlib names (`Span`, `ImmSpan`, `StringLiteral`, `StringSpan`, `Optional`) for M1 regression tests."""

from moqlite import SqlValue, SqliteError, ToSql


struct Span(Copyable, Movable, ToSql):
    var marker: Int64

    def __init__(out self, marker: Int64):
        self.marker = marker

    def to_sql(self) raises SqliteError -> SqlValue:
        return SqlValue.integer(self.marker)


struct ImmSpan(Copyable, Movable, ToSql):
    var marker: Int64

    def __init__(out self, marker: Int64):
        self.marker = marker

    def to_sql(self) raises SqliteError -> SqlValue:
        return SqlValue.integer(self.marker)


struct StringLiteral(Copyable, Movable, ToSql, Writable):
    var marker: Int64

    def __init__(out self, marker: Int64):
        self.marker = marker

    def write_to(self, mut writer: Some[Writer]):
        writer.write("spoof-lit")

    def to_sql(self) raises SqliteError -> SqlValue:
        return SqlValue.integer(self.marker)


struct StringSpan(Copyable, Movable, ToSql, Writable):
    var marker: Int64

    def __init__(out self, marker: Int64):
        self.marker = marker

    def write_to(self, mut writer: Some[Writer]):
        writer.write("spoof-span")

    def to_sql(self) raises SqliteError -> SqlValue:
        return SqlValue.integer(self.marker)


struct Optional(Copyable, Movable, ToSql):
    var tag: Int64

    def __init__(out self, tag: Int64):
        self.tag = tag

    def to_sql(self) raises SqliteError -> SqlValue:
        return SqlValue.integer(self.tag)
