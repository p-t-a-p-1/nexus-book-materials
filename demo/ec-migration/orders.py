from common import Problem

DDL = """
CREATE TABLE IF NOT EXISTS orders (
    order_id text PRIMARY KEY, sku text NOT NULL, quantity integer NOT NULL CHECK (quantity > 0),
    status text NOT NULL CHECK (status IN ('PENDING', 'CONFIRMED', 'CANCELLED'))
);
CREATE TABLE IF NOT EXISTS intents (
    order_id text PRIMARY KEY, sku text NOT NULL, quantity integer NOT NULL CHECK (quantity > 0)
);
"""

def find(db, order_id):
    return db.execute("SELECT * FROM orders WHERE order_id = %s", (order_id,)).fetchone()

def register(db, table, order_id, sku, quantity):
    if table == "intents":
        db.execute("INSERT INTO intents VALUES (%s, %s, %s) ON CONFLICT DO NOTHING",
                   (order_id, sku, quantity))
        row = db.execute("SELECT * FROM intents WHERE order_id = %s", (order_id,)).fetchone()
    else:
        db.execute("INSERT INTO orders VALUES (%s, %s, %s, 'PENDING') ON CONFLICT DO NOTHING",
                   (order_id, sku, quantity))
        row = find(db, order_id)
    if (row["sku"], row["quantity"]) != (sku, quantity):
        raise Problem(409, "order identifier already used with different input")
    return row

def transition(db, order_id, before, after):
    db.execute("UPDATE orders SET status = %s WHERE order_id = %s AND status = %s",
               (after, order_id, before))
