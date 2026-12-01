"""Throughput benchmark for `moqlite` (cached C-ABI vtable, prepared reuse, reflection vs manual)."""

from std.time import perf_counter_ns

from moqlite import Database, TransactionMode


@fieldwise_init
struct BenchRow(Copyable, Movable):
    var id: Int64
    var serial: Int64
    var name: String
    var price: Float64


def main() raises:
    var db = Database.open_in_memory()
    db.exec(
        "CREATE TABLE brands ("
        " id INTEGER PRIMARY KEY,"
        " serial INTEGER NOT NULL,"
        " name TEXT NOT NULL,"
        " price REAL NOT NULL"
        ");"
    )

    comptime N: Int = 50_000
    var name_buf = String("RAY-BAN-OPTIC")

    # 1. Prepared-statement reuse + SQLITE_STATIC zero-copy insert inside RAII transaction
    var t0 = perf_counter_ns()
    var tx = db.transaction(TransactionMode.immediate)
    var ins = db.prepare(
        "INSERT INTO brands (serial, name, price) VALUES (?, ?, ?)"
    )
    for i in range(N):
        ins.reset()
        ins.bind_int64(1, Int64(100000 + i))
        ins.unsafe_bind_text_static(2, name_buf)
        ins.bind_float64(3, 149.95)
        ins.run()
    _ = name_buf^
    tx^.commit()
    var dt_ins_ms = Float64(perf_counter_ns() - t0) / 1_000_000.0

    # 2. Manual hot-loop scan with zero-copy column_str
    t0 = perf_counter_ns()
    var q = db.prepare("SELECT id, serial, name, price FROM brands")
    var sum_serial: Int64 = 0
    var total_name_bytes = 0
    while q.step():
        sum_serial += q.column_int64(1)
        total_name_bytes += q.column_str(2).byte_length()
    var dt_manual_ms = Float64(perf_counter_ns() - t0) / 1_000_000.0

    # 3. Compile-time positional reflection `query_all[BenchRow]`
    t0 = perf_counter_ns()
    var rows = db.query_all[BenchRow](
        "SELECT id, serial, name, price FROM brands"
    )
    var dt_reflect_ms = Float64(perf_counter_ns() - t0) / 1_000_000.0

    # 4. By-name reflection `query_all_by_name[BenchRow]` (column map resolved once)
    t0 = perf_counter_ns()
    var rows_named = db.query_all_by_name[BenchRow](
        "SELECT price, name, serial, id FROM brands"
    )
    var dt_named_ms = Float64(perf_counter_ns() - t0) / 1_000_000.0

    print(
        "Rows:",
        N,
        "| checksum:",
        sum_serial,
        total_name_bytes,
        len(rows),
        len(rows_named),
    )
    print(
        "  insert (reuse + static bind):",
        dt_ins_ms,
        "ms (",
        Int(Float64(N) / (dt_ins_ms / 1000.0)),
        "rows/s )",
    )
    print(
        "  scan manual (zero-copy str): ",
        dt_manual_ms,
        "ms (",
        Int(Float64(N) / (dt_manual_ms / 1000.0)),
        "rows/s )",
    )
    print(
        "  query_all[Struct] (pos):     ",
        dt_reflect_ms,
        "ms (",
        Int(Float64(N) / (dt_reflect_ms / 1000.0)),
        "rows/s )",
    )
    print(
        "  query_all_by_name[Struct]:   ",
        dt_named_ms,
        "ms (",
        Int(Float64(N) / (dt_named_ms / 1000.0)),
        "rows/s )",
    )
