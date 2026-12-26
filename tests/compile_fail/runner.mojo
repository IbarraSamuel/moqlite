"""Compile-fail verification runner for `moqlite` borrow/lifetime and type-safety contracts."""

from std.ffi import c_int, external_call
from std.os import getenv, remove
from std.os.path import exists
from std.subprocess import run
from std.testing import TestSuite, assert_true


def _cleanup_file(path: String):
    if exists(path):
        try:
            remove(path)
        except:
            pass


def _temp_dir_prefix() -> String:
    var raw = getenv("TMPDIR", "/tmp")
    if raw.byte_length() == 0:
        return String("/tmp")
    return String(raw.rstrip("/"))


def _temp_bin_path(tag: StaticString) -> String:
    var tmp_dir = _temp_dir_prefix()
    var pid = Int(external_call["getpid", c_int]())
    return String(t"{tmp_dir}/moqlite_cf_{pid}_{tag}")


def _run_compile_fail(
    fixture_path: String,
    out_bin: String,
    required_substr_a: String,
    required_substr_b: String,
    extra_include: String = "",
) raises:
    var marker = "__MOQLITE_CF_EXIT__:"
    var inc_flag = String(
        t" -I {extra_include}"
    ) if extra_include.byte_length() > 0 else String("")
    # Intentionally omit `--Werror` so warning-only regressions cannot masquerade as compile-fail passes.
    var cmd = String(
        t"mojo build -I package{inc_flag} {fixture_path} -o {out_bin} 2>&1;"
        t' echo "{marker}$?"'
    )
    var output: String
    try:
        output = run(cmd)
    finally:
        _cleanup_file(out_bin)

    var parts = output.split(marker)
    assert_true(
        len(parts) >= 2,
        String(t"missing exit marker for {fixture_path}; output:\n{output}"),
    )
    var code_str = String(parts[len(parts) - 1]).strip()
    assert_true(
        code_str != "0",
        String(
            t"expected non-zero exit code for compile-fail fixture"
            t" {fixture_path}, got 0; output:\n{output}"
        ),
    )
    assert_true(
        not exists(out_bin),
        String(
            t"compile-fail fixture {fixture_path} unexpectedly produced binary"
        ),
    )
    assert_true(
        required_substr_a in output and required_substr_b in output,
        String(
            t"fixture {fixture_path} failed for unexpected reason.\nExpected"
            t" substrings: '{required_substr_a}' and"
            t" '{required_substr_b}'\nActual compiler output:\n{output}"
        ),
    )


def test_fail_close_with_live_stmt() raises:
    _run_compile_fail(
        "tests/compile_fail/fail_close_with_live_stmt.mojo",
        _temp_bin_path("live_stmt"),
        "use of uninitialized value 'db'",
        "st.column_count()",
    )


def test_fail_close_with_live_tx() raises:
    _run_compile_fail(
        "tests/compile_fail/fail_close_with_live_tx.mojo",
        _temp_bin_path("live_tx"),
        "use of uninitialized value 'db'",
        "tx^.commit()",
    )


def test_fail_escape_row_str() raises:
    _run_compile_fail(
        "tests/compile_fail/fail_escape_row_str.mojo",
        _temp_bin_path("escape_row_str"),
        "identical(origin_of(st), ImmStaticOrigin)",
        "cannot prove constraint",
    )


def test_fail_nested_savepoint_escape() raises:
    _run_compile_fail(
        "tests/compile_fail/fail_nested_savepoint_escape.mojo",
        _temp_bin_path("nested_sp"),
        "use of uninitialized value 'tx'",
        "sp^.release()",
    )


def test_fail_unsupported_bind_type() raises:
    _run_compile_fail(
        "tests/compile_fail/fail_unsupported_bind_type.mojo",
        _temp_bin_path("unsupported_bind"),
        "moqlite: cannot bind unsupported type",
        "UnsupportedBind",
    )


def test_fail_unsupported_decode_type() raises:
    _run_compile_fail(
        "tests/compile_fail/fail_unsupported_decode_type.mojo",
        _temp_bin_path("unsupported_decode"),
        "moqlite: unsupported column target type",
        "UnsupportedDecode",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
