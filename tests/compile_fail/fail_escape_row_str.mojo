from moqlite import Database


def leak() raises -> StringSpan[ImmStaticOrigin]:
    var db = Database.open_in_memory()
    var st = db.prepare("SELECT 'hello'")
    _ = st.step()
    return st.row().get_str(0)


def main() raises:
    _ = leak()
