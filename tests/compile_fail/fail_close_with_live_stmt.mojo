from moqlite import Database


def main() raises:
    var db = Database.open_in_memory()
    var st = db.prepare("SELECT 1")
    db^.close()
    _ = st.column_count()
