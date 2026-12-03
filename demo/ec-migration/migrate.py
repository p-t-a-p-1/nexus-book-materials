import sys

from psycopg import sql

from common import connect

TABLES = {
    1: ("catalog", ["products"]),
    2: ("inventory", ["stock", "reservations"]),
    3: ("orders", ["orders", "intents"]),
}

def records(db, table):
    return db.execute(sql.SQL("SELECT * FROM {} ORDER BY 1").format(table)).fetchall()

def copy_stage(stage):
    destination, tables = TABLES[stage]
    with connect("legacy") as source, connect(destination) as target:
        if stage == 3 and source.execute(
            "SELECT 1 FROM orders WHERE status = 'PENDING' LIMIT 1"
        ).fetchone():
            raise RuntimeError("Wait for all orders to finish before moving the orders database")
        for name in tables:
            table = sql.Identifier(name)
            before = records(source, table)
            target.execute(sql.SQL("TRUNCATE {}").format(table))
            if before:
                statement = sql.SQL("INSERT INTO {} VALUES ({})").format(
                    table, sql.SQL(", ").join([sql.Placeholder()] * len(before[0]))
                )
                with target.cursor() as cursor:
                    cursor.executemany(statement, [tuple(row.values()) for row in before])
            if before != records(target, table):
                raise RuntimeError(f"{name}: source and destination differ")
            print(f"{name}: {len(before)} rows match")

if __name__ == "__main__":
    copy_stage(int(sys.argv[1]))
