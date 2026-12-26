"""Extract and compile fenced `mojo` code blocks from `README.md` (or `--perno` `moqlite_perno/README.md`)."""

from std.ffi import c_int, external_call
from std.os import getenv, remove
from std.os.path import exists
from std.subprocess import run
from std.sys.arg import argv
from std.testing import assert_equal, assert_true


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


def _compile_doc_block(
    doc_path: String,
    block_idx: Int,
    code: String,
    expect_fail: Bool,
    include_flags: String,
) raises:
    var tmp_dir = _temp_dir_prefix()
    var pid = Int(external_call["getpid", c_int]())
    var src_path = String(t"{tmp_dir}/moqlite_doc_{pid}_{block_idx}.mojo")
    var out_bin = String(t"{tmp_dir}/moqlite_doc_{pid}_{block_idx}_bin")
    var marker = "__MOQLITE_DOC_EXIT__:"
    try:
        with open(src_path, "w") as f:
            f.write(code)
        var cmd = String(
            t"mojo build --Werror -O1 {include_flags} {src_path} -o {out_bin}"
            t' 2>&1; echo "{marker}$?"'
        )
        var output = run(cmd)
        var parts = output.split(marker)
        assert_true(
            len(parts) >= 2,
            String(
                t"missing exit marker for {doc_path} block #{block_idx}:"
                t" {output}"
            ),
        )
        var code_str = String(parts[len(parts) - 1]).strip()
        if expect_fail:
            assert_true(
                code_str != "0",
                String(
                    t"expected compile-fail for {doc_path} block #{block_idx},"
                    t" but build succeeded"
                ),
            )
            assert_true(
                not exists(out_bin),
                String(
                    t"compile-fail {doc_path} block #{block_idx} produced"
                    t" binary"
                ),
            )
        else:
            assert_true(
                code_str == "0",
                String(
                    t"doc snippet failed to compile ({doc_path} block"
                    t" #{block_idx}, exit {code_str}):\n{output}"
                ),
            )
    finally:
        _cleanup_file(src_path)
        _cleanup_file(out_bin)


def _is_ident_byte(b: Byte) -> Bool:
    return (
        (b >= Byte(ord("a")) and b <= Byte(ord("z")))
        or (b >= Byte(ord("A")) and b <= Byte(ord("Z")))
        or (b >= Byte(ord("0")) and b <= Byte(ord("9")))
        or b == Byte(ord("_"))
    )


def _leading_backticks(s: String) -> Int:
    var bs = s.as_bytes()
    var count = 0
    while count < len(bs) and bs[count] == Byte(ord("`")):
        count += 1
    return count


def _mojo_fence_len(trimmed: String) -> Int:
    var bt_count = _leading_backticks(trimmed)
    if bt_count < 3:
        return 0
    var bs = trimmed.as_bytes()
    var n = len(bs)
    var i = bt_count
    while i < n and (bs[i] == Byte(ord(" ")) or bs[i] == Byte(ord("\t"))):
        i += 1
    var j = i
    while j < n:
        if bs[j] == Byte(ord("`")):
            return 0
        j += 1
    if n - i < 4:
        return 0
    if (
        bs[i] != Byte(ord("m"))
        or bs[i + 1] != Byte(ord("o"))
        or bs[i + 2] != Byte(ord("j"))
        or bs[i + 3] != Byte(ord("o"))
    ):
        return 0
    if n - i > 4 and _is_ident_byte(bs[i + 4]):
        return 0
    return bt_count


def _is_closing_fence(trimmed: String, open_len: Int) -> Bool:
    var bt_count = _leading_backticks(trimmed)
    return bt_count >= open_len and bt_count == trimmed.byte_length()


def _scan_markdown_files(
    md_files: List[String],
    include_flags: String,
    mut compiled_ok: Int,
    mut compile_fail_ok: Int,
    mut fragments: Int,
) raises:
    var block_idx = 0
    for doc_path in md_files:
        var content: String
        with open(doc_path, "r") as f:
            content = f.read()

        var lines = content.splitlines()
        var in_mojo = False
        var open_fence_len = 0
        var is_fragment = False
        var is_compile_fail = False
        var pending_fragment = False
        var pending_compile_fail = False
        var buf = String("")

        for raw_line in lines:
            var line = String(raw_line)
            var trimmed = String(line.strip())
            if not in_mojo:
                if trimmed == "<!-- doc-test: fragment -->":
                    pending_fragment = True
                    continue
                if trimmed == "<!-- doc-test: compile-fail -->":
                    pending_compile_fail = True
                    continue
                var fence_len = _mojo_fence_len(trimmed)
                if fence_len > 0:
                    in_mojo = True
                    open_fence_len = fence_len
                    is_fragment = pending_fragment
                    is_compile_fail = pending_compile_fail
                    pending_fragment = False
                    pending_compile_fail = False
                    buf = String("")
                else:
                    if trimmed.byte_length() > 0:
                        pending_fragment = False
                        pending_compile_fail = False
            else:
                if _is_closing_fence(trimmed, open_fence_len):
                    in_mojo = False
                    open_fence_len = 0
                    block_idx += 1
                    if is_fragment:
                        fragments += 1
                    elif is_compile_fail:
                        _compile_doc_block(
                            doc_path, block_idx, buf, True, include_flags
                        )
                        compile_fail_ok += 1
                    else:
                        _compile_doc_block(
                            doc_path, block_idx, buf, False, include_flags
                        )
                        compiled_ok += 1
                else:
                    buf += line
                    buf += "\n"

        assert_true(
            not in_mojo,
            String(t"unclosed ```mojo fence in {doc_path}"),
        )


def main() raises:
    var perno_mode = False
    var args = argv()
    for i in range(1, len(args)):
        if String(args[i]) == "--perno":
            perno_mode = True

    var md_files = List[String]()
    var compiled_ok = 0
    var compile_fail_ok = 0
    var fragments = 0

    if perno_mode:
        md_files.append(String("moqlite_perno/README.md"))
        _scan_markdown_files(
            md_files, "-I package", compiled_ok, compile_fail_ok, fragments
        )
        assert_equal(compiled_ok, 4)
        assert_equal(fragments, 0)
        print(
            String(
                t"OK: moqlite_perno/README.md doc-tests passed"
                t" (compiled={compiled_ok}, compile_fail={compile_fail_ok},"
                t" fragments={fragments})."
            )
        )
    else:
        md_files.append(String("README.md"))
        _scan_markdown_files(
            md_files, "-I package", compiled_ok, compile_fail_ok, fragments
        )
        assert_true(compiled_ok >= 8)
        assert_true(fragments >= 1)
        print(
            String(
                t"OK: README.md doc-tests passed"
                t" (compiled={compiled_ok}, compile_fail={compile_fail_ok},"
                t" fragments={fragments})."
            )
        )
