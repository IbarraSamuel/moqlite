from moqlite import Database


@fieldwise_init
struct UnsupportedBind(Copyable, Movable):
    var x: Int


def main() raises:
    var db = Database.open_in_memory()
    _ = db.execute("SELECT ?", UnsupportedBind(1))
