from moqlite import Database


def main() raises:
    var db = Database.open_in_memory()
    var tx = db.transaction()
    var sp = tx.savepoint("inner")
    tx^.commit()
    sp^.release()
