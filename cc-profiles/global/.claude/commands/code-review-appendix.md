---
disable-model-invocation: true
---

# Code Review — 規模分流與進階 opt-in（附錄）

由 `/code-review` Step 2.8 與「進階 opt-in」引用，**不單獨使用**。2.8 門檻觸發才 Read Step 2.8 段；帶 `--with-pr-draft` 或用戶要求時才 Read「進階 opt-in」段；未命中不讀、也不要憑印象套用。

---

## Step 2.8 — 規模分流細則（門檻與計數排除見主檔 Step 2.8）
**前置判定：同質批次不 fan-out**（派 worker 前先跑）。若 `crcheck [batch]` 顯示變更集為**同目錄 + 同副檔名**且 **stat 眾數佔 ≥80%**（例：`眾數 +2/-2 ×29`），視為同質批次，**不分組**，仍整體派一個 reviewer（主檔 2.9，prompt 附本段），由 reviewer 依下列同質批次法審，主 loop 不自審：① Read **全部 outlier 檔**（必，離群就是漏改的形狀）② 隨機抽 **2 個眾數檔** Read 確認 pattern 一致 ③ 對 **pattern 本身**做一次 Step 3 推理（語意只改了一次，判一次即可）④ 3.8 完整性用同目錄同前綴檔案清單對照 changed 清單找漏改：

```bash
# 同族但本次未改的檔 → 逐一判定是否該改
comm -13 <(git diff --name-only [--staged] -- <dir> | sed 's|.*/||' | sort) <(ls <dir>/<prefix>*.<ext> | sed 's|.*/||' | sort)
```

只有**非同質**的 >10 檔 / >500 行才走下列分組 fan-out：

① 按目錄 / 語言 / 職責分組，每組 ≤5 檔且 ≤250 行，**組間檔案集不相交**，分組清單先印給用戶看
①-耗時 預估耗時拆組：被審檔含**單檔 >1500 行**者該檔單獨成組，同組不再併其他被審檔
② 每組派一個 `Agent(subagent_type:"opus-reviewer")` 並行跑 Step 3（label `opus-reviewer-high-<slug>`）。**review 子項一律由 `opus-reviewer` 等級執行（effort high），不得改派其他 agent 類型**；純機械且與審查判斷無關的收集（跑 lint / 逐檔 stat）留在主 loop 用一次 `crcheck` 解決，不另外派 worker
③ agent prompt 必含：Step 3 相關段落、finding 格式（含重現指令欄位）、分級判準 D1–D7、**只准回報自己分到的檔案**
④ 主 loop **不自己逐檔讀 diff**（會爆 context 並漂移），只做：彙整去重統一分級 → **抽驗** 🔴 自己重跑重現指令（≤5 筆全驗，>5 筆隨機抽 5）（不符 → 該組退回重跑，報告已登記者以新 ROUND 重新 capture）→ 補跑跨組維度（3.1 原子性、3.8 跨檔引用一致性，單組看不出來）
⑤ agent 回報後主 session **必須核對**，不得直接採信

---

## 進階 opt-in（預設不跑）

- **A** PWD 含 `.github/` 或 commit 慣例引用 `#NNN` → `gh issue list --state open --search "is:assignee:@me" --limit 5`，在 Why 段提示「這是不是要 close 的 issue」
- **B** repo 有 `.husky/` / `.pre-commit-config.yaml` / `lefthook.yml` → 提示該 hook 會跑哪些檢查，避免與 Step 2.5 重複
- **C** >10 檔且偵測到多種 type（feat + refactor + chore）→ 建議拆成數個 commit 並列分組；用戶說不拆 → 照 Step 2.8 分流審完
- **D** 本次 message 明顯偏離 `git log --oneline -20` 風格 → 一句提示，不阻擋
- **E** `--with-pr-draft` → 附加產出 PR description（沿用 Why / Impact / Test plan + `git --literal-pathspecs log --format='%an' -- <file>` 推 reviewer hint）
