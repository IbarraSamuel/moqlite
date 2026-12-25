"""Cooperative `StopToken` -> `sqlite3_interrupt` cancellation & blocking helpers."""

from std.atomic import Atomic, Ordering
from std.memory import MutOpaquePointer, MutPointer, Pointer
from std.sys import inlined_assembly

from moqlite import InterruptHandle
from perno import AsyncMutex, AsyncSemaphore, IoError, StopToken
from perno.core.markers import Send, Sync
from perno.spi import BlockingWorkFn, Io, StopCallbackNode, WorkerHandle
from perno.sync import AsyncMutexGuard, SemaphorePermit

from .error import AsyncSqliteError


@fieldwise_init
struct SendInterruptHandle(
    Defaultable, Equatable, Send, Sync, TrivialRegisterPassable
):
    """`Send & Sync` wrapper around `moqlite.InterruptHandle`.

    Safety: callers must guarantee the underlying `sqlite3*` connection cannot
    be concurrently closed while `interrupt()` may execute.
    """

    var inner: InterruptHandle

    def __init__(out self):
        self.inner = InterruptHandle()

    @inline(.always)
    def is_valid(self) -> Bool:
        return self.inner.is_valid()

    @inline(.always)
    def interrupt(self):
        self.inner.interrupt()


@inline(.always)
def _memory_pin(ptr: MutOpaquePointer[MutUnsafeUntrackedOrigin]):
    """Compiler barrier preventing ASAP drop or dead-store elimination across `io_blocking`.
    """
    inlined_assembly[
        "", NoneType, constraints="r,~{memory}", has_side_effect=True
    ](ptr)


@inline(.always)
def _is_stop_flagged(
    stop_flag_ptr: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin]
) -> Bool:
    return stop_flag_ptr[].load[ordering=Ordering.acquire]() != 0


@inline(.always)
def _make_untracked_str(s: StringSpan) -> StringSpan[ImmUnsafeUntrackedOrigin]:
    var b = s.as_bytes()
    return StringSpan[ImmUnsafeUntrackedOrigin](
        unsafe_from_utf8=ImmSpan[Byte, ImmUnsafeUntrackedOrigin](
            unsafe_ptr=b.unsafe_ptr().unsafe_origin_cast[
                ImmUnsafeUntrackedOrigin
            ](),
            length=len(b),
        )
    )


@inline(.always)
def _make_untracked_span[
    T: AnyType
](s: ImmSpan[T, _]) -> ImmSpan[T, ImmUnsafeUntrackedOrigin]:
    return ImmSpan[T, ImmUnsafeUntrackedOrigin](
        unsafe_ptr=s.unsafe_ptr().unsafe_origin_cast[
            ImmUnsafeUntrackedOrigin
        ](),
        length=len(s),
    )


@fieldwise_init
struct _StopInterruptCtx(TrivialRegisterPassable):
    var handle: SendInterruptHandle
    var stop_flag: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin]


def _on_stop_interrupt(
    raw: MutOpaquePointer[MutUnsafeUntrackedOrigin],
    mut worker: WorkerHandle,
):
    var ctx = raw.unsafe_bitcast[_StopInterruptCtx]()
    # Record stop BEFORE sqlite3_interrupt so a work_fn that has not entered
    # SQLite yet (where sqlite3_interrupt is a no-op) observes stop_flag == 1.
    ctx[].stop_flag[].store[ordering=Ordering.release](1)
    ctx[].handle.interrupt()


def _acquire_mutex[
    I: Io
](
    mut io: I, mut mtx: AsyncMutex, stop_token: StopToken
) raises AsyncSqliteError -> AsyncMutexGuard:
    if stop_token.stop_requested():
        raise AsyncSqliteError.from_io(IoError.STOPPED)
    var guard_opt = mtx.try_lock_guard()
    if guard_opt:
        if stop_token.stop_requested():
            raise AsyncSqliteError.from_io(IoError.STOPPED)
        return guard_opt.take()
    var mtx_guard: AsyncMutexGuard
    try:
        mtx_guard = io.async_op_stoppable(mtx.lock(), stop_token)
    except e:
        raise AsyncSqliteError.from_io(e)
    if stop_token.stop_requested():
        raise AsyncSqliteError.from_io(IoError.STOPPED)
    return mtx_guard^


def _acquire_permit[
    I: Io
](
    mut io: I, mut sem: AsyncSemaphore, n: Int, stop_token: StopToken
) raises AsyncSqliteError -> SemaphorePermit:
    if stop_token.stop_requested():
        raise AsyncSqliteError.from_io(IoError.STOPPED)
    var permit_opt = sem.try_acquire_permit(n)
    if permit_opt:
        if stop_token.stop_requested():
            raise AsyncSqliteError.from_io(IoError.STOPPED)
        return permit_opt.take()
    var permit: SemaphorePermit
    try:
        permit = io.async_op_stoppable(sem.acquire_permit(n), stop_token)
    except e:
        raise AsyncSqliteError.from_io(e)
    if stop_token.stop_requested():
        raise AsyncSqliteError.from_io(IoError.STOPPED)
    return permit^


def _run_blocking_uninterruptible[
    I: Io
](
    mut io: I,
    work_fn: BlockingWorkFn,
    ctx_ptr: MutOpaquePointer[MutUnsafeUntrackedOrigin],
) raises AsyncSqliteError:
    _memory_pin(ctx_ptr)
    try:
        _ = io.io_blocking(work_fn, ctx_ptr)
    except e:
        _memory_pin(ctx_ptr)
        raise AsyncSqliteError.from_io(e)
    _memory_pin(ctx_ptr)


def _run_blocking_cancellable[
    I: Io
](
    mut io: I,
    work_fn: BlockingWorkFn,
    ctx_ptr: MutOpaquePointer[MutUnsafeUntrackedOrigin],
    handle: SendInterruptHandle,
    stop_token: StopToken,
    stop_flag_ptr: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin],
) raises AsyncSqliteError:
    """Run `work_fn(ctx_ptr)` via `io.io_blocking` with cooperative cancellation.

    Safety invariants:
    - Caller MUST hold the mutex guard or semaphore permit keeping the target
      `Database` open until this function returns or raises.
    - Even if `stop_token` fires in flight, this function waits unconditionally
      for `io.io_blocking` to complete AND calls `unregister_callback` (which
      spin-waits for any concurrent foreign `_on_stop_interrupt`) before
      returning or raising.
    - Callers must keep their stack-allocated request struct and `stop_flag`
      alive until after this function returns or raises.
    """
    if stop_token.stop_requested():
        raise AsyncSqliteError.from_io(IoError.STOPPED)
    var stop_ctx = _StopInterruptCtx(handle, stop_flag_ptr)
    var stop_ctx_ptr = (
        Pointer(to=stop_ctx)
        .unsafe_bitcast[NoneType]()
        .unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
    )
    var stop_node = StopCallbackNode(_on_stop_interrupt, stop_ctx_ptr)
    var stop_armed = False
    if stop_token.stop_possible():
        var snode_ptr = Pointer(to=stop_node).unsafe_origin_cast[
            MutUnsafeUntrackedOrigin
        ]()
        if not stop_token.register_callback(snode_ptr, io.worker()):
            # Already stopped: callback ran inline on caller thread.
            _ = stop_node
            _ = stop_ctx
            raise AsyncSqliteError.from_io(IoError.STOPPED)
        stop_armed = True
    var io_err: Optional[IoError] = None
    _memory_pin(stop_ctx_ptr)
    _memory_pin(ctx_ptr)
    try:
        _ = io.io_blocking(work_fn, ctx_ptr)
    except e:
        io_err = Optional(e)
    _memory_pin(ctx_ptr)
    _memory_pin(stop_ctx_ptr)
    if stop_armed:
        stop_token.unregister_callback(
            Pointer(to=stop_node).unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
        )
    _ = stop_node
    _ = stop_ctx
    if io_err:
        raise AsyncSqliteError.from_io(io_err.value())
