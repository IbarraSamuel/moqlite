"""Cached C-ABI function pointer table for `libsqlite3`.

Resolves all `sqlite3_*` symbols once process-wide for the default `libsqlite3`
(cached in a lock-free atomic BSS slot) and per custom `library_path` handle,
avoiding per-call `dlsym` + `dlerror` + dynamic linker lock overhead while
preserving full Mojo origin tracking on every argument passed across the C ABI
boundary.
"""

from std.ffi import OwnedDLHandle, RTLD, c_char, c_int
from std.memory import (
    Allocation,
    ImmPointer,
    Layout,
    Pointer,
    alloc,
    dealloc,
)
from std.os import getenv
from std.sys.info import CompilationTarget

from ._compat import (
    atomic_cas_acq_rel_uint,
    atomic_load_acquire_uint,
    default_sqlite_api_slot,
)
from .constants import SQLITE_CANTOPEN
from .error import SqliteError, _reject_interior_nul


@fieldwise_init
struct _CSym[Ret: RegisterPassable](TrivialRegisterPassable):
    """A pre-resolved C function pointer invoked directly via C ABI (zero `dlsym`).
    """

    var _ptr: ImmPointer[NoneType, ImmUntrackedOrigin]

    @inline(.always)
    def __call__[*T: AnyType](self, *args: *T) -> Self.Ret:
        # SAFETY: `self._ptr` was resolved from `libsqlite3` via `dlsym` for a
        # C-ABI function matching `(*T) -> Self.Ret`, and `_SqliteApi._lib`
        # keeps the shared library loaded for the lifetime of this table.
        var fn_ptr = Pointer(to=self._ptr).unsafe_bitcast[
            def(*a: *T) thin abi("C") -> Self.Ret
        ]()[]
        return fn_ptr(*args)


@fieldwise_init
struct _CVoidSym(TrivialRegisterPassable):
    """A pre-resolved `void`-returning C function pointer invoked directly via C ABI.
    """

    var _ptr: ImmPointer[NoneType, ImmUntrackedOrigin]

    @inline(.always)
    def __call__[*T: AnyType](self, *args: *T):
        # SAFETY: `self._ptr` was resolved from `libsqlite3` via `dlsym` for a
        # C-ABI `void` function matching `(*T) -> None`, and `_SqliteApi._lib`
        # keeps the shared library loaded for the lifetime of this table.
        var fn_ptr = Pointer(to=self._ptr).unsafe_bitcast[
            def(*a: *T) thin abi("C") -> None
        ]()[]
        fn_ptr(*args)


def _resolve_void(
    lib: OwnedDLHandle, name: StaticString
) raises SqliteError -> _CVoidSym:
    guard case .some(sym) = lib.get_symbol[NoneType](name) else:
        raise SqliteError.library(
            "dlsym", String(t"libsqlite3 symbol not found: '{name}'")
        )
    # SAFETY: The resolved symbol address stays valid for as long as `_SqliteApi`
    # keeps `lib` alive in `self._lib`.
    return _CVoidSym(sym.unsafe_origin_cast[ImmUntrackedOrigin]())


def _resolve[
    Ret: RegisterPassable
](lib: OwnedDLHandle, name: StaticString) raises SqliteError -> _CSym[Ret]:
    guard case .some(sym) = lib.get_symbol[NoneType](name) else:
        raise SqliteError.library(
            "dlsym", String(t"libsqlite3 symbol not found: '{name}'")
        )
    # SAFETY: The resolved symbol address stays valid for as long as `_SqliteApi`
    # keeps `lib` alive in `self._lib`.
    return _CSym[Ret](sym.unsafe_origin_cast[ImmUntrackedOrigin]())


def _open_sqlite_lib(
    custom_path: Optional[String],
) raises SqliteError -> OwnedDLHandle:
    if case .some(ref p) = custom_path:
        _reject_interior_nul(p.as_bytes(), "open", "Library path")
        try:
            return OwnedDLHandle(p, flags=RTLD.NOW | RTLD.LOCAL)
        except err:
            raise SqliteError.library(
                "dlopen", String(err), code=SQLITE_CANTOPEN
            )

    # Prefer conda/pixi-packaged libsqlite if CONDA_PREFIX is active, falling back
    # to the system dynamic library path.
    var conda_prefix = getenv("CONDA_PREFIX", "")
    comptime lib_name = (
        "libsqlite3.dylib" if CompilationTarget.is_macos() else "libsqlite3.so.0"
    )
    if conda_prefix.byte_length() > 0:
        var conda_lib = String(t"{conda_prefix}/lib/{lib_name}")
        try:
            return OwnedDLHandle(conda_lib, flags=RTLD.NOW | RTLD.LOCAL)
        except:
            pass
    try:
        return OwnedDLHandle(lib_name, flags=RTLD.NOW | RTLD.LOCAL)
    except err:
        raise SqliteError.library("dlopen", String(err), code=SQLITE_CANTOPEN)


@inline(.never)
def _db_error(
    api: _SqliteApi, db: Int, rc: c_int, operation: StaticString
) -> SqliteError:
    var ext_rc = api.extended_errcode(db) if db != 0 else rc
    # SAFETY: `sqlite3_errmsg(db)` returns a non-null NUL-terminated UTF-8 string
    # for any valid non-zero `sqlite3*` connection handle.
    var msg = String(
        unsafe_from_utf8_ptr=api.errmsg(db)
    ) if db != 0 else String(t"SQLite error code {rc}")
    return SqliteError.from_raw(rc, ext_rc, operation, msg^)


struct _SqliteApi(Movable):
    """Owns the `OwnedDLHandle` and pre-resolved C-ABI symbols."""

    var _lib: OwnedDLHandle

    var open_v2: _CSym[c_int]
    var close: _CSym[c_int]
    var close_v2: _CSym[c_int]
    var db_readonly: _CSym[c_int]
    var errmsg: _CSym[ImmPointer[UInt8, ImmUntrackedOrigin]]
    var errcode: _CSym[c_int]
    var extended_errcode: _CSym[c_int]
    var busy_timeout: _CSym[c_int]
    var exec: _CSym[c_int]
    var prepare_v2: _CSym[c_int]
    var step: _CSym[c_int]
    var reset: _CSym[c_int]
    var clear_bindings: _CSym[c_int]
    var finalize: _CSym[c_int]
    var bind_int64: _CSym[c_int]
    var bind_double: _CSym[c_int]
    var bind_null: _CSym[c_int]
    var bind_text: _CSym[c_int]
    var bind_blob: _CSym[c_int]
    var bind_parameter_index: _CSym[c_int]
    var bind_parameter_count: _CSym[c_int]
    var column_count: _CSym[c_int]
    var column_type: _CSym[c_int]
    var column_int64: _CSym[Int64]
    var column_double: _CSym[Float64]
    var column_bytes: _CSym[c_int]
    var column_text: _CSym[Optional[ImmPointer[UInt8, ImmUntrackedOrigin]]]
    var column_blob: _CSym[Optional[ImmPointer[Byte, ImmUntrackedOrigin]]]
    var column_name: _CSym[Optional[ImmPointer[c_char, ImmUntrackedOrigin]]]
    var last_insert_rowid: _CSym[Int64]
    var changes: _CSym[c_int]
    var total_changes: _CSym[c_int]
    var get_autocommit: _CSym[c_int]
    var libversion: _CSym[ImmPointer[UInt8, ImmUntrackedOrigin]]
    var free: _CVoidSym
    var expanded_sql: _CSym[Optional[ImmPointer[c_char, ImmUntrackedOrigin]]]
    var stmt_readonly: _CSym[c_int]
    var stmt_busy: _CSym[c_int]
    var interrupt: _CVoidSym
    var wal_checkpoint_v2: _CSym[c_int]
    var backup_init: _CSym[Int]
    var backup_step: _CSym[c_int]
    var backup_finish: _CSym[c_int]
    var changes64: _CSym[Int64]
    var total_changes64: _CSym[Int64]
    var sql: _CSym[Optional[ImmPointer[c_char, ImmUntrackedOrigin]]]

    def __init__(
        out self, custom_path: Optional[String] = None
    ) raises SqliteError:
        var lib = _open_sqlite_lib(custom_path)
        self.open_v2 = _resolve[c_int](lib, "sqlite3_open_v2")
        self.close = _resolve[c_int](lib, "sqlite3_close")
        self.close_v2 = _resolve[c_int](lib, "sqlite3_close_v2")
        self.db_readonly = _resolve[c_int](lib, "sqlite3_db_readonly")
        self.errmsg = _resolve[ImmPointer[UInt8, ImmUntrackedOrigin]](
            lib, "sqlite3_errmsg"
        )
        self.errcode = _resolve[c_int](lib, "sqlite3_errcode")
        self.extended_errcode = _resolve[c_int](lib, "sqlite3_extended_errcode")
        self.busy_timeout = _resolve[c_int](lib, "sqlite3_busy_timeout")
        self.exec = _resolve[c_int](lib, "sqlite3_exec")
        self.prepare_v2 = _resolve[c_int](lib, "sqlite3_prepare_v2")
        self.step = _resolve[c_int](lib, "sqlite3_step")
        self.reset = _resolve[c_int](lib, "sqlite3_reset")
        self.clear_bindings = _resolve[c_int](lib, "sqlite3_clear_bindings")
        self.finalize = _resolve[c_int](lib, "sqlite3_finalize")
        self.bind_int64 = _resolve[c_int](lib, "sqlite3_bind_int64")
        self.bind_double = _resolve[c_int](lib, "sqlite3_bind_double")
        self.bind_null = _resolve[c_int](lib, "sqlite3_bind_null")
        self.bind_text = _resolve[c_int](lib, "sqlite3_bind_text")
        self.bind_blob = _resolve[c_int](lib, "sqlite3_bind_blob")
        self.bind_parameter_index = _resolve[c_int](
            lib, "sqlite3_bind_parameter_index"
        )
        self.bind_parameter_count = _resolve[c_int](
            lib, "sqlite3_bind_parameter_count"
        )
        self.column_count = _resolve[c_int](lib, "sqlite3_column_count")
        self.column_type = _resolve[c_int](lib, "sqlite3_column_type")
        self.column_int64 = _resolve[Int64](lib, "sqlite3_column_int64")
        self.column_double = _resolve[Float64](lib, "sqlite3_column_double")
        self.column_bytes = _resolve[c_int](lib, "sqlite3_column_bytes")
        self.column_text = _resolve[
            Optional[ImmPointer[UInt8, ImmUntrackedOrigin]]
        ](lib, "sqlite3_column_text")
        self.column_blob = _resolve[
            Optional[ImmPointer[Byte, ImmUntrackedOrigin]]
        ](lib, "sqlite3_column_blob")
        self.column_name = _resolve[
            Optional[ImmPointer[c_char, ImmUntrackedOrigin]]
        ](lib, "sqlite3_column_name")
        self.last_insert_rowid = _resolve[Int64](
            lib, "sqlite3_last_insert_rowid"
        )
        self.changes = _resolve[c_int](lib, "sqlite3_changes")
        self.total_changes = _resolve[c_int](lib, "sqlite3_total_changes")
        self.get_autocommit = _resolve[c_int](lib, "sqlite3_get_autocommit")
        self.libversion = _resolve[ImmPointer[UInt8, ImmUntrackedOrigin]](
            lib, "sqlite3_libversion"
        )
        self.free = _resolve_void(lib, "sqlite3_free")
        self.expanded_sql = _resolve[
            Optional[ImmPointer[c_char, ImmUntrackedOrigin]]
        ](lib, "sqlite3_expanded_sql")
        self.stmt_readonly = _resolve[c_int](lib, "sqlite3_stmt_readonly")
        self.stmt_busy = _resolve[c_int](lib, "sqlite3_stmt_busy")
        self.interrupt = _resolve_void(lib, "sqlite3_interrupt")
        self.wal_checkpoint_v2 = _resolve[c_int](
            lib, "sqlite3_wal_checkpoint_v2"
        )
        self.backup_init = _resolve[Int](lib, "sqlite3_backup_init")
        self.backup_step = _resolve[c_int](lib, "sqlite3_backup_step")
        self.backup_finish = _resolve[c_int](lib, "sqlite3_backup_finish")
        self.changes64 = _resolve[Int64](lib, "sqlite3_changes64")
        self.total_changes64 = _resolve[Int64](lib, "sqlite3_total_changes64")
        self.sql = _resolve[Optional[ImmPointer[c_char, ImmUntrackedOrigin]]](
            lib, "sqlite3_sql"
        )
        self._lib = lib^


def _alloc_sqlite_api(
    var api: _SqliteApi,
) -> ImmPointer[_SqliteApi, ImmUnsafeUntrackedOrigin]:
    var a = alloc[_SqliteApi](Layout[_SqliteApi](length=1))
    var raw = a^.unsafe_leak()
    raw.unsafe_write(api^)
    return raw.unsafe_mut_cast[False]().unsafe_origin_cast[
        ImmUnsafeUntrackedOrigin
    ]()


def _release_sqlite_api(
    api: ImmPointer[_SqliteApi, ImmUnsafeUntrackedOrigin], owns_api: Bool
):
    if owns_api:
        var mp = api.unsafe_mut_cast[True]().unsafe_origin_cast[
            MutUntrackedOrigin
        ]()
        mp.unsafe_deinit_pointee()
        dealloc(
            Allocation[_SqliteApi](
                unsafe_owned_ptr=mp,
                layout=Layout[_SqliteApi](length=1),
            )
        )


def _acquire_sqlite_api(
    custom_path: Optional[String],
) raises SqliteError -> Tuple[
    ImmPointer[_SqliteApi, ImmUnsafeUntrackedOrigin], Bool
]:
    if Bool(custom_path):
        return (_alloc_sqlite_api(_SqliteApi(custom_path)), True)

    var slot = default_sqlite_api_slot()
    var cached = atomic_load_acquire_uint(slot)
    if cached != 0:
        return (
            ImmPointer[_SqliteApi, ImmUnsafeUntrackedOrigin](
                unsafe_from_address=Int(cached)
            ),
            False,
        )

    var candidate = _alloc_sqlite_api(_SqliteApi(None))
    var expected: UInt = 0
    if atomic_cas_acq_rel_uint(slot, expected, UInt(Int(candidate))):
        return (candidate, False)
    if expected != 0:
        # Lost init race: drop our duplicate table & refcounted OwnedDLHandle.
        _release_sqlite_api(candidate, True)
        return (
            ImmPointer[_SqliteApi, ImmUnsafeUntrackedOrigin](
                unsafe_from_address=Int(expected)
            ),
            False,
        )
    # Comptime interpreter fallback (CAS returns False with expected == 0):
    # avoid null pointer reconstruction and leak.
    return (candidate, True)
