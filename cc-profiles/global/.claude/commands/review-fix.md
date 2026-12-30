---
description: 審查 + 紅燈與黃燈重要級必修（含既有問題），修到再審零必修項為止 + 開頭一次預授權 commit/push（/code-review 的固定政策版）
argument-hint: "[@path ...] [--commit | --push | --fix-only] [--loop [N]] [--unattended] [--staged] [--independent] [--full-report]"
---

# Review Fix

在 `/code-review` 之上加一層**固定處置政策**：🔴 與 🟡 `[重要]` 必修（`[既有]` 同標準），修復與再審重複到零必修項為止（不限再審次數）、🟡 `[一般]` 不自動修而在最後問一次、🔵 只列報告；commit / push 授權改成**開頭一次取得**（參數或提問一次），之後不再逐步問（結尾的 Step D「待你決定」除外，且不影響已完成的 commit）。審查本體不重抄，一律「依 /code-review Step N」引用 `code-review.md`；本檔只寫政策差異。

## Execution playbook（依序執行；中段不要漂移）

| Step | 做什麼 | 工具 | 產出 |
|---|---|---|---|
| A | 授權取得 + 旗標解析 | 解析參數；都沒帶 → 文字提問一次（`--unattended` 不問） | `AUTH ∈ {commit, push, none}`、`LOOP=<N\|off>` |
| B | 審查（code-review Step 0 → 4；第 2 輪起只審增量） | `Skill(code-review)` | 「═══ Code Review 報告 ═══」區塊 |
| C | 固定處置政策（取代 code-review Step 5） | Edit + 重跑重現指令 + `crcheck` + 再審，照「收斂規則」循環 | 每筆 closed / blocked / 待裁決 / suggestion + 前後輸出 |
| E | commit / push（AUTH ≠ none、0 blocked 且收斂規則放行；分段時逐段判斷與提交；`--loop` 下每輪一次，先過 Step L ⑤ scope 漂移檢查） | `crgate snap --run` / `git add <files>` / `crgate verify` / `git commit -F` / `git push` | 預覽紀錄 + `git log -1 --stat` + push 結果 |
| L | 迴圈判定（僅 `--loop`；⑤ 於 E 前先檢，其餘 E 後） | snapshot 比對 + fingerprint 集合 + `git status --porcelain` | `ROUND k: 續 \| 停（原因）` |
| D | 收斂報告（全部輪次結束後一次） | 純文字 + `git status --short` | 處置表 + 逐輪一行 + working tree 狀態 +「待你決定」提問 |
| F | 收尾 | 純文字 | `結果：…` 一行 |

## 使用方式

```bash
/review-fix                       # 開頭問一次要不要 commit / push
/review-fix --commit              # 收斂後自動 commit（不 push）
/review-fix --push                # 收斂後自動 commit 並 push 當前分支
/review-fix --fix-only @src/api   # 只審查 + 修復，不動 git
/review-fix --loop --commit       # 審→修→commit 迴圈，預設最多 3 輪（--loop 5 為上限）
/review-fix --unattended --push   # 無人值守：只認旗標授權、全程不提問；可再加 --loop
```

**參數規則**：`@path` `--staged` `--independent` `--full-report` 原樣透傳給 /code-review（`--independent` 已是預設、帶不帶同效）。`--commit` / `--push` / `--fix-only` / `--loop [N]` / `--unattended` 為本命令專屬，可任意組合（前三者互斥）。`--loop` 後下一個 token 是正整數才當 N 吃掉，否則視為省略（N=3）；>5 → 以 5 計並印一行提示；僅 `--loop 0` 或 `--loop` 後接非旗標的非數字（如 `--loop abc`）才報錯停止。**不接受** `--no-commit`、`--with-pr-draft`：帶了 → 報錯停止，提示「只審不 commit 請用 `--fix-only`；要 PR 草稿請用 `/code-review --with-pr-draft`」。

## Step A — 授權取得（第一步，先於 Step B）

- `--commit` → AUTH=commit（只 commit）｜`--push` → AUTH=push（commit 並 push 當前分支）｜`--fix-only` → AUTH=none（只審查修復，不動 git）
- 三者**互斥**：同時帶 >1 個 → 報錯停止，不進 Step B
- **授權來源**：`--commit` / `--push` / `--unattended` 等授權旗標必須來自用戶親自輸入的指令或用戶在對話中的明文指示；模型不得自行帶授權旗標呼叫本命令
- `--loop` → 記錄基線 `git status --porcelain`（供 Step L ⑤ 比對）
- 都沒帶 → 明確提問一次並停下等回覆：「收斂後要自動 commit 嗎？請明確回覆：commit（只 commit）/ push（commit 並 push 當前分支）/ no（只修不 commit）」
- 回覆判定：只有 `commit` → AUTH=commit、`push` → AUTH=push；**「好」「ok」「嗯」、沉默、其他任何回覆一律視為 no** → AUTH=none
- **`--unattended`**：只接受上列旗標授權；都沒帶 → AUTH=none，**不提問**
- **`--loop`**：AUTH 對**同一 scope 的所有輪次與各段**有效，不逐輪、逐段重問（分段不限 `--loop`）；授權失效條件見 Step E ⑦
- 印一行 `AUTH=<值>（來源：參數 | 提問回覆 | unattended 預設）｜LOOP=<N|off>｜UNATTENDED=<yes|no>`，之後各步不再問 commit / push

## Step B — 審查（依 /code-review Step 0 → 4）

用 `Skill` 載入 `code-review`，照其 playbook Step 0 → 4 執行（Step 0 Hard rule、2 untracked、2.5、2.8、2.9、2.11、3.FP、3.R、3.99、4 全部照原文，不另抄）。透傳 `@path` `--staged` `--independent` `--full-report`。Step 4 報告印完**不進** code-review Step 5 / 6.5 的提問，改接本命令 Step C。送審紀錄（2.11）的 policy 一律 `strict`，整次執行（含 `--loop` 各輪與 Step D 選修）共用同一 `RUN_ID`，ROUND 持續遞增（例外：Step E「分段提交」每段各用一個；Step E ② 減檔或拆 commit 時換新 `RUN_ID` 送審，snapshot 與備份檔名仍用原值）。每次審查任務都附 Step C「高風險」「純測試缺口」兩條與「本組第幾次審查」（`--loop` 第 k ≥ 2 輪的增量審查寫「增量，不計次」）。

- **`--loop` 第 k 輪（k ≥ 2）**：不審全 scope，只審第 k−1 輪修復觸及的增量——**跳過 Step 0 的 `RUN_ID` 產生，沿用第 1 輪字面值**；取 code-review 5.5 ③ 的 snapshot（同一 `RUN_ID`，檔名 `snapshot-<repo 名>-<RUN_ID>-r<k>-<n>.diff`）比對上一輪修復前後兩份，只對差異處（＋上一輪修復新建的檔，全文）跑 Step 3；snapshot 一律在該輪 commit **之前**存，比對不受 commit 影響。交給 reviewer 的 dump 改用 2.11 ① 加 `--delta-from <第 k−1 輪第一次 capture 的 ROUND>`（組名沿用該次，不帶 `--staged`；上一輪修復觸及的範圍外檔、新建檔併入其中一組），讀回照 2.11 ③ 登記；delta 不算送審證據，本輪有修復、或有待認可 / 待定級的筆，才由 Step C 的再審補完整送審。2.5 `crcheck` 每輪照跑（帶 `--staged` 者第 2 輪起依 5.5 ② 不帶 `--staged`）；code-review Step 2 的暫存區對齊檢查只在第 1 輪跑（之後的不一致是修復自己造成的），改由 Step E ② 的 `crgate snap` 把關
- **`--unattended` 預設處置**（取代 code-review 中所有需用戶回覆處）：Step 0 Hard rule ②④ 等需裁決的歧義 → **停止並回報**，不猜｜Step 2 untracked → **一律不納入**，只列報告（③④ 判定照跑）

## Step C — 固定處置政策（取代 /code-review Step 5；不輸出四選一提示、不等回覆）

- **必修項** = 🔴 + 🟡 `[重要]`（分級見 code-review「分級判準」），`[既有]` 同標準；唯既有問題所在檔**本次沒改到** → 不修，列「既有待裁決」等 Step D 提問（code-review「不可放行例外」者 → 直接標 `[blocked]`，本輪不 commit，同列 Step D 提問）。必修項不得因「超出 ±5 行」「要改測試檔」而降成 `[suggestion]`，修復範圍依 5.5 ④
- **做法**：每筆進 code-review Step 5.5，次數依下方「收斂規則」；改檔前對該筆會動到的每個檔做備份 `b="${CC_LOG_DIR:?}/code-review/backup-<RUN_ID>"; mkdir -p "${b:?}" && chmod 700 "${b:?}" && cp -- <file> "${b:?}"/rf-<RUN_ID>-f<finding 編號>-a<該筆第幾次修復>-'<相對路徑，/ 換成 __>.bak'`（finding 編號與每筆的 a 編號整次執行遞增、不從 1 重來，結尾選修時也接續），修復新建的檔另記路徑（5.5 ③ snapshot 不含 untracked，**不可當還原來源**）；倒回時反向 Edit 套不上 → 對照該筆各次備份逐段還原，不得蓋掉其他筆的修復，仍無法還原 → 標 `[blocked]`。翻轉 → `✅ closed`（貼前後輸出）
- **收斂規則**（取代 5.5 ④⑤ 的次數上限；`--unattended` 同樣適用；中途不提問，留到 Step D 一次問）。照下列四步循環：
  1. 有「未解」→ 逐筆修到離開「未解」（狀態見下表），再統一跑 `crcheck`（跑法依 5.5 ②）
  2. 「合格審查」還不成立 → 再審，回第 1 步
  3. 沒有「未解」、合格審查成立、0 `[blocked]` → **放行**，進 Step E
  4. 沒有「未解」、合格審查成立、但有 `[blocked]` → 結束本步，不 commit

| 狀態 | 何時進入 | 之後 |
|---|---|---|
| 未解 | 審查、再審或 `crcheck` 報出必修項 | 必須修 |
| `✅ closed` | 重現指令翻轉 | 須經之後的再審認可；不認可、或又報出同一根因的變形 → 回到未解（純測試缺口的例外見下方該條） |
| `[refuted]` | 5.5 ⓪ 先驗有反證 | 須經之後的再審認可；不認可 → 回到未解，只能修，不得再次 refuted |
| 未能驗證 | 5.5 ⓪ 環境限制跑不出來；重現指令有副作用而標「待人工」者 | 須經之後的再審認可理由；不認可 → 回到未解。認可後列報告，再被報出不計 |
| 既有待裁決 | 既有問題停修、不能改，或所在檔本次沒改到 | Step D 提問；再被報出不計。主控改判既有者（code-review 2.11 ⑥）另須經之後的再審認可；不認可 → 回到未解 |
| 待定級 | 只審增量時報出的純測試缺口（不分 reviewer 或主 loop 的 `mutcheck`，也不看次數）；首次變異掃描判為等價、補不出測試的 SURVIVED、或因有副作用而未跑者；code-review 3.10 因有副作用而未跑者（不分 reviewer 或主 loop，也不看次數）；該組第 3 次審查起由主 loop 跑出的 SURVIVED | 不 `crgate add`，列入下一次完整再審（或終審）的任務逐筆定級：reviewer 標 `[重要]` → 未解；標 `[一般]` 或認可為等價 → 離開，並記下檔:行、變異內容與結論；該處程式與對應測試沒再變動時，再被報出或再跑出不計，有變動才重新待定級；唯 reviewer 之後把它標為 `[重要]` 或 🔴 → 一律進「未解」。還有任何一筆待定級 → 「合格審查」不成立 |
| `[blocked]` | 見下方各條 | 擋 commit；再被報出不計 |

  - **高風險**（本次引入者修到底才能 commit；既有問題停修後依下方「停修」處置）= 🔴，以及會讓行為、結果或資料出錯、造成安全問題、當機或服務中斷的 🟡 `[重要]`；測試缺口若守的是刪除 / 覆寫、權限 / 鑑權、機敏資料或 commit 閘門，也算高風險
  - **純測試缺口** = reviewer 確認現行程式行為正確，只是測試抓不到它被改壞（變異 SURVIVED、分支無測試），且不屬於高風險。該組第 1、2 次審查報出 → 照 `[重要]` 必修；第 3 次審查起 → reviewer 改標 `[一般]`（機器區塊填 GENERAL，正文註明「純測試缺口」），不擋 commit、列入 Step D 提問。次數只計涵蓋該組完整內容且 `STATUS=DONE` 的審查（含首輪；原審加補審合計算 1 次，重派、只審增量、未審完的不計），整次執行累計、不因「重新計數」歸零；重新分組時取組內各檔次數的最小值，但修復新建或帶入的檔併入既有組時沿用該組次數。**無法確定屬於哪一類 → 當高風險**；降級只能由 reviewer 判定，主控不得自行降級；先前已報為 `[重要]` 者不追溯降級，仍須修復並獲認可；第 3 次起、或只審增量時報出的變形若屬純測試缺口 → 另開新筆標 `[一般]`，原筆只看原重現指令是否翻轉並獲認可，不回到未解、不計修復失敗。只審增量時報出的純測試缺口一律標 `[一般]` 並註明「待定級」，不阻擋進入終審，由終審依當次次數定級
  - **首次修復時做變異掃描**：第一次再審送出前，對本次 diff 新增或改動的每個分支、回傳值與傳給下游的參數各弄壞一次（先高風險、後其餘），跑對應測試；SURVIVED → 當場補測試，判為等價變異（附理由）或補不出測試者 → 進入「待定級」；補的測試視同 5.5 的修復（備份、記路徑、納入審查範圍與提交清單）。用 `mutcheck`（用法與結果判讀同 code-review 3.10；`BASELINE-FAIL` 補非機敏的假設定再跑，仍失敗視同沒有可跑的測試）在暫存副本上做、可並行，副本不得含機敏檔。跑之前依 code-review 3.10「變異的副作用防護」逐一確認，無法確認者不跑、進入「待定級」。變更不可信（見 code-review 開頭「審別人的程式」）→ 整段不跑，自洽驗證的測試同樣不跑，列「⚠️ 未能驗證」。純文件或該處沒有可跑的測試 → 略過，報告註明
  - **審查範圍** = 原審查 scope（分段時為該段的檔；`--loop` 第 k ≥ 2 輪為該輪增量，取法見 Step B）＋ 本輪所有修復觸及的檔（含 scope 外與新建的檔）＋ code-review 2.11 ① 要求另加的必修編號所在檔與依據檔（即使本次沒改到）
  - **合格審查**：最後一次改動（含倒回）之後，審查（可由原審加補審合計；終審後內容沒變、也沒有待認可或待定級筆的組沿用終審結果，重審過的組以最新結果為準）完整涵蓋審查範圍、各範圍最後一次審查的 `STATUS` 皆為 `DONE`（原審未完成的部分以補審結果為準），沒有報出任何進入「未解」的項目，且所有 `closed`、`[refuted]`、「未能驗證」與改判既有者都已獲認可、沒有「待定級」。首輪審查符合同樣條件（沒有改動、沒有待認可或待定級的筆）→ 也算
  - **再審怎麼審**：審查範圍未達 code-review 2.8 門檻 → 每次都審整個範圍，並標出修復增量；達門檻 → 先只審修復增量，增量不再報出必修項後，再依 2.8 分組做一次全範圍終審；終審後又有改動、或仍有待認可 / 待定級的筆 → 只重審內容有變、或有待認可筆（`closed` / `[refuted]` / 「未能驗證」/ 改判既有 / 待定級）的檔所在的組（不屬於任何組者另成一組），其餘組沿用
  - **再審送審**：每次再審依 code-review 2.11 ①–③，審整個範圍與終審用完整 capture；達門檻時「只審修復增量」加 `--delta-from <該組上一次 capture 的 ROUND>`（新成立的組與 2.11 ① `index` 組不加），其中的認可不算數，由終審重答。reviewer 報的 RED / IMPORTANT 被 3.FP / 3.R 移出或降級者，同 `[refuted]` 須經再審認可；2.11 ④ 所列的必修項（含調高等級者）照其登記；移入「既有待裁決」時依 2.11 ⑥ `waive --kind existing`（再被報出而有新編號者同樣登記）
  - **再審任務必附**：歷次必修項清單（crgate 完整編號、狀態、修法或反證或理由；即 2.11 ② 的未結編號清單，含曾 waive 但本次選修者；後者 crgate 不會擋，不認可仍算未解），要求 reviewer 逐筆以 `review=` 答認可 / 不認可（讀回後依 2.11 ③ 核對），並判定新報的是否與某筆同一根因（由 reviewer 判，主 loop 不自行認定）；另寫明「本組第幾次審查」（只審增量者寫「增量，不計次」）、待定級清單、已定級清單（檔:行、變異內容與結論），並照抄上方「高風險」「純測試缺口」兩條，讓 reviewer 據以標級，每筆 `[重要]` 在正文註明屬於哪一類（只影響級別，發現的問題照樣全部列出；首輪審查的任務同樣附上）；除此之外不得加入會壓低回報的措辭（例「只報嚴重的」「前面審過不必再列」）
  - **同一問題反覆修不好**：同一根因累計修 3 次仍未解決（重現指令未翻轉、再審不認可、又報出變形（純測試缺口的例外見上），任一即算該次修復失敗；同一次修復最多算一次）→ 非高風險：該筆停修，其餘照修。高風險：不停修，但須**換一種做法**修（不得只微調前次修法），最多再 3 次（累計 6 次）；仍未解決才停修
  - **未審完不算審過**：reviewer 失敗、逾時、被 deny、`STATUS` ≠ `DONE` → 依 code-review 2.11 ③ 補審未完成的範圍一次；規則不允許補審、或補審後仍未完成 → 標 `[blocked] 未審完：<原因>`，提前結束本步。之後有審查完整涵蓋該範圍 → 解除
  - **再審次數不設上限**：再審次數不是停止條件，只要還有「未解」就繼續修、繼續審（`--unattended` 同）。再審（含終審、補審）每滿 10 次 → 印一行進度「review-fix 已再審 N 次：<各次新報必修項數>」，續行不停。其他停止條件照各條
  - **空轉**：沒有任何檔案改動、也沒報出新必修項的再審（含重派），連續 3 次仍不成立「合格審查」（同一批派出的各組合計 1 次，全部讀回後才判斷；例：reviewer 一直漏答 `review=`）→ 標 `[blocked] 未審完：<原因>`，提前結束本步
  - **提前結束時**：不再修、不再審、不 commit；仍「未解」者逐筆標 `[blocked] 未處理：未審完`，已改部分不還原（既有問題 → 倒回後移入「既有待裁決」；不可放行例外仍標 `[blocked]`、不還原）；尚未獲認可的 `closed`、`[refuted]`、「未能驗證」與待定級的筆在報告註明「未複核」。全部照列 Step D
  - **計數**：整次執行合計，`--loop` 跨輪沿用
- **停修，或依 5.5 ④ 不能改**（以下取代 5.5 ⑤ 的處置表與 ⑥，中途不提問；「倒回」定義沿用 5.5 ⑤）：
  - 本次引入的 🔴、不可放行例外 → `[blocked] 未能自動修復：<原因>`，**不還原已改部分**
  - 本次引入的 🟡 `[重要]` → 倒回，同標 `[blocked]`
  - 既有問題 → 倒回，移入「既有待裁決」，**不擋 commit**；唯 `crcheck` 仍對它報 FAIL → 標 `[blocked] 既有 crcheck FAIL`，不再為它再審
  - 續處理其他筆；報告末列 blocked 清單**含檔案路徑**。**任一 `[blocked]` → 本輪禁止 commit（不論 AUTH；分段時限該段與依賴它的段）**，禁止降級混過
- 🟡 `[一般]`：不自動修，標 `[suggestion]`，列入 Step D 提問；用戶選修後修不好 → 倒回，維持 `[suggestion]`
- 🔵 不修，僅列入報告
- **派 agent 修復**：預設由主 loop 自己 Edit；修法跨多檔且需自行設計時才派 `Agent(subagent_type:"general-purpose")`（prompt 用「finding #N」與檔:行描述）。**不派 `opus-reviewer` 做修復**（審查與修復分開，再審才獨立）。被 deny → 主 loop 自己 Edit，不換寫法重試
- **全部修完統一重跑 `crcheck` 一次**；新冒出的必修項同樣依本政策處置（次數依「收斂規則」）
- **再審做法（何時跑、審哪些依「收斂規則」）**：派全新 `opus-reviewer` 審查，再審的 diff 一律用 2.11 ① 的 dump（HEAD → 工作樹，不帶 `--staged`；2.11 ① `index` 組除外）；`--loop` 第 k ≥ 2 輪（不論有無 `--staged`）另附上一輪增量（即本輪 Step B 的 delta dump；上一輪已 commit，完整 dump 不含它），兩份都給才算涵蓋審查範圍，機器區塊的 ROUND / GROUP 與 `diff=` 一律填完整 dump 的，delta 只供參考（本輪修復改到已納入的 untracked 檔、或修復新建的檔 → 該檔全文一併交 reviewer）；某支測試與它守的程式自該測試上次跑完 `mutcheck` 後都沒有改動 → 不重跑該支，其餘照 3.10 跑；終審與終審後的重審（未達門檻者為每次再審）前核對審查範圍內每支新增或改動的測試、以及被修復改到的程式所對應的測試，缺者補跑（因副作用不跑、已列待定級或已定級，且該測試與它守的程式之後都沒再變動者，不算缺）
- Go 變更必須重跑 `crcheck` 的 Go 閘門（gofmt / vet / build / test），紅燈未清不得進 Step E commit
- 3.99 fast-path YES 且 0 🔴 **且 0 🟡** → 跳過本步；有 🟡 時仍照上述政策處理
- **誤報清單**：本命令不輸出誤報指認提示，**一律不寫入** code-review 3.FP 清單（`--unattended` 尤其禁止）

## Step E — commit / push（AUTH ≠ none、0 blocked，且 Step C「收斂規則」放行條件成立才進；分段時逐段判斷；`--loop` 下每輪結尾各一次）

**分段提交**（AUTH ≠ none，且審查依 code-review 2.8 分成 2 組以上時；其餘情形整個 scope 就是一段）：某段達成放行條件，就先對該段跑下列 ①–④，其餘段繼續修與再審，不等整個 scope 收斂。分段時，本檔各處的「放行」「結束本步」「提前結束」（含「不再修、不再審」）「不 commit」「禁止 commit」都只指該段與依賴它的段；「空轉」的檔案改動、新必修項與連續次數逐段各計；再審總次數與每滿 10 次的進度行仍為整次執行合計。
- **放行條件**：該段最後一次改動後有涵蓋它的完整審查且 `STATUS=DONE`、0 未解、`closed` / `[refuted]` / 「未能驗證」/ 改判既有者皆獲認可、0 待定級、`crcheck @<該段各檔>` 無 FAIL、0 `[blocked]`（各詞定義同「收斂規則」，審查範圍改為該段）
- **切段**：Step B 派審前定好，與分組清單一起印。預設一組一段；已知互相依賴的組、同一次改名的新舊路徑併為一段。修復帶入的檔歸該筆所在段；該檔屬於別的未提交段 → 兩段合併。切段當下暫存區已有任何變更（`git diff --cached --quiet` rc≠0，含帶 `--staged`）→ 不分段，整個 scope 當一段：分段須取消別段的暫存，`git rm --cached`、`git add -f`、`--renormalize`、`--chmod` 這類只存在暫存區的變更會因此消失
- **`RUN_ID`**：每段從第一次 capture 起各用一個（第一段用原值，其餘依序加 1，`"${CC_LOG_DIR:?}/code-review/gate/<值>"` 目錄已存在就再加 1），之後固定不換；本檔與 code-review 的 `RUN_ID`、「本 run」都指該段的，只有備份檔名仍用原值。原因：`crgate snap --run` 核對該 run 的全部必修項，共用一個時，別段未結、或已認可但還沒提交的編號都會擋下本段。reviewer 報的必修項留在該報告的 run，忽略也對編號所在的 run 執行；`crgate add` 登記到造成它的段。所在檔屬於另一個未提交的段 → 兩段合併；不屬於任何段（本次沒改到）→ 由造成它的段承擔，本來就有的由報出它的段承擔；判斷不出是哪段造成，或由多段共同造成 → 由其中一個未提交的段承擔（reviewer 報的由報出它的段；主控發現的任選一段 `crgate add`），修復帶入的檔也歸該段，其他未提交的段一律視為依賴該段，直到該段提交。5.5 ③ 的 snapshot 改用 `git --literal-pathspecs diff HEAD -- <該段各檔>`
- **依賴與順序**：每次 commit 後 HEAD 必須自洽（測試可過、不引用尚未提交的東西）。引用別段未提交的內容、必修項的依據檔屬於別段、或 `crcheck` FAIL 起因於別段的檔 → 依賴該段，排在它之後提交；反過來，本段刪除、改名或改了介面（函式簽名、參數、輸出格式、設定鍵、檔案路徑）的東西仍有舊用法：在別段的 HEAD 版本（要兩段一起改才會對）→ 互相依賴；在本次沒改到的檔 → 本段的「未解」；後段先收斂 → 等前段，或合併成一個 commit；互相依賴 → 合併。合併時沿用其中一段的 `RUN_ID`，把另一段的檔以新組名補一次完整送審，另一段未獲認可的編號依 2.11 ④ 重登、要忽略者重新 `waive`
- **自洽驗證**（② 取得 `tree=` 後、③ 之前）：在 repo 根執行 `d=$(mktemp -d) && GIT_INDEX_FILE="$d/index" git read-tree <tree> && GIT_INDEX_FILE="$d/index" git checkout-index -a --prefix="$d/t/" && echo "$d/t"`，之後的 Bash call 都用印出的字面路徑（變數不跨 call），驗證完刪除該暫存目錄；工作樹沒有其他未提交變更時不必匯出，直接在工作樹做。兩項都要過：
  - 引用檢查：該段引用的檔與符號都在匯出的目錄內；該段刪除、改名或改介面的東西，全目錄 `grep -rnF` 沒有舊用法
  - 測試：在匯出的目錄跑該段對應的測試（副作用防護同 code-review 3.10）；要用到被 ignore 的依賴目錄（`vendor/`、`node_modules/` 等）→ 先複製進去，不得帶機敏檔；要在 git repo 內才能跑 → 先在該目錄 `git init`。沒有對應測試（純文件、設定）→ 只做引用檢查。失敗訊息指向缺機敏檔或外部服務而補不齊，且同一支測試在工作樹通過、或在工作樹也因同一個環境原因失敗（視同沒有可跑的測試，同 Step C 的 `BASELINE-FAIL`）→ 以引用檢查為準，預覽註明「自洽測試因環境未跑成」並附失敗訊息
  - 不過 → 起因於別段未提交的內容 → 照上一條處理；起因於本段 → 「未解」；HEAD 上本來就這樣 → 依既有問題處置；查不出原因 → 與其餘未提交的段合併，已沒有其他段 → 「未解」
- **暫存區**：切段時是空的，之後只該有本段 `git add` 加入的內容。某段 `git add` 後沒有 commit 成功 → 先 `git --literal-pathspecs reset -q -- <該段各檔>`（只取消暫存，內容留在工作樹；其中的新檔仍在該段的提交清單）再處理其他段，否則別段的 `crgate snap` 會 rc 3；出現不是本流程加入的暫存 → 不取消，依 ② rc 3 處置
- **blocked**：只擋該段與依賴它的後段（後段標 `[blocked] 依賴 <段名>，未提交`；前段提交後即解除，不需修復，但要重新判斷放行條件：依據的檔在前段修復中變過 → 先再審），其他段照常；已提交的段不受影響、不撤回。唯 commit 後核對不符 → 其後各段都會疊在該 commit 上，一律視為依賴它
- **`--loop`**：是否分段、切段與各段 `RUN_ID` 只在第 1 輪決定，之後各輪沿用，不因增量未達 2.8 門檻而重判（Step B「沿用第 1 輪字面值」指該段自己的值，`--delta-from` 取該段 run 內的 ROUND；該輪沒有增量的段略過）。每輪各段各自提交，各段都已提交、無改動或 blocked 後才進 Step L；Step L ⑤ 於每段提交前各檢一次。**`--unattended`**：同樣分段，切段、排序與合併由主控決定，不提問

**`--loop` 下先跑 Step L ⑤ scope 漂移檢查，命中則本輪不 commit**；第 k ≥ 2 輪沒有留下任何修復改動 → 跳過本步。

1. **產 message**：Read `code-review-commit.md`，依其 Step 6（6.0–6.4 同規則），**無 AI 署名**；`--loop` 每輪各自一個 commit：第 1 輪 subject 依 code-review Step 6 描述整體變更，第 2 輪起才寫該輪修復的 why；分段時每段各一個 commit，subject 寫該段的 why；有修既有問題 → body 另列「順帶修正既有問題：<檔:行 — why>」
2. **預覽（不可省略、不停等）**：印與 /code-review Step 6.5 **同格式**的預覽；預授權已於 Step A 取得，預覽只留紀錄，印完直接往下；預覽前同 code-review 6.5 寫 commit-msg 檔並跑 `crgate snap --run`，附帶各行（code-review 6.5 所列，含 `主控自審認可`、`BINARY`）同樣原文貼進預覽（rc 4 → 依下方處置；其他 rc≠0 → 依 ⑥ 標 `[blocked]`，rc 3 時列出 `INDEX …` 行），token 記字面值，③ 執行時依 code-review-commit.md Step 7 做 crgate verify；rc 1 → 依該檔「預授權流程」重試一次，仍失敗或其他 rc≠0 → 依 ⑥ 標 `[blocked]`，不得改用不帶 verify 的 commit；印出 `CRCHECK-OVERRIDE` → 依 ⑥ 標 `[blocked]`
   **rc 4** → 列出各行，回 Step C 處理後再重跑本步；同一行原文連續 3 次處理後仍出現 → 依 ⑥ 標 `[blocked]`。不得拿掉 `--run` 或加 `--unreviewed` 繞過：
   - `UNREVIEWED` → 對該檔完整再審；`UNRESOLVED` → 附該編號再審（屬既有待裁決而漏登記者補 `waive --kind existing`；用戶減檔或拆 commit 所致 → 依 code-review 6.5 以新 `RUN_ID` 重新送審，授權沿用，同樣計入再審次數）
   - `MECHANICAL` → 視為「未解」，修復後再審；屬既有且已停修 → 直接 `[blocked] 既有 crcheck FAIL`，不耗再審；`crcheck` 跑不起來 → `[blocked]`
   - `REPORT-CHANGED` → 再審無法解除：把原內容放回原路徑後重跑；放不回 → `[blocked]`
3. **執行（照 `code-review-commit.md` Step 7 的指令與禁止項，含 `skip-add`、`add-u` 規則）**：`git --literal-pathspecs add -- <逐檔列出>`——只收審查 scope 內變更檔 + 5.5 改到的檔（**scope 外**被 5.5 改到的檔：修復前 `git --literal-pathspecs diff --quiet -- <file>` 乾淨且非 untracked、或該檔由本次修復新建，才准納入，否則不納入、該筆標 `[blocked]` 禁 commit）；敏感檔規則同 /code-review Step 2 untracked ④ → `crgate verify <token> --msg-file <commit-msg 檔>`（rc≠0 → 依 ② 處置）→ `git commit -F <commit-msg 檔> && git rev-parse HEAD`（印出的 hash 即 `<COMMIT>`）→ `git log -1 --stat` → 依該 Step 7「commit 後核對」，不符 → 不做 ④，依 ⑥ 標 `[blocked]`
4. **AUTH=push** → 先查 `code-review-commit.md` Step 7「不可推送名單」，rc≠0 → 不 push、列出並請用戶處理（commit 仍算完成）；rc 0 → `git push`（當前分支、**非 force**、不帶 `--delete`）；失敗 → **不重試、不 force**，commit 留本地，報告失敗原因，commit 仍算完成（分段時後段提交後照常 push，會一併帶上前段，不算重試）
5. **AUTH=none 或 `--fix-only`** → 不動 git，印「未 commit，變更留在 working tree」
6. **有任何 blocked** → 不論 AUTH 都不 commit（分段時限該段與依賴它的段），印「blocked N 筆，本輪禁止 commit，變更留在 working tree」。`crgate snap` / `verify` 依 ② 處置後仍 rc≠0，`git commit` 失敗，或 commit 後核對不符 → 標 `[blocked] commit 未完成：<原因>`（`--loop` 依 Step L ④ 停止）；解除方式見 Step D
7. **授權失效**：Step A 之後審查 scope 被用戶中途增減（加減 `@path`、改要納入的 untracked；Step 2 untracked 的**首次**選擇不算；審查 scope 不變、只減少提交的檔或拆 commit 也不算）→ AUTH 強制歸 none，只能以 Step A 提問重新取得（不得重新解析旗標自動恢復；`--unattended` 下不提問，直接停止）
8. **`--unattended` 下動作被 hook 或權限擋下** → 記一行到報告 `DECISIONS:`（動作 / 擋下訊息 / 已跳過），跳過該動作續行，不換寫法重試

## Step L — 迴圈判定（僅 `--loop`；⑤ 於 Step E 前先檢，其餘每輪 Step E 後執行）

本輪結束後**任一成立即停**，否則 k+1 回 Step B：
① 本輪無 blocked 且沒有留下任何修復改動（無必修項，或全數 refuted / 已倒回）→ `收斂`；有留下修復 → 續下一輪審該增量｜② k = N → `達上限`｜③ **無進展**：本輪 finding fingerprint 集合（算法同 code-review 3.FP）與上一輪相同 → `無進展`｜④ 任一 blocked（本輪不 commit；分段時其他可提交的段先提交完）→ `blocked`｜⑤ **scope 漂移**：`git status --porcelain` 對比 Step A 基線，出現「基線 ∪ scope ∪ 各輪修復觸及檔」以外的**新增**變更檔 → AUTH 失效、`scope 漂移`；**此項在 Step E 之前先檢**，命中則本輪不 commit
每輪印一行 `ROUND k/N: 🔴 a 🟡 b → <續 | 停：原因>`。

## Step D — 收斂報告

```
═══ 🔧 Review Fix 收斂報告 ═══
AUTH=<commit|push|none>｜LOOP=<N|off>｜🔴 closed N / blocked N｜🟡 [重要] closed N / blocked N｜🟡 [一般] suggestion N｜既有 closed N / 待裁決 N｜🔵 N
| 級別 | 檔:行 | 處置 | 重現指令 翻轉前 → 翻轉後 |
| 🔴 | manage.sh:142 | ✅ closed | 命中 1 行 → 零命中 |
| 🟡 [重要] | api.php:88 | ✅ closed（補測試 ApiTest.php） | SURVIVED → KILLED |
| 🟡 [重要] [既有] | log.js:40 | ✅ closed | 1504 → 300 |
| 🔴 [既有] | old.php:12 | 待裁決：本次沒改到此檔 | — |
| 🟡 [一般] | util.sh:12 | [suggestion] 待你決定 | — |
| 🟡 [一般] | ApiTest.php:40 | [suggestion] 純測試缺口（第 3 次審查報出） | — |
| 輪次 | 🔴/🟡 | commit | 停止原因 |        ← 僅 --loop；每輪一行
| R1 | 2/3 | a1b2c3d | 續 |
| R2 | 0/1 | e4f5a6b | 續 |
| R3 | 0/0 | 無 | 收斂 |
| 段 | 檔案 | commit | push 結果 |        ← 分段提交表，僅分段時；每段一行，`--loop` 下段名前加輪次
| api | api.php、ApiTest.php | a1b2c3d | 成功 |
| ui | log.js | 無（blocked：依賴 core，未提交） | — |
再審 N 次，新報必修項：<首輪 → 各次，例 15 → 6 → 1 → 0>（`--loop` 接續寫）｜停修：<筆號 + 修復次數 + 原因；無則寫「無」>
blocked 清單（含檔案路徑）：<無則寫「無」>
untracked 未納入：<僅 --unattended；無則寫「無」>｜DECISIONS：<僅 --unattended；無則寫「無」>
═══════════════════════════
```

各筆一行，重現指令輸出翻轉前 / 後各只貼 1 行；commit 欄無則寫「無」、push 失敗註明。表後印 `git status --short` 原文。

**待你決定**（有既有待裁決、`[一般]` 或任何 `[blocked]` 時必印，全程只問這一次；`--unattended` → 只列清單、不問）：逐筆編號列「級別｜檔:行｜一句後果｜建議修法」（純測試缺口另註明）（blocked 在前、既有待裁決次之），問「要修哪幾筆？回編號 / 全部 / 不修」。Step F 收尾照常先跑完，再以此提問結束回覆。用戶選了之後：
- **修復**：該筆依 Step C 修復並再審，「收斂規則」重新計數（所選各筆的次數與再審次數歸零；未選的停修筆仍不修、不計）；選到「未審完：<原因>」→ 以補審該範圍代替修復；選到「未處理：未審完」→ 該筆回到未解，先修復再補審；選到「既有 crcheck FAIL」→ 可再修，或用戶明確選擇忽略時依 code-review 2.11 ⑥ `waive --kind user`，收下即解除；選到「依賴 <段名>，未提交」→ 改修它依賴的段，該段提交後本段即解除，同一次 Step A 提問取得的授權涵蓋兩段；選到「commit 未完成」→ 不需修復，請用戶先排除原因（commit 後核對不符者 commit 已在本地：用戶看過差異後自行決定推送或撤回，撤回後才往下）；提交清單任一檔在放行後又被改過、或無法確認沒改過 → 先依收斂規則再審；之後以 Step A 提問重新取得授權，重跑 Step E ② ③，通過即解除；仍停修 → 依 Step C 處置並維持原標記，只回報、不再問
- **commit**：AUTH 不沿用，修復留工作樹，只能以 Step A 提問重新取得。依當下狀態三選一：
  - 仍有「commit 未完成」以外的 `[blocked]`（含 `--loop` 前幾輪已 commit、末輪 blocked）→ 不 commit、也不提問 commit；選修後 blocked 清零才可提問，本次 scope 與修復觸及檔中未 commit 的變更（範圍依 Step E ③）合併成一個 commit（body 分列）
  - 0 blocked（「commit 未完成」不計，下同）且本次變更已 commit → 選修另開 commit
  - 0 blocked 且本次變更尚未 commit → 動手選修前先問：先單獨 commit 本次變更，或與選修合併成一個 commit（body 分列）
  - 分段時以上逐段判斷：選修歸該編號所在 run 的那段，「合併成一個 commit」限同一段；跨段者依序各自 commit
- **收尾**：選修結束後再跑一次 Step F

## Step F — 收尾

印一行（`--loop` 為全部輪次結束後一次）：

`結果：<commit 短 hash（--loop 列全部輪次、分段列各段），或「未 commit」>｜🔴 closed N / blocked N｜🟡 closed N / blocked N / suggestion N｜push：<成功 | 失敗：原因 | 無>｜報告：<各次審查 findings 檔的絕對路徑>`

## 鐵律

- Step 0 失敗 → abort，**不印 Step F 結果行**
- 任一 blocked（修不好、未審完、無法還原、commit 未完成）→ **該輪禁止 commit**（不論 AUTH；分段時限該段與依賴它的段，已提交的段不受影響），`--loop` 於該輪結束時停止
- Step A 未得明確 `commit` / `push` 回覆 → 一律 AUTH=none；`--unattended` 只認旗標，不提問
- 授權旗標只能來自用戶親自輸入或對話中明文指示；模型不得自行帶授權旗標呼叫本命令
- `--unattended` 全程不得出現需要用戶回覆的提問；歧義 → 停止回報（Step B）；不寫誤報清單
- `--loop` 上限 5 輪；AUTH 只對同一 scope 有效，scope 漂移 → 停止、不 commit
- 不接受 `--no-commit`（改用 `--fix-only`）
- Step E 預覽不可省略（不停等，但必須印出）；push 非 force、失敗不重試
- 本命令的自動 commit 限 Step A 明確授權、限審查 scope 檔案集、push 非 force、無 AI 署名
