"""障害ケース。lab.sh が gateway コンテナの中で python - <ケース> として実行する。

ケース: normal duplicate insufficient-stock fail-confirm lost-response
        saga-restart-start / saga-restart-finish（Sagaサーバーの停止は lab.sh が間に行う）
precondition: 教材の初期状態（注文3件が CONFIRMED、在庫26）かを確認する。
各ケースは Saga の最終状態、注文の状態、在庫の前後、予約の試行回数を表示し、
PASS/FAIL を出す（FAIL は終了コード1）。障害の注入は DEMO_FAULTS=1 で有効になる。
"""
import sys
import time

from common import connect, http

GATEWAY = "http://gateway:8080"
SAGA = "http://saga:12080"
BASELINE_ORDERS = {"order-before", "catalog-stage", "inventory-stage"}
BASELINE_STOCK = 26


def api(path, data=None):
    return http(GATEWAY, path, "POST" if data is not None else "GET", data)


def stock():
    return api("/stock/mug")[1]["available"]


def order_state(order_id):
    code, body = api(f"/orders/{order_id}")
    return body["status"] if code == 200 else None


def place(order_id, quantity):
    return api("/orders", {"orderId": order_id, "sku": "mug", "quantity": quantity})


def saga_status(order_id):
    code, body = http(SAGA, f"/sagas/{order_id}")
    return body.get("status") if code == 200 else None


def timeline_size(order_id):
    code, body = http(SAGA, f"/sagas/{order_id}/detail")
    return len(body.get("timeline", [])) if code == 200 else 0


def reservation(order_id):
    """(attempts, released)。予約の行がなければ (0, None)。"""
    with connect("inventory") as db:
        row = db.execute("SELECT attempts, released FROM reservations WHERE order_id = %s",
                         (order_id,)).fetchone()
    return (row["attempts"], row["released"]) if row else (0, None)


def wait_for(check, timeout):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = check()
        if value:
            return value
        time.sleep(0.4)
    return None


def wait_saga(order_id, expected, timeout=80):
    wait_for(lambda: saga_status(order_id) == expected, timeout)
    return saga_status(order_id)


def args_value(flag):
    return int(sys.argv[sys.argv.index(flag) + 1]) if flag in sys.argv else None


class Result:
    def __init__(self, name):
        self.name = name
        self.checks = []
        print(f"== fault {name} ==")

    def check(self, label, ok):
        self.checks.append((label, bool(ok)))

    def line(self, text):
        print("  " + text)

    def finish(self, summary):
        failed = [label for label, ok in self.checks if not ok]
        for label, ok in self.checks:
            print(f"  [{'ok' if ok else 'NG'}] {label}")
        verdict = "FAIL" if failed else "PASS"
        print(f"{verdict}: {self.name}  {summary}")
        sys.exit(1 if failed else 0)


def start_order(result, order_id, quantity, expect_before):
    """新しい注文IDだけ受け付ける。実行済みなら lab.sh reset を案内して終了する。"""
    if order_state(order_id) is not None:
        print(f"SKIP: {order_id} は実行済みです。新しいコピーか ./lab.sh reset --yes のあとに実行してください。")
        sys.exit(2)
    before = stock()
    if expect_before is not None:
        result.check(f"開始時の在庫は期待どおり {expect_before}（実際 {before}）", before == expect_before)
    code, body = place(order_id, quantity)
    result.line(f"POST /orders {order_id} x{quantity} -> HTTP {code} {body}")
    return before, code


def run_order_case(name, order_id, quantity, saga_expected, order_expected,
                   delta, attempts_check, expect_before):
    result = Result(name)
    before, code = start_order(result, order_id, quantity, expect_before)
    result.check("受付は HTTP 202", code == 202)
    final_saga = wait_saga(order_id, saga_expected)
    final_order = wait_for(lambda: order_state(order_id) == order_expected, 10) and order_state(order_id)
    after = stock()
    attempts, released = reservation(order_id)
    result.line(f"Saga 最終状態: {final_saga}（履歴 {timeline_size(order_id)} 件）")
    result.line(f"注文の状態: {final_order or order_state(order_id)}")
    result.line(f"在庫: {before} -> {after}")
    result.line(f"予約の試行回数 attempts: {attempts}（released={released}）")
    result.check(f"Saga は {saga_expected}", final_saga == saga_expected)
    result.check(f"注文は {order_expected}", final_order == order_expected)
    result.check(f"在庫の増減は {delta:+d}", after - before == delta)
    result.check(attempts_check[0], attempts_check[1](attempts, released))
    result.finish(f"Saga={final_saga} order={final_order} stock {before}->{after} attempts={attempts}")


def normal(expect_before):
    run_order_case("normal", "success", 2, "COMPLETED", "CONFIRMED", -2,
                   ("予約は1回で、解放されていない", lambda n, r: n == 1 and r is False), expect_before)


def duplicate(expect_before):
    # 先に normal を実行済みなら success をそのまま使う。なければここで登録する。
    if order_state("success") is None:
        place("success", 2)
        wait_saga("success", "COMPLETED")
        wait_for(lambda: order_state("success") == "CONFIRMED", 10)
    result = Result("duplicate")
    before = stock()
    if expect_before is not None:
        result.check(f"開始時の在庫は期待どおり {expect_before}（実際 {before}）", before == expect_before)
    original = api("/orders/success")[1]
    code_same, body_same = place("success", 2)
    code_other, body_other = place("success", 3)
    after = stock()
    attempts, released = reservation("success")
    result.line(f"同じ内容で再送 -> HTTP {code_same} {body_same}")
    result.line(f"数量を変えて再送 -> HTTP {code_other} {body_other}")
    result.line(f"Saga 最終状態: {saga_status('success')}（元の注文のまま）")
    result.line(f"注文の状態: {order_state('success')}")
    result.line(f"在庫: {before} -> {after}")
    result.line(f"予約の試行回数 attempts: {attempts}（released={released}）")
    result.check("同じ内容の再送は HTTP 200 で元の注文を返す", code_same == 200 and body_same == original)
    result.check("内容が違う再送は HTTP 409", code_other == 409)
    result.check("Saga は COMPLETED のまま", saga_status("success") == "COMPLETED")
    result.check("注文は CONFIRMED のまま", order_state("success") == "CONFIRMED")
    result.check("在庫は変わらない", after == before)
    result.check("予約の試行は1回のまま", attempts == 1)
    result.finish(f"resend={code_same}/{code_other} stock {before}->{after} attempts={attempts}")


def insufficient_stock(expect_before):
    run_order_case("insufficient-stock", "shortage", 1000, "COMPENSATED", "CANCELLED", 0,
                   ("在庫を減らす前に失敗し、解放済みの記録だけが残る", lambda n, r: r is True),
                   expect_before)


def fail_confirm(expect_before):
    run_order_case("fail-confirm", "fail-confirm", 2, "COMPENSATED", "CANCELLED", 0,
                   ("予約は1回で、補償により解放済み", lambda n, r: n == 1 and r is True), expect_before)


def lost_response(expect_before):
    run_order_case("lost-response", "retry-lost-response", 2, "COMPLETED", "CONFIRMED", -2,
                   ("予約の試行は2回以上で、解放されていない", lambda n, r: n >= 2 and r is False), expect_before)


def saga_restart_start(expect_before):
    result = Result("saga-restart-start（1/2: 予約まで）")
    before, code = start_order(result, "recover-after-kill", 2, expect_before)
    reserved = wait_for(lambda: reservation("recover-after-kill")[0] == 1, 10)
    status = saga_status("recover-after-kill")
    result.line(f"予約が保存された: {bool(reserved)}、Saga の状態: {status}")
    result.check("受付は HTTP 202", code == 202)
    result.check("在庫予約が保存された", reserved)
    result.check("この時点で Saga は RUNNING", status == "RUNNING")
    failed = [label for label, ok in result.checks if not ok]
    for label, ok in result.checks:
        print(f"  [{'ok' if ok else 'NG'}] {label}")
    print("FAIL: saga-restart (1/2)" if failed else "OK: 予約まで進みました。Sagaサーバーを止めます")
    sys.exit(1 if failed else 0)


def saga_restart_finish(expect_before):
    before = args_value("--before")
    result = Result("saga-restart")
    healthy = wait_for(lambda: http_ok(), 60)
    result.check("再起動した Saga の /health が 200", healthy)
    final_saga = wait_saga("recover-after-kill", "COMPLETED")
    final_order = wait_for(lambda: order_state("recover-after-kill") == "CONFIRMED", 10) and "CONFIRMED"
    after = stock()
    attempts, released = reservation("recover-after-kill")
    result.line(f"Saga 最終状態: {final_saga}（履歴 {timeline_size('recover-after-kill')} 件）")
    result.line(f"注文の状態: {order_state('recover-after-kill')}")
    result.line(f"在庫: {before} -> {after}")
    result.line(f"予約の試行回数 attempts: {attempts}（released={released}）")
    result.check("Saga は COMPLETED", final_saga == "COMPLETED")
    result.check("注文は CONFIRMED", final_order == "CONFIRMED")
    result.check("在庫の増減は -2（二重に減っていない）", after - before == -2)
    result.check("予約の試行は2回以上で、解放されていない（再実行された）", attempts >= 2 and released is False)
    result.finish(f"Saga={final_saga} order={final_order} stock {before}->{after} attempts={attempts}")


def http_ok():
    try:
        return http(SAGA, "/health")[0] == 200
    except OSError:
        return False


def precondition():
    with connect("orders") as db:
        rows = db.execute("SELECT order_id, status FROM orders").fetchall()
    ids = {r["order_id"] for r in rows}
    ok = (ids == BASELINE_ORDERS and all(r["status"] == "CONFIRMED" for r in rows)
          and stock() == BASELINE_STOCK)
    if ok:
        print(f"OK: 初期状態です（注文 {sorted(ids)}、在庫 {BASELINE_STOCK}）")
    else:
        print(f"初期状態ではありません: 注文 {sorted(ids)}、在庫 {stock()}")
    sys.exit(0 if ok else 1)


CASES = {
    "normal": normal,
    "duplicate": duplicate,
    "insufficient-stock": insufficient_stock,
    "fail-confirm": fail_confirm,
    "lost-response": lost_response,
    "saga-restart-start": saga_restart_start,
    "saga-restart-finish": saga_restart_finish,
}

if __name__ == "__main__":
    name = sys.argv[1]
    if name == "precondition":
        precondition()
    CASES[name](args_value("--expect-before"))
