"""WAL-optimized async SQLite3 connection pool (`AsyncPool`)."""

from std.atomic import Atomic, Ordering
from std.memory import (
    Allocation,
    ImmPointer,
    Layout,
    MutOpaquePointer,
    MutPointer,
    Pointer,
    alloc,
    dealloc,
)

from moqlite import (
    CheckpointMode,
    CheckpointResult,
    Database,
    JournalMode,
    OpenOptions,
    SQLITE_MISUSE,
    SqliteError,
    Synchronous,
    ThreadMode,
    TransactionMode,
)
from perno import AsyncMutex, AsyncSemaphore, IoError, StopToken
from perno.core.markers import Send, Sync
from perno.spi import Io
from perno.sync import SemaphorePermit

from .cancel import (
    SendInterruptHandle,
    _acquire_mutex,
    _acquire_permit,
    _is_stop_flagged,
    _make_untracked_str,
    _run_blocking_cancellable,
    _run_blocking_uninterruptible,
)
from .database import (
    _slot_exec,
    _slot_execute,
    _slot_execute_many_structs,
    _slot_execute_struct,
    _slot_query_all,
    _slot_query_one,
    _slot_query_opt,
    _slot_transaction,
    _slot_wal_checkpoint,
    _slot_with_connection,
)
from .error import AsyncSqliteError


# --- URL normalization & SQLite URI percent-decoding (public-only copy) ---


def _normalize_pool_url(database_url: StringSpan) -> Tuple[String, Bool]:
    var s = database_url.strip()
    if s == "sqlite::memory:" or s == ":memory:":
        return (String(":memory:"), False)
    if s.startswith("file:"):
        return (String(s), True)
    if s.startswith("sqlite://"):
        var stripped = s.removeprefix("sqlite://")
        if "?" in stripped:
            return (String(t"file:{stripped}"), True)
        return (String(stripped), False)
    if s.startswith("sqlite:"):
        var stripped = s.removeprefix("sqlite:")
        if "?" in stripped:
            return (String(t"file:{stripped}"), True)
        return (String(stripped), False)
    return (String(s), False)


def _hex_digit(b: Byte) -> Int:
    if b >= Byte(0x30) and b <= Byte(0x39):  # '0'..'9'
        return Int(b - Byte(0x30))
    if b >= Byte(0x41) and b <= Byte(0x46):  # 'A'..'F'
        return Int(b - Byte(0x41)) + 10
    if b >= Byte(0x61) and b <= Byte(0x66):  # 'a'..'f'
        return Int(b - Byte(0x61)) + 10
    return -1


def _decoded_bytes_eq(
    bytes: ImmSpan[Byte, _], start: Int, length: Int, target: StaticString
) -> Bool:
    """Compare a single-pass SQLite `%XX`-decoded byte slice against `target`.

    Stops at `%00` (`0x00`) to match SQLite's NUL-terminated C-string URI
    parsing.
    """
    var tb = target.as_bytes()
    var tlen = len(tb)
    var i = start
    var stop = start + length
    var j = 0
    while i < stop:
        var out_b = bytes[i]
        if out_b == Byte(0x25) and i + 2 < stop:  # '%'
            var hi = _hex_digit(bytes[i + 1])
            var lo = _hex_digit(bytes[i + 2])
            if hi >= 0 and lo >= 0:
                out_b = Byte((hi << 4) | lo)
                i += 3
            else:
                i += 1
        else:
            i += 1
        if out_b == Byte(0):
            break
        if j >= tlen or out_b != tb[j]:
            return False
        j += 1
    return j == tlen


def _is_memory_url(database_url: StringSpan, uri_opt: Bool) -> Bool:
    var norm = _normalize_pool_url(database_url)
    var path = StringSpan(norm[0])
    var is_uri = uri_opt or norm[1]
    if path == "" or path == ":memory:":
        return True
    if not is_uri or not path.startswith("file:"):
        return False
    # SQLite URI grammar: file:[//authority]<path>?<query>#<fragment>
    var body = path.removeprefix("file:")
    var bytes = body.as_bytes()
    var end = len(bytes)
    for i in range(end):
        if bytes[i] == Byte(0x23):  # '#'
            end = i
            break
    var q_idx = -1
    for i in range(end):
        if bytes[i] == Byte(0x3F):  # '?'
            q_idx = i
            break
    var path_end = end if q_idx < 0 else q_idx
    var path_start = 0
    var path_len = path_end
    if (
        path_end >= 2
        and bytes[0] == Byte(0x2F)  # '/'
        and bytes[1] == Byte(0x2F)  # '/'
    ):
        var slash_idx = -1
        for i in range(2, path_end):
            if bytes[i] == Byte(0x2F):  # '/'
                slash_idx = i
                break
        if slash_idx >= 0:
            path_start = slash_idx
            path_len = path_end - slash_idx
        else:
            path_start = path_end
            path_len = 0
    if _decoded_bytes_eq(bytes, path_start, path_len, "") or _decoded_bytes_eq(
        bytes, path_start, path_len, ":memory:"
    ):
        return True
    var last_mode_memory = False
    if q_idx >= 0:
        var seg_start = q_idx + 1
        var i = seg_start
        while i <= end:
            if i == end or bytes[i] == Byte(0x26):  # '&'
                var eq_idx = -1
                for k in range(seg_start, i):
                    if bytes[k] == Byte(0x3D):  # '='
                        eq_idx = k
                        break
                if eq_idx >= 0 and _decoded_bytes_eq(
                    bytes, seg_start, eq_idx - seg_start, "mode"
                ):
                    last_mode_memory = _decoded_bytes_eq(
                        bytes, eq_idx + 1, i - eq_idx - 1, "memory"
                    )
                seg_start = i + 1
            i += 1
    return last_mode_memory


# --- Pool configuration ---


struct AsyncPoolConfig(Copyable, Movable):
    """Configuration for `AsyncPool.open`."""

    var reader_count: Int
    var create: Bool
    var uri: Bool
    var foreign_keys: Bool
    var busy_timeout_ms: Int
    var journal_mode: Optional[JournalMode]
    var synchronous: Optional[Synchronous]
    var library_path: Optional[String]

    def __init__(
        out self,
        *,
        reader_count: Int = 4,
        create: Bool = True,
        uri: Bool = False,
        foreign_keys: Bool = True,
        busy_timeout_ms: Int = 5000,
        journal_mode: Optional[JournalMode] = JournalMode.wal,
        synchronous: Optional[Synchronous] = Synchronous.normal,
        library_path: Optional[String] = None,
    ):
        self.reader_count = reader_count
        self.create = create
        self.uri = uri
        self.foreign_keys = foreign_keys
        self.busy_timeout_ms = busy_timeout_ms
        self.journal_mode = journal_mode
        self.synchronous = synchronous
        self.library_path = library_path.copy()

    def __init__(out self, *, copy: Self):
        self.reader_count = copy.reader_count
        self.create = copy.create
        self.uri = copy.uri
        self.foreign_keys = copy.foreign_keys
        self.busy_timeout_ms = copy.busy_timeout_ms
        self.journal_mode = copy.journal_mode
        self.synchronous = copy.synchronous
        self.library_path = copy.library_path.copy()


# --- Off-thread open & close requests ---


struct _PoolOpenReq(Movable):
    var url: StringSpan[ImmUnsafeUntrackedOrigin]
    var cfg_ptr: ImmPointer[AsyncPoolConfig, ImmUnsafeUntrackedOrigin]
    var is_memory: Bool
    var stop_flag: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin]
    var writer: Optional[Database]
    var readers_ptr: MutPointer[
        List[Optional[Database]], MutUnsafeUntrackedOrigin
    ]
    var err: Optional[SqliteError]
    var stopped: Bool

    def __init__(
        out self,
        url: StringSpan[ImmUnsafeUntrackedOrigin],
        cfg_ptr: ImmPointer[AsyncPoolConfig, ImmUnsafeUntrackedOrigin],
        is_memory: Bool,
        stop_flag: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin],
        readers_ptr: MutPointer[
            List[Optional[Database]], MutUnsafeUntrackedOrigin
        ],
    ):
        self.url = url
        self.cfg_ptr = cfg_ptr
        self.is_memory = is_memory
        self.stop_flag = stop_flag
        self.writer = None
        self.readers_ptr = readers_ptr
        self.err = None
        self.stopped = False


def _pool_open_work(raw: MutOpaquePointer[MutUnsafeUntrackedOrigin]) -> Int32:
    var r = raw.unsafe_bitcast[_PoolOpenReq]()
    if _is_stop_flagged(r[].stop_flag):
        r[].stopped = True
        return Int32(0)
    try:
        var cfg = r[].cfg_ptr
        var writer_opts = OpenOptions(
            read_only=False,
            create=cfg[].create,
            uri=cfg[].uri,
            thread_mode=ThreadMode.no_mutex,
            foreign_keys=cfg[].foreign_keys,
            busy_timeout_ms=cfg[].busy_timeout_ms,
            journal_mode=cfg[].journal_mode,
            synchronous=cfg[].synchronous,
            library_path=cfg[].library_path.copy(),
        )
        # Open writer first so file creation and WAL/synchronous pragmas run
        # before any read-only reader opens the database.
        r[].writer = Optional(Database.open(r[].url, writer_opts))
        if not r[].is_memory:
            var reader_opts = OpenOptions.read_only_defaults()
            reader_opts.uri = cfg[].uri
            reader_opts.thread_mode = ThreadMode.no_mutex
            reader_opts.foreign_keys = cfg[].foreign_keys
            reader_opts.busy_timeout_ms = cfg[].busy_timeout_ms
            reader_opts.library_path = cfg[].library_path.copy()
            for _ in range(cfg[].reader_count):
                if _is_stop_flagged(r[].stop_flag):
                    r[].readers_ptr[].clear()
                    if r[].writer:
                        _ = r[].writer.take()
                    r[].stopped = True
                    return Int32(0)
                var reader = Database.open(r[].url, reader_opts)
                reader.exec("PRAGMA query_only = ON;")
                r[].readers_ptr[].append(Optional(reader^))
        if _is_stop_flagged(r[].stop_flag):
            r[].readers_ptr[].clear()
            if r[].writer:
                _ = r[].writer.take()
            r[].stopped = True
    except e:
        r[].readers_ptr[].clear()
        if r[].writer:
            _ = r[].writer.take()
        r[].err = Optional(e^)
    return Int32(0)


struct _CloseManyReq(Movable):
    var dbs_ptr: MutPointer[List[Database], MutUnsafeUntrackedOrigin]
    var first_err: Optional[SqliteError]

    def __init__(
        out self,
        dbs_ptr: MutPointer[List[Database], MutUnsafeUntrackedOrigin],
    ):
        self.dbs_ptr = dbs_ptr
        self.first_err = None


def _close_many_work(raw: MutOpaquePointer[MutUnsafeUntrackedOrigin]) -> Int32:
    var r = raw.unsafe_bitcast[_CloseManyReq]()
    while len(r[].dbs_ptr[]) > 0:
        var db = r[].dbs_ptr[].pop()
        try:
            db^.close()
        except e:
            if not r[].first_err:
                r[].first_err = Optional(e^)
    return Int32(0)


# --- Pinned refcounted pool state & lock-free reader lease ---


struct _AsyncPoolState(Deinitable, not Movable, Sync):
    var refcount: Atomic[Int]
    var closed: Atomic[UInt8]
    var is_memory: Bool
    var writer_mtx: AsyncMutex
    var writer: Optional[Database]
    var reader_sem: AsyncSemaphore
    var reader_count: Int
    var reader_hint: Atomic[Int]
    var reader_busy: Optional[
        MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin]
    ]
    var readers: List[Optional[Database]]

    def __init__(
        out self,
        is_memory: Bool,
        reader_count: Int,
        reader_busy: Optional[
            MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin]
        ],
    ):
        self.refcount = Atomic[Int](1)
        self.closed = Atomic[UInt8](0)
        self.is_memory = is_memory
        self.writer_mtx = AsyncMutex()
        self.writer = None
        self.reader_sem = AsyncSemaphore(reader_count)
        self.reader_count = reader_count
        self.reader_hint = Atomic[Int](0)
        self.reader_busy = reader_busy
        self.readers = List[Optional[Database]]()

    def __deinit__(deinit self):
        self.readers.clear()
        if self.writer:
            _ = self.writer.take()
        if self.reader_count > 0 and self.reader_busy:
            var bp = self.reader_busy.value()
            for i in range(self.reader_count):
                bp.unsafe_offset(i).unsafe_deinit_pointee()
            dealloc(
                Allocation[Atomic[UInt8]](
                    unsafe_owned_ptr=bp.unsafe_origin_cast[
                        MutUntrackedOrigin
                    ](),
                    layout=Layout[Atomic[UInt8]](length=self.reader_count),
                )
            )


def _alloc_pool_state(
    is_memory: Bool,
    var writer: Database,
    var readers: List[Optional[Database]],
) -> MutPointer[_AsyncPoolState, MutUnsafeUntrackedOrigin]:
    var rc = 0 if is_memory else len(readers)
    var busy_ptr: Optional[
        MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin]
    ] = None
    if rc > 0:
        var ba = alloc[Atomic[UInt8]](Layout[Atomic[UInt8]](length=rc))
        var braw = ba^.unsafe_leak()
        for i in range(rc):
            braw.unsafe_offset(i).unsafe_write(Atomic[UInt8](0))
        busy_ptr = Optional(braw.unsafe_origin_cast[MutUnsafeUntrackedOrigin]())
    var a = alloc[_AsyncPoolState](Layout[_AsyncPoolState](length=1))
    var ptr = a^.unsafe_leak()

    def _init_state() {is_memory, rc, busy_ptr} -> _AsyncPoolState:
        return _AsyncPoolState(is_memory, rc, busy_ptr)

    ptr.unsafe_write(init_with=_init_state)
    ptr[].writer = Optional(writer^)
    ptr[].readers = readers^
    return ptr.unsafe_origin_cast[MutUnsafeUntrackedOrigin]()


def _retain_pool_state(
    ptr: MutPointer[_AsyncPoolState, MutUnsafeUntrackedOrigin]
):
    _ = ptr[].refcount.fetch_add[ordering=Ordering.relaxed](1)


def _release_pool_state(
    ptr: MutPointer[_AsyncPoolState, MutUnsafeUntrackedOrigin]
):
    if ptr[].refcount.fetch_sub[ordering=Ordering.acquire_release](1) == 1:
        var mp = ptr.unsafe_origin_cast[MutUntrackedOrigin]()
        mp.unsafe_deinit_pointee()
        dealloc(
            Allocation[_AsyncPoolState](
                unsafe_owned_ptr=mp,
                layout=Layout[_AsyncPoolState](length=1),
            )
        )


struct _ReaderLease(Deinitable, Movable):
    var state: MutPointer[_AsyncPoolState, MutUnsafeUntrackedOrigin]
    var slot: Int
    var permit: Optional[SemaphorePermit]

    def __init__(
        out self,
        state: MutPointer[_AsyncPoolState, MutUnsafeUntrackedOrigin],
        slot: Int,
        var permit: SemaphorePermit,
    ):
        self.state = state
        self.slot = slot
        self.permit = Optional(permit^)

    def __deinit__(deinit self):
        if self.slot >= 0 and self.state[].reader_busy:
            self.state[].reader_busy.value().unsafe_offset(self.slot)[].store[
                ordering=Ordering.release
            ](0)
        if self.permit:
            _ = self.permit.take()


struct AsyncPool(Copyable, Deinitable, Send, Sync):
    """WAL-optimized async SQLite3 pool (1 writer + N read-only readers).

    For `:memory:` databases (including `sqlite::memory:`, `file::memory:`,
    `mode=memory` URIs, percent-encoded equivalents, and empty-path private
    temporary databases like `""` or `file:`), the pool gracefully collapses to
    a single shared connection (`is_memory() == True`, `reader_count() == 0`)
    so readers and writers share the same schema.

    Note: on file databases each reader is opened with `SQLITE_OPEN_READONLY` and
    `PRAGMA query_only = ON;`. `PRAGMA query_only = ON` rejects SQL writes, though
    SQLite's `sqlite3_backup_step` API is not blocked by `query_only`.
    """

    var _state: MutPointer[_AsyncPoolState, MutUnsafeUntrackedOrigin]

    def __init__(
        out self,
        state: MutPointer[_AsyncPoolState, MutUnsafeUntrackedOrigin],
    ):
        self._state = state

    def __init__(out self, *, copy: Self):
        _retain_pool_state(copy._state)
        self._state = copy._state

    def __deinit__(deinit self):
        _release_pool_state(self._state)

    @inline(.always)
    def _writer_slot_ptr(
        self,
    ) -> MutPointer[Optional[Database], MutUnsafeUntrackedOrigin]:
        return Pointer(to=self._state[].writer).unsafe_origin_cast[
            MutUnsafeUntrackedOrigin
        ]()

    @inline(.always)
    def _reader_slot_ptr(
        self, slot: Int
    ) -> MutPointer[Optional[Database], MutUnsafeUntrackedOrigin]:
        return Pointer(to=self._state[].readers[slot]).unsafe_origin_cast[
            MutUnsafeUntrackedOrigin
        ]()

    def _acquire_reader_lease[
        I: Io
    ](
        self, mut io: I, stop_token: StopToken, closed_op: StaticString
    ) raises AsyncSqliteError -> _ReaderLease:
        if self._state[].closed.load[ordering=Ordering.acquire]() != 0:
            raise AsyncSqliteError.closed(closed_op)
        var permit: SemaphorePermit
        try:
            permit = _acquire_permit(
                io, self._state[].reader_sem, 1, stop_token
            )
        except e:
            if (
                e.io_error() == Optional(IoError.CANCELED)
                and self._state[].closed.load[ordering=Ordering.acquire]() != 0
            ):
                raise AsyncSqliteError.closed(closed_op)
            raise e^
        if self._state[].closed.load[ordering=Ordering.acquire]() != 0:
            raise AsyncSqliteError.closed(closed_op)
        var n = self._state[].reader_count
        var raw_start = self._state[].reader_hint.fetch_add[
            ordering=Ordering.relaxed
        ](1)
        var base = raw_start % n
        if base < 0:
            base += n
        var slot = -1
        var bp = self._state[].reader_busy.value()
        # Holding 1 SemaphorePermit guarantees at least one free reader slot exists.
        while slot < 0:
            for offset in range(n):
                var idx = (base + offset) % n
                var expected = UInt8(0)
                if bp.unsafe_offset(idx)[].compare_exchange[
                    success_ordering=Ordering.acquire_release,
                    failure_ordering=Ordering.acquire,
                ](expected, 1):
                    slot = idx
                    break
        return _ReaderLease(self._state, slot, permit^)

    @staticmethod
    def open[
        I: Io
    ](
        mut io: I,
        database_url: StringSpan,
        config: AsyncPoolConfig = AsyncPoolConfig(),
        *,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> AsyncPool:
        """Open a WAL-optimized async SQLite pool off-thread."""
        if config.reader_count < 1:
            raise AsyncSqliteError.from_sqlite(
                SqliteError.library(
                    "pool.open",
                    String("reader_count must be >= 1."),
                    code=SQLITE_MISUSE,
                )
            )
        if stop_token.stop_requested():
            raise AsyncSqliteError.from_io(IoError.STOPPED)
        var is_mem = _is_memory_url(database_url, config.uri)
        var cfg = config.copy()
        var stop_flag = Atomic[UInt8](0)
        var stop_flag_ptr = Pointer(to=stop_flag).unsafe_origin_cast[
            MutUnsafeUntrackedOrigin
        ]()
        var cfg_ptr = (
            Pointer(to=cfg)
            .unsafe_mut_cast[False]()
            .unsafe_origin_cast[ImmUnsafeUntrackedOrigin]()
        )
        var readers = List[Optional[Database]]()
        var readers_ptr = Pointer(to=readers).unsafe_origin_cast[
            MutUnsafeUntrackedOrigin
        ]()
        var req = _PoolOpenReq(
            _make_untracked_str(database_url),
            cfg_ptr,
            is_mem,
            stop_flag_ptr,
            readers_ptr,
        )
        var ctx = (
            Pointer(to=req)
            .unsafe_bitcast[NoneType]()
            .unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
        )
        _run_blocking_cancellable(
            io,
            _pool_open_work,
            ctx,
            SendInterruptHandle(),
            stop_token,
            stop_flag_ptr,
        )
        var stopped = req.stopped
        var err_opt: Optional[SqliteError] = None
        if req.err:
            err_opt = Optional(req.err.take())
        var writer_opt: Optional[Database] = None
        if req.writer:
            writer_opt = Optional(req.writer.take())
        _ = req
        _ = cfg
        _ = stop_flag
        if stopped:
            raise AsyncSqliteError.from_io(IoError.STOPPED)
        if err_opt:
            raise AsyncSqliteError.from_sqlite(err_opt.take())
        return AsyncPool(_alloc_pool_state(is_mem, writer_opt.take(), readers^))

    @inline(.always)
    def is_memory(self) -> Bool:
        """Return `True` when collapsed to 1 shared connection (`:memory:`, `mode=memory`, or empty-path private temp DB).
        """
        return self._state[].is_memory

    @inline(.always)
    def reader_count(self) -> Int:
        """Number of dedicated read-only connections (`0` when collapsed to 1 shared connection).
        """
        return self._state[].reader_count

    @inline(.always)
    def is_closed(self) -> Bool:
        """Return `True` if `close(io)` has been called on this pool."""
        return self._state[].closed.load[ordering=Ordering.acquire]() != 0

    # --- Reader-routed queries (collapse to writer under writer_mtx on :memory:) ---

    def query_all[
        T: Movable & Deinitable, I: Io, *Ts: AnyType
    ](
        self,
        mut io: I,
        sql: StringSpan,
        *args: *Ts,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> List[T]:
        if self._state[].is_memory:
            var mtx_guard = _acquire_mutex(
                io, self._state[].writer_mtx, stop_token
            )
            var rows = _slot_query_all[T, False, I](
                io,
                self._writer_slot_ptr(),
                sql,
                args,
                stop_token,
                "pool.query_all",
            )
            _ = mtx_guard^
            return rows^
        var lease = self._acquire_reader_lease(io, stop_token, "pool.query_all")
        var rows = _slot_query_all[T, False, I](
            io,
            self._reader_slot_ptr(lease.slot),
            sql,
            args,
            stop_token,
            "pool.query_all",
        )
        _ = lease^
        return rows^

    def query_all_by_name[
        T: Movable & Deinitable, I: Io, *Ts: AnyType
    ](
        self,
        mut io: I,
        sql: StringSpan,
        *args: *Ts,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> List[T]:
        if self._state[].is_memory:
            var mtx_guard = _acquire_mutex(
                io, self._state[].writer_mtx, stop_token
            )
            var rows = _slot_query_all[T, True, I](
                io,
                self._writer_slot_ptr(),
                sql,
                args,
                stop_token,
                "pool.query_all_by_name",
            )
            _ = mtx_guard^
            return rows^
        var lease = self._acquire_reader_lease(
            io, stop_token, "pool.query_all_by_name"
        )
        var rows = _slot_query_all[T, True, I](
            io,
            self._reader_slot_ptr(lease.slot),
            sql,
            args,
            stop_token,
            "pool.query_all_by_name",
        )
        _ = lease^
        return rows^

    def query_one[
        T: Movable & Deinitable, I: Io, *Ts: AnyType
    ](
        self,
        mut io: I,
        sql: StringSpan,
        *args: *Ts,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> T:
        if self._state[].is_memory:
            var mtx_guard = _acquire_mutex(
                io, self._state[].writer_mtx, stop_token
            )
            var row = _slot_query_one[T, 0, I](
                io,
                self._writer_slot_ptr(),
                sql,
                args,
                stop_token,
                "pool.query_one",
            )
            _ = mtx_guard^
            return row^
        var lease = self._acquire_reader_lease(io, stop_token, "pool.query_one")
        var row = _slot_query_one[T, 0, I](
            io,
            self._reader_slot_ptr(lease.slot),
            sql,
            args,
            stop_token,
            "pool.query_one",
        )
        _ = lease^
        return row^

    def query_one_by_name[
        T: Movable & Deinitable, I: Io, *Ts: AnyType
    ](
        self,
        mut io: I,
        sql: StringSpan,
        *args: *Ts,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> T:
        if self._state[].is_memory:
            var mtx_guard = _acquire_mutex(
                io, self._state[].writer_mtx, stop_token
            )
            var row = _slot_query_one[T, 1, I](
                io,
                self._writer_slot_ptr(),
                sql,
                args,
                stop_token,
                "pool.query_one_by_name",
            )
            _ = mtx_guard^
            return row^
        var lease = self._acquire_reader_lease(
            io, stop_token, "pool.query_one_by_name"
        )
        var row = _slot_query_one[T, 1, I](
            io,
            self._reader_slot_ptr(lease.slot),
            sql,
            args,
            stop_token,
            "pool.query_one_by_name",
        )
        _ = lease^
        return row^

    def query_opt[
        T: Movable & Deinitable, I: Io, *Ts: AnyType
    ](
        self,
        mut io: I,
        sql: StringSpan,
        *args: *Ts,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> Optional[T]:
        if self._state[].is_memory:
            var mtx_guard = _acquire_mutex(
                io, self._state[].writer_mtx, stop_token
            )
            var row = _slot_query_opt[T, False, I](
                io,
                self._writer_slot_ptr(),
                sql,
                args,
                stop_token,
                "pool.query_opt",
            )
            _ = mtx_guard^
            return row^
        var lease = self._acquire_reader_lease(io, stop_token, "pool.query_opt")
        var row = _slot_query_opt[T, False, I](
            io,
            self._reader_slot_ptr(lease.slot),
            sql,
            args,
            stop_token,
            "pool.query_opt",
        )
        _ = lease^
        return row^

    def query_opt_by_name[
        T: Movable & Deinitable, I: Io, *Ts: AnyType
    ](
        self,
        mut io: I,
        sql: StringSpan,
        *args: *Ts,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> Optional[T]:
        if self._state[].is_memory:
            var mtx_guard = _acquire_mutex(
                io, self._state[].writer_mtx, stop_token
            )
            var row = _slot_query_opt[T, True, I](
                io,
                self._writer_slot_ptr(),
                sql,
                args,
                stop_token,
                "pool.query_opt_by_name",
            )
            _ = mtx_guard^
            return row^
        var lease = self._acquire_reader_lease(
            io, stop_token, "pool.query_opt_by_name"
        )
        var row = _slot_query_opt[T, True, I](
            io,
            self._reader_slot_ptr(lease.slot),
            sql,
            args,
            stop_token,
            "pool.query_opt_by_name",
        )
        _ = lease^
        return row^

    def query_scalar[
        T: Movable & Deinitable, I: Io, *Ts: AnyType
    ](
        self,
        mut io: I,
        sql: StringSpan,
        *args: *Ts,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> T:
        if self._state[].is_memory:
            var mtx_guard = _acquire_mutex(
                io, self._state[].writer_mtx, stop_token
            )
            var val = _slot_query_one[T, 2, I](
                io,
                self._writer_slot_ptr(),
                sql,
                args,
                stop_token,
                "pool.query_scalar",
            )
            _ = mtx_guard^
            return val^
        var lease = self._acquire_reader_lease(
            io, stop_token, "pool.query_scalar"
        )
        var val = _slot_query_one[T, 2, I](
            io,
            self._reader_slot_ptr(lease.slot),
            sql,
            args,
            stop_token,
            "pool.query_scalar",
        )
        _ = lease^
        return val^

    def with_reader[
        R: Movable & Deinitable,
        I: Io,
        F: def(Database) raises -> R,
    ](
        self,
        mut io: I,
        var func: F,
        *,
        stop_token: StopToken = StopToken(),
    ) raises -> R:
        """Run `func(db)` against a read-only reader (or shared writer on `:memory:`).
        """
        if self._state[].is_memory:
            var mtx_guard = _acquire_mutex(
                io, self._state[].writer_mtx, stop_token
            )
            var res = _slot_with_connection[R, I, F](
                io,
                self._writer_slot_ptr(),
                func^,
                stop_token,
                "pool.with_reader",
            )
            _ = mtx_guard^
            return res^
        var lease = self._acquire_reader_lease(
            io, stop_token, "pool.with_reader"
        )
        var res = _slot_with_connection[R, I, F](
            io,
            self._reader_slot_ptr(lease.slot),
            func^,
            stop_token,
            "pool.with_reader",
        )
        _ = lease^
        return res^

    # --- Writer-routed mutations & transactions ---

    def exec[
        I: Io
    ](
        self,
        mut io: I,
        sql: StringSpan,
        *,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError:
        var mtx_guard = _acquire_mutex(io, self._state[].writer_mtx, stop_token)
        _slot_exec(io, self._writer_slot_ptr(), sql, stop_token, "pool.exec")
        _ = mtx_guard^

    def execute[
        I: Io, *Ts: AnyType
    ](
        self,
        mut io: I,
        sql: StringSpan,
        *args: *Ts,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> Int64:
        var mtx_guard = _acquire_mutex(io, self._state[].writer_mtx, stop_token)
        var changes = _slot_execute(
            io,
            self._writer_slot_ptr(),
            sql,
            args,
            stop_token,
            "pool.execute",
        )
        _ = mtx_guard^
        return changes

    def execute_struct[
        I: Io, T: AnyType
    ](
        self,
        mut io: I,
        sql: StringSpan,
        ref val: T,
        *,
        strict: Bool = False,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> Int64:
        var mtx_guard = _acquire_mutex(io, self._state[].writer_mtx, stop_token)
        var changes = _slot_execute_struct(
            io,
            self._writer_slot_ptr(),
            sql,
            val,
            strict,
            stop_token,
            "pool.execute_struct",
        )
        _ = mtx_guard^
        return changes

    def execute_many_structs[
        I: Io, T: AnyType
    ](
        self,
        mut io: I,
        sql: StringSpan,
        items: ImmSpan[T, _],
        *,
        strict: Bool = False,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> Int64:
        var mtx_guard = _acquire_mutex(io, self._state[].writer_mtx, stop_token)
        var changes = _slot_execute_many_structs(
            io,
            self._writer_slot_ptr(),
            sql,
            items,
            strict,
            stop_token,
            "pool.execute_many_structs",
        )
        _ = mtx_guard^
        return changes

    def wal_checkpoint[
        I: Io
    ](
        self,
        mut io: I,
        mode: CheckpointMode = .passive,
        db_name: StringSpan = "main",
        *,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> CheckpointResult:
        var mtx_guard = _acquire_mutex(io, self._state[].writer_mtx, stop_token)
        var res = _slot_wal_checkpoint(
            io,
            self._writer_slot_ptr(),
            mode,
            db_name,
            stop_token,
            "pool.wal_checkpoint",
        )
        _ = mtx_guard^
        return res

    def with_writer[
        R: Movable & Deinitable,
        I: Io,
        F: def(Database) raises -> R,
    ](
        self,
        mut io: I,
        var func: F,
        *,
        stop_token: StopToken = StopToken(),
    ) raises -> R:
        """Run `func(db)` against the serialized writer connection off-thread.
        """
        var mtx_guard = _acquire_mutex(io, self._state[].writer_mtx, stop_token)
        var res = _slot_with_connection[R, I, F](
            io,
            self._writer_slot_ptr(),
            func^,
            stop_token,
            "pool.with_writer",
        )
        _ = mtx_guard^
        return res^

    def write_transaction[
        R: Movable & Deinitable,
        I: Io,
        F: def(Database) raises -> R,
    ](
        self,
        mut io: I,
        mode: TransactionMode,
        var func: F,
        *,
        stop_token: StopToken = StopToken(),
    ) raises -> R:
        """Run `BEGIN`, `func(db)`, and `COMMIT` (or `ROLLBACK` on error) on the writer off-thread.

        Callers must not manually invoke `db.commit()` or `db.rollback()` inside `func`.
        """
        var mtx_guard = _acquire_mutex(io, self._state[].writer_mtx, stop_token)
        var res = _slot_transaction[R, I, F](
            io,
            self._writer_slot_ptr(),
            mode,
            func^,
            stop_token,
            "pool.write_transaction",
        )
        _ = mtx_guard^
        return res^

    def write_transaction[
        R: Movable & Deinitable,
        I: Io,
        F: def(Database) raises -> R,
    ](
        self,
        mut io: I,
        var func: F,
        *,
        mode: TransactionMode = .immediate,
        stop_token: StopToken = StopToken(),
    ) raises -> R:
        """Run `BEGIN`, `func(db)`, and `COMMIT` (or `ROLLBACK` on error) on the writer off-thread.
        """
        var mtx_guard = _acquire_mutex(io, self._state[].writer_mtx, stop_token)
        var res = _slot_transaction[R, I, F](
            io,
            self._writer_slot_ptr(),
            mode,
            func^,
            stop_token,
            "pool.write_transaction",
        )
        _ = mtx_guard^
        return res^

    def close[I: Io](self, mut io: I) raises AsyncSqliteError:
        """Drain active readers/writers and close all connections off-thread (idempotent).
        """
        var writer_guard = _acquire_mutex(
            io, self._state[].writer_mtx, StopToken()
        )
        if self._state[].closed.load[ordering=Ordering.acquire]() != 0:
            _ = writer_guard^
            return
        var held_permits: Optional[SemaphorePermit] = None
        if not self._state[].is_memory and self._state[].reader_count > 0:
            held_permits = Optional(
                _acquire_permit(
                    io,
                    self._state[].reader_sem,
                    self._state[].reader_count,
                    StopToken(),
                )
            )
        # Publish closed = 1 strictly before closing reader_sem so waiters woken
        # with IoError.CANCELED always observe closed == 1 and report SQLITE_MISUSE.
        self._state[].closed.store[ordering=Ordering.release](1)
        if held_permits:
            self._state[].reader_sem.close()
        var dbs = List[Database]()
        if self._state[].writer:
            dbs.append(self._state[].writer.take())
        for i in range(len(self._state[].readers)):
            if self._state[].readers[i]:
                dbs.append(self._state[].readers[i].take())
        if len(dbs) > 0:
            var req = _CloseManyReq(
                Pointer(to=dbs).unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
            )
            var ctx = (
                Pointer(to=req)
                .unsafe_bitcast[NoneType]()
                .unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
            )
            _run_blocking_uninterruptible(io, _close_many_work, ctx)
            var first_err_opt: Optional[SqliteError] = None
            if req.first_err:
                first_err_opt = Optional(req.first_err.take())
            _ = req
            _ = dbs
            if first_err_opt:
                if held_permits:
                    _ = held_permits.take()
                _ = writer_guard^
                raise AsyncSqliteError.from_sqlite(first_err_opt.take())
        if held_permits:
            _ = held_permits.take()
        _ = writer_guard^
