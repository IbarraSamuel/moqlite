"""Async SQLite3 single-connection wrapper (`AsyncDatabase`) and shared offload helpers."""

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
    OpenOptions,
    SqliteError,
    ThreadMode,
    TransactionMode,
)
from perno import AsyncMutex, IoError, StopToken
from perno.core.markers import Send, Sync
from perno.spi import Io

from .cancel import (
    SendInterruptHandle,
    _acquire_mutex,
    _is_stop_flagged,
    _make_untracked_str,
    _run_blocking_cancellable,
    _run_blocking_uninterruptible,
)
from .error import AsyncSqliteError


# --- Request structs & non-capturing BlockingWorkFn workers (always return Int32(0)) ---


struct _OpenReq(Movable):
    var url: StringSpan[ImmUnsafeUntrackedOrigin]
    var opts_ptr: ImmPointer[OpenOptions, ImmUnsafeUntrackedOrigin]
    var stop_flag: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin]
    var db: Optional[Database]
    var err: Optional[SqliteError]
    var stopped: Bool

    def __init__(
        out self,
        url: StringSpan[ImmUnsafeUntrackedOrigin],
        opts_ptr: ImmPointer[OpenOptions, ImmUnsafeUntrackedOrigin],
        stop_flag: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin],
    ):
        self.url = url
        self.opts_ptr = opts_ptr
        self.stop_flag = stop_flag
        self.db = None
        self.err = None
        self.stopped = False


def _open_work(raw: MutOpaquePointer[MutUnsafeUntrackedOrigin]) -> Int32:
    var r = raw.unsafe_bitcast[_OpenReq]()
    if _is_stop_flagged(r[].stop_flag):
        r[].stopped = True
        return Int32(0)
    try:
        var opened = Database.open(r[].url, r[].opts_ptr[])
        if _is_stop_flagged(r[].stop_flag):
            _ = opened^
            r[].stopped = True
        else:
            r[].db = Optional(opened^)
    except e:
        r[].err = Optional(e^)
    return Int32(0)


struct _CloseReq(Movable):
    var db: Optional[Database]
    var err: Optional[SqliteError]

    def __init__(out self, var db: Database):
        self.db = Optional(db^)
        self.err = None


def _close_work(raw: MutOpaquePointer[MutUnsafeUntrackedOrigin]) -> Int32:
    var r = raw.unsafe_bitcast[_CloseReq]()
    if r[].db:
        try:
            var db = r[].db.take()
            db^.close()
        except e:
            r[].err = Optional(e^)
    return Int32(0)


struct _SqliteClosureReq[
    R: Movable & Deinitable,
    F: def(mut Database) raises SqliteError -> R,
](Movable):
    var db_ptr: MutPointer[Database, MutUnsafeUntrackedOrigin]
    var fn_ptr: MutPointer[Self.F, MutUnsafeUntrackedOrigin]
    var stop_flag: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin]
    var result: Optional[Self.R]
    var err: Optional[SqliteError]
    var stopped: Bool

    def __init__(
        out self,
        db_ptr: MutPointer[Database, MutUnsafeUntrackedOrigin],
        fn_ptr: MutPointer[Self.F, MutUnsafeUntrackedOrigin],
        stop_flag: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin],
    ):
        self.db_ptr = db_ptr
        self.fn_ptr = fn_ptr
        self.stop_flag = stop_flag
        self.result = None
        self.err = None
        self.stopped = False


def _sqlite_closure_work[
    R: Movable & Deinitable,
    F: def(mut Database) raises SqliteError -> R,
](raw: MutOpaquePointer[MutUnsafeUntrackedOrigin]) -> Int32:
    var r = raw.unsafe_bitcast[_SqliteClosureReq[R, F]]()
    if _is_stop_flagged(r[].stop_flag):
        r[].stopped = True
        return Int32(0)
    try:
        r[].result = Optional(r[].fn_ptr[](r[].db_ptr[]))
    except e:
        r[].err = Optional(e^)
    return Int32(0)


struct _ClosureReq[
    R: Movable & Deinitable,
    F: def(mut Database) raises -> R,
](Movable):
    var db_ptr: MutPointer[Database, MutUnsafeUntrackedOrigin]
    var fn_ptr: MutPointer[Self.F, MutUnsafeUntrackedOrigin]
    var stop_flag: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin]
    var result: Optional[Self.R]
    var err: Optional[Error]
    var stopped: Bool

    def __init__(
        out self,
        db_ptr: MutPointer[Database, MutUnsafeUntrackedOrigin],
        fn_ptr: MutPointer[Self.F, MutUnsafeUntrackedOrigin],
        stop_flag: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin],
    ):
        self.db_ptr = db_ptr
        self.fn_ptr = fn_ptr
        self.stop_flag = stop_flag
        self.result = None
        self.err = None
        self.stopped = False


def _closure_work[
    R: Movable & Deinitable,
    F: def(mut Database) raises -> R,
](raw: MutOpaquePointer[MutUnsafeUntrackedOrigin]) -> Int32:
    var r = raw.unsafe_bitcast[_ClosureReq[R, F]]()
    if _is_stop_flagged(r[].stop_flag):
        r[].stopped = True
        return Int32(0)
    try:
        r[].result = Optional(r[].fn_ptr[](r[].db_ptr[]))
    except e:
        r[].err = Optional(e^)
    return Int32(0)


struct _TxReq[
    R: Movable & Deinitable,
    F: def(mut Database) raises -> R,
](Movable):
    var db_ptr: MutPointer[Database, MutUnsafeUntrackedOrigin]
    var mode: TransactionMode
    var fn_ptr: MutPointer[Self.F, MutUnsafeUntrackedOrigin]
    var stop_flag: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin]
    var result: Optional[Self.R]
    var err: Optional[Error]
    var stopped: Bool

    def __init__(
        out self,
        db_ptr: MutPointer[Database, MutUnsafeUntrackedOrigin],
        mode: TransactionMode,
        fn_ptr: MutPointer[Self.F, MutUnsafeUntrackedOrigin],
        stop_flag: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin],
    ):
        self.db_ptr = db_ptr
        self.mode = mode
        self.fn_ptr = fn_ptr
        self.stop_flag = stop_flag
        self.result = None
        self.err = None
        self.stopped = False


def _tx_work[
    R: Movable & Deinitable,
    F: def(mut Database) raises -> R,
](raw: MutOpaquePointer[MutUnsafeUntrackedOrigin]) -> Int32:
    var r = raw.unsafe_bitcast[_TxReq[R, F]]()
    if _is_stop_flagged(r[].stop_flag):
        r[].stopped = True
        return Int32(0)
    try:
        var db_ptr = r[].db_ptr
        var tx = db_ptr[].transaction(r[].mode)
        var res = r[].fn_ptr[](db_ptr[])
        tx^.commit()
        r[].result = Optional(res^)
    except e:
        r[].err = Optional(e^)
    return Int32(0)


# --- Shared slot helpers reused by AsyncDatabase and AsyncPool ---


def _borrow_slot(
    db_slot_ptr: MutPointer[Optional[Database], MutUnsafeUntrackedOrigin],
    closed_op: StaticString,
) raises AsyncSqliteError -> Tuple[
    MutPointer[Database, MutUnsafeUntrackedOrigin], SendInterruptHandle
]:
    if not db_slot_ptr[]:
        raise AsyncSqliteError.closed(closed_op)
    var handle = SendInterruptHandle(db_slot_ptr[].value().interrupt_handle())
    var db_ptr = Pointer(to=db_slot_ptr[].value()).unsafe_origin_cast[
        MutUnsafeUntrackedOrigin
    ]()
    return (db_ptr, handle)


def _slot_run_sqlite[
    I: Io,
    R: Movable & Deinitable,
    F: def(mut Database) raises SqliteError -> R,
](
    mut io: I,
    db_slot_ptr: MutPointer[Optional[Database], MutUnsafeUntrackedOrigin],
    var func: F,
    stop_token: StopToken,
    closed_op: StaticString,
) raises AsyncSqliteError -> R:
    var borrowed = _borrow_slot(db_slot_ptr, closed_op)
    var stop_flag = Atomic[UInt8](0)
    var stop_flag_ptr = Pointer(to=stop_flag).unsafe_origin_cast[
        MutUnsafeUntrackedOrigin
    ]()
    var fn_ptr = Pointer(to=func).unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
    var req = _SqliteClosureReq[R, F](borrowed[0], fn_ptr, stop_flag_ptr)
    var ctx = (
        Pointer(to=req)
        .unsafe_bitcast[NoneType]()
        .unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
    )
    _run_blocking_cancellable(
        io,
        _sqlite_closure_work[R, F],
        ctx,
        borrowed[1],
        stop_token,
        stop_flag_ptr,
    )
    var stopped = req.stopped
    var err_opt: Optional[SqliteError] = None
    if req.err:
        err_opt = Optional(req.err.take())
    var res_opt: Optional[R] = None
    if req.result:
        res_opt = Optional(req.result.take())
    _ = req
    _ = func
    _ = stop_flag
    if stopped:
        raise AsyncSqliteError.from_io(IoError.STOPPED)
    if err_opt:
        raise AsyncSqliteError.from_sqlite(err_opt.take())
    return res_opt.take()


def _slot_exec[
    I: Io
](
    mut io: I,
    db_slot_ptr: MutPointer[Optional[Database], MutUnsafeUntrackedOrigin],
    sql: StringSpan,
    stop_token: StopToken,
    closed_op: StaticString,
) raises AsyncSqliteError:
    def _run(mut db: Database) raises SqliteError {imm sql} -> NoneType:
        db.exec(sql)
        return None

    _ = _slot_run_sqlite[I, NoneType, type_of(_run)](
        io, db_slot_ptr, _run, stop_token, closed_op
    )


def _slot_execute[
    I: Io, *Ts: AnyType
](
    mut io: I,
    db_slot_ptr: MutPointer[Optional[Database], MutUnsafeUntrackedOrigin],
    sql: StringSpan,
    ref args: VariadicPack[False, *Ts],
    stop_token: StopToken,
    closed_op: StaticString,
) raises AsyncSqliteError -> Int64:
    def _run(mut db: Database) raises SqliteError {imm sql, imm args} -> Int64:
        return db.execute(sql, *args)

    return _slot_run_sqlite[I, Int64, type_of(_run)](
        io, db_slot_ptr, _run^, stop_token, closed_op
    )


def _slot_execute_struct[
    I: Io, T: AnyType
](
    mut io: I,
    db_slot_ptr: MutPointer[Optional[Database], MutUnsafeUntrackedOrigin],
    sql: StringSpan,
    ref val: T,
    strict: Bool,
    stop_token: StopToken,
    closed_op: StaticString,
) raises AsyncSqliteError -> Int64:
    def _run(
        mut db: Database,
    ) raises SqliteError {imm sql, imm val, imm strict} -> Int64:
        return db.execute_struct(sql, val, strict=strict)

    return _slot_run_sqlite[I, Int64, type_of(_run)](
        io, db_slot_ptr, _run^, stop_token, closed_op
    )


def _slot_execute_many_structs[
    I: Io, T: AnyType
](
    mut io: I,
    db_slot_ptr: MutPointer[Optional[Database], MutUnsafeUntrackedOrigin],
    sql: StringSpan,
    items: ImmSpan[T, _],
    strict: Bool,
    stop_token: StopToken,
    closed_op: StaticString,
) raises AsyncSqliteError -> Int64:
    def _run(
        mut db: Database,
    ) raises SqliteError {imm sql, imm items, imm strict} -> Int64:
        return db.execute_many_structs(sql, items, strict=strict)

    return _slot_run_sqlite[I, Int64, type_of(_run)](
        io, db_slot_ptr, _run, stop_token, closed_op
    )


def _slot_query_all[
    T: Movable & Deinitable, BY_NAME: Bool, I: Io, *Ts: AnyType
](
    mut io: I,
    db_slot_ptr: MutPointer[Optional[Database], MutUnsafeUntrackedOrigin],
    sql: StringSpan,
    ref args: VariadicPack[False, *Ts],
    stop_token: StopToken,
    closed_op: StaticString,
) raises AsyncSqliteError -> List[T]:
    def _run(
        mut db: Database,
    ) raises SqliteError {imm sql, imm args} -> List[T]:
        comptime if BY_NAME:
            return db.query_all_by_name[T](sql, *args)
        else:
            return db.query_all[T](sql, *args)

    return _slot_run_sqlite[I, List[T], type_of(_run)](
        io, db_slot_ptr, _run^, stop_token, closed_op
    )


def _slot_query_one[
    T: Movable & Deinitable, MODE: Int, I: Io, *Ts: AnyType
](
    mut io: I,
    db_slot_ptr: MutPointer[Optional[Database], MutUnsafeUntrackedOrigin],
    sql: StringSpan,
    ref args: VariadicPack[False, *Ts],
    stop_token: StopToken,
    closed_op: StaticString,
) raises AsyncSqliteError -> T:
    # MODE: 0 = query_one, 1 = query_one_by_name, 2 = query_scalar
    def _run(mut db: Database) raises SqliteError {imm sql, imm args} -> T:
        comptime if MODE == 1:
            return db.query_one_by_name[T](sql, *args)
        elif MODE == 2:
            return db.query_scalar[T](sql, *args)
        else:
            return db.query_one[T](sql, *args)

    return _slot_run_sqlite[I, T, type_of(_run)](
        io, db_slot_ptr, _run^, stop_token, closed_op
    )


def _slot_query_opt[
    T: Movable & Deinitable, BY_NAME: Bool, I: Io, *Ts: AnyType
](
    mut io: I,
    db_slot_ptr: MutPointer[Optional[Database], MutUnsafeUntrackedOrigin],
    sql: StringSpan,
    ref args: VariadicPack[False, *Ts],
    stop_token: StopToken,
    closed_op: StaticString,
) raises AsyncSqliteError -> Optional[T]:
    def _run(
        mut db: Database,
    ) raises SqliteError {imm sql, imm args} -> Optional[T]:
        comptime if BY_NAME:
            return db.query_opt_by_name[T](sql, *args)
        else:
            return db.query_opt[T](sql, *args)

    return _slot_run_sqlite[I, Optional[T], type_of(_run)](
        io, db_slot_ptr, _run^, stop_token, closed_op
    )


def _slot_wal_checkpoint[
    I: Io
](
    mut io: I,
    db_slot_ptr: MutPointer[Optional[Database], MutUnsafeUntrackedOrigin],
    mode: CheckpointMode,
    db_name: StringSpan,
    stop_token: StopToken,
    closed_op: StaticString,
) raises AsyncSqliteError -> CheckpointResult:
    def _run(
        mut db: Database,
    ) raises SqliteError {imm mode, imm db_name} -> CheckpointResult:
        return db.wal_checkpoint(mode, db_name)

    return _slot_run_sqlite[I, CheckpointResult, type_of(_run)](
        io, db_slot_ptr, _run, stop_token, closed_op
    )


def _slot_with_connection[
    R: Movable & Deinitable,
    I: Io,
    F: def(mut Database) raises -> R,
](
    mut io: I,
    db_slot_ptr: MutPointer[Optional[Database], MutUnsafeUntrackedOrigin],
    var func: F,
    stop_token: StopToken,
    closed_op: StaticString,
) raises -> R:
    var borrowed = _borrow_slot(db_slot_ptr, closed_op)
    var stop_flag = Atomic[UInt8](0)
    var stop_flag_ptr = Pointer(to=stop_flag).unsafe_origin_cast[
        MutUnsafeUntrackedOrigin
    ]()
    var fn_ptr = Pointer(to=func).unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
    var req = _ClosureReq[R, F](borrowed[0], fn_ptr, stop_flag_ptr)
    var ctx = (
        Pointer(to=req)
        .unsafe_bitcast[NoneType]()
        .unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
    )
    _run_blocking_cancellable(
        io, _closure_work[R, F], ctx, borrowed[1], stop_token, stop_flag_ptr
    )
    var stopped = req.stopped
    var err_opt: Optional[Error] = None
    if req.err:
        err_opt = Optional(req.err.take())
    var res_opt: Optional[R] = None
    if req.result:
        res_opt = Optional(req.result.take())
    _ = req
    _ = func
    _ = stop_flag
    if stopped:
        raise AsyncSqliteError.from_io(IoError.STOPPED)
    if err_opt:
        raise err_opt.take()
    return res_opt.take()


def _slot_transaction[
    R: Movable & Deinitable,
    I: Io,
    F: def(mut Database) raises -> R,
](
    mut io: I,
    db_slot_ptr: MutPointer[Optional[Database], MutUnsafeUntrackedOrigin],
    mode: TransactionMode,
    var func: F,
    stop_token: StopToken,
    closed_op: StaticString,
) raises -> R:
    var borrowed = _borrow_slot(db_slot_ptr, closed_op)
    var stop_flag = Atomic[UInt8](0)
    var stop_flag_ptr = Pointer(to=stop_flag).unsafe_origin_cast[
        MutUnsafeUntrackedOrigin
    ]()
    var fn_ptr = Pointer(to=func).unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
    var req = _TxReq[R, F](borrowed[0], mode, fn_ptr, stop_flag_ptr)
    var ctx = (
        Pointer(to=req)
        .unsafe_bitcast[NoneType]()
        .unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
    )
    _run_blocking_cancellable(
        io, _tx_work[R, F], ctx, borrowed[1], stop_token, stop_flag_ptr
    )
    var stopped = req.stopped
    var err_opt: Optional[Error] = None
    if req.err:
        err_opt = Optional(req.err.take())
    var res_opt: Optional[R] = None
    if req.result:
        res_opt = Optional(req.result.take())
    _ = req
    _ = func
    _ = stop_flag
    if stopped:
        raise AsyncSqliteError.from_io(IoError.STOPPED)
    if err_opt:
        raise err_opt.take()
    return res_opt.take()


# --- Pinned refcounted state for AsyncDatabase ---


struct _AsyncDbState(Deinitable, not Movable, Sync):
    var refcount: Atomic[Int]
    var closed: Atomic[UInt8]
    var mutex: AsyncMutex
    var db: Optional[Database]

    def __init__(out self):
        self.refcount = Atomic[Int](1)
        self.closed = Atomic[UInt8](0)
        self.mutex = AsyncMutex()
        self.db = None


def _alloc_db_state(
    var db: Database,
) -> MutPointer[_AsyncDbState, MutUnsafeUntrackedOrigin]:
    var a = alloc[_AsyncDbState](Layout[_AsyncDbState](length=1))
    var ptr = a^.unsafe_leak()

    def _init_state() -> _AsyncDbState:
        return _AsyncDbState()

    ptr.unsafe_write(init_with=_init_state)
    ptr[].db = Optional(db^)
    return ptr.unsafe_origin_cast[MutUnsafeUntrackedOrigin]()


def _retain_db_state(ptr: MutPointer[_AsyncDbState, MutUnsafeUntrackedOrigin]):
    _ = ptr[].refcount.fetch_add[ordering=Ordering.relaxed](1)


def _release_db_state(ptr: MutPointer[_AsyncDbState, MutUnsafeUntrackedOrigin]):
    if ptr[].refcount.fetch_sub[ordering=Ordering.release](1) == 1:
        _ = ptr[].refcount.load[ordering=Ordering.acquire]()
        var mp = ptr.unsafe_origin_cast[MutUntrackedOrigin]()
        mp.unsafe_deinit_pointee()
        dealloc(
            Allocation[_AsyncDbState](
                unsafe_owned_ptr=mp,
                layout=Layout[_AsyncDbState](length=1),
            )
        )


struct AsyncDatabase(Copyable, Deinitable, Send, Sync):
    """Atomic-refcounted async SQLite3 connection offloaded via `perno.Io.io_blocking`.

    Opens the underlying `moqlite.Database` with `ThreadMode.no_mutex` and
    serializes all operations through a pinned `perno.AsyncMutex`, making it
    safe to share across fibers and shards (`IoGroup`, `ScopedIoGroup`, `AnyIo`).
    """

    var _state: MutPointer[_AsyncDbState, MutUnsafeUntrackedOrigin]

    def __init__(
        out self,
        state: MutPointer[_AsyncDbState, MutUnsafeUntrackedOrigin],
    ):
        self._state = state

    def __init__(out self, *, copy: Self):
        _retain_db_state(copy._state)
        self._state = copy._state

    def __deinit__(deinit self):
        _release_db_state(self._state)

    @inline(.always)
    def _slot_ptr(
        self,
    ) -> MutPointer[Optional[Database], MutUnsafeUntrackedOrigin]:
        return Pointer(to=self._state[].db).unsafe_origin_cast[
            MutUnsafeUntrackedOrigin
        ]()

    @staticmethod
    def open[
        I: Io
    ](
        mut io: I,
        database_url: StringSpan,
        options: OpenOptions = OpenOptions(),
        *,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> AsyncDatabase:
        """Open a SQLite database asynchronously with `ThreadMode.no_mutex`."""
        if stop_token.stop_requested():
            raise AsyncSqliteError.from_io(IoError.STOPPED)
        var opts = options.copy()
        opts.thread_mode = ThreadMode.no_mutex
        var stop_flag = Atomic[UInt8](0)
        var stop_flag_ptr = Pointer(to=stop_flag).unsafe_origin_cast[
            MutUnsafeUntrackedOrigin
        ]()
        var opts_ptr = (
            Pointer(to=opts)
            .unsafe_mut_cast[False]()
            .unsafe_origin_cast[ImmUnsafeUntrackedOrigin]()
        )
        var req = _OpenReq(
            _make_untracked_str(database_url), opts_ptr, stop_flag_ptr
        )
        var ctx = (
            Pointer(to=req)
            .unsafe_bitcast[NoneType]()
            .unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
        )
        _run_blocking_cancellable(
            io,
            _open_work,
            ctx,
            SendInterruptHandle(),
            stop_token,
            stop_flag_ptr,
        )
        var stopped = req.stopped
        var err_opt: Optional[SqliteError] = None
        if req.err:
            err_opt = Optional(req.err.take())
        var db_opt: Optional[Database] = None
        if req.db:
            db_opt = Optional(req.db.take())
        _ = req
        _ = opts
        _ = stop_flag
        if stopped:
            raise AsyncSqliteError.from_io(IoError.STOPPED)
        if err_opt:
            raise AsyncSqliteError.from_sqlite(err_opt.take())
        return AsyncDatabase(_alloc_db_state(db_opt.take()))

    @staticmethod
    def open_in_memory[
        I: Io
    ](
        mut io: I, *, stop_token: StopToken = StopToken()
    ) raises AsyncSqliteError -> AsyncDatabase:
        """Open a private in-memory SQLite database asynchronously."""
        return Self.open(
            io,
            ":memory:",
            OpenOptions.in_memory_defaults(),
            stop_token=stop_token,
        )

    @inline(.always)
    def is_closed(self) -> Bool:
        """Return `True` if `close(io)` has been called on this handle."""
        return self._state[].closed.load[ordering=Ordering.acquire]() != 0

    def exec[
        I: Io
    ](
        self,
        mut io: I,
        sql: StringSpan,
        *,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError:
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        _slot_exec(io, self._slot_ptr(), sql, stop_token, "async.exec")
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
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var changes = _slot_execute(
            io, self._slot_ptr(), sql, args, stop_token, "async.execute"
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
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var changes = _slot_execute_struct(
            io,
            self._slot_ptr(),
            sql,
            val,
            strict,
            stop_token,
            "async.execute_struct",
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
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var changes = _slot_execute_many_structs(
            io,
            self._slot_ptr(),
            sql,
            items,
            strict,
            stop_token,
            "async.execute_many_structs",
        )
        _ = mtx_guard^
        return changes

    def query_all[
        T: Movable & Deinitable, I: Io, *Ts: AnyType
    ](
        self,
        mut io: I,
        sql: StringSpan,
        *args: *Ts,
        stop_token: StopToken = StopToken(),
    ) raises AsyncSqliteError -> List[T]:
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var rows = _slot_query_all[T, False, I](
            io, self._slot_ptr(), sql, args, stop_token, "async.query_all"
        )
        _ = mtx_guard^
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
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var rows = _slot_query_all[T, True, I](
            io,
            self._slot_ptr(),
            sql,
            args,
            stop_token,
            "async.query_all_by_name",
        )
        _ = mtx_guard^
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
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var row = _slot_query_one[T, 0, I](
            io, self._slot_ptr(), sql, args, stop_token, "async.query_one"
        )
        _ = mtx_guard^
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
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var row = _slot_query_one[T, 1, I](
            io,
            self._slot_ptr(),
            sql,
            args,
            stop_token,
            "async.query_one_by_name",
        )
        _ = mtx_guard^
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
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var row = _slot_query_opt[T, False, I](
            io, self._slot_ptr(), sql, args, stop_token, "async.query_opt"
        )
        _ = mtx_guard^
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
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var row = _slot_query_opt[T, True, I](
            io,
            self._slot_ptr(),
            sql,
            args,
            stop_token,
            "async.query_opt_by_name",
        )
        _ = mtx_guard^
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
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var val = _slot_query_one[T, 2, I](
            io, self._slot_ptr(), sql, args, stop_token, "async.query_scalar"
        )
        _ = mtx_guard^
        return val^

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
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var res = _slot_wal_checkpoint(
            io,
            self._slot_ptr(),
            mode,
            db_name,
            stop_token,
            "async.wal_checkpoint",
        )
        _ = mtx_guard^
        return res

    def with_connection[
        R: Movable & Deinitable,
        I: Io,
        F: def(mut Database) raises -> R,
    ](
        self,
        mut io: I,
        var func: F,
        *,
        stop_token: StopToken = StopToken(),
    ) raises -> R:
        """Execute `func(db)` on the blocking pool while holding exclusive connection access.
        """
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var res = _slot_with_connection[R, I, F](
            io,
            self._slot_ptr(),
            func^,
            stop_token,
            "async.with_connection",
        )
        _ = mtx_guard^
        return res^

    def transaction[
        R: Movable & Deinitable,
        I: Io,
        F: def(mut Database) raises -> R,
    ](
        self,
        mut io: I,
        mode: TransactionMode,
        var func: F,
        *,
        stop_token: StopToken = StopToken(),
    ) raises -> R:
        """Run `BEGIN`, `func(db)`, and `COMMIT` (or `ROLLBACK` on error) off-thread.

        Callers must not manually invoke `db.commit()` or `db.rollback()` inside `func`.
        """
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var res = _slot_transaction[R, I, F](
            io,
            self._slot_ptr(),
            mode,
            func^,
            stop_token,
            "async.transaction",
        )
        _ = mtx_guard^
        return res^

    def transaction[
        R: Movable & Deinitable,
        I: Io,
        F: def(mut Database) raises -> R,
    ](
        self,
        mut io: I,
        var func: F,
        *,
        mode: TransactionMode = .immediate,
        stop_token: StopToken = StopToken(),
    ) raises -> R:
        """Run `BEGIN`, `func(db)`, and `COMMIT` (or `ROLLBACK` on error) off-thread.
        """
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, stop_token)
        var res = _slot_transaction[R, I, F](
            io,
            self._slot_ptr(),
            mode,
            func^,
            stop_token,
            "async.transaction",
        )
        _ = mtx_guard^
        return res^

    def close[I: Io](self, mut io: I) raises AsyncSqliteError:
        """Close the underlying connection off-thread (idempotent, never cancelled).
        """
        var mtx_guard = _acquire_mutex(io, self._state[].mutex, StopToken())
        self._state[].closed.store[ordering=Ordering.release](1)
        if not self._state[].db:
            _ = mtx_guard^
            return
        var req = _CloseReq(self._state[].db.take())
        var ctx = (
            Pointer(to=req)
            .unsafe_bitcast[NoneType]()
            .unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
        )
        _run_blocking_uninterruptible(io, _close_work, ctx)
        var err_opt: Optional[SqliteError] = None
        if req.err:
            err_opt = Optional(req.err.take())
        _ = req
        _ = mtx_guard^
        if err_opt:
            raise AsyncSqliteError.from_sqlite(err_opt.take())
