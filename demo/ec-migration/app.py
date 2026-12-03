import json
import os
import re
import signal
import socket
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import URLError
from urllib.parse import urlsplit

import catalog
import inventory
import orders
from common import Problem, connect, http

ROLE = os.environ["ROLE"]
STAGE = int(os.getenv("STAGE", "0"))
SAGA = "http://saga:12080"
FAULTS = os.getenv("DEMO_FAULTS") == "1"
TOKEN = re.compile(r"[a-z0-9-]{1,48}")

def init():
    if ROLE == "gateway":
        return
    with connect(ROLE) as db:
        if ROLE in {"legacy", "catalog"}:
            db.execute(catalog.DDL)
        if ROLE in {"legacy", "inventory"}:
            db.execute(inventory.DDL)
        if ROLE in {"legacy", "orders"}:
            db.execute(orders.DDL)
        if ROLE == "legacy":
            db.execute("INSERT INTO products VALUES ('mug', 'マグカップ') ON CONFLICT DO NOTHING")
            db.execute("INSERT INTO stock VALUES ('mug', 30) ON CONFLICT DO NOTHING")

def order_input(data):
    try:
        order_id, sku, quantity = data["orderId"], data["sku"], data["quantity"]
        if type(quantity) is str and quantity.isdecimal():
            quantity = int(quantity)
        if not (TOKEN.fullmatch(order_id) and TOKEN.fullmatch(sku)
                and type(quantity) is int and 1 <= quantity <= 1000):
            raise ValueError()
    except (KeyError, TypeError, ValueError):
        raise Problem(400, "invalid orderId, sku or quantity") from None
    return order_id, sku, quantity

def resource(row):
    return (200, row) if row else (404, {"error": "not found"})

def api(method, path, data):
    if path == "/health":
        if ROLE != "gateway":
            with connect(ROLE) as db:
                db.execute("SELECT 1")
        return 200, {"role": ROLE, "stage": STAGE}
    if ROLE == "gateway":
        if path.startswith("/products/") and method == "GET":
            target = "catalog" if STAGE >= 1 else "legacy"
        elif path.startswith("/stock/") and method == "GET":
            target = "inventory" if STAGE >= 2 else "legacy"
        elif (path == "/orders" and method == "POST") or (
            path.startswith("/orders/") and method == "GET"
        ):
            target = "orders" if STAGE >= 3 else "legacy"
        else:
            raise Problem(404, "not found")
        return http(f"http://{target}:8080", path, method, data)
    if path.startswith("/internal/") and method == "POST":
        return internal(path.removeprefix("/internal/"), data)
    if path == "/orders" and method == "POST" and ROLE in {"legacy", "orders"}:
        return place(data)
    prefix, _, key = path[1:].partition("/")
    if method == "GET" and TOKEN.fullmatch(key):
        with connect(ROLE) as db:
            if prefix == "products" and ROLE in {"legacy", "catalog"}:
                return resource(catalog.find(db, key))
            if prefix == "stock" and ROLE in {"legacy", "inventory"}:
                return resource(inventory.find(db, key))
            if prefix == "orders" and ROLE in {"legacy", "orders"}:
                return resource(orders.find(db, key))
    raise Problem(404, "not found")

def place(data):
    order_id, sku, quantity = order_input(data)
    if STAGE:
        code, _ = http("http://catalog:8080", f"/products/{sku}")
        if code == 404:
            raise Problem(422, "unknown product")
        if code != 200:
            raise Problem(503, "catalog unavailable")
    with connect(ROLE) as db:
        existing = orders.find(db, order_id)
        if existing and (existing["sku"], existing["quantity"]) != (sku, quantity):
            raise Problem(409, "order identifier already used with different input")
        if STAGE < 2:
            order = orders.register(db, "orders", order_id, sku, quantity)
            if order["status"] == "PENDING":
                inventory.reserve(db, order_id, sku, quantity)
                orders.transition(db, order_id, "PENDING", "CONFIRMED")
            return 200, orders.find(db, order_id)
        if existing and existing["status"] in {"CONFIRMED", "CANCELLED"}:
            return 200, existing
        orders.register(db, "intents", order_id, sku, quantity)
    saga_path = f"/sagas/{order_id}"
    code, state = http(SAGA, saga_path + "?async=true", "PUT",
                       {"sagaName": "place-order",
                        "input": {"orderId": order_id, "sku": sku, "quantity": quantity}})
    if code == 409:
        code, state = http(SAGA, saga_path)
    if code not in {200, 202}:
        raise Problem(503, "saga unavailable; retry with the same order identifier")
    return 202, {"order_id": order_id, "saga_status": state["status"]}

def internal(action, data):
    order_id = data.get("orderId", "")
    if not isinstance(order_id, str) or not TOKEN.fullmatch(order_id):
        raise Problem(400, "invalid orderId")
    first_reserve = False
    with connect(ROLE) as db:
        if ROLE == "inventory" and action == "reserve":
            first_reserve = inventory.reserve(db, *order_input(data))
        elif ROLE == "inventory" and action == "release":
            inventory.release(db, order_id)
        elif ROLE in {"legacy", "orders"} and action == "open":
            orders.register(db, "orders", *order_input(data))
        elif ROLE in {"legacy", "orders"} and action == "confirm":
            if FAULTS and order_id.startswith("fail-"):
                raise Problem(422, "demo: order confirmation rejected")
            orders.transition(db, order_id, "PENDING", "CONFIRMED")
        elif ROLE in {"legacy", "orders"} and action == "unconfirm":
            orders.transition(db, order_id, "CONFIRMED", "PENDING")
        elif ROLE in {"legacy", "orders"} and action == "cancel":
            orders.transition(db, order_id, "PENDING", "CANCELLED")
        else:
            raise Problem(404, "not found")
    return 200, {"drop": FAULTS and first_reserve and order_id.startswith(("retry-", "recover-"))}

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.dispatch()

    def do_POST(self):
        self.dispatch()

    def dispatch(self):
        path = urlsplit(self.path).path
        try:
            data = None
            if self.command == "POST":
                length = int(self.headers.get("Content-Length", "0"))
                if not 0 < length <= 8192:
                    raise Problem(400, "invalid body length")
                data = json.loads(self.rfile.read(length))
                if not isinstance(data, dict):
                    raise Problem(400, "expected a JSON object")
            status, result = api(self.command, path, data)
            if path == "/internal/reserve" and result.pop("drop", False):
                if data["orderId"].startswith("recover-"):
                    time.sleep(12)
                self.close_connection = True
                self.connection.shutdown(socket.SHUT_RDWR)
                return
        except Problem as error:
            status, result = error.status, {"error": str(error)}
        except (URLError, TimeoutError, ConnectionError, OSError):
            status, result = 503, {"error": "upstream unavailable; retry with the same identifier"}
        except ValueError:
            status, result = 400, {"error": "invalid JSON"}
        response = json.dumps(result, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        try:
            self.wfile.write(response)
        except (BrokenPipeError, ConnectionResetError):
            pass

class Server(ThreadingHTTPServer):
    daemon_threads = False

def stop(_signal, _frame):
    raise KeyboardInterrupt

if __name__ == "__main__":
    init()
    signal.signal(signal.SIGTERM, stop)
    with Server(("0.0.0.0", 8080), Handler) as server:
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
