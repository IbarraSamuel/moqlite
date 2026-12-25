from moqlite import Database


@fieldwise_init
struct UnsupportedDecode(Copyable, Movable):
    var x: Int


def main() raises:
    var db = Database.open_in_memory()
    var st = db.prepare("SELECT 1")
    _ = st.step()
    _ = st.row().get[UnsupportedDecode](0)
