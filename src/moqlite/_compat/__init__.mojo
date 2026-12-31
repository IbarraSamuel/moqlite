"""Private Mojo compiler and stdlib compatibility layer.

This module is the sole file in `moqlite` allowed to import private
`std.builtin.*` / `std.sys._*` hooks, call `_unsafe_get_enum_payload`, or emit
`pop.global_alloc` globals (enforced by `pixi run test-compat-audit`).
"""

from std.atomic import Atomic
from std.builtin._enum import EnumLike
from std.builtin.rebind import downcast, rebind_var
from std.builtin.tuple import __TupleLike
from std.builtin.variadics import TypeList
from std.collections.string.string_span import _get_kgen_string
from std.memory import MutPointer, Pointer
from std.sys import align_of

comptime _ZERO_UINT: UInt = 0


@inline(.always)
def optional_payload_ref[
    E: EnumLike
](ref opt: E) -> ref[origin_of(opt)] TypeList[
    Trait=AnyType, E._enum_case_types
]()[1]:
    """Return a borrowed reference to case 1 (`.some`) payload tuple of `Optional`.

    Safety:
        Caller must ensure discriminant 1 (`.some`) is active (i.e., `Bool(opt)`
        is `True`).
    """
    return Pointer(to=opt._unsafe_get_enum_payload[1]()).unsafe_origin_cast[
        origin_of(opt)
    ]()[]


@inline(.never)
def default_sqlite_api_slot() -> (
    MutPointer[Atomic[UInt], MutUnsafeUntrackedOrigin]
):
    """Process-wide zero-initialized BSS atomic slot holding the cached `_SqliteApi` pointer.

    Must stay `@inline(.never)` so `pop.global_alloc` emits a single `.bss`
    symbol per binary rather than duplicating the global across inlined callers.
    """
    var raw = Pointer[UInt, MutUnsafeUntrackedOrigin](
        kgen_pointer=__mlir_op.`pop.global_alloc`[
            name=_get_kgen_string["_moqlite_default_sqlite_api"](),
            count=Int(1).__mlir_index__(),
            _type=Pointer[
                UInt, MutUnsafeUntrackedOrigin
            ]._mlir_kgen_pointer_type,
            alignment=align_of[UInt]().__mlir_index__(),
            initializer=_ZERO_UINT,
        ]()
    )
    return raw.unsafe_bitcast[Atomic[UInt]]()


@inline(.always)
def atomic_load_acquire_uint(
    slot: MutPointer[Atomic[UInt], MutUnsafeUntrackedOrigin],
) -> UInt:
    """Load `UInt` from an atomic BSS slot with acquire ordering."""
    if __is_run_in_comptime_interpreter:
        return 0
    return slot[].load[ordering=.acquire]()


@inline(.always)
def atomic_cas_acq_rel_uint(
    slot: MutPointer[Atomic[UInt], MutUnsafeUntrackedOrigin],
    mut expected: UInt,
    desired: UInt,
) -> Bool:
    """Compare-exchange `UInt` on an atomic BSS slot with acq_rel/acquire ordering.
    """
    if __is_run_in_comptime_interpreter:
        return False
    return slot[].compare_exchange[
        success_ordering=.acquire_release, failure_ordering=.acquire
    ](expected, desired)


@inline(.always)
def is_stdlib_string_literal[T: AnyType]() -> Bool:
    """Return True if `T` is stdlib `StringLiteral[...]`.

    Lives in `_compat` because it references the `std.builtin.*` module path,
    which `pixi run test-compat-audit` isolates to `src/moqlite/_compat/`.
    """
    return (
        reflect[T]
        .name()
        .startswith("std.builtin.string_literal.StringLiteral[")
    )


@inline(.always)
def is_stdlib_optional[T: AnyType]() -> Bool:
    """Return True if `T` is stdlib `Optional[...]`."""
    return reflect[T].name().startswith("std.collections.optional.Optional[")
