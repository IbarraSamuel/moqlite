from moqlite import Database


def main() raises:
    var db = Database.open_in_memory()
    var tx = db.transaction()
    db^.close()
    tx^.commit()
