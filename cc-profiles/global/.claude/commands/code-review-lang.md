---
disable-model-invocation: true
---

# Code Review — 低命中語言條件段（附錄）

由 `/code-review` Step 3 引用。**命中對應 fingerprint 才 Read 本檔**，未命中不要讀、也不要憑印象套用其中任何檢查項（那是幻覺）。

段號沿用主檔：3.12–3.15 自主檔搬入（主檔留引用行），3.16+ 為本檔原有，與主檔的 3.11（shell）不重號。

---

### 3.12 [fw:laravel] / [lang:php] 條件檢查（**本段含強制 tool call，不可純推理**）

**A. 後門 / 鑑權繞過掃描（全 repo 掃，不限本次 diff）**——`crcheck` `[laravel]` 在這一段只查 `Route::any` / `withoutMiddleware` / 略過驗證（最多列 3 筆位置）、`cors.php`、CSRF `$except`（最多列 8 行）；測試後門（`test_only`、`debug_login`）、`config/auth.php`、nginx 設定，以及超過上限沒列出的位置，一律自己跑下列 grep。模型的工作是**逐筆判定「本次引入」vs「既有殘留」**，兩者都要列進報告。`crcheck` 未提供該區塊時自己跑：

```bash
grep -rnE 'Route::any|->withoutMiddleware|(mock|skip|bypass|fake)_?([Ss]ign|[Aa]uth|[Vv]erify)|test[_-]?only|debug[_-]?login' routes/ app/Http/
grep -rnE "'allowed_origins'\s*=>\s*\[\s*'\*'" config/cors.php ; grep -nE 'guard|driver|provider|hash' config/auth.php
grep -nA20 '\$except' app/Http/Middleware/VerifyCsrfToken.php ; ls nginx*.conf docker/nginx/*.conf 2>/dev/null | xargs -r grep -nE 'proxy_pass|location|auth_basic|allow|deny'
```

本次引入的 `Route::any` / `withoutMiddleware` / 略過簽章或身分驗證的函式（如 `skipAuth`）/ `allowed_origins: ['*']` / CSRF `$except` 新增項 = **🔴 無例外**（D2）；既有殘留 → 經 3.R 確認確有問題者照實際嚴重度分級並標 `[既有]`，處置依 `code-review.md`「嚴重度上限」②：所在檔本次有改到 → 必修；沒改到 → 列「既有待裁決」先問，另開 commit 清理；修不好或未修都不阻擋本次 commit；檔案不存在 → `crcheck` 印 `Skipped (檔案不存在)`，是不適用，照貼原文即可。

**B. 框架正確性**：新端點有 FormRequest / `validate()`，未驗證輸入直入 model = 🔴｜新端點有 policy / gate（只有 `auth` middleware 擋不住水平越權）= 🔴｜`DB::raw` / `whereRaw` 含變數拼接 = 🔴｜mass assignment `$fillable`/`$guarded`，**`$guarded = []` = 🔴**｜migration 可 rollback（有 `down()` 且真能還原）／queue job 冪等｜Eloquent N+1（`with()` 預載入）／`SELECT *` 過取｜改 config 後是否需 `config:clear` 並寫進 Impact 段｜PHP 通用：prepared statement 不做 string concat、`strict_types` 與 param/return type、`===` 避免 type juggling、`unserialize()` 不吃不可信輸入。

### 3.13–3.15 其餘條件段
- **3.13 `[lang:js]` `[lang:ts]`**：`any` / `as unknown as` 濫用／`==` 應改 `===`／async 缺 await（unhandled rejection）／React `useEffect` deps 完整與 cleanup／React key 穩定唯一（不用 array index）／Vue `defineProps` `defineEmits` 型別與 `v-for` key
- **3.14 `[lang:py]`**：mutable default arg（`def f(x=[])`）／bare `except:`／`with` context manager 管資源／type hint 完整性（若該專案使用 typing）
- **3.15 `[infra:docker]`**：多階段 build 縮 image／non-root user（`USER appuser`）／`HEALTHCHECK` 存在／base image pin 版本（不用 `latest`）／`.dockerignore` 排除 `.git` `node_modules` `.env`／**新增 `privileged: true`、`cap_add`、`ports: "0.0.0.0:3306:3306"`、掛載 docker.sock = 🔴**

### 3.16 [lang:go] 條件檢查（**本段含強制 tool call，不可純推理**）

**強制步驟**：reviewer 在 module 目錄帶 `GOTOOLCHAIN=local` 跑 `go vet ./...`、`go test ./...`、`staticcheck ./...`，三者輸出摘要寫進 findings；任一失敗至少列 🔴。因無網路 / 無 DB 而失敗的測試標「環境失敗」，以 `crcheck` 的 `go test` 結果為準。`staticcheck` 未安裝標 Skipped（不自動安裝）。任務寫明變更不可信 → 三者都不跑，列「⚠️ 未能驗證」。

- [ ] error 是否真的被檢查（不是 `_, _ = ...`）
- [ ] goroutine leak（缺 context cancel / channel close）
- [ ] `defer` 在 loop 內的累積問題
- [ ] interface 是否定義在 consumer 端
- [ ] error 以 `%w` 包裝且未被吞掉
- [ ] `context` 是否沿呼叫鏈傳遞並處理 `ctx.Done()`
- [ ] goroutine 是否有結束條件
- [ ] 共享狀態是否有鎖或 channel 保護
- [ ] `defer` 是否寫在 loop 內
- [ ] 資源 `Close` 是否檢查錯誤

### 3.17 [lang:rust] 條件檢查

- [ ] `unwrap()` / `expect()` 在非測試 code 出現 → 改 `?` 或顯式錯誤處理
- [ ] `panic!` 用在 library code（library 不該主動 panic）
- [ ] `unsafe` block：是否有 SAFETY: 註解說明不變式、是否真的必要
- [ ] ownership / lifetime：clone 濫用拖效能、`Rc<RefCell<T>>` 在 single-thread 內是否真有 shared mutability 需求
- [ ] `async` fn 在 sync context 被 block，或反之

### 3.18 [lang:ruby] [fw:rails] 條件檢查

- [ ] mass assignment：strong params（`params.require(:x).permit(...)`）有用
- [ ] N+1：`includes` / `preload` / `eager_load` 預載入
- [ ] callback 鏈過長（`before_save` / `after_commit` 互相觸發 → 不可預測）
- [ ] `find_each` / `in_batches` 處理大量 record
- [ ] migration `change` 方法是否 reversible（不可逆改用 `up` / `down`）

### 3.19 [lang:java] 條件檢查

- [ ] NPE 風險：返回 `Optional<T>` 而非 nullable，避免 `obj.method()` 前未 null 檢查
- [ ] resource：IO / JDBC connection 用 try-with-resources
- [ ] `equals()` / `hashCode()` 同步覆寫
- [ ] Stream API：terminal operation 有呼叫（無 terminal 整段 noop）
- [ ] 例外鏈：catch 後重拋是否帶 cause（`new XException(e)`）

### 3.20 [lang:kotlin] 條件檢查

- [ ] `!!` non-null assertion 濫用 → 改 `?:` / `let` / `requireNotNull` 帶訊息
- [ ] coroutine：`GlobalScope` 禁用，用結構化 scope（`viewModelScope` / `lifecycleScope`）
- [ ] `data class` copy 後 hashCode/equals 行為符合預期
- [ ] suspend 函式內呼阻塞 IO 改用 `withContext(Dispatchers.IO)`
- [ ] `lateinit` vs `by lazy` 選擇是否合理

### 3.21 [infra:terraform] 條件檢查

- [ ] backend 設 remote state（S3 / GCS）並啟用 state locking（DynamoDB lock 表）
- [ ] `count` vs `for_each`：動態資源用 `for_each`（避免重排序時整批 destroy）
- [ ] provider version pin（`required_version` + `required_providers`）
- [ ] 敏感變數 `sensitive = true`，禁明文寫進 .tfvars 進 git
- [ ] `lifecycle { prevent_destroy = true }` 用於不可恢復資源（DB / KMS key）

### 3.22 [infra:gha] (GitHub Actions) 條件檢查

- [ ] action 用 SHA pin（`uses: actions/checkout@a1b2c3...` 而非 `@v4`）— supply chain 防護
- [ ] `permissions:` 顯式宣告，預設用 `read-all` 然後對需要寫的 job 局部覆寫
- [ ] secrets 不出現在 `${{ }}` 直接拼進 shell（用 env 注入）
- [ ] PR from fork 觸發的 workflow 不直接拿 secrets（`pull_request_target` 慎用）
- [ ] timeout 設定（`timeout-minutes:`），避免卡死 job 吃用量

---

本檔所有 finding 一律套主檔 Step 3 的「finding 硬性要求」（重現指令 + 貼輸出）與分級判準 D1–D7。
