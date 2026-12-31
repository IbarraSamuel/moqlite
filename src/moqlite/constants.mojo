"""SQLite3 constants, typed configuration enums, `OpenOptions`, and `Null` marker."""

from std.ffi import c_int

# --- Result Codes ---

comptime SQLITE_OK: c_int = 0
comptime SQLITE_ERROR: c_int = 1
comptime SQLITE_PERM: c_int = 3
comptime SQLITE_ABORT: c_int = 4
comptime SQLITE_BUSY: c_int = 5
comptime SQLITE_LOCKED: c_int = 6
comptime SQLITE_NOMEM: c_int = 7
comptime SQLITE_READONLY: c_int = 8
comptime SQLITE_INTERRUPT: c_int = 9
comptime SQLITE_IOERR: c_int = 10
comptime SQLITE_CORRUPT: c_int = 11
comptime SQLITE_FULL: c_int = 13
comptime SQLITE_CANTOPEN: c_int = 14
comptime SQLITE_SCHEMA: c_int = 17
comptime SQLITE_TOOBIG: c_int = 18
comptime SQLITE_CONSTRAINT: c_int = 19
comptime SQLITE_MISMATCH: c_int = 20
comptime SQLITE_MISUSE: c_int = 21
comptime SQLITE_AUTH: c_int = 23
comptime SQLITE_FORMAT: c_int = 24
comptime SQLITE_RANGE: c_int = 25
comptime SQLITE_NOTADB: c_int = 26
comptime SQLITE_ROW: c_int = 100
comptime SQLITE_DONE: c_int = 101

# --- Extended Result Codes ---

comptime SQLITE_BUSY_RECOVERY: c_int = SQLITE_BUSY | (1 << 8)
comptime SQLITE_BUSY_SNAPSHOT: c_int = SQLITE_BUSY | (2 << 8)
comptime SQLITE_READONLY_RECOVERY: c_int = SQLITE_READONLY | (1 << 8)
comptime SQLITE_READONLY_CANTLOCK: c_int = SQLITE_READONLY | (2 << 8)
comptime SQLITE_READONLY_DBMOVED: c_int = SQLITE_READONLY | (4 << 8)
comptime SQLITE_CONSTRAINT_CHECK: c_int = SQLITE_CONSTRAINT | (1 << 8)
comptime SQLITE_CONSTRAINT_FOREIGNKEY: c_int = SQLITE_CONSTRAINT | (3 << 8)
comptime SQLITE_CONSTRAINT_NOTNULL: c_int = SQLITE_CONSTRAINT | (5 << 8)
comptime SQLITE_CONSTRAINT_PRIMARYKEY: c_int = SQLITE_CONSTRAINT | (6 << 8)
comptime SQLITE_CONSTRAINT_TRIGGER: c_int = SQLITE_CONSTRAINT | (7 << 8)
comptime SQLITE_CONSTRAINT_UNIQUE: c_int = SQLITE_CONSTRAINT | (8 << 8)
comptime SQLITE_CONSTRAINT_ROWID: c_int = SQLITE_CONSTRAINT | (10 << 8)

# --- Fundamental Column Datatypes ---

comptime SQLITE_INTEGER: c_int = 1
comptime SQLITE_FLOAT: c_int = 2
comptime SQLITE_TEXT: c_int = 3
comptime SQLITE_BLOB: c_int = 4
comptime SQLITE_NULL: c_int = 5

# --- Open Flags ---

comptime SQLITE_OPEN_READONLY: c_int = 0x00000001
comptime SQLITE_OPEN_READWRITE: c_int = 0x00000002
comptime SQLITE_OPEN_CREATE: c_int = 0x00000004
comptime SQLITE_OPEN_URI: c_int = 0x00000040
comptime SQLITE_OPEN_MEMORY: c_int = 0x00000080
comptime SQLITE_OPEN_NOMUTEX: c_int = 0x00008000
comptime SQLITE_OPEN_FULLMUTEX: c_int = 0x00010000

# --- Destructor Sentinels for bind_text / bind_blob ---

comptime SQLITE_STATIC: Int = 0
comptime SQLITE_TRANSIENT: Int = -1

# --- WAL Checkpoint Modes ---

comptime SQLITE_CHECKPOINT_PASSIVE: c_int = 0
comptime SQLITE_CHECKPOINT_FULL: c_int = 1
comptime SQLITE_CHECKPOINT_RESTART: c_int = 2
comptime SQLITE_CHECKPOINT_TRUNCATE: c_int = 3


@fieldwise_init
struct Null(Equatable, TrivialRegisterPassable, Writable):
    """Sentinel value for binding SQL `NULL` in variadic `bind_all` / `execute` calls.
    """

    def write_to(self, mut w: Some[Writer]):
        w.write("NULL")


enum ColumnType(Equatable, ImplicitlyCopyable, Writable):
    """Fundamental SQLite column storage class."""

    case integer
    case float
    case text
    case blob
    case null

    @staticmethod
    @inline(.always)
    def from_raw(code: c_int) -> ColumnType:
        match code:
            case == SQLITE_INTEGER:
                return .integer
            case == SQLITE_FLOAT:
                return .float
            case == SQLITE_TEXT:
                return .text
            case == SQLITE_BLOB:
                return .blob
            case _:
                return .null

    def write_to(self, mut w: Some[Writer]):
        match self:
            case .integer:
                w.write("INTEGER")
            case .float:
                w.write("REAL")
            case .text:
                w.write("TEXT")
            case .blob:
                w.write("BLOB")
            case .null:
                w.write("NULL")


enum JournalMode(Equatable, ImplicitlyCopyable, Writable):
    """SQLite `PRAGMA journal_mode` setting."""

    case delete
    case truncate
    case persist
    case memory
    case wal
    case off

    def pragma_sql(self) -> StaticString:
        match self:
            case .delete:
                return "PRAGMA journal_mode = DELETE;"
            case .truncate:
                return "PRAGMA journal_mode = TRUNCATE;"
            case .persist:
                return "PRAGMA journal_mode = PERSIST;"
            case .memory:
                return "PRAGMA journal_mode = MEMORY;"
            case .wal:
                return "PRAGMA journal_mode = WAL;"
            case .off:
                return "PRAGMA journal_mode = OFF;"

    def write_to(self, mut w: Some[Writer]):
        match self:
            case .delete:
                w.write("DELETE")
            case .truncate:
                w.write("TRUNCATE")
            case .persist:
                w.write("PERSIST")
            case .memory:
                w.write("MEMORY")
            case .wal:
                w.write("WAL")
            case .off:
                w.write("OFF")


enum Synchronous(Equatable, ImplicitlyCopyable, Writable):
    """SQLite `PRAGMA synchronous` setting."""

    case off
    case normal
    case full
    case extra

    def pragma_sql(self) -> StaticString:
        match self:
            case .off:
                return "PRAGMA synchronous = OFF;"
            case .normal:
                return "PRAGMA synchronous = NORMAL;"
            case .full:
                return "PRAGMA synchronous = FULL;"
            case .extra:
                return "PRAGMA synchronous = EXTRA;"

    def write_to(self, mut w: Some[Writer]):
        match self:
            case .off:
                w.write("OFF")
            case .normal:
                w.write("NORMAL")
            case .full:
                w.write("FULL")
            case .extra:
                w.write("EXTRA")


enum TransactionMode(Equatable, ImplicitlyCopyable, Writable):
    """SQLite transaction locking mode."""

    case deferred
    case immediate
    case exclusive

    def begin_sql(self) -> StaticString:
        match self:
            case .deferred:
                return "BEGIN DEFERRED;"
            case .immediate:
                return "BEGIN IMMEDIATE;"
            case .exclusive:
                return "BEGIN EXCLUSIVE;"

    def _begin_cstr(self) -> StaticString:
        match self:
            case .deferred:
                return "BEGIN DEFERRED;\0"
            case .immediate:
                return "BEGIN IMMEDIATE;\0"
            case .exclusive:
                return "BEGIN EXCLUSIVE;\0"

    def write_to(self, mut w: Some[Writer]):
        match self:
            case .deferred:
                w.write("DEFERRED")
            case .immediate:
                w.write("IMMEDIATE")
            case .exclusive:
                w.write("EXCLUSIVE")


enum ThreadMode(Equatable, ImplicitlyCopyable, Writable):
    """SQLite connection threading/mutex open flag."""

    case default
    case no_mutex
    case full_mutex

    def write_to(self, mut w: Some[Writer]):
        match self:
            case .default:
                w.write("DEFAULT")
            case .no_mutex:
                w.write("NOMUTEX")
            case .full_mutex:
                w.write("FULLMUTEX")


enum CheckpointMode(Equatable, ImplicitlyCopyable, Writable):
    """SQLite WAL checkpoint mode for `Database.wal_checkpoint()`."""

    case passive
    case full
    case restart
    case truncate

    @inline(.always)
    def raw_code(self) -> c_int:
        match self:
            case .passive:
                return SQLITE_CHECKPOINT_PASSIVE
            case .full:
                return SQLITE_CHECKPOINT_FULL
            case .restart:
                return SQLITE_CHECKPOINT_RESTART
            case .truncate:
                return SQLITE_CHECKPOINT_TRUNCATE

    def write_to(self, mut w: Some[Writer]):
        match self:
            case .passive:
                w.write("PASSIVE")
            case .full:
                w.write("FULL")
            case .restart:
                w.write("RESTART")
            case .truncate:
                w.write("TRUNCATE")


@fieldwise_init
struct CheckpointResult(Equatable, TrivialRegisterPassable, Writable):
    """Frame counts returned by `Database.wal_checkpoint()`."""

    var log_frames: Int32
    var checkpointed_frames: Int32

    def write_to(self, mut w: Some[Writer]):
        w.write(
            t"CheckpointResult(log_frames={self.log_frames},"
            t" checkpointed_frames={self.checkpointed_frames})"
        )


struct OpenOptions(Copyable, Movable):
    """Configuration for opening a SQLite `Database` connection."""

    var read_only: Bool
    var create: Bool
    var uri: Bool
    var thread_mode: ThreadMode
    var foreign_keys: Bool
    var busy_timeout_ms: Int
    var journal_mode: Optional[JournalMode]
    var synchronous: Optional[Synchronous]
    var library_path: Optional[String]

    def __init__(
        out self,
        *,
        read_only: Bool = False,
        create: Bool = True,
        uri: Bool = False,
        thread_mode: ThreadMode = .default,
        foreign_keys: Bool = True,
        busy_timeout_ms: Int = 5000,
        journal_mode: Optional[JournalMode] = JournalMode.wal,
        synchronous: Optional[Synchronous] = Synchronous.normal,
        library_path: Optional[String] = None,
    ):
        self.read_only = read_only
        self.create = create
        self.uri = uri
        self.thread_mode = thread_mode
        self.foreign_keys = foreign_keys
        self.busy_timeout_ms = busy_timeout_ms
        self.journal_mode = journal_mode
        self.synchronous = synchronous
        self.library_path = library_path.copy()

    @staticmethod
    def read_only_defaults() -> OpenOptions:
        """Preset for read-only connections (no WAL pragma writes)."""
        return OpenOptions(
            read_only=True,
            create=False,
            foreign_keys=True,
            busy_timeout_ms=5000,
            journal_mode=None,
            synchronous=None,
        )

    @staticmethod
    def in_memory_defaults() -> OpenOptions:
        """Preset for `:memory:` connections (skips file-only WAL pragma)."""
        return OpenOptions(
            read_only=False,
            create=True,
            foreign_keys=True,
            busy_timeout_ms=5000,
            journal_mode=None,
            synchronous=None,
        )

    def flags(self, *, force_uri: Bool = False) -> c_int:
        var f: c_int
        if self.read_only:
            f = SQLITE_OPEN_READONLY
        else:
            f = SQLITE_OPEN_READWRITE
            if self.create:
                f |= SQLITE_OPEN_CREATE
        if self.uri or force_uri:
            f |= SQLITE_OPEN_URI
        match self.thread_mode:
            case .no_mutex:
                f |= SQLITE_OPEN_NOMUTEX
            case .full_mutex:
                f |= SQLITE_OPEN_FULLMUTEX
            case .default:
                pass
        return f
