DDL = """
CREATE TABLE IF NOT EXISTS products (
    sku text PRIMARY KEY, name text NOT NULL
);
"""

def find(db, sku):
    return db.execute("SELECT * FROM products WHERE sku = %s", (sku,)).fetchone()
