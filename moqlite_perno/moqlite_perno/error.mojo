"""Structured error type for async SQLite operations over Perno."""

from moqlite import SQLITE_MISUSE, SqliteError
from perno import IoError


struct AsyncSqliteError(Copyable, Equatable, Writable):
    """Error wrapping either a `moqlite.SqliteError` or a `perno.IoError`."""

    var _sqlite: Optional[SqliteError]
    var _io: Optional[IoError]

    def __init__(out self, var err: SqliteError):
        self._sqlite = Optional(err^)
        self._io = None

    def __init__(out self, err: IoError):
        self._sqlite = None
        self._io = Optional(err)

    def __init__(out self, *, copy: Self):
        self._sqlite = copy._sqlite.copy()
        self._io = copy._io

    @staticmethod
    def from_sqlite(var err: SqliteError) -> AsyncSqliteError:
        """Construct an `AsyncSqliteError` from a `SqliteError`."""
        return AsyncSqliteError(err^)

    @staticmethod
    def from_io(err: IoError) -> AsyncSqliteError:
        """Construct an `AsyncSqliteError` from a `perno.IoError`."""
        return AsyncSqliteError(err)

    @staticmethod
    def closed(operation: StaticString = "closed") -> AsyncSqliteError:
        """Construct a misuse error for operations on a closed handle/pool."""
        return AsyncSqliteError.from_sqlite(
            SqliteError.library(
                operation,
                String("Async SQLite connection or pool is closed."),
                code=SQLITE_MISUSE,
            )
        )

    @inline(.always)
    def is_sqlite(self) -> Bool:
        """Return `True` if this wraps a `moqlite.SqliteError`."""
        return Bool(self._sqlite)

    @inline(.always)
    def is_io(self) -> Bool:
        """Return `True` if this wraps a `perno.IoError`."""
        return Bool(self._io)

    @inline(.always)
    def is_stopped(self) -> Bool:
        """Return `True` if cancelled before entering SQLite (`IoError.STOPPED`).
        """
        if self._io:
            return self._io.value() == IoError.STOPPED
        return False

    @inline(.always)
    def is_interrupted(self) -> Bool:
        """Return `True` if interrupted inside SQLite (`SQLITE_INTERRUPT`)."""
        if self._sqlite:
            return self._sqlite.value().is_interrupt()
        return False

    @inline(.always)
    def is_cancelled(self) -> Bool:
        """Return `True` for either `IoError.STOPPED` or `SQLITE_INTERRUPT`."""
        return self.is_stopped() or self.is_interrupted()

    def sqlite_error(self) -> Optional[SqliteError]:
        """Return a copy of the underlying `SqliteError`, if present."""
        return self._sqlite.copy()

    def io_error(self) -> Optional[IoError]:
        """Return the underlying `perno.IoError`, if present."""
        return self._io

    def __eq__(self, other: Self) -> Bool:
        return self._sqlite == other._sqlite and self._io == other._io

    def write_to(self, mut writer: Some[Writer]):
        if self._sqlite:
            self._sqlite.value().write_to(writer)
        elif self._io:
            writer.write("moqlite_perno[io]: ")
            self._io.value().write_to(writer)
        else:
            writer.write("moqlite_perno[unknown error]")
