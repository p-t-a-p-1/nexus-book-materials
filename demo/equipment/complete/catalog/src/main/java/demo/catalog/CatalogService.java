package demo.catalog;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.scalar.db.api.*;
import com.scalar.db.exception.transaction.*;
import com.scalar.db.io.Key;
import com.scalar.db.service.TransactionFactory;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.*;
import java.util.concurrent.Executors;

/**
 * 備品カタログサービス。namespace "catalog" の equipment テーブルだけを所有する。
 * 貸出サービスから呼ばれる checkout は、貸出サービスが始めたグローバルトランザクションの
 * 「ブランチ」として動く。commit / rollback は呼び出し側の仕事で、このサービスは行わない。
 */
public class CatalogService {
  static final String NS = "catalog", TABLE = "equipment";
  static final ObjectMapper JSON = new ObjectMapper();
  static final int MAX_ATTEMPTS = 3;

  final GlobalTransactionManager manager;

  CatalogService(GlobalTransactionManager manager) {
    this.manager = manager;
  }

  public static void main(String[] args) throws Exception {
    // transaction_manager=cluster の設定ファイルから、グローバルトランザクション用の管理オブジェクトを得る
    String config = env("SCALARDB_CONFIG", "/config/client.properties");
    GlobalTransactionManager manager = TransactionFactory.create(config).getGlobalTransactionManager();
    start(manager, Integer.parseInt(env("PORT", "8080")));
  }

  /** HTTPサーバーを起動する。manager は本番ではCluster用、開発確認では別実装が渡される。 */
  public static HttpServer start(GlobalTransactionManager manager, int port) throws Exception {
    CatalogService service = new CatalogService(manager);
    service.seed(false);
    HttpServer server = HttpServer.create(new InetSocketAddress(port), 0);
    server.createContext("/", service::handle);
    server.setExecutor(Executors.newFixedThreadPool(16));
    server.start();
    System.out.println("catalog listening on " + port);
    return server;
  }

  // ---- HTTP ルーティング ------------------------------------------------

  void handle(HttpExchange ex) throws IOException {
    try {
      String method = ex.getRequestMethod();
      String[] p = ex.getRequestURI().getPath().replaceAll("^/|/$", "").split("/");
      String query = Optional.ofNullable(ex.getRequestURI().getQuery()).orElse("");
      if (method.equals("GET") && p.length == 1 && p[0].equals("health")) {
        reply(ex, 200, Map.of("status", "ok"));
      } else if (method.equals("GET") && path(p, "api", "equipment")) {
        if (query.contains("scenario=empty")) reply(ex, 200, List.of()); // 教材用: 空の一覧
        else if (query.contains("scenario=error")) reply(ex, 503, Map.of("error", "equipment unavailable")); // 教材用: 取得失敗
        else reply(ex, 200, list());
      } else if (method.equals("GET") && path(p, "api", "equipment", null)) {
        Map<String, Object> item = find(p[2]);
        if (item == null) reply(ex, 404, Map.of("error", "not found"));
        else reply(ex, 200, item);
      } else if (method.equals("POST") && path(p, "internal", "equipment", null, "checkout")) {
        JsonNode body = JSON.readTree(ex.getRequestBody());
        checkout(ex, p[2], body.path("globalTransactionId").asText(), body.path("loanId").asText());
      } else if (method.equals("POST") && path(p, "internal", "demo", "reset")) {
        seed(true); // 教材用: 初期状態へ戻す（lab.sh check が使う）
        reply(ex, 200, Map.of("reset", true));
      } else {
        reply(ex, 404, Map.of("error", "not found"));
      }
    } catch (Exception e) {
      e.printStackTrace();
      reply(ex, 500, Map.of("error", "internal error"));
    }
  }

  // ---- 貸出サービスから呼ばれるブランチ処理 ---------------------------------

  void checkout(HttpExchange ex, String equipmentId, String globalTxId, String loanId) throws IOException {
    BranchTransaction branch = null;
    try {
      // 【トランザクション境界】貸出サービスが始めたグローバルトランザクションに、ブランチとして参加する
      branch = manager.beginBranch(globalTxId);
      Optional<Result> row = branch.get(getOf(equipmentId));
      if (row.isEmpty()) {
        endFailure(branch);
        reply(ex, 404, Map.of("error", "not found"));
        return;
      }
      if (!"available".equals(row.get().getText("status"))) {
        // 貸出中なら何も書かず、ブランチを「失敗」で閉じる。呼び出し側は全体をロールバックする
        endFailure(branch);
        reply(ex, 409, Map.of("error", "already checked out"));
        return;
      }
      branch.update(
          Update.newBuilder().namespace(NS).table(TABLE)
              .partitionKey(Key.ofText("equipment_id", equipmentId))
              .textValue("status", "checked_out")
              .textValue("current_loan_id", loanId)
              .build());
      // 【トランザクション境界】このサービスの作業は終わり。コミットは呼び出し側が全ブランチの終了後に行う
      branch.end(BranchTransaction.Status.SUCCESS);
      reply(ex, 200, Map.of("equipmentId", equipmentId, "status", "checked_out"));
    } catch (CrudConflictException | TransactionNotFoundException e) {
      // 同時更新の競合。呼び出し側は最初からやり直せる（retry=true）
      endFailure(branch);
      reply(ex, 409, Map.of("error", "conflict", "retry", true));
    } catch (Exception e) {
      endFailure(branch);
      e.printStackTrace();
      reply(ex, 500, Map.of("error", "checkout failed"));
    }
  }

  /** どの経路でも、開始したブランチは必ず end で閉じる（公式の規則）。失敗しても元の例外は隠さない。 */
  static void endFailure(BranchTransaction branch) {
    if (branch == null) return;
    try {
      branch.end(BranchTransaction.Status.FAILURE);
    } catch (Exception ignored) {
      // グローバルトランザクション側がロールバックするため、ここでは何もしない
    }
  }

  // ---- 読み取りと初期データ -------------------------------------------------

  List<Map<String, Object>> list() throws Exception {
    return inTransaction(branch -> {
      List<Map<String, Object>> items = new ArrayList<>();
      for (Result r : branch.scan(Scan.newBuilder().namespace(NS).table(TABLE).all().build())) {
        items.add(toMap(r));
      }
      items.sort(Comparator.comparing(m -> (String) m.get("id")));
      return items;
    });
  }

  Map<String, Object> find(String id) throws Exception {
    return inTransaction(branch -> branch.get(getOf(id)).map(CatalogService::toMap).orElse(null));
  }

  /** equipment.json から初期データを入れる。reset=false は空のときだけ、true は必ず初期状態へ戻す。 */
  void seed(boolean reset) throws Exception {
    JsonNode items = JSON.readTree(Files.readString(Path.of(env("SEED_FILE", "/app/equipment.json"))));
    for (int attempt = 1; ; attempt++) {
      try {
        inTransaction(branch -> {
          boolean empty = branch.scan(Scan.newBuilder().namespace(NS).table(TABLE).all().build()).isEmpty();
          if (!empty && !reset) return null;
          for (JsonNode item : items) {
            branch.upsert(
                Upsert.newBuilder().namespace(NS).table(TABLE)
                    .partitionKey(Key.ofText("equipment_id", item.get("id").asText()))
                    .textValue("name", item.get("name").asText())
                    .textValue("category", item.get("category").asText())
                    .textValue("status", item.get("status").asText())
                    .textValue("current_loan_id", null)
                    .build());
          }
          return null;
        });
        return;
      } catch (Exception e) {
        if (attempt >= 10) throw e;
        System.err.println("seed retry " + attempt + ": " + e);
        Thread.sleep(2000);
      }
    }
  }

  interface Work<T> {
    T run(BranchTransaction branch) throws Exception;
  }

  /** このサービスだけで完結する処理。グローバルトランザクションを始め、自分のブランチで実行し、コミットする。 */
  <T> T inTransaction(Work<T> work) throws Exception {
    for (int attempt = 1; ; attempt++) {
      GlobalTransaction global = null;
      BranchTransaction branch = null;
      try {
        global = manager.begin();
        branch = manager.beginBranch(global.getId());
        T result = work.run(branch);
        branch.end(BranchTransaction.Status.SUCCESS);
        global.commit();
        return result;
      } catch (CrudConflictException | CommitConflictException | TransactionNotFoundException e) {
        endFailure(branch);
        rollback(global);
        if (attempt >= MAX_ATTEMPTS) throw e; // 競合は最初からやり直す。回数を超えたら呼び出し側へ
      } catch (Exception e) {
        endFailure(branch);
        rollback(global);
        throw e;
      }
    }
  }

  static void rollback(GlobalTransaction global) {
    if (global == null) return;
    try {
      global.rollback();
    } catch (Exception ignored) {
    }
  }

  // ---- 小さな部品 -----------------------------------------------------------

  static Get getOf(String id) {
    return Get.newBuilder().namespace(NS).table(TABLE).partitionKey(Key.ofText("equipment_id", id)).build();
  }

  static Map<String, Object> toMap(Result r) {
    Map<String, Object> m = new LinkedHashMap<>();
    m.put("id", r.getText("equipment_id"));
    m.put("name", r.getText("name"));
    m.put("category", r.getText("category"));
    m.put("status", r.getText("status"));
    m.put("currentLoanId", r.isNull("current_loan_id") ? null : r.getText("current_loan_id"));
    return m;
  }

  /** パスの各要素を比較する。期待値が null の位置は何でも一致する。 */
  static boolean path(String[] actual, String... expected) {
    if (actual.length != expected.length) return false;
    for (int i = 0; i < actual.length; i++) {
      if (expected[i] != null && !expected[i].equals(actual[i])) return false;
    }
    return true;
  }

  static void reply(HttpExchange ex, int status, Object body) throws IOException {
    byte[] bytes = JSON.writeValueAsString(body).getBytes(StandardCharsets.UTF_8);
    ex.getResponseHeaders().set("Content-Type", "application/json; charset=utf-8");
    ex.sendResponseHeaders(status, bytes.length);
    ex.getResponseBody().write(bytes);
    ex.close();
  }

  static String env(String name, String fallback) {
    String v = System.getenv(name);
    return v == null || v.isBlank() ? fallback : v;
  }
}
