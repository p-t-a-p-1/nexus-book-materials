package demo.loan;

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
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.time.Instant;
import java.util.*;
import java.util.concurrent.Executors;

/**
 * 貸出サービス。namespace "loan" の loans テーブルを所有し、グローバルトランザクションを始める側。
 * 備品カタログの更新（別サービス）と貸出記録の追加（このサービス）を、一つのトランザクションで確定する。
 */
public class LoanService {
  static final String NS = "loan", TABLE = "loans";
  static final ObjectMapper JSON = new ObjectMapper();

  // 再試行の方針: ScalarDBの競合（別のトランザクションと同時に同じ行を更新した）は、
  // 公式ガイドに沿ってトランザクション全体を最初からやり直す。最大3回、少し待ってから。
  // やり直すと備品は貸出中に見えるので、通常は「すでに貸出中」(409) で終わる。
  // 備品がすでに貸出中のとき、3回やり直しても競合が続くとき: 再試行せず409を返す。
  static final int MAX_ATTEMPTS = 3;

  final GlobalTransactionManager manager;
  final HttpClient http = HttpClient.newHttpClient();
  final String catalogUrl = env("CATALOG_URL", "http://catalog:8080");

  LoanService(GlobalTransactionManager manager) {
    this.manager = manager;
  }

  public static void main(String[] args) throws Exception {
    String config = env("SCALARDB_CONFIG", "/config/client.properties");
    GlobalTransactionManager manager = TransactionFactory.create(config).getGlobalTransactionManager();
    start(manager, Integer.parseInt(env("PORT", "8080")));
  }

  public static HttpServer start(GlobalTransactionManager manager, int port) throws Exception {
    LoanService service = new LoanService(manager);
    HttpServer server = HttpServer.create(new InetSocketAddress(port), 0);
    server.createContext("/", service::handle);
    server.setExecutor(Executors.newFixedThreadPool(16));
    server.start();
    System.out.println("loan listening on " + port);
    return server;
  }

  // ---- HTTP ルーティング ------------------------------------------------

  void handle(HttpExchange ex) throws IOException {
    try {
      String method = ex.getRequestMethod();
      String[] p = ex.getRequestURI().getPath().replaceAll("^/|/$", "").split("/");
      if (method.equals("GET") && p.length == 1 && p[0].equals("health")) {
        reply(ex, 200, Map.of("status", "ok"));
      } else if (method.equals("GET") && path(p, "api", "loans")) {
        reply(ex, 200, listLoans());
      } else if (method.equals("GET") && path(p, "api", "loans", null)) {
        Map<String, Object> loan = findLoan(p[2]);
        if (loan == null) reply(ex, 404, Map.of("error", "not found"));
        else reply(ex, 200, loan);
      } else if (method.equals("POST") && path(p, "api", "loans")) {
        JsonNode body = JSON.readTree(ex.getRequestBody());
        String fault = ex.getRequestHeaders().getFirst("X-Demo-Fault"); // 教材用の故障注入
        if (fault == null) fault = body.path("fault").asText(null);
        String loanId = body.path("loanId").asText("");
        if (loanId.isBlank()) loanId = "loan-" + UUID.randomUUID().toString().substring(0, 8);
        String equipmentId = body.path("equipmentId").asText("");
        String borrower = body.path("borrower").asText("");
        if (equipmentId.isBlank() || borrower.isBlank()) {
          reply(ex, 400, Map.of("error", "equipmentId and borrower are required"));
        } else {
          Reply r = createLoan(loanId, equipmentId, borrower, fault);
          reply(ex, r.status, r.body);
        }
      } else if (method.equals("POST") && path(p, "internal", "demo", "reset")) {
        resetLoans(); // 教材用: 貸出記録をすべて消す（lab.sh check が使う）
        reply(ex, 200, Map.of("reset", true));
      } else {
        reply(ex, 404, Map.of("error", "not found"));
      }
    } catch (Exception e) {
      e.printStackTrace();
      reply(ex, 500, Map.of("error", "internal error"));
    }
  }

  // ---- 貸出の作成（グローバルトランザクション）--------------------------------

  record Reply(int status, Object body) {}

  /** 競合のときだけ全体をやり直す。それ以外の結果はそのまま返す。 */
  Reply createLoan(String loanId, String equipmentId, String borrower, String fault) {
    for (int attempt = 1; ; attempt++) {
      try {
        return attemptLoan(loanId, equipmentId, borrower, fault);
      } catch (RetryableConflict | CrudConflictException | CommitConflictException | TransactionNotFoundException e) {
        if (attempt >= MAX_ATTEMPTS) {
          return new Reply(409, Map.of("error", "conflict; please retry"));
        }
        sleep(50L * attempt);
      } catch (UnknownTransactionStatusException e) {
        // コミット結果が分からない。ロールバックせず、貸出記録を確認してもらう
        return new Reply(503, Map.of("error", "transaction status unknown; check loan " + loanId));
      } catch (Exception e) {
        e.printStackTrace();
        return new Reply(500, Map.of("error", "loan failed; rolled back"));
      }
    }
  }

  static class RetryableConflict extends Exception {}

  static class DemoFault extends RuntimeException {
    DemoFault(String point) {
      super("demo fault injected: " + point);
    }
  }

  Reply attemptLoan(String loanId, String equipmentId, String borrower, String fault) throws Exception {
    GlobalTransaction global = null;
    BranchTransaction branch = null;
    boolean commitAttempted = false;
    try {
      // 【トランザクション境界 1】グローバルトランザクションを始める。この ID を他サービスに渡す
      global = manager.begin();
      // GlobalTransaction 自体は読み書きできないので、このサービスも自分のブランチを開く
      branch = manager.beginBranch(global.getId());

      // 【別サービスの更新】備品カタログへ、同じトランザクション ID で貸出を依頼する
      Reply catalog = callCatalog(global.getId(), equipmentId, loanId);
      if (catalog.status == 409 && catalog.body instanceof Map<?, ?> m && Boolean.TRUE.equals(m.get("retry"))) {
        throw new RetryableConflict();
      }
      if (catalog.status != 200) {
        // 貸出中(409)や該当なし(404)。何も確定せず、finally で全体をロールバックする
        return new Reply(catalog.status, catalog.body);
      }
      if ("after-catalog".equals(fault)) throw new DemoFault(fault); // 教材用: カタログ更新のあとに失敗

      // 【自サービスの更新】貸出記録を追加する
      String createdAt = Instant.now().toString();
      branch.insert(
          Insert.newBuilder().namespace(NS).table(TABLE)
              .partitionKey(Key.ofText("loan_id", loanId))
              .textValue("equipment_id", equipmentId)
              .textValue("borrower", borrower)
              .textValue("status", "ACTIVE")
              .textValue("created_at", createdAt)
              .build());
      branch.end(BranchTransaction.Status.SUCCESS);
      if ("after-insert".equals(fault)) throw new DemoFault(fault); // 教材用: 自分の記録を書いたあとに失敗

      // 【トランザクション境界 2】すべてのブランチが SUCCESS で終わったので、全体を確定する
      commitAttempted = true;
      global.commit();
      return new Reply(201, loanMap(loanId, equipmentId, borrower, "ACTIVE", createdAt));
    } catch (UnknownTransactionStatusException e) {
      commitAttempted = true; // 結果不明のときはロールバックしない
      throw e;
    } finally {
      if (!commitAttempted) abort(branch, global);
    }
  }

  /** 失敗時の後始末: 自分のブランチを FAILURE で閉じ、全体をロールバックする。どちらも元の失敗を隠さない。 */
  static void abort(BranchTransaction branch, GlobalTransaction global) {
    if (branch != null) {
      try {
        branch.end(BranchTransaction.Status.FAILURE);
      } catch (Exception ignored) {
      }
    }
    if (global != null) {
      try {
        global.rollback();
      } catch (Exception ignored) {
      }
    }
  }

  Reply callCatalog(String globalTxId, String equipmentId, String loanId) throws Exception {
    String body = JSON.writeValueAsString(Map.of("globalTransactionId", globalTxId, "loanId", loanId));
    HttpRequest request =
        HttpRequest.newBuilder(URI.create(catalogUrl + "/internal/equipment/" + equipmentId + "/checkout"))
            .timeout(Duration.ofSeconds(10))
            .header("Content-Type", "application/json")
            .POST(HttpRequest.BodyPublishers.ofString(body))
            .build();
    HttpResponse<String> response = http.send(request, HttpResponse.BodyHandlers.ofString());
    return new Reply(response.statusCode(), JSON.readValue(response.body(), Map.class));
  }

  // ---- 読み取りと初期化 -----------------------------------------------------

  List<Map<String, Object>> listLoans() throws Exception {
    return inTransaction(branch -> {
      List<Map<String, Object>> loans = new ArrayList<>();
      for (Result r : branch.scan(Scan.newBuilder().namespace(NS).table(TABLE).all().build())) {
        loans.add(toMap(r));
      }
      loans.sort(Comparator.comparing(m -> (String) m.get("loanId")));
      return loans;
    });
  }

  Map<String, Object> findLoan(String loanId) throws Exception {
    return inTransaction(branch ->
        branch.get(Get.newBuilder().namespace(NS).table(TABLE).partitionKey(Key.ofText("loan_id", loanId)).build())
            .map(LoanService::toMap).orElse(null));
  }

  void resetLoans() throws Exception {
    inTransaction(branch -> {
      for (Result r : branch.scan(Scan.newBuilder().namespace(NS).table(TABLE).all().build())) {
        branch.delete(
            Delete.newBuilder().namespace(NS).table(TABLE)
                .partitionKey(Key.ofText("loan_id", r.getText("loan_id"))).build());
      }
      return null;
    });
  }

  interface Work<T> {
    T run(BranchTransaction branch) throws Exception;
  }

  /** このサービスだけで完結する処理（他サービスを呼ばない）。 */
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
        abort(branch, global);
        if (attempt >= MAX_ATTEMPTS) throw e;
      } catch (Exception e) {
        abort(branch, global);
        throw e;
      }
    }
  }

  // ---- 小さな部品 -----------------------------------------------------------

  static Map<String, Object> loanMap(String loanId, String equipmentId, String borrower, String status, String createdAt) {
    Map<String, Object> m = new LinkedHashMap<>();
    m.put("loanId", loanId);
    m.put("equipmentId", equipmentId);
    m.put("borrower", borrower);
    m.put("status", status);
    m.put("createdAt", createdAt);
    return m;
  }

  static Map<String, Object> toMap(Result r) {
    return loanMap(r.getText("loan_id"), r.getText("equipment_id"), r.getText("borrower"),
        r.getText("status"), r.getText("created_at"));
  }

  static boolean path(String[] actual, String... expected) {
    if (actual.length != expected.length) return false;
    for (int i = 0; i < actual.length; i++) {
      if (expected[i] != null && !expected[i].equals(actual[i])) return false;
    }
    return true;
  }

  static void sleep(long millis) {
    try {
      Thread.sleep(millis);
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
    }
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
