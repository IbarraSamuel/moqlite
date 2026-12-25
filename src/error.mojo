"""Structured `SqliteError` type capturing primary and extended SQLite result codes."""

from std.collections import ImmSpan
from std.ffi import c_int

from .constants import (
    SQLITE_BUSY,
    SQLITE_CONSTRAINT,
    SQLITE_CONSTRAINT_FOREIGNKEY,
    SQLITE_CONSTRAINT_NOTNULL,
    SQLITE_CONSTRAINT_PRIMARYKEY,
    SQLITE_CONSTRAINT_UNIQUE,
    SQLITE_CORRUPT,
    SQLITE_ERROR,
    SQLITE_INTERRUPT,
    SQLITE_LOCKED,
    SQLITE_MISMATCH,
    SQLITE_MISUSE,
    SQLITE_OK,
    SQLITE_RANGE,
    SQLITE_READONLY,
)


struct SqliteError(Copyable, Equatable, Movable, Writable):
    """Structured error raised by `moqlite` operations.

    Captures SQLite's primary result code (`code`), extended result code
    (`extended_code`), failing `operation`, and error `message` at the point
    of failure—so the error details remain intact even after an RAII
    `Transaction` rolls back during stack unwinding.

    Because `SqliteError` conforms to `Writable`, it implicitly converts to
    Mojo's built-in `Error` inside functions declared with plain `raises`.
    """

    var code: Int32
    var extended_code: Int32
    var operation: StaticString
    var message: String

    def __init__(
        out self,
        code: Int32,
        extended_code: Int32,
        operation: StaticString,
        var message: String,
    ):
        self.code = code
        self.extended_code = extended_code
        self.operation = operation
        self.message = message^

    @staticmethod
    def library(
        operation: StaticString,
        var message: String,
        code: c_int = SQLITE_ERROR,
    ) -> SqliteError:
        """Create a library-level `SqliteError` (e.g., decode or lookup error).
        """
        var primary = Int32(code & c_int(0xFF))
        return SqliteError(primary, Int32(code), operation, message^)

    @staticmethod
    def from_raw(
        rc: c_int,
        extended_rc: c_int,
        operation: StaticString,
        var message: String,
    ) -> SqliteError:
        """Create a `SqliteError` from raw SQLite primary and extended codes."""
        var primary = Int32(rc & c_int(0xFF))
        var ext = Int32(extended_rc) if extended_rc != SQLITE_OK else Int32(rc)
        return SqliteError(primary, ext, operation, message^)

    # --- Classification Helpers ---

    @inline(.always)
    def is_constraint(self) -> Bool:
        """Return `True` if this error is any `SQLITE_CONSTRAINT` violation."""
        return self.code == Int32(SQLITE_CONSTRAINT)

    @inline(.always)
    def is_unique_violation(self) -> Bool:
        """Return `True` for `UNIQUE` or `PRIMARY KEY` constraint violations."""
        return self.extended_code == Int32(
            SQLITE_CONSTRAINT_UNIQUE
        ) or self.extended_code == Int32(SQLITE_CONSTRAINT_PRIMARYKEY)

    @inline(.always)
    def is_foreign_key_violation(self) -> Bool:
        """Return `True` for `FOREIGN KEY` constraint violations."""
        return self.extended_code == Int32(SQLITE_CONSTRAINT_FOREIGNKEY)

    @inline(.always)
    def is_not_null_violation(self) -> Bool:
        """Return `True` for `NOT NULL` constraint violations."""
        return self.extended_code == Int32(SQLITE_CONSTRAINT_NOTNULL)

    @inline(.always)
    def is_busy(self) -> Bool:
        """Return `True` for `SQLITE_BUSY` or `SQLITE_LOCKED` contention errors.
        """
        return self.code == Int32(SQLITE_BUSY) or self.code == Int32(
            SQLITE_LOCKED
        )

    @inline(.always)
    def is_readonly(self) -> Bool:
        """Return `True` for `SQLITE_READONLY` errors."""
        return self.code == Int32(SQLITE_READONLY)

    @inline(.always)
    def is_misuse(self) -> Bool:
        """Return `True` for `SQLITE_MISUSE` errors."""
        return self.code == Int32(SQLITE_MISUSE)

    @inline(.always)
    def is_interrupt(self) -> Bool:
        """Return `True` for `SQLITE_INTERRUPT` errors."""
        return self.code == Int32(SQLITE_INTERRUPT)

    @inline(.always)
    def is_corrupt(self) -> Bool:
        """Return `True` for `SQLITE_CORRUPT` errors."""
        return self.code == Int32(SQLITE_CORRUPT)

    @inline(.always)
    def is_mismatch(self) -> Bool:
        """Return `True` for `SQLITE_MISMATCH` errors."""
        return self.code == Int32(SQLITE_MISMATCH)

    @inline(.always)
    def is_range(self) -> Bool:
        """Return `True` for `SQLITE_RANGE` errors."""
        return self.code == Int32(SQLITE_RANGE)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            t"moqlite[{self.operation}] ({self.extended_code}): {self.message}"
        )


@inline(.always)
def _reject_interior_nul(
    bytes: ImmSpan[Byte, _],
    operation: StaticString,
    label: StaticString,
) raises SqliteError:
    """Raise `SQLITE_MISUSE` if `bytes` contains any embedded NUL byte."""
    for b in bytes:
        if b == Byte(0):
            raise SqliteError.library(
                operation,
                String(t"{label} must not contain NUL bytes."),
                code=SQLITE_MISUSE,
            )
