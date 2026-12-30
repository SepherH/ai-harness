# Code Review

對當前 git repo 的未提交變更（或指定 scope）執行深度審查，通過並取得**明確授權**後產出高品質 Conventional Commit。定位是 **commit 前最後一道防線**：每個「通過」都要有指令輸出支撐，沒有工具動作的維度只能進「⚠️ 未能驗證」，不得寫成「✅ 通過」。

**前置工具**：`whereami`、`crcheck`、`crgate`、`mutcheck`、`fixturecheck` 由 ai-harness 提供；找不到這些工具時，請使用者先在 `~/.zshrc` 載入 ai-harness 的 `claude_start.sh`、從新的終端機重開 Claude Code（登入 shell 不是 zsh 時，另加 `export CLAUDE_CODE_SHELL=$(command -v zsh)`，並先執行 `zsh` 再啟動 `claude`），然後停止。文中「同目錄」與「本命令檔」的目錄是 `${AI_HARNESS_ROOT}/cc-profiles/global/.claude/commands/`，交給 reviewer 時寫展開後的絕對路徑。
**審別人的程式**：`crcheck` 會執行被審專案的 Go 測試等程式；預設視為使用者自己的變更，照常執行、不另外問。對話提到、或有跡象顯示變更來自不信任的人（套用外來 patch、正在 merge 陌生人的分支）→ 本命令與 `/review-fix` 所有 `crcheck` 與 `crgate` 指令前都加 `CRCHECK_NO_EXEC=1`，也不跑它的測試與 `mutcheck`，未跑的列「⚠️ 未能驗證」；派 reviewer 時在任務寫明「變更不可信，不執行被審程式」。有跡象但不確定 → 先問使用者（`--unattended` 視為不可信）。

| Step | 動作 | 預期 tool call | 預期輸出形式 |
|---|---|---|---|
| 0 | 鎖定 git repo + RUN_ID | `whereami`（fallback `pwd && git rev-parse --show-toplevel`）+ 印 `RUN_ID=` | repo 狀態原文 + `RUN_ID=…` |
| 2 ① | 收集變更（**只拉 stat**） | 並行 status / untracked / `--stat` / `--numstat` / log | stat + untracked 清單 |
| 2.5 | **機械前檢 + 偵測語言** | **一次 `crcheck`** | 固定格式區塊；`Detected:` 定條件段，FAIL 行直接成 🔴 |
| 2.8 | 規模分流 | 扣排除樣式後 >10 檔或 >500 行 → Read 附錄（同質批次整體派一個 reviewer 依附錄同質批次法審／非同質分組派 `opus-reviewer`） | 分組清單 + agent 回報 + 核對 |
| 2.9 | 獨立審查（每次必走） | 整體（2.8 已分組則各組）派全新 `opus-reviewer` | 報告 + 核對 |
| 2.11 | 送審紀錄 | 派審前 `crgate capture`、讀回後 `crgate reviewed` | `RUN= … DIFF=` + 各筆完整編號 |
| 3 | 跑審查維度 | Read（被改函式範圍）/ grep caller / 重現指令 | 🔴/🟡/🔵 finding，每筆含重現指令 + 輸出 |
| 3.FP | 已知誤報比對 | fingerprint + 比對清單 | 命中者移出，計 N |
| 3.R | 自我反駁 pass | 純推理 | 每筆 🔴/🟡 的四問答案 + 已排除清單 |
| 3.99 | fast-path（可選） | 讀 `crcheck` 結尾 | `Fast-path: …` 一行 |
| 4 | 出報告 | 純文字輸出 | 「═══ Code Review 報告 ═══」區塊 |
| 5 | finding 處置確認 | 文字提示等回覆（`--unattended` 免問） | 四選一（修必修項 / 全部修 / 忽略 / 取消）＋誤報指認 — **不是** commit 授權 |
| 5.5 | 自查修復閉環 | 先驗（不符標 `[refuted]`）+ Edit + 重跑重現指令 + `crcheck` + snapshot 比對 | 每筆前後輸出對照（未翻轉依 5.5 ⑤ 處置表） |
| 6 | 產 commit message | Read `code-review-commit.md` + 6.4 self-lint | `<type>(<scope>): <why-subject>` + body |
| 6.5 | **commit 授權 gate** | `crgate snap --run` + 輸出預覽後**停止** | `git add` 清單 + 未納入清單 + message 全文 |
| 7 | 執行 commit | 照附錄 `git add <files> && git commit` | `git log -1 --stat` 驗證 |
| 收尾 | 印一行結果 | 純文字輸出 | `結果：<hash 或未 commit>｜🔴 N｜🟡 N｜報告：<路徑>` |

**鐵律**（純指向，正文為準）：abort → Step 0 Hard rule、收尾｜`crcheck` FAIL / 跑不動 → 2.5｜Skipped → 2.5｜commit 授權 → 6.5｜`--no-commit` → Step 4 處置｜`--unattended` → 5、5.5 ⑤⑥、3.99｜flag 仲裁 → 參數規則。

## 使用方式

```bash
/code-review                  # review 當前目錄全部變更；@path 可限定 scope（多個並列）
/code-review --staged         # 只看已 stage 的變更
/code-review --no-commit      # 跑到 Step 4 報告即停；--full-report 則禁用 fast-path 走完整 Step 4
/code-review --unattended     # 無人值守：Step 5 免問直接修，5.5 兩輪未翻轉不停下（見 Step 5 / 5.5）
/review-fix [--commit|--push|--fix-only]   # 紅燈與黃燈重要級必修（含既有問題），修到零必修項為止，commit/push 於開頭一次授權，見 review-fix.md
/code-review --with-pr-draft  # 附帶產出 PR description（見 `code-review-appendix.md`「進階 opt-in」E）
```

**參數規則**：`@path` 一律當 scope filter；`--staged` `--no-commit` `--full-report` `--independent` `--with-pr-draft` `--unattended` 為全部合法 flag（**無帶值 flag**；`--independent` 已是預設，帶不帶同效）；不接受 dir 名作位置參數（要切目錄先 `cd`）。**覆寫總則**：預設行為都可在對話直接說（「強制檢 3.5」「忽略 [fw:vue]」「跑測試」），flag 只是備援。`--unattended` 與 `--no-commit` 同時帶 → `--no-commit` 優先（更保守，不動任何檔）。

## Step 0 — 鎖定 git repo（強制第一步）

**第一個 tool call 必須是 `whereami`**（執行失敗則 fallback `pwd && git rev-parse --show-toplevel && git status -sb`），**同一 call 尾端加 `echo "RUN_ID=$(date +%Y%m%d%H%M%S)"`，並以 `for t in whereami crcheck crgate mutcheck fixturecheck; do command -v "$t" >/dev/null || echo "缺少 $t"; done; echo "CC_LOG_DIR=${CC_LOG_DIR:-缺少}"; echo "AI_HARNESS_ROOT=${AI_HARNESS_ROOT:-缺少}"` 檢查前置工具（印出「缺少」→ 依開頭「前置工具」停止）**，輸出原文回貼給用戶。`RUN_ID` 記字面值（2.11 送審紀錄與 5.5 snapshot 用，變數不跨 Bash call）；**呼叫端已給 `RUN_ID` → 沿用，不另產生**（policy 與未結編號清單同樣沿用呼叫端給的）。
**Hard rule（違反必須 abort）**：① 不在 git repo → abort，提示「請先 cd 到 git repo 再呼叫」｜② PWD ≠ repo root：有 `@path` 且都落在 PWD 子樹內 → 繼續，否則列衝突請用戶裁決，**禁止自動 cd**｜③ 偵測到 **submodule pointer 變更**而非實際內容變更 → 提示 `cd` 進該 submodule 重跑，**拒絕**在 superproject root 對 pointer 做內容 review｜④ detached HEAD / rebase / merge / cherry-pick 中 → 警告非常態 commit 時機，問是否真要繼續。

## Step 2 — 收集變更（先 stat → 分流 → 交 reviewer）

① **先只拉 stat**（**禁止**先拉 `-U15`：大 diff 會在分流前爆 context）：

```bash
git status --porcelain                          # 完整狀態含 untracked
git ls-files --others --exclude-standard        # 未被 .gitignore 排除的 untracked
git diff --staged --stat && git diff --stat && git log --oneline -10   # 含 commit 風格
git diff --staged --numstat -M && git diff --numstat -M   # 2.8 計數用
```

② 跑 Step 2.5 `crcheck`，再依 Step 2.8 判定是否分組。
③ **主 loop 不拉完整 diff**，只把整體 scope（2.8 fan-out 時為分組檔案集）交給 reviewer；reviewer 審的完整 diff **不排除任何檔**（2.8 排除樣式只用於計數）｜同質批次 → 仍整體派一個 reviewer，由 reviewer 依附錄同質批次法審（outlier 全讀＋抽樣），主 loop 不自審。

有 `@path` 時把 stat 與 diff 都限縮到 scope。
**暫存區對齊檢查（所有模式，任何修復之前）**：commit 會提交整個 index，與審查範圍不一致時沒審過的內容會被 commit → 跑 `crgate check [--staged] [-- <@path 各路徑>]`（帶 `--staged` / `@path` 時照帶；路徑逐一列實際路徑，不寫萬用字元）。rc 0 → 續行｜rc 3 → 停下，原文列出 `INDEX …` 行，請用戶補 stage、取消 stage，或改用能涵蓋它的範圍；`--unattended` → 停止並回報（無 `FINAL:` 行）；`--no-commit` 只警告不停、`/review-fix --fix-only` 照停｜rc 2 → 停下回報

**Untracked 處理（hard rule）**：① 逐一列給用戶並問「哪些納入本次 commit」，**不得自行決定**（`--unattended` 不問，依 Step 5 該段）｜② 納入者 → 只把清單交 2.9 reviewer，由 reviewer **`Read` 全檔**跑完整 Step 3（主 loop 不讀；新檔沒有 diff，只能全文審，這是敏感內容最易漏的入口）｜③ 未納入者 → 檢查本次 diff 是否 `source`/`require`/`import`/`include` 了它，有引用卻不納入 = **🔴 commit 不完整**｜④ 檔名命中敏感檔（清單見 3.9）→ **🔴 拒絕納入**，即使用戶要求也先確認 `.gitignore` 是否漏設。

**Context 擴大（hard rule）**：符合任一就必須 Read 原始碼，不能只看 diff —— 單檔改 ≥30 行 ／ ≥3 個 hunk ／ 改了函式簽名或常數語意 ／ 改動落在 `if`-`case` 分支內 ／ shell 改到函式定義。檔案 ≤400 行 → Read 全檔；**>400 行 → 只 Read 被改函式範圍**（照 `crcheck` `[funcs]` 給的行號 `sed -n 'a,bp'`）。改到符號名 / 欄位語意 → `grep -rn '<symbol>' <repo>` 貼**完整**輸出；**禁止 `| head` 截斷**，先 `wc -l` 確認筆數再決定分批。

## Step 2.5 — 機械前檢 `crcheck`（一次 Bash call，<2s）

`crcheck`（或 `crcheck --staged` / `crcheck @path...`，沿用本次 flag 與 scope；有納入的 untracked → 另跑一次 `crcheck @<納入各檔>`，逐檔指名才會檢查內容）。輸出**原文貼進報告**，逐行解讀：

| 輸出行 | 處置 |
|---|---|
| `Detected:` | 已統計 changed files 副檔名 + shebang + fingerprint 檔，**不自己 `ls` 猜**；依下方對照表決定套哪些 conditional 段 |
| `[scope]` WARN | 指定範圍沒有任何變更，等於沒檢查：先核對路徑並改正重跑；確實沒有變更（例 `/review-fix --loop` 第 2 輪起上一輪已 commit）→ 不算 🟡 |
| `Untracked: N → <path>` | 進 Step 2 的 untracked 處理流程 |
| `[funcs]` 被改函式與行號區間 | Step 2「Context 擴大」照此範圍 Read，不整檔讀 |
| `[batch]` 同 pattern 批次變更 + 逐檔 diff stat | **stat 離群檔（行數異於眾數）由 reviewer 必 Read 全檔**（附錄同質批次法 ①）；離群未解釋 = 🔴（批次變更漏改一檔時就會長這樣） |
| `[risk]` 高風險 pattern 命中 | 逐筆判定是否本次引入；命中即 **fast-path DISABLED** |
| `[project]` 專案硬規則 | 違反 = 🔴（判準 D7），語意項見 3.0.5 |
| `[laravel]` 後門/鑑權 grep 結果 | 見 3.12 A 段（`code-review-lang.md`），模型判「本次引入 vs 既有殘留」，並補跑該段列的其餘 grep |
| `[syntax]` `[secret]` `[conflict]` `[debug]` `[lang:go]` 等檢查區塊 | `FAIL` = 🔴（D4/D3）／`WARN` = 🟡；`[syntax]` 的 Python / JS WARN 由 reviewer 讀檔確認：不是語言版本較新或需要轉譯造成的，就是 🔴 D4；JSON WARN 由 reviewer 確認讀它的程式接受該寫法，不接受 = 🔴 D4；`[debug]`、`[laravel]` 的 WARN 依 3.9、3.12 判讀，符合 🔴 條件就是 🔴（這幾類都不適用「不重報」）／`Skipped — 未檢查：<原因>`（該查卻沒查到，任何區塊都適用）照抄進報告「⚠️ 未能驗證」／`Skipped (<原因>)`、「無需檢查」是不適用，不列 |
| overlay 行（`overlay: <repo>/.claude/code-review.local.md`） | 該 repo 有專屬高風險路徑 / 容器 php runtime / 測試提示；命中高風險路徑時**禁止 fast-path** |
| 結尾 `═══ N FAIL / M WARN / fast-path: YES\|NO ═══` | `NO` → 一律走完整 Step 4 |

**FAIL 行不需模型判斷，直接寫成 🔴**（重現指令即該行指令本身）。變更含 Go（`.go` / `go.mod` / `go.sum`）時 `crcheck` 依最近 `go.mod` 分 module 跑 gofmt / vet / build / test（cgo 可用時加 `-race`），任一 FAIL = 🔴 且阻擋 Step 6.5 commit；**Go 審查底線不得低於本流程，不得只做推理審查**。`semgrep` 要連網取得規則，預設不跑；使用者設 `CRCHECK_SEMGREP=1` 且已安裝才跑，結果在 `[semgrep]` 區塊，沒開啟不列入「未能驗證」。
`crcheck` 執行失敗 → 印出錯誤原文，**手動跑對應指令降級**（`zsh -n` / `docker compose config -q` / `jq -e` / `git diff --check` / secret grep），並在報告註記「crcheck 不可用，機械檢查為手動降級版」，**不得靜默跳過整個 Step 2.5**。**測試預設不跑**（Go 例外：Go 閘門一律實跑 `go test`）：`crcheck` 只列涵蓋本次改動的測試檔名與建議指令，用戶說「跑測試」才跑，pass/fail 數字寫進報告。

**`Detected:` → 條件段**（3.12 以後在 `code-review-lang.md`）：

| Fingerprint | conditional 段 |
|---|---|
| changed files 含 `*.sh` `*.zsh` `*.bash`，或 shebang `#!/bin/zsh\|bash\|sh` | `[lang:shell]`（shebang zsh → 再套 `[lang:zsh]`）→ 3.11 |
| `composer.json`（含 `laravel/framework` → `[fw:laravel]`） | `[lang:php]` `[fw:laravel]` → 3.12 |
| `package.json`（含 `vue`/`react`/`svelte`/`next` → 對應 fw；看 tsconfig.json） | `[lang:js]` `[lang:ts]` → 3.13 |
| `requirements.txt` / `pyproject.toml` / `setup.py` | `[lang:py]` → 3.14 |
| `Dockerfile` / `docker-compose*.yml` | `[infra:docker]` → 3.15 |
| `go.mod` / `Cargo.toml` / `Gemfile` / `pom.xml` / `build.gradle` / `*.tf` / `.github/workflows/*.yml` | `[lang:go]` `[lang:rust]` `[lang:ruby]` `[lang:java]` `[lang:kotlin]` `[infra:terraform]` `[infra:gha]` → 見 `code-review-lang.md` |

**Skipped 行的唯一用途**：只對 fingerprint **命中但本次刻意不跑**的段印 `Skipped: [fw:laravel] (用戶指定略過)`。未命中的語言不印 Skipped（灌水）、不套其檢查項。

## Step 2.8 — 規模分流（>10 檔 **或** >500 行時強制，非建議）
**門檻計數排除**（只排除計數，不排除審查）：`*.lock` `*-lock.json` `*-lock.yaml` `go.sum`｜`vendor/**` `node_modules/**` `third_party/**`｜`dist/**` `build/**` `*.min.js` `*.min.css` `*.map` `*.pb.go` `*_generated.*` `*.generated.*`。以 Step 2 ① `--numstat` 扣掉上列後的檔數與 +/- 行數，**再加上已納入的 untracked 檔**（檔數 + 各檔 `wc -l` 行數）判定。
**觸發 → Read 同目錄 `code-review-appendix.md` 的 Step 2.8 段**（同質批次判定 + fan-out ①–⑤ + 主 loop 核對）照做；未觸發不讀。

## Step 2.9 — 獨立審查（每次必走）
**每次審查一律走本步**（fast-path 亦同，見 3.99）；`--independent` 已是預設、帶不帶同效。主 loop 不拉完整 diff，**整體**派一個**全新** `Agent(subagent_type:"opus-reviewer")`（effort high；看不到本 session 對話，只拿 2.11 ① 的 dump 檔 + 2.11 ② 的任務內容 + 納入的 untracked 檔（須 `Read` 全檔）+ 本命令檔 + `crcheck` 輸出）；2.8 已分組派 reviewer 時各組即本步，不另派整體。reviewer 被 hook 或權限擋下而派不出去 → 停下回報，用戶選略過的檔列「⚠️ 未能驗證」、不得寫入「✅ 通過」，並視為 fast-path NO。
主 loop 只做三件事：核對每筆 🔴 的重現指令能否跑出同樣輸出（**執行前先看該指令有無副作用**：寫檔 / 網路 / 刪除者**不跑**、標「待人工」；`mutcheck` 在自建副本內跑、並通過 3.10「變異的副作用防護」者除外）、彙整報告、執行 Step 5 / 6.5 gate。**主 loop 禁止**自己逐檔讀 diff 或跑逐筆機械迴圈。

## Step 2.11 — 送審紀錄 `crgate`（每次派 reviewer 都跑，含 fast-path 與 `--no-commit`）
Step 6.5 只認「每個檔最後一次完整送審」：已審完、且內容等於要提交的內容；少記一步就 rc 4。
**代入值**：`<RUN>` = Step 0 的 `RUN_ID`｜`<ROUND>` = 本 run 已用過的最大輪次 + 1，從 1 起（沿用 `RUN_ID` 時先 `ls "${CC_LOG_DIR:?}/code-review/gate/<RUN>/captures"` 查，檔名即 `r<輪>-<組>`）；同一批派出的各組同輪、檔案不相交｜`<GROUP>` = 2.8 分出的組名（英數、`_`、`-`），沒分組用 `all`｜`<POLICY>` = `basic`；`/review-fix` 或呼叫端指定者 `strict`，同一 run 不得變更，也不得換 repo（換了就另產生 `RUN_ID`）｜`<D>` = `${CC_LOG_DIR:?}/code-review` 展開後的絕對路徑（先 `echo` 一次，記字面值；過程檔一律放這裡、不寫進被審 repo，才不會混進提交）｜`<repo 名>` = repo 根的 basename（檔名帶它，多個專案才不會互撞）｜`<P>` = `<D>/cr-<repo 名>-<RUN>-r<ROUND>-<GROUP>`｜**路徑**：本步、6.5 與 Step 7 的指令都在 repo 根執行（不在根時用 `( cd "<repo 根>" && … )`），路徑相對 repo 根、寫實際檔名（git 對中文檔名印的引號跳脫不能照抄，改用 `git -c core.quotePath=false …` 取得）；**代入指令的 repo 內檔名一律用單引號包**，含 `'` 者寫成 `'\''`（否則檔名內的 `$` 會被展開、`[ ]` 會被當成樣式；`/review-fix` 與本命令各附錄同此；條文裡含 `${…}`、`$HOME`、`~` 的固定路徑要展開，照原文寫）

① **派審前 capture**（逐組；路徑逐一列出，含刪除、改名的舊路徑、已納入的 untracked，以及本 run 送審過、現已消失的檔（HEAD 與工作樹都沒有、本 run 又沒送審過的不列）；**另加**未 waive 的 RED / IMPORTANT 編號（含曾 waive 但本次選修、及依據檔在認可後又變動者；已認可且所在檔與依據檔都沒再變動者可不帶）的所在檔與依據檔，即使本次沒改到：同一筆放同一組，不屬於任何組者併入其中一組；依據檔已消失且上層是 symlink 或 submodule 者（`crgate` 會在 stderr 印原因），須把本次全部變更放在同一組重新認可）。新成立的組沒有前次紀錄，不帶 `--delta-from`。**一律不帶 `--staged`**（已納入的 untracked 併入原組），例外：
- 不列入本次提交、但有未提交變更的檔（只改在工作樹、他人改動、未納入的 untracked）：是上述所在檔或依據檔才送審，另成 `index` 組並帶 `--staged`（送審 index 內容，即本次提交時的內容；不帶則認可永遠對不上）。同一筆因此分屬兩組時，編號列入所在檔那組，`review=` 只填該組內的檔。
- `--no-commit` 遇對齊檢查 rc 3 仍續行：`--staged` 只用於本次帶 `--staged` 且尚未做任何修復時（已納入的 untracked 不在 index，另成一組不帶）。

rc≠0 → 停下回報，不派審：

```bash
mkdir -p "<D>" && crgate capture --run <RUN> --round <ROUND> --group <GROUP> --policy <POLICY> [--staged] --out "<P>-dump.md" -- <該組各檔>
```

② **交給 reviewer**：`<P>-dump.md` 是變更內容的唯一依據，不另抓 `git diff`。任務寫明 RUN / ROUND / GROUP、變更是否可信（不可信 → 不執行被審程式，見開頭「審別人的程式」）、**未結編號清單**（本 run 所有未 waive、或曾 waive 但本次選修的 RED / IMPORTANT 編號中，所在檔屬本組者，含先前已認可的，附 檔:行 與修法、反證或理由；其中本次沒改到的檔不在 dump 內，直接讀原檔，① `index` 組的檔改讀 `git show ':<檔>'`，index 內沒有者（未追蹤，capture 印 `GONE`）視為本次提交不含此檔、不必讀；首輪寫「無」）、capture 印的 `GONE` / `BINARY` 行原文（`GONE` = 已消失，dump 內看不到，可當 `review=` 的依據；`BINARY` = dump 看不到內容，須直接讀原檔，讀不出內容就列「⚠️ 未能驗證」，已列者視為審完、不影響填 DONE），並要求報告內放剛好一個下列區塊（其他行不得以 `CRGATE-REPORT` / `CRGATE-END` 開頭）。**不把 capture 印的 `DIFF=` 值告訴 reviewer**，由其自行計算。reviewer 把報告寫到 `<P>-findings.md`（唯一可寫的檔；補審的檔名見 ③）：

```
CRGATE-REPORT v1
run=<RUN> round=<ROUND> group=<GROUP> diff=<對收到的 dump 檔實跑 sha256sum 的值>
status=<DONE|PARTIAL>
finding=<流水號>|<RED|IMPORTANT|GENERAL|BLUE>|<new|existing>|<D1–D7|secret|go|rule|->|<檔:行>
review=<完整編號>|<accept|reject>|<依據的檔>
total=RED:<n>,IMPORTANT:<n>,GENERAL:<n>,BLUE:<n>
CRGATE-END
```

`status=DONE` 只有在 dump 內全部變更都審完時才可填（補審與原審合計涵蓋整份 dump 即可，任務須附原審已審完的範圍；同質批次依附錄 2.8 的方法審完即視為審完）；只核對單筆一律 `PARTIAL`，其中的 accept 不採計。`finding=` 每筆一行（🔴 = RED、🟡 `[重要]` = IMPORTANT、🟡 `[一般]` = GENERAL、🔵 = BLUE；`[既有]` = existing）；判準：機敏 `secret`、Go 閘門 `go`、3.9 其他 🔴 `rule`、非 🔴 且無對應者 `-`，只填一個。**位置**須是已存在的檔加單一行號（不收目錄、行區間、省略行號）：漏建的檔指到引用它或應改的現存檔；submodule、巢狀 repo 寫其本身路徑，經過 symlink 目錄的寫實際路徑，大小寫同 git 內。`total=` 只計區塊內的 `finding=` 行。`review=` 對未結清單**逐筆**回答，accept = 認可修復、反證或理由；依據多檔就寫多行，必含該筆所在檔，且都在本組路徑內；清單內的問題仍在 → 用原編號 reject，不另開 finding（改判既有者只答是否認可改判的依據）。路徑一律相對 repo 根，區塊內不得有其他行。
③ **讀回後登記**：`crgate reviewed --run <RUN> --round <ROUND> --group <GROUP> --findings "<P>-findings.md"`，印出的完整編號（`r<輪>-<組>-<流水號>`）記進報告各筆。rc 1 → 視為沒審過：以同一份 dump 與同一組 RUN / ROUND / GROUP 重派一次並附上 rc 1 的訊息原文（訊息指 diff 檔已變動 → 改以新 ROUND 重新 capture），再失敗 → 該組以未審完處理；報告檔不存在（rc 2）→ 同 rc 1 重派；其他 rc 2 → 停下回報。**登記後逐筆核對**報告正文的每一個結論：(a) 每筆 🔴 / 🟡 `[重要]` 都要有對應的 RED / IMPORTANT 編號，判準與新增 / 既有也須一致，缺漏、等級較低或不一致者依 ④ 以正確值 `crgate add`；(b) 未結編號清單每個編號都要有 `review=`，認可 / 退回與正文一致（PARTIAL 者看補審那份）；(c) 區塊 status 與回報的 STATUS 一致（BLOCKED 對 PARTIAL 算一致）。(b)(c) 缺漏或不一致 → 以新 ROUND 重審。`status=PARTIAL` 的補審沿用同一 ROUND / GROUP，流水號接續、`review=` 全部重答，報告另存 `<P>-findings-2.md`，不得覆寫已登記的檔。
④ **報告以外的必修項**：主控自己發現的、報告正文有而區塊漏列、等級較低或判準、新增 / 既有不符的（③，`--src` 填 `main`）、定案等級高於原編號等級的（`--src` 填 `main`；`/review-fix` 屬「待定級」的筆先交 reviewer 定級、不登記，見其 Step C 狀態表）→ 一律 `crgate add --run <RUN> --level <RED|IMPORTANT> --origin <new|existing> --criterion <同 ②> --at <檔:行> --src main`，得編號 `m-<n>`；位置的限制同 ②，rc 1 → 改正位置重登。`crcheck` FAIL 不必登記，Step 6.5 會自行重跑。
⑤ **主控自審**（限 `basic`；`strict` 一律由 reviewer 再審）：進 Step 6 前，有任何修復改動，或有未 waive 的 RED / IMPORTANT 編號（已修復、`[refuted]`、3.FP / 3.R 移出或降級、用戶指認誤報、依 ⑥ 改判既有、「未能驗證」或「待人工」而用戶選擇繼續）→ 以新 ROUND、組名 `self` 照 ① 做完整 capture（不帶 `--delta-from`；路徑 = 修復觸及的檔 ＋ 這些編號所在檔；① 的 `index` 組同樣分開，組名 `self-index`，各自登記），再跑 `crgate reviewed --run <RUN> --round <ROUND> --group self --self --accept <完整編號>=<檔> …`（每個編號至少列其所在檔；沒有編號則不帶 `--accept`）。之後又改了檔 → 再做一次。仍未解決的筆不得 `--accept`。本 run 還沒有任何 reviewer 審完（全部 PARTIAL、被 deny）→ 會 rc 1，先補審。
⑥ **忽略**：`crgate waive --run <RUN> --kind <existing|user> --id <編號> --reason <文字>`。`existing` = 「既有待裁決」（理由寫「既有待裁決」；用戶選修、另開 commit 者註明）；`user` = 用戶在對話明確選擇忽略的筆，`--reason` 填**用戶原話**（換行改空格），`--unattended` 不得用。`crcheck` FAIL 的編號為 `crcheck:<區塊名>`，只收 `user`，**以區塊為單位、同一 run 內持續有效**，徵求同意時須列出該區塊當下全部 FAIL 內容。rc 1 = 該筆不可忽略，照必修項處理。**主控把 reviewer 標 `new` 的筆改判既有**（`existing` 不收；不可放行例外不得改判）→ `strict` 附依據列入未結編號清單，交 reviewer 以 `review=` 認可，`basic` 走 ⑤ 主控自審；互動時也可由用戶裁決後 `waive --kind user`。
⑦ **報告檔**：登記後不得改動、覆寫或移走，要重審就用新 ROUND；dump 同樣不得改動（同一 run 之後再 commit 仍會核對）。

## Step 3 — 審查維度

### 3.0.5 專案硬規則 🔴（永遠不 skip，優先於所有通用維度）
`crcheck` `[project]` 不是 Skipped 時，該區塊已涵蓋**機械可判定**項；本段模型補**語意項**：
① Read 被審 repo 根的 `CLAUDE.md`（或 `.claude/CLAUDE.md`）——無此檔 → 印 `Skipped: 3.0.5 (no CLAUDE.md)`
② 找出其中明文規定「必須 / 禁止」的規則，與本次變更逐條比對，依它自己的規則判斷：違反 = 🔴（判準 D7）；只是建議或偏好的條文不算硬規則，也不得自行補上它沒寫的規則
③ CLAUDE.md 有規定但 `crcheck` 沒查、模型也查不了的 → 進「⚠️ 未能驗證」，不得寫成通過

### 3.1–3.10 通用維度（`Skip if` 命中才跳過，並在報告記錄原因）

| # | 維度 | Skip if | 檢查重點 |
|---|---|---|---|
| 3.1 | 原子性與規模 | 不 skip | 混合不相關變更（feat + refactor + style）→ 列拆分方式；混合大量格式化 → 建議獨立 commit。規模：≤5 檔/≤200 行 ✅｜6–10/201–500 🟡｜11–20/501–1000 🟡 建議拆｜>20/>1000 🟡 強烈建議拆（後兩級同時觸發 Step 2.8） |
| 3.2 | 邏輯正確性 🔴 | 純註解/格式/import 排序（無控制流改動） | 邊界條件（off-by-one、空集合、null、0、負數、極大值）／分支未覆蓋的 case／迴圈終止與遞迴 base case／狀態變更順序（先驗證再寫入、先寫副本再 swap） |
| 3.3 | 錯誤處理 🔴 | 無新增/修改 try-catch、async call、外部 IO | 是否吞錯不報／非同步失敗路徑／對外呼叫的 timeout 與 retry／錯誤訊息含足夠排查 context |
| 3.4 | 資料完整性 🔴 | 無 DB / cache / 共享狀態 / 跨進程通訊變動 | 多步驟 DB 操作包 transaction／關聯資料更新刪除同步（孤兒記錄）／共享狀態 read-modify-write 的 race／冪等性（同請求重送不重複寫） |
| 3.5 | 安全性（OWASP）🔴 | 全為 docs / 註解 / 純測試 / 純格式 | Injection（SQL/Command/LDAP/NoSQL 參數化或 escape）／Auth 與 Access Ctrl（endpoint 有鑑權；水平「A 改 B 資料」與垂直「普通用戶調管理 API」越權）／Sensitive Data（密碼 token 雜湊加密、log 不洩 PII）／Misconfiguration（CORS `*` + credentials、CSP、debug mode 未關、`chmod 0777`）／XSS・反序列化・XXE・SSRF（回顯前 escape、不反序列化不可信輸入、XML 禁外部實體、URL fetch allowlist）／Path Traversal 與 Upload（路徑 normalize 未逃出 base、類型大小 MIME 驗證、儲存與執行權限分離）／新 dependency 無已知 CVE／登入失敗與權限拒絕有 audit log |
| 3.6 | 效能 🟡 | <20 行且無迴圈 / 查詢 / IO / 大物件變動 | N+1／缺索引／`SELECT *` 過取／大量資料未 paginate 或 chunk／重複計算未 cache／同步 IO 阻塞主執行緒／記憶體與 listener 未 cleanup |
| 3.7 | 程式碼品質 🟡 | 純 docs / 設定檔 / generated code | 重複程式碼可抽共用／函數 >50 行或巢狀 >3 層／命名（`data`/`info`/`tmp` 扣分）／magic number／未使用變數與死程式碼／註解解釋「為什麼」而非「做什麼」 |
| 3.8 | 完整性與引用 🔴 | 無 export / interface / 公開簽名 / schema 改動 | interface 改了所有 impl 是否同步／重新命名的遺漏 reference（**`grep -rn` 全 repo，禁 head 截斷**）／新檔正確 export、被刪檔無殘留引用／schema 或 migration 對應 model 與 DTO／公開 API 對應 SDK 文件 測試 |
| 3.10 | 測試 🟡 | 純 docs / 純設定檔（**diff 新增或改動測試檔 / 測試 case 時不得 skip**，測試 commit 也不例外） | 新功能有對應測試／bug fix 有 regression test 重現原 bug／測試真的會 fail without the fix／**變異證據**：每支新增或改動的測試至少跑一次 `mutcheck <目標檔> '<sed 改法>' -- <測試指令>`（弄壞它宣稱要擋的行為，該行輸出即重現指令）；`SURVIVED` = 🟡（測試抓不到它宣稱的東西）、`NO-OP` = 換改法重跑；`BASELINE-FAIL` = 還沒變異測試就不過，換改法沒用 → 補非機敏的假設定再跑一次，仍失敗進「⚠️ 未能驗證」；構造不出變異 → 進「⚠️ 未能驗證」寫明原因，不得寫成通過；**在副本上跑**：`mutcheck` 會就地改目標檔、跑完才還原，所以先把 repo 複製到 `mktemp -d` 的目錄（不含 `.env` 等機敏檔），在副本內執行，不得對使用者的工作樹跑；**變異的副作用防護**（`mutcheck` 含 `--expect-pass`、`/review-fix` 首次變異掃描皆適用，不分 reviewer 或主 loop）：暫存副本只隔離程式碼，不隔離動作；守護被弄壞、或變異改到動作的目標時，刪除會真的執行。凡程式或測試會刪除 / 覆寫檔案、連網、寫資料庫或操作容器者，跑之前先讀測試與**套用變異後的程式**，確認這些動作全部仍是替身、或目標全在測試自建的暫存目錄內；不得把目標路徑、連線位址、容器名變異成這範圍以外的值；無法確認 → 不跑，進「⚠️ 未能驗證」並註明「有副作用未跑」（`/review-fix` 另進其 Step C「待定級」，定級前不得 commit）／**寫死特例檢查**：實作檔有改動時跑一次 `fixturecheck`（審查帶 `--staged` 時同帶；已有修復改動則不帶，否則看不到只改在工作樹的修復），HIT 行交 reviewer 判是否為了過測試寫死，確認寫死 = 🔴，共用常數等誤報註明理由略過；印 `Skipped` = 沒有比對 → 有對應測試就用 `--tests` 指定重跑，仍 Skipped 或 rc 3 → 進「⚠️ 未能驗證」／**改輸入驗證**：每支新增或改動的測試至少挑一個輸入換成測試與實作都沒出現過的鄰近值、依規格獨立推導預期，跑 `mutcheck --expect-pass <測試檔> '<sed>' -- <測試指令>`，先看 `changed_lines` 與 diff 確認只改到目標案例且該案例確實有執行；`HELD` 記為證據；`HARDCODE-SUSPECT` 須先確認新輸入合法、預期推導無誤、失敗定位在實作特例才判 🔴（該行即重現指令），否則 🟡 或進「⚠️ 未能驗證」寫明原因；推不出規格預期同樣進「⚠️ 未能驗證」 |

### 3.9 不應 commit 的內容（永遠不 skip，commit 安全閥）
`crcheck` `[debug]` `[secret]` `[conflict]` 已機械掃過，**零命中才可寫「3.9 通過」**。模型補判機械掃不出的語意殘留：
- 🔴 debug 殘留：`console.log`／`debugger`／`var_dump` `dd` `print_r`／`fmt.Println` `println!`／`binding.pry` `byebug` `ipdb.set_trace`／**shell：`set -x`、`setopt xtrace`、`echo "DEBUG`、`echo "here`**（命令列工具的正式輸出不算；`crcheck` 只列 WARN 者，確認是殘留才算 🔴）
- 🔴 敏感檔：`.env` `.env.*` `.env-*` `.env_*` `.envrc`（含 `.envrc.*`、`.envrc-*`、`.envrc_*`）／`*.pem` `*.key` `*.p12`／`id_rsa` 等 SSH 私鑰／`credentials*` `secrets*` 的資料檔（無副檔名、json、yml、ini、env、txt、tfvars 等；`credentials.py` 這類原始碼不算）；以上加 `.bak` `.old` `.orig` `~` 的備份同樣算；`.example` `.sample` `.template` `.dist` 範本不算（含 `.env-example` 這類寫法與範本的備份）／明文密碼、API key、DB connection string
- 🟡 **臨時註解掉的實際指令（`# rm -rf ...` / `# systemctl restart ...`）— 功能等於沒生效**／**寫死覆蓋變數的測試值（`TARGET=localhost` 蓋掉參數）**／大段被註解的程式碼／過時 `@deprecated` 仍被引用
- 🔵 `TODO` / `FIXME` / `HACK` / `XXX` — 列位置不阻擋

### 3.11 [lang:shell] / [lang:zsh] 條件檢查（命中率最高，優先跑）
- **破壞性 🔴**：`rm -rf` / `mv` / `> file` 路徑含變數 → 變數為空會炸什麼？必須 `"${VAR:?VAR is empty}"` 或前置 `[[ -n $VAR ]] || return 1`｜`cd <dir>` 未檢查回傳值就接後續 → `cd "$d" || return 1`｜`eval` 或未 quote 變數進指令位置（command injection）｜新增破壞性指令（`git reset --hard` / `git clean -fd` / `docker volume rm` / `DROP` / `truncate`）有無 confirm gate
- **Quoting / 展開 🔴**：變數展開都有雙引號（刻意 word splitting 須註解說明）｜`$@` vs `$*`、陣列用 `"${arr[@]}"`｜檔名含空白換行（`find -print0 | xargs -0`、`while IFS= read -r`）
- **zsh 專屬 🔴**（shebang zsh 時）：陣列索引從 **1** 開始（`${arr[0]}` 為空）｜`read -A` 而非 `read -a`｜無自動 word splitting，要切割須 `${=var}` / `${(s: :)var}`｜glob 無匹配會**報錯中止**，迴圈前需 `setopt null_glob` 或 `(N)` qualifier
- **錯誤處理 🟡**：`set -e` 在 pipe / `$(...)` / `if` 條件 / `&&` 鏈中失效 → 需 `set -o pipefail`，關鍵步驟仍顯式檢查 `$?`｜`set -u` 下未定義變數會中止，有無 `${VAR:-default}`｜`trap 'cleanup' EXIT INT TERM` 清暫存與背景 job｜外部指令存在性檢查（`command -v jq >/dev/null || return 1`），不假設 PATH（cron / launchd 下 PATH 極簡，homebrew 路徑不在內）｜`[ ]` 改 `[[ ]]`／算術用 `(( ))` 不用 `expr`／暫存檔用 `mktemp`／函式內變數 `local`/`typeset`
- **專案的 shell 規定 🔴**（與 3.0.5 互補）：被審 repo 的 `CLAUDE.md` 對 shell 有明文規定（例：互動輸入、函式命名、必要的 guard）→ 逐條比對，違反 = 🔴（判準 D7）；沒有規定就略過


### 3.12+ 其餘條件段（附錄，命中才讀）
命中 3.12 以後的 fingerprint（含 `crcheck` `[laravel]` 區塊）→ **Read 同目錄 `code-review-lang.md` 對應段**（3.12 含強制 tool call，不可純推理）；未命中不讀不套。

### Finding 硬性要求（每一筆都適用，無例外）
每筆 finding 必須含「**重現指令**」欄位，且**實際跑過並貼出輸出**；跑不出來分兩流：① 重現指令跑出的輸出與描述矛盾（反證）→ **刪除該 finding**｜② 因環境限制跑不出來（需正式環境設定、外部服務、競態時序、權限或容器限制）→ 移入「⚠️ 未能驗證」，寫明限制與需要的環境，不計 🔴 / 🟡、不阻擋 commit，但有未能驗證項時報告**不得寫成全綠**；不得以環境限制為由保留沒有任何指令證據的推測。格式：

```
🔴 1. rm -rf 路徑變數可能為空｜檔案：manage.sh:142｜判準命中：D1
   - 重現：$ sed -n '138,145p' manage.sh   → [貼出真實輸出]
   - 建議修正：改 rm -rf "${SBX_DIR:?SBX_DIR empty}"
```

**分級判準（逐條對照，不憑感覺）**——🔴 = 命中以下任一：D1 資料或檔案不可逆遺失（`rm -rf` / `DROP` / `truncate` / 覆寫）｜D2 鑑權、授權、CSRF、CORS 被繞過或放寬｜D3 秘密外洩（明文 credential 進 repo / 寫進 log / 回傳前端）｜D4 語法錯誤或服務起不來（`crcheck` `[syntax]` 類 FAIL，或經確認的 Python / JS / JSON 語法 WARN）｜D5 明確錯誤的邏輯：**必須寫出一個具體輸入使結果錯誤**｜D6 已知會發生的資料不一致（缺 transaction 且已有並發路徑）｜D7 違反被審 repo 的 CLAUDE.md 明文硬規則（認定方式見 3.0.5）。
**🟡** = 有具體危害但需特定前提，且前提未證實成立（例：N+1 但資料量目前僅百筆）。分兩級，行首一律仍是 🟡、緊接固定標籤（例 `🟡 [重要] 2. …`）：`[重要]` = 合理條件下會造成行為錯誤、資料錯誤、安全問題，或測試守不住新行為（例：`mutcheck` SURVIVED、新分支無測試；唯 `/review-fix` 同一組第 3 次審查起、或只審增量時，「純測試缺口」改標 `[一般]`，定義見其 Step C「收斂規則」），**必寫一句具體後果**｜`[一般]` = 可讀性、命名、重複、可維護性等品質問題，**無行為差異**；使用者看得到的行為或結果會出錯者一律 `[重要]`，不得因「影響小」「可手動恢復」標 `[一般]`。**🔵** = 風格 / 可讀性 / 未來技術債，無行為差異。**無法歸類 → 一律降到 🔵 並註明「判準未命中，僅供參考」。禁止把「感覺不太對」標成 🔴。**
**🔵 上限與不報**：🔵 每份報告最多 5 筆（取影響最大者），其餘只印「另 🔵 N 筆未列」｜不報：`crcheck` 已 FAIL / WARN 的同一行不由模型重報（Python / JS / JSON 語法、`[debug]`、`[laravel]` 的 WARN 除外，見 2.5）；generated / lock / vendor（同 2.8 排除樣式）只審不報 🔵；`[既有]` 且非 3.0.5 / 3.9 / D3 的 🔵 不列。
**嚴重度上限（hard rule）**：① 改動規模（檔數 / 行數）本身**不得判 🔴**，只觸發 2.8 分流｜② 3.R ③ 判「既有」（非本次 diff 引入）→ **照實際嚴重度分級，不因既有而降級**，級別後加標 `[既有]`（例 `🔴 [既有]`、`🟡 [重要] [既有]`），處置同「必修項」（Step 5）；修不好或尚未取得同意者列入「既有待裁決」，不計入 `[blocked]`、不阻擋本次 commit（`crcheck` 仍報 FAIL 者除外：須修好，或由用戶依 2.11 ⑥ 忽略）；**不可放行例外**：3.0.5 專案硬規則、3.9 不應 commit 的內容、機敏外洩（D3）、Go 閘門 FAIL 的 🔴，即使既有、即使所在檔本次沒改到，都算必修項，未修好前不得 commit（四類皆不可忽略）。只處理審查過程中遇到的既有問題，不為找既有問題擴大審查範圍。

### Step 3.FP — 已知誤報比對（列完 finding 後、3.R 前強制執行）
清單：`${CC_LOG_DIR:?}/code-review/review-fp/<repo 名>.tsv`（不寫進被審 repo；repo 名取 toplevel basename），TSV 六欄：fingerprint／規則或維度／檔案／摘要／登錄日期／登錄依據；不存在 → 略過本步。
**fingerprint** = 維度（段號如 `3.11`）+ 檔案相對路徑 + `檔:行` 該行去空白內容的 sha1 前 12 碼（不含行號：行號漂移不失效，內容改了自動失效）：

```bash
cd "$(git rev-parse --show-toplevel)" && printf '%s|%s|%s' '<維度>' '<檔案>' "$(sed -n '<行>p' '<檔案>' | tr -d '[:space:]')" | shasum -a 1 | cut -c1-12
cut -f1 "${CC_LOG_DIR:?}/code-review/review-fp/<repo 名>.tsv" | grep -cx '<fp>'   # ≥1 = 命中
```

先 `cd` 到 toplevel（檔案路徑為相對 toplevel）；`sed` 讀到空內容（檔不存在 / 行已刪 / 空行）→ **不算 fingerprint、不比對**，該筆照常進 3.R。
命中者**不列入報告**（不進 3.R），計入 N，報告尾端印「已知誤報略過 N 筆」。`crcheck` FAIL 行不比對。寫入只在 Step 5「誤報指認」。機敏類（3.9 敏感檔 / D3 / `crcheck` [secret]）fingerprint 命中仍進 3.R，不移出。

### Step 3.R — 自我反駁 pass（3.FP 後強制執行）
對**每一筆 🔴 與 🟡**逐筆自問，答案寫進報告（一行即可）：① 我看得到完整 context 嗎？沒有 → 先 Read 再重判，或降級並註記「context 不足」｜② 有沒有 diff 之外的既存程式碼已處理了這個問題（呼叫端已驗證、上層已包 transaction）？｜③ 這是這份 diff **引入**的，還是本來就存在的？既有問題標 `[既有]`，依「嚴重度上限」② 照實際嚴重度分級，並註明所在檔**本次有無改到**（決定直接修或先問）｜④ 我的重現指令輸出真的支持這個結論嗎？只有反證才標刪除，環境失敗依 Finding 硬性要求 ② 進「⚠️ 未能驗證」。
反駁後仍成立才留下。**被反駁掉的也要列出來**（「已排除：X，因為 Y」）——這是防止下次重複誤報的唯一紀錄。

## Step 3.99 — Trivial diff fast-path（可選短路）
**六條同時成立**才可跳過 Step 4 完整報告直接進 Step 6：① 僅 1 檔｜② 變更 <50 行（含 + 與 -）｜③ Step 3 無任何 🔴（含既有待裁決）｜④ **`crcheck` 結尾為 `fast-path: YES`**（零 FAIL、零高風險 pattern 命中、無 untracked 待決、無 overlay 高風險路徑命中）｜⑤ Step 3 與 2.9 reviewer 回報無任何 🟡，且 `crcheck` 零 WARN（fast-path 只省報告篇幅，不豁免黃燈處置）｜⑥ ⚠️ 未能驗證 = 0（有未能驗證項不得走 fast-path，須進 Step 4 列出）。
短路時印一行：`Fast-path: 1 file / 23 lines / crcheck clean → 直接進 commit message 階段`。第 ④ 條是機械閘，**不得由模型自評代替**；`crcheck` 印 `fast-path: NO` 時報告必須寫明「因命中 `<X>` 而不 fast-path」。`--full-report` 可強制走完整 Step 4。fast-path 不跳過 2.9：reviewer 照審，只是報告從簡。**Step 6.5 gate 在 fast-path 下照跑，不可跳過。**
**與 `--no-commit` 的仲裁**：`--no-commit` 下 fast-path 仍可短路，但短路後**只印 fast-path 那一行 + `crcheck` 總結行即停**（不進 Step 6），接著收尾。｜**與 `--unattended` 的仲裁**：同理可短路，短路後只印該行 + `crcheck` 總結行 + 5.5 ⑥ 的 `FINAL:` 行即停，**不進 Step 6**（進了就會撞上 6.5 gate 卡死，違背本 flag 目的），接著收尾。

## Step 4 — 審查報告

**長度硬上限（超過就截，不要靠自制）**：每筆 finding 的重現輸出貼 **≤5 行**，超過用 `…(共 N 行)` 截尾——但 grep 完整性驗證仍須**先 `wc -l`** 拿到真實筆數再截（截的是呈現，不是查證）｜3.R 自我反駁**每筆 🔴/🟡 一行**（四問答案合寫成一句）｜「已排除」**≤3 條**、「⚠️ 未能驗證」**≤3 條**，超過的合併成一條「其餘 N 項：<逗號列>」｜「✅ 通過維度」**每維度一行**。**整份報告目標 ≤80 行**（不含 `crcheck` 原文）。

```
═══ 📋 Code Review 報告 ═══
📊 <repo>@<branch>｜Detected: <lang/fw>｜檔案數 N（+L1/-L2）｜untracked 納入：<清單>
   crcheck: <N FAIL / M WARN / fast-path: YES|NO>｜Skipped 條件段：[fw:laravel]（命中卻不跑者才列）
───────────────────────────
🔴 嚴重問題（X） / 🟡 警告（X） / 🔵 建議（X）   ← 每筆照「Finding 硬性要求」格式
🗒 既有待裁決（M）：<編號 + 級別 + 檔:行>（不計入上列數字；無則不印）
───────────────────────────
🧪 自我反駁（3.R）：保留 #1（四問皆通過）／已排除 <原 finding>，因為 <理由>
🔁 VERIFY: 3.R 排除 a｜主 loop 重跑 k 筆推翻 m
⚠️ 未能驗證（X）— 需人工確認｜例：<3.8 跨檔引用一致性>｜原因：<caller 在外部套件未逐一 grep>
   ｜建議人工動作：<git grep 'methodName' -- 'app/**'>
✅ 通過維度（每維度一行，僅列有工具動作支撐者，例「3.9 — crcheck [debug]/[secret] 零命中」；其餘歸「未能驗證」）
🗂 已知誤報略過 N 筆（3.FP；清單存在才印）
═══════════════════════════
```

處置：🔴（既有待裁決者除外）預設須修正才 commit；用戶可於 Step 5 明確選「忽略繼續」覆寫，**例外：`crcheck` [secret] FAIL、機敏外洩（D3）、Go 閘門 FAIL（gofmt / vet / build / test）與其他 `crgate waive` 不收的筆（2.11 ⑥）不可覆寫**｜🟡 `[重要]` 與 🔴 同為必修項，`[一般]` 由用戶選擇（Step 5）｜🔵 僅供參考。`--no-commit` → 報告輸出後直接跳到收尾，不進 Step 5。

## Step 5 — Finding 處置確認（此步**不是** commit 授權）

**必修項** = 🔴 + 🟡 `[重要]`，`[既有]` 同標準；唯既有問題所在檔**本次沒改到**（不在本次 diff、也非納入的 untracked）→ 不算必修項，列「既有待裁決」，用戶選了才修（「不可放行例外」不適用本句）。
**有 🔴、🟡 或既有待裁決**：「發現 🔴 X、🟡 重要 Y、🟡 一般 Z（其中既有 N）；既有待裁決 M 筆：<編號 + 檔:行>。 1. 修必修項（進 Step 5.5） 2. 全部修（必修項 + `[一般]` + 既有待裁決） 3. 忽略繼續（不建議） 4. 取消；也可指定編號，例『1 加 #5』」（0 筆必修項 → 不列選項 1；含機敏外洩、Go 閘門 FAIL、專案硬規則（D7）、判準 `rule`，或 `crcheck` 的 `syntax` / `varguard` / `conflict` / `laravel` / `semgrep` 以外區塊 FAIL 時不提供選項 3，且指定編號不得略過該筆）｜**僅有未能驗證**（0 🔴 0 🟡/🔵、未能驗證 > 0）：「⚠️ X 項未能驗證（見報告），是否繼續？」｜**全綠**（須未能驗證 = 0 且既有待裁決 = 0）：「✅ 審查通過。」
本步只決定 finding 怎麼處理。**是否 commit 於 Step 6.5 另行詢問；「審查通過」不等於授權 commit。** 選 4（取消）→ 直接進收尾。
**登記**（2.11 ⑥）：既有待裁決（含用戶選修者、`--unattended`）→ 逐筆 `waive --kind existing`（主控改判既有者依該處另辦）；用戶選 3，或指定編號時明確略過的必修項 → 逐筆 `waive --kind user`。
用戶選修的「既有待裁決」中，所在檔本次沒改到者不混進本次 commit：6.5 預覽列在「未納入」，本次 commit 後先對這些檔重做 2.11 ⑤（此時已列入提交，不帶 `--staged`），再另跑一次 Step 6 / 6.5。

**`--unattended`（不輸出提示、不等回覆）**：Step 0 Hard rule ②④ 需裁決者 → 停止並回報（無 `FINAL:` 行）；Step 2 untracked → `@path` 逐檔明列者視為已納入（④ 敏感檔仍拒絕），其餘一律不納入、只列報告；必修項 → 直接進 Step 5.5，但**只改 scope 內的檔**（呼叫端只 commit 自己的檔案集），修法需動 scope 外檔案者不改，依 5.5 ⑤ 處置；`[一般]` 不修、標 `[suggestion]`；既有待裁決只列報告、不計入 🔴 數；全綠 → 印 5.5 ⑥ 的 `FINAL:` 行後收尾。

**誤報指認（清單唯一寫入時機）**：用戶**明確**判定某筆「誤報」（例「#2 誤報」）→ 移出處置，依 3.FP 算 fingerprint 後 append。**機敏外洩類 finding 不得僅憑用戶一句「誤報」登錄或以既有 fingerprint 略過**，須先以指令取得反證（例如確認該值為 placeholder / 測試假值 / 已撤銷）並寫進登錄依據欄；3.FP 比對命中機敏類 fingerprint 時照常進 3.R 不移出。

```bash
d="${CC_LOG_DIR:?}/code-review/review-fp"; mkdir -p "${d:?}" && printf '%s\t%s\t%s\t%s\t%s\t%s\n' '<fp>' '<維度>' '<檔案>' '<摘要>' "$(date +%F)" '用戶 Step 5 判定 RUN_ID=<RUN_ID>' >> "${d:?}/<repo 名>.tsv"
```

**不登錄**：3.R 自行反駁掉的、用戶只說「忽略」的、`--unattended`（全程不寫）。

## Step 5.5 — 自查修復閉環（Step 5 選 1、2 或指定編號時強制走完）

⓪ **先驗**：進 5.5 的每一筆（含 🟡 與既有問題）先由主 loop 重跑其重現指令，輸出與 finding 不符 → 標 `[refuted]` 移出、不修；只有反證才標 `[refuted]`，環境失敗依 Finding 硬性要求 ② 進「⚠️ 未能驗證」（重現指令有副作用者不重跑，依 2.9 的副作用判斷處理）；推翻數計入 Step 4 `VERIFY` 行的 k / m（5.5 結束時重印該行）
① **關閉條件是重現指令翻轉，不是模型宣稱**：修完**重跑同一條指令**，輸出從「命中」變「零命中 / rc=0 / pass」才可標 `✅ closed`，並**貼出前後兩段輸出**。grep 類 → 零命中；`zsh -n` / `php -l` 類 → rc=0；邏輯類（D5）→ 必須寫出「該具體錯誤輸入現在得到正確結果」的驗證指令
② **修復後強制重跑 `crcheck`**（<2s），確保修 A 沒引入 B；本次帶 `--staged` 或 `@path` 者改跑 `crcheck @<原 scope 與所有修復觸及的檔，逐檔列出，含新建檔>`、不帶 `--staged`；兩者都沒帶者照跑 `crcheck`，有已納入的未追蹤檔或修復新建的檔 → 再跑一次 `crcheck @<這些檔，逐檔列出>`，兩次都要過（未追蹤檔只有逐檔指名才會檢查內容；機敏、debug 殘留與 gofmt 在 `--staged` 下讀 index，看不到只改在工作樹的修復）。`--staged` 下修復後的查證一律以工作樹為準：①的重現指令若讀 index（`crcheck --staged`、`git diff --staged`、`git show :<檔>`）→ 改用讀工作樹的同一檢查（`crcheck @<檔>`、`git --literal-pathspecs diff HEAD -- <檔>`、直接讀檔），修復前後都用這個版本各跑一次再比對
③ **只重審增量**：修復前與每輪修後各存 snapshot，`diff` 比對前後兩份，只對差異處跑 Step 3 推理，不整份重跑（省 turn，也避免第二輪產生新幻覺 finding）。檔名固定用 Step 0 `RUN_ID` 字面值，**禁止 `$$`**（每次 Bash call 是獨立 shell，`$$` 會變）、**不要用 `$SCRATCH`**（CC Bash 未定義會寫到 `/`）；`--staged` 模式改 `git diff HEAD`（同時涵蓋 staged 與 working tree；Edit 只改 working tree，只用 `git diff --staged` 修前修後相同、增量恆空）。修復新建的檔不在 `git diff` 內，另列路徑並全文審；n=0 與 n=k 必在不同 Bash call，**每個 Bash call 都必須含 `d=` 那行**（下列每行可單獨執行）：

```bash
d="${CC_LOG_DIR:?}/code-review"; mkdir -p "${d:?}" && git diff > "${d:?}/snapshot-<repo 名>-<RUN_ID>-<n>.diff"   # n=0 修復前，第 k 輪修後 n=k；--staged → git diff HEAD
d="${CC_LOG_DIR:?}/code-review"; diff "$d/snapshot-<repo 名>-<RUN_ID>-<n-1>.diff" "$d/snapshot-<repo 名>-<RUN_ID>-<n>.diff"
```
④ **修復範圍**：預設只動該 finding 指到的行 ±5 行；必修項與用戶指定要修的項目，修復確實需要時可動其他函式或檔案（含新增、修改測試檔），限該筆所需、不順手重構；超出 ±5 行的部分視為新變更，走完整 Step 3（`/review-fix` 由其「收斂規則」的再審涵蓋）。改檔前逐檔備份、新建檔記路徑（做法同 `/review-fix` Step C）。動本次沒改到的檔案前先確認 `git --literal-pathspecs status --porcelain -- <file>` 無輸出（同一 `RUN_ID` 內任何一輪修復造成的變更不算，以記錄的修復觸及檔清單判斷）；已有他人未提交變更 → 不改，依 ⑤ 處置。修復引出的新必修項同樣進 5.5，但**再審總共最多 2 次**：第 2 次再審仍有新必修項 → 不再修，依 ⑤ 處置（`/review-fix` 不適用本次數與 ⑤ 的 2 輪，依其 Step C「收斂規則」）
⑤ **最多 2 輪**：同一筆（必修項或用戶指定要修的項目）修 2 輪仍無法翻轉，或依 ④ / Step 5 不能改 → 依下表處置，**禁止降級混過**｜**禁語**：不得出現「已修正」「應該沒問題了」而無前後輸出對照

| 該筆屬於 | 互動 | `--unattended` |
|---|---|---|
| 本次引入的 🔴、不可放行例外 | 停下交給用戶，報告寫「未能自動修復：<原因>」 | **不停**，標 `[blocked] 未能自動修復：<原因>`，**不還原已改的部分**；報告末列 blocked 清單**含每筆觸及的檔案路徑**，供呼叫端排除該檔 |
| 本次引入的 🟡 `[重要]` | 倒回，停下交給用戶 | 倒回，標 `[suggestion] <原因>` |
| 既有問題 | 倒回，移入「既有待裁決」；5.5 全部跑完後列出並問一次「續 commit / 再修 / 取消」，得到回覆才進 Step 6；選「再修」→ 該筆重新給 2 輪（再審另計最多 2 次），仍修不好則倒回並只問「續 commit / 取消」；選「取消」→ 收尾 | 倒回，移入「既有待裁決」，報告末重列 <編號 + 檔:行 + 原因> |
| `[一般]` | 倒回，標 `[suggestion]` | （不修） |

**倒回** = 以 Edit 反向套用該筆 old/new（不整檔覆蓋），並移除該筆新建的檔、不得列入 `git add`。新必修項是由某筆既有問題的修復引出、又修不好 → 連同該筆既有修復一起倒回，以既有問題處置。移入「既有待裁決」者依 2.11 ⑥ 登記；修復中主控自己發現的必修項依 2.11 ④ 登記；進 Step 6 前依 2.11 ⑤ 做主控自審
⑥ **`--unattended` → 印一行 `FINAL: 🔴 未解 N｜blocked N｜待認可 N｜既有待裁決 N`（未進 5.5 也要印；既有待裁決不計入 🔴 未解，呼叫端以此行判斷是否收斂；待認可 = 未 waive 且未獲 reviewer 認可的 RED / IMPORTANT 筆數，N > 0 時下一行列出編號：`strict` 下即未收斂，須附這些編號再審，`basic` 下僅供參考），跑完 5.5 即停**，不進 6 / 6.5 / 7（取不到 commit 授權，停在 gate 等於卡死），接著收尾

## Step 6 / 7 — Commit message 與執行 commit（附錄）

走到 Step 6 才 **Read 同目錄 `code-review-commit.md`**，照其 Step 6（6.0–6.4 message 規範）產 message → 回本檔 Step 6.5 gate → 授權後照附錄 Step 7 執行與禁止項；之前不讀。

## Step 6.5 — Commit 授權 gate（hard rule，無例外，不可與 Step 5 合併）

**預覽前**先把 commit message 全文寫入 `${CC_LOG_DIR:?}/code-review/commit-msg-<repo 名>-<RUN_ID>.txt`（`RUN_ID` 用 Step 0 字面值，目錄不存在先 `mkdir -p`），並在**同一 Bash call** 跑 `crgate snap --run <RUN_ID> --msg-file <該檔> -- <提交清單>`（列出本次要提交的全部檔，含刪除與改名的舊路徑，HEAD 與工作樹都沒有的檔不列，但 `git --literal-pathspecs ls-files --cached -- <檔>` 仍有輸出者（曾 stage，不論有沒有印 `GONE`）一律列入；印 `skip-add=<檔>` 者已 stage 為刪除、或會隨清單內的 symlink 一起刪除，Step 7 的 `git add` 不列它，預覽仍列並標「刪除」；印 `add-u=<檔>` 者已追蹤但位於被 ignore 的目錄，Step 7 改以 `git add -u` 加入，預覽照列；rc 3 → index 與提交清單不一致，停下列出、不預覽；rc 4 → 依下段處置），把 `CRGATE=<token>` 那行原文放在預覽最後一行，另印的 `MECHANICAL-WARN` / `CRCHECK-OVERRIDE`（機械檢查被換成替身：停下告知使用者；使用者同意後以 `env -u CRGATE_CRCHECK crgate …` 重跑）/ `WAIVED` / `UNREVIEWED-OK` / `主控自審` / `主控自審認可` / `SELF-NEW` / `BINARY` / `NO-RUN` 各行也**原文**貼進預覽，曾 waive 但本次選修的 `WAIVED` 行後註明「已修復，不是忽略」；token 與 `tree=` 記字面值。**授權只對該 token 有效**（Step 7 於 `git add` 後以 `crgate verify` 核對，不符即授權作廢）。
**rc 4（送審證據不足，不出 token）**：停下，原文列出各行與下列處置，不預覽；不得拿掉 `--run` 或自行加 `--unreviewed` 繞過（`/review-fix` 改依其 Step E ②）：
- `UNREVIEWED <檔>`：該檔沒審完，或送審後又被改過 → 確認改動來源後重新送審；用戶依 2.9 明確選略過的檔 → 可加 `--unreviewed '<檔>=<用戶原話>'` 重跑，`UNREVIEWED-OK` 行照貼預覽（`--unattended` 不得用）
- `UNRESOLVED <編號>`：該筆未獲認可、也未忽略 → 修復後認可，或由用戶決定忽略；用戶減檔或拆 commit、使該筆所在檔不在提交清單而擋下 → 以新 `RUN_ID` 只對要提交的檔重新送審（2.11 ①–③；原 run 的編號不沿用：所在檔在提交清單內且仍未解決者依 2.11 ④ 重登，要忽略者重新 `waive`），再以新 `RUN_ID` 重跑本步
- `REPORT-CHANGED <報告檔>`：把原內容放回原路徑；放不回 → 以新 `RUN_ID` 重審
- `MECHANICAL <區塊>`：修到 `crcheck` 通過，或由用戶決定忽略（2.11 ⑥）；跑不起來 → 先排除原因；檔名以冒號開頭或含雙引號、反斜線、控制字元 → 不可忽略，改名或移出提交

**先完整輸出下列預覽，然後停下**：

```
即將執行：
  git add <逐一列出，一行一個，含 新增/修改 標記>
  未納入（working tree 仍有變更）：<逐一列出，無則寫「無」>
commit message 全文：<type>(<scope>): <subject> + <body 全文，不省略>
送審紀錄：<snap 印出的 MECHANICAL-WARN / WAIVED / UNREVIEWED-OK / 主控自審 / 主控自審認可 / SELF-NEW / BINARY / NO-RUN 各行原文；無則寫「無」>
CRGATE=<token>
```

然後**明確提問並停止**：「以上是否確認 commit？（需明確回覆 `commit` / `go` / `確認` / `授權`；「好」「嗯」「ok」一律視為**不**授權）」
未得明確授權 → **禁止**執行任何 `git add` / `git commit`｜用戶要求改 message 或增減檔案 → 改完**重跑本步預覽**，不得沿用先前授權｜**review 全綠、fast-path 短路時同樣要跑本步**（全綠不是授權）。

## 收尾（強制，每種結局都要印）

**時機**：本命令**任何**結束點的最後一行輸出（由 `/review-fix` 呼叫時改由其 Step F 印）。印一行：

`結果：<commit 短 hash，或「未 commit」>｜🔴 N｜🟡 N｜報告：<各組 findings 檔的絕對路徑；還沒送審則寫「無」>`

**Step 0 abort（不在 git repo）→ 不印**（沒有結果可列）。

## 進階 opt-in（預設不跑）

issue 提示 / hook 提示 / 拆 commit 建議 / 風格偏離提示 / `--with-pr-draft` → **帶 `--with-pr-draft` 或用戶要求時 Read 同目錄 `code-review-appendix.md` 的「進階 opt-in」段**；預設不讀。
