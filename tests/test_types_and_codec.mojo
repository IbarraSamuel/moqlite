"""Type, codec, strict storage-class validation, Float32 single-rounding, UTF-8/NUL data, and M1 spoofed-type tests."""

from std.math import isinf, isnan
from std.memory import bitcast
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_true,
)

from moqlite import (
    ColumnType,
    Database,
    FromSql,
    Null,
    SQLITE_MISMATCH,
    SqlValue,
    SqliteError,
    ToSql,
)
from support.spoofed_types import (
    ImmSpan as SpoofImmSpan,
    Optional as SpoofOptional,
    Span as SpoofSpan,
    StringLiteral as SpoofStringLiteral,
    StringSpan as SpoofStringSpan,
)


def _assert_mismatch_code(err: SqliteError) raises:
    assert_true(err.is_mismatch())
    assert_equal(err.code, Int32(SQLITE_MISMATCH))


@fieldwise_init
struct PositiveOnly(Copyable, Equatable, FromSql, Movable, ToSql):
    var n: Int64

    def to_sql(self) raises SqliteError -> SqlValue:
        return SqlValue.integer(self.n)

    @staticmethod
    def from_sql(val: SqlValue) raises SqliteError -> Self:
        if case .integer(v) = val:
            if v > 0:
                return PositiveOnly(v)
        raise SqliteError.library(
            "PositiveOnly.from_sql",
            String("expected positive INTEGER"),
            code=SQLITE_MISMATCH,
        )


def test_all_integer_widths_bounds_and_overflow() raises:
    var db = Database.open_in_memory()

    # Exact min/max round-trips for all signed widths.
    assert_equal(db.query_scalar[Int64]("SELECT ?", Int64.min), Int64.min)
    assert_equal(db.query_scalar[Int64]("SELECT ?", Int64.max), Int64.max)
    assert_equal(db.query_scalar[Int]("SELECT ?", Int.min), Int.min)
    assert_equal(db.query_scalar[Int]("SELECT ?", Int.max), Int.max)
    assert_equal(db.query_scalar[Int32]("SELECT ?", Int32.min), Int32.min)
    assert_equal(db.query_scalar[Int32]("SELECT ?", Int32.max), Int32.max)
    assert_equal(db.query_scalar[Int16]("SELECT ?", Int16.min), Int16.min)
    assert_equal(db.query_scalar[Int16]("SELECT ?", Int16.max), Int16.max)
    assert_equal(db.query_scalar[Int8]("SELECT ?", Int8.min), Int8.min)
    assert_equal(db.query_scalar[Int8]("SELECT ?", Int8.max), Int8.max)

    # Exact min/max round-trips for unsigned widths representable in signed Int64.
    assert_equal(db.query_scalar[UInt8]("SELECT ?", UInt8.min), UInt8.min)
    assert_equal(db.query_scalar[UInt8]("SELECT ?", UInt8.max), UInt8.max)
    assert_equal(db.query_scalar[UInt16]("SELECT ?", UInt16.min), UInt16.min)
    assert_equal(db.query_scalar[UInt16]("SELECT ?", UInt16.max), UInt16.max)
    assert_equal(db.query_scalar[UInt32]("SELECT ?", UInt32.min), UInt32.min)
    assert_equal(db.query_scalar[UInt32]("SELECT ?", UInt32.max), UInt32.max)
    assert_equal(db.query_scalar[UInt64]("SELECT ?", UInt64(0)), UInt64(0))
    assert_equal(
        db.query_scalar[UInt64]("SELECT ?", UInt64(Int64.max)),
        UInt64(Int64.max),
    )
    assert_equal(db.query_scalar[UInt]("SELECT ?", UInt(0)), UInt(0))
    assert_equal(
        db.query_scalar[UInt]("SELECT ?", UInt(Int64.max)), UInt(Int64.max)
    )

    # Bool round-trips (0 and 1).
    assert_false(db.query_scalar[Bool]("SELECT ?", False))
    assert_true(db.query_scalar[Bool]("SELECT ?", True))

    # Bind rejection for UInt64 / UInt > Int64.max.
    var st = db.prepare("SELECT ?")
    var caught_u64 = False
    try:
        st.bind(1, UInt64(Int64.max) + UInt64(1))
    except err:
        caught_u64 = True
        _assert_mismatch_code(err)
    assert_true(caught_u64)

    var caught_u64_max = False
    try:
        st.bind(1, UInt64.max)
    except err:
        caught_u64_max = True
        _assert_mismatch_code(err)
    assert_true(caught_u64_max)

    var caught_uint = False
    try:
        st.bind(1, UInt(Int64.max) + UInt(1))
    except err:
        caught_uint = True
        _assert_mismatch_code(err)
    assert_true(caught_uint)

    # Decode overflow/underflow rejections for narrow signed widths.
    var cases_fail = 0
    try:
        _ = db.query_scalar[Int8]("SELECT ?", Int64(128))
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1
    try:
        _ = db.query_scalar[Int8]("SELECT ?", Int64(-129))
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1
    try:
        _ = db.query_scalar[Int16]("SELECT ?", Int64(32768))
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1
    try:
        _ = db.query_scalar[Int16]("SELECT ?", Int64(-32769))
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1
    try:
        _ = db.query_scalar[Int32]("SELECT ?", Int64(Int32.max) + Int64(1))
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1
    try:
        _ = db.query_scalar[Int32]("SELECT ?", Int64(Int32.min) - Int64(1))
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1

    # Negative -> unsigned and narrow unsigned overflow.
    try:
        _ = db.query_scalar[UInt8]("SELECT -1")
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1
    try:
        _ = db.query_scalar[UInt8]("SELECT 256")
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1
    try:
        _ = db.query_scalar[UInt16]("SELECT -1")
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1
    try:
        _ = db.query_scalar[UInt16]("SELECT 65536")
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1
    try:
        _ = db.query_scalar[UInt32]("SELECT -1")
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1
    try:
        _ = db.query_scalar[UInt32]("SELECT ?", Int64(UInt32.max) + Int64(1))
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1
    try:
        _ = db.query_scalar[UInt64]("SELECT -1")
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1
    try:
        _ = db.query_scalar[UInt]("SELECT -1")
    except err:
        _assert_mismatch_code(err)
        cases_fail += 1

    assert_equal(cases_fail, 14)


def test_floats_and_single_rounding() raises:
    var db = Database.open_in_memory()

    # IEEE-754 +/-Inf and integer widening.
    var pinf = Float64(1.0) / Float64(0.0)
    var ninf = Float64(-1.0) / Float64(0.0)
    var nan_val = Float64(0.0) / Float64(0.0)
    assert_true(isnan(nan_val))

    var got_pinf = db.query_scalar[Float64]("SELECT ?", pinf)
    var got_ninf = db.query_scalar[Float64]("SELECT ?", ninf)
    assert_true(isinf(got_pinf) and got_pinf > 0.0)
    assert_true(isinf(got_ninf) and got_ninf < 0.0)

    # SQLite stores NaN as NULL.
    var got_nan = db.query_scalar[Optional[Float64]]("SELECT ?", nan_val)
    assert_false(Bool(got_nan))

    # Integer widening into Float64 and Float32.
    assert_equal(db.query_scalar[Float64]("SELECT 42"), 42.0)
    assert_equal(db.query_scalar[Float32]("SELECT 42"), Float32(42.0))

    # M2 Float32 single-rounding regression (avoid double-rounding via Float64).
    var n1 = Int64((1 << 55) + (1 << 32) + (1 << 31) - 1)
    var expected1 = Float32(n1)
    var got1 = db.query_scalar[Float32]("SELECT ?", n1)
    assert_equal(bitcast[DType.uint32](expected1), UInt32(0x5B000001))
    assert_equal(bitcast[DType.uint32](got1), bitcast[DType.uint32](expected1))

    var opt1 = db.query_scalar[Optional[Float32]]("SELECT ?", n1)
    assert_true(Bool(opt1))
    assert_equal(bitcast[DType.uint32](opt1.value()), UInt32(0x5B000001))

    var st1 = db.prepare("SELECT ?")
    st1.bind_int64(1, n1)
    assert_true(st1.step())
    assert_equal(
        bitcast[DType.uint32](st1.row().get[Float32](0)), UInt32(0x5B000001)
    )
    st1.reset()

    var n2 = Int64(-((1 << 54) + (1 << 30) + 1))
    var expected2 = Float32(n2)
    var got2 = db.query_scalar[Float32]("SELECT ?", n2)
    assert_equal(bitcast[DType.uint32](got2), bitcast[DType.uint32](expected2))

    var n3 = Int64((1 << 62) + (1 << 38) + 1)
    var expected3 = Float32(n3)
    var got3 = db.query_scalar[Float32]("SELECT ?", n3)
    assert_equal(bitcast[DType.uint32](got3), bitcast[DType.uint32](expected3))

    # Float32 bind round-trip.
    var f32_in = Float32(1.25)
    assert_equal(db.query_scalar[Float32]("SELECT ?", f32_in), f32_in)


def test_strict_storage_class_rejections() raises:
    var db = Database.open_in_memory()

    var rejects = 0
    # TEXT -> numeric/Bool
    try:
        _ = db.query_scalar[Int64]("SELECT 'abc'")
    except err:
        _assert_mismatch_code(err)
        rejects += 1
    try:
        _ = db.query_scalar[Int32]("SELECT '123'")
    except err:
        _assert_mismatch_code(err)
        rejects += 1
    try:
        _ = db.query_scalar[UInt64]("SELECT '1'")
    except err:
        _assert_mismatch_code(err)
        rejects += 1
    try:
        _ = db.query_scalar[Bool]("SELECT '1'")
    except err:
        _assert_mismatch_code(err)
        rejects += 1
    try:
        _ = db.query_scalar[Float64]("SELECT '3.14'")
    except err:
        _assert_mismatch_code(err)
        rejects += 1
    try:
        _ = db.query_scalar[Float32]("SELECT '3.14'")
    except err:
        _assert_mismatch_code(err)
        rejects += 1

    # FLOAT -> INTEGER/Bool
    try:
        _ = db.query_scalar[Int64]("SELECT 1.5")
    except err:
        _assert_mismatch_code(err)
        rejects += 1
    try:
        _ = db.query_scalar[Bool]("SELECT 1.0")
    except err:
        _assert_mismatch_code(err)
        rejects += 1

    # BLOB -> numeric/String
    try:
        _ = db.query_scalar[Int64]("SELECT X'0102'")
    except err:
        _assert_mismatch_code(err)
        rejects += 1
    try:
        _ = db.query_scalar[Float64]("SELECT X'0102'")
    except err:
        _assert_mismatch_code(err)
        rejects += 1
    try:
        _ = db.query_scalar[String]("SELECT X'4142'")
    except err:
        _assert_mismatch_code(err)
        rejects += 1

    # Verify strict String decode does NOT mutate column storage class!
    var st_int = db.prepare("SELECT 12345, 2.5, X'4142'")
    assert_true(st_int.step())
    assert_true(st_int.column_type(0) == ColumnType.integer)
    assert_true(st_int.column_type(1) == ColumnType.float)
    assert_true(st_int.column_type(2) == ColumnType.blob)

    var s_rej = 0
    try:
        _ = st_int.row().get[String](0)
    except err:
        _assert_mismatch_code(err)
        s_rej += 1
    try:
        _ = st_int.row().get[String](1)
    except err:
        _assert_mismatch_code(err)
        s_rej += 1
    try:
        _ = st_int.row().get[String](2)
    except err:
        _assert_mismatch_code(err)
        s_rej += 1
    assert_equal(s_rej, 3)
    # Must still report original storage classes (sqlite3_column_text was never called).
    assert_true(st_int.column_type(0) == ColumnType.integer)
    assert_true(st_int.column_type(1) == ColumnType.float)
    assert_true(st_int.column_type(2) == ColumnType.blob)
    st_int.reset()

    # Non-BLOB -> List[Byte]
    try:
        _ = db.query_scalar[List[Byte]]("SELECT 1")
    except err:
        _assert_mismatch_code(err)
        rejects += 1
    try:
        _ = db.query_scalar[List[Byte]]("SELECT 1.5")
    except err:
        _assert_mismatch_code(err)
        rejects += 1
    try:
        _ = db.query_scalar[List[Byte]]("SELECT 'abc'")
    except err:
        _assert_mismatch_code(err)
        rejects += 1

    # NULL -> non-Optional (including FromSql)
    try:
        _ = db.query_scalar[Int64]("SELECT NULL")
    except err:
        _assert_mismatch_code(err)
        rejects += 1
    try:
        _ = db.query_scalar[String]("SELECT NULL")
    except err:
        _assert_mismatch_code(err)
        rejects += 1
    try:
        _ = db.query_scalar[PositiveOnly]("SELECT NULL")
    except err:
        _assert_mismatch_code(err)
        rejects += 1

    # Optional[T] accepts NULL, rejects wrong storage class strictly.
    assert_false(Bool(db.query_scalar[Optional[Int64]]("SELECT NULL")))
    try:
        _ = db.query_scalar[Optional[Int64]]("SELECT 'oops'")
    except err:
        _assert_mismatch_code(err)
        rejects += 1
    try:
        _ = db.query_scalar[Optional[String]]("SELECT 42")
    except err:
        _assert_mismatch_code(err)
        rejects += 1

    # Dynamic SqlValue accepts all 5 storage classes.
    var sv_st = db.prepare("SELECT NULL, 7, 1.5, 'hi', X'AA'")
    assert_true(sv_st.step())
    assert_true(sv_st.row().get[SqlValue](0).is_null())
    assert_equal(sv_st.row().get[SqlValue](1).as_int64().or_else(0), Int64(7))
    assert_equal(sv_st.row().get[SqlValue](2).as_float64().or_else(0.0), 1.5)
    assert_equal(
        sv_st.row().get[SqlValue](3).as_text().or_else(String("")), "hi"
    )
    assert_equal(
        len(sv_st.row().get[SqlValue](4).as_blob().or_else(List[Byte]())), 1
    )
    sv_st.reset()

    # FromSql valid round-trip + custom rejection.
    assert_equal(
        db.query_scalar[PositiveOnly]("SELECT ?", PositiveOnly(9)).n, Int64(9)
    )
    try:
        _ = db.query_scalar[PositiveOnly]("SELECT -3")
    except err:
        _assert_mismatch_code(err)
        rejects += 1

    assert_equal(rejects, 20)


def test_strings_spans_utf8_and_embedded_nul_data() raises:
    var db = Database.open_in_memory()
    db.exec("CREATE TABLE data (t TEXT, b BLOB);")

    # Multi-byte UTF-8 and embedded NUL bytes are valid DATA values.
    var utf8 = String("日本語 🚀 café")
    var nul_text_bytes: List[Byte] = [
        Byte(ord("h")),
        Byte(ord("e")),
        Byte(ord("l")),
        Byte(ord("l")),
        Byte(ord("o")),
        Byte(0),
        Byte(ord("w")),
        Byte(ord("o")),
        Byte(ord("r")),
        Byte(ord("l")),
        Byte(ord("d")),
    ]
    var nul_text = String(StringSpan(unsafe_from_utf8=Span(nul_text_bytes)))
    var nul_blob: List[Byte] = [
        Byte(0x00),
        Byte(0x01),
        Byte(0x00),
        Byte(0xFF),
        Byte(0x00),
    ]
    var none_val: NoneType = NoneType()
    var lit = "literal-val"
    var stat: StaticString = "static-val"

    _ = db.execute("INSERT INTO data (t, b) VALUES (?, ?)", utf8, nul_blob)
    _ = db.execute("INSERT INTO data (t, b) VALUES (?, ?)", nul_text, Null())
    _ = db.execute("INSERT INTO data (t, b) VALUES (?, ?)", lit, none_val)
    _ = db.execute("INSERT INTO data (t, b) VALUES (?, ?)", stat, Null())

    var q = db.prepare("SELECT t, b FROM data ORDER BY rowid")
    assert_true(q.step())
    assert_equal(q.column_text(0), utf8)
    var b_out = q.column_blob(1)
    assert_equal(len(b_out), 5)
    assert_equal(b_out[0], Byte(0x00))
    assert_equal(b_out[1], Byte(0x01))
    assert_equal(b_out[2], Byte(0x00))
    assert_equal(b_out[3], Byte(0xFF))
    assert_equal(b_out[4], Byte(0x00))

    assert_true(q.step())
    var t_bytes = q.column_bytes(0)
    assert_equal(len(t_bytes), 11)
    assert_equal(t_bytes[5], Byte(0))
    assert_true(q.column_is_null(1))

    assert_true(q.step())
    assert_equal(q.column_str(0), "literal-val")
    assert_true(q.column_is_null(1))

    assert_true(q.step())
    assert_equal(q.column_str(0), "static-val")
    assert_false(q.step())

    # Overwrite-before-step regression proving Statement.bind copies StringSpan / Span / ImmSpan via SQLITE_TRANSIENT!
    var st = db.prepare("SELECT ?, ?, ?")
    var txt_buf = List[Byte]()
    for b in "original-text-buffer".as_bytes():
        txt_buf.append(b)
    var mut_blob_buf: List[Byte] = [Byte(1), Byte(2), Byte(3), Byte(4)]
    var imm_blob_buf: List[Byte] = [Byte(9), Byte(8), Byte(7), Byte(6)]

    var sp_txt = StringSpan(unsafe_from_utf8=Span(txt_buf))
    var sp_mut = Span[Byte](mut_blob_buf)
    var sp_imm = ImmSpan(Span(imm_blob_buf))
    st.bind(1, sp_txt)
    st.bind(2, sp_mut)
    st.bind(3, sp_imm)

    # Mutate all backing buffers BEFORE step() executes.
    for i in range(len(txt_buf)):
        txt_buf[i] = Byte(ord("X"))
    for i in range(len(mut_blob_buf)):
        mut_blob_buf[i] = Byte(0xEE)
    for i in range(len(imm_blob_buf)):
        imm_blob_buf[i] = Byte(0xDD)

    assert_true(st.step())
    assert_equal(st.column_str(0), "original-text-buffer")
    var got_mut = st.column_blob(1)
    assert_equal(len(got_mut), 4)
    assert_equal(got_mut[0], Byte(1))
    assert_equal(got_mut[3], Byte(4))
    var got_imm = st.column_blob(2)
    assert_equal(len(got_imm), 4)
    assert_equal(got_imm[0], Byte(9))
    assert_equal(got_imm[3], Byte(6))
    st.reset()


# --- M1 Spoofed-Type Regressions ---


union _SwappedOptUnion(Copyable, Movable, ToSql):
    # Discriminant 0 = some, 1 = none (swapped vs stdlib Optional!).
    case some(Int64)
    case none()

    def to_sql(self) raises SqliteError -> SqlValue:
        match self:
            case .some(v):
                return SqlValue.integer(v)
            case .none():
                return SqlValue.text(String("swapped-none"))


@fieldwise_init
struct LitHolder(Copyable, Movable):
    var label: StaticString


def test_m1_spoofed_type_regressions() raises:
    var db = Database.open_in_memory()

    # Spoofed types sharing stdlib names must route to ToSql, never stdlib unsafe casts.
    assert_equal(db.query_scalar[Int64]("SELECT ?", SpoofSpan(101)), Int64(101))
    assert_equal(
        db.query_scalar[Int64]("SELECT ?", SpoofImmSpan(102)), Int64(102)
    )
    assert_equal(
        db.query_scalar[Int64]("SELECT ?", SpoofStringLiteral(103)), Int64(103)
    )
    assert_equal(
        db.query_scalar[Int64]("SELECT ?", SpoofStringSpan(104)), Int64(104)
    )
    assert_equal(
        db.query_scalar[Int64]("SELECT ?", SpoofOptional(105)), Int64(105)
    )

    # Swapped-discriminant union must route to ToSql without reading wrong enum payload.
    assert_equal(
        db.query_scalar[Int64]("SELECT ?", _SwappedOptUnion.some(106)),
        Int64(106),
    )
    assert_equal(
        db.query_scalar[String]("SELECT ?", _SwappedOptUnion.none()),
        "swapped-none",
    )

    # Local union with swapped discriminants.
    var u_some = _SwappedOptUnion.some(202)
    assert_equal(db.query_scalar[Int64]("SELECT ?", u_some), Int64(202))

    # LitHolder bound via bind_struct.
    db.exec("CREATE TABLE lh (label TEXT);")
    _ = db.execute_struct(
        "INSERT INTO lh (label) VALUES (:label)",
        LitHolder("from-struct-literal"),
    )
    assert_equal(
        db.query_scalar[String]("SELECT label FROM lh"), "from-struct-literal"
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
