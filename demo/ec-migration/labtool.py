"""lab.sh が gateway コンテナの中で実行する確認用スクリプト（標準入力から渡される）。

使い方: python - status|check|saga <段階> [注文ID]
HTTP は gateway、DB は db に接続する。ホストに Python や jq は要らない。
"""
import json
import sys

from common import connect, http

GATEWAY = "http://gateway:8080"
SAGA = "http://saga:12080"
INITIAL_STOCK = 30
REFERENCE_ORDER = "order-before"


def owner_db(stage):
    """注文を持つDB。ステージ3から orders、それまでは legacy。"""
    return "orders" if stage >= 3 else "legacy"


def orders_of(stage):
    with connect(owner_db(stage)) as db:
        return db.execute(
            "SELECT order_id, sku, quantity, status FROM orders ORDER BY order_id"
        ).fetchall()


def stock():
    code, body = http(GATEWAY, "/stock/mug")
    return body["available"] if code == 200 else None


def expected_stock(rows):
    """期待する在庫 = 30 - CONFIRMED の mug 注文の数量合計。"""
    return INITIAL_STOCK - sum(r["quantity"] for r in rows
                               if r["sku"] == "mug" and r["status"] == "CONFIRMED")


def status(stage):
    rows = orders_of(stage)
    print(f"在庫 mug: {stock()}")
    print(f"注文（{owner_db(stage)} DB の orders）: {len(rows)} 件")
    for r in rows:
        print(f"  {r['order_id']:<22} {r['sku']} x{r['quantity']}  {r['status']}")


def check(stage):
    failed = 0

    def report(ok, message):
        nonlocal failed
        print(("PASS: " if ok else "FAIL: ") + message)
        failed += 0 if ok else 1

    code, health = http(GATEWAY, "/health")
    report(code == 200 and health.get("stage") == stage,
           f"入口は stage {health.get('stage')} で応答（.stage は {stage}）")
    code, product = http(GATEWAY, "/products/mug")
    report(code == 200 and product.get("name") == "マグカップ",
           f"商品 mug の名前は {product.get('name', '取得できません')}")
    code, ref = http(GATEWAY, f"/orders/{REFERENCE_ORDER}")
    if code == 200:
        report(ref.get("status") == "CONFIRMED", f"{REFERENCE_ORDER} は {ref.get('status')}")
    else:
        report(False, f"{REFERENCE_ORDER} が見つかりません（HTTP {code}）。"
                      f"./lab.sh order {REFERENCE_ORDER} で登録します")
    rows = orders_of(stage)
    pending = [r["order_id"] for r in rows if r["status"] == "PENDING"]
    actual = stock()
    if pending:
        report(False, f"未完了(PENDING)の注文があります: {', '.join(pending)}。確定か取消しを待ってください")
    else:
        want = expected_stock(rows)
        report(actual == want,
               f"在庫は {actual}（期待 {want} = {INITIAL_STOCK} - CONFIRMED の数量合計 "
               f"{INITIAL_STOCK - want}）")
    sys.exit(1 if failed else 0)


def saga_view(order_id):
    code, info = http(SAGA, f"/sagas/{order_id}")
    if code == 404:
        print(f"Saga {order_id}: 見つかりません（段階2より前の注文か、注文IDの誤りです）")
        sys.exit(1)
    if code != 200:
        print(f"Saga {order_id}: 取得に失敗しました（HTTP {code}）")
        sys.exit(1)
    print(f"Saga {order_id}: {info.get('status')}（{info.get('sagaName')}）")
    code, detail = http(SAGA, f"/sagas/{order_id}/detail")
    if code != 200:
        print(f"  履歴を取得できません（HTTP {code}）")
        sys.exit(1)
    timeline = detail.get("timeline", [])
    print(f"  履歴 {len(timeline)} 件（古い順、時刻はUTC）")
    print("   # | 時刻         | 操作 | ステップ | 結果")
    for number, event in enumerate(timeline, 1):
        print(describe(number, event))


# タイムラインの type を、読み手向けの「操作」と「結果」に直す。
EVENT_LABELS = {
    "SAGA_STARTED": ("開始", "RUNNING"),
    "STEP_COMPLETED": ("実行", "成功"),
    "STEP_FAILED": ("実行", "失敗"),
    "SAGA_COMPENSATING": ("補償開始", "COMPENSATING"),
    "STEP_COMPENSATED": ("補償", "成功"),
    "SAGA_COMPLETED": ("終了", "COMPLETED"),
    "SAGA_COMPENSATED": ("終了", "COMPENSATED"),
    "SAGA_CLAIMED": ("引き取り", "再起動後のSagaが未完了の処理を再実行"),
}


def describe(number, event):
    action, result = EVENT_LABELS.get(event["type"], (event["type"], event.get("resultingStatus") or ""))
    clock = event["timestamp"][11:23]
    step = event.get("stepName") or "-"
    line = f"  {number:>2} | {clock} | {action} | {step} | {result}"
    if event.get("detail"):
        line += f"  ({event['detail'].split(': ')[-1][:90]})"
    return line


if __name__ == "__main__":
    command = sys.argv[1]
    stage = int(sys.argv[2])
    if command == "status":
        status(stage)
    elif command == "check":
        check(stage)
    elif command == "saga":
        saga_view(sys.argv[3])
