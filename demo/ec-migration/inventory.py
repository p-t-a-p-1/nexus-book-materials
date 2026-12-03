from common import Problem

DDL = """
CREATE TABLE IF NOT EXISTS stock (
    sku text PRIMARY KEY, available integer NOT NULL CHECK (available >= 0)
);
CREATE TABLE IF NOT EXISTS reservations (
    order_id text PRIMARY KEY, sku text, quantity integer, released boolean NOT NULL,
    attempts integer NOT NULL DEFAULT 1
);
"""

def find(db, sku):
    return db.execute("SELECT * FROM stock WHERE sku = %s", (sku,)).fetchone()

def reserve(db, order_id, sku, quantity):
    db.execute("SELECT pg_advisory_xact_lock(hashtextextended(%s, 0))", (order_id,))
    existing = db.execute(
        "SELECT * FROM reservations WHERE order_id = %s", (order_id,)
    ).fetchone()
    if existing:
        if existing["released"] or (existing["sku"], existing["quantity"]) != (sku, quantity):
            raise Problem(409, "reservation conflict")
        db.execute("UPDATE reservations SET attempts = attempts + 1 WHERE order_id = %s", (order_id,))
        return False
    changed = db.execute(
        "UPDATE stock SET available = available - %s WHERE sku = %s AND available >= %s",
        (quantity, sku, quantity),
    )
    if changed.rowcount != 1:
        raise Problem(422, "insufficient stock")
    db.execute("INSERT INTO reservations VALUES (%s, %s, %s, false, 1)", (order_id, sku, quantity))
    return True

def release(db, order_id):
    db.execute("SELECT pg_advisory_xact_lock(hashtextextended(%s, 0))", (order_id,))
    reservation = db.execute(
        "SELECT * FROM reservations WHERE order_id = %s", (order_id,)
    ).fetchone()
    if not reservation:
        db.execute("INSERT INTO reservations (order_id, released) VALUES (%s, true)", (order_id,))
    elif not reservation["released"]:
        db.execute(
            "UPDATE stock SET available = available + %s WHERE sku = %s",
            (reservation["quantity"], reservation["sku"]),
        )
        db.execute("UPDATE reservations SET released = true WHERE order_id = %s", (order_id,))
