---
description: 快速 commit：只掃 debug 殘留與敏感檔，不做深度審查；列出檔案清單與 message，明確授權後才 commit
argument-hint: "[@path ...] [--staged] [--no-commit]"
disable-model-invocation: true
---

# Git Commit

對當前 git repo 的未提交變更做**快速 commit**：不跑深度 code review，只保留最小安全閥（debug code / 敏感檔），直接產出高品質 Conventional Commit。

> 需要完整審查（OWASP / 效能 / 語言條件檢查）請改用 `/code-review`。本指令定位是「變更已確認沒問題，只想要一個好的 commit」。

## Execution playbook（依序執行，不要漂移）

| Step | 動作 | 預期 tool call | 預期輸出 |
|---|---|---|---|
| 0 | 鎖定 git repo | `whereami`（fallback `pwd && git rev-parse --show-toplevel`），再跑 `git status --long` | 一段 repo 狀態原文 |
| 1 | 收集變更 + 已 staged 檢查 | 並行 git status / 檔名清單 / log → 取 `tree=` → 看該 tree 的 diff | 變更 stat 摘要 + 已 staged 清單 + `tree=` |
| 2 | 最小安全閥掃描 | 純推理（掃 Step 1 印出的內容） | debug code / 敏感檔 / conflict marker 命中清單 |
| 3 | 產 commit message | 純推理 + 自我 lint | `<type>(<scope>): <why-subject>` + body |
| 3.5 | **commit 授權 gate** | 寫訊息檔、取 token，輸出預覽後**停止** | `git add` 清單 + 未納入清單 + message 全文 + token |
| 4 | 執行 commit | 照 Step 4 指令區（核對 token → `git add` 逐檔 → 再核對 → `git commit -F`） | `git log -1 --stat` 驗證 |

**鐵律**：
- Step 0 失敗（不在 git repo / submodule pointer-only）→ abort，不要硬跑後面
- Step 1 已 staged 的檔有非本次範圍的 → 停下告知用戶，**不得**一併提交，也**不得**自行 unstage
- Step 2 命中 🔴（敏感檔 / debug code）→ 停下詢問用戶，**不自動 commit**
- Step 3 commit message 未過 self-lint → 重寫，不要硬送
- Step 3.5 未得明確授權 → **禁止**任何 `git add` / `git commit`（安全閥全綠也一樣）
- 加 `--no-commit` → 跑到 Step 3 即停（只報告掃描結果與 message，不進 Step 3.5、不 commit）

---

## 使用方式

```bash
/commit                          # commit 當前目錄全部變更
/commit @path/to/file            # 限定 scope（單檔或目錄）
/commit @src/api @src/db         # 多 scope
/commit --staged                 # 只 commit 已 stage 的變更
/commit --no-commit              # 只掃安全閥 + 產 message，不 commit
```

**參數規則**：
- `@path` token 一律當 **scope filter**（限定 commit 哪些檔案）
- `--staged` / `--no-commit` 是 flag
- **不接受** dir 名作位置參數（要切目錄請先 `cd` 再呼叫）

---

## Step 0 — 鎖定 git repo（強制第一步，不可省略）

**第一個 tool call 必須是 `whereami`**（不存在則 fallback `pwd && git rev-parse --show-toplevel && git status -sb`），輸出原文回貼給用戶。

**Hard rule — 環境一致性檢查**（違反必須 abort）：

1. 不在 git repo 內 → 立即 abort，提示「請先 cd 到 git repo 再呼叫」
2. PWD ≠ git repo root：
   - 用戶有給 `@path` 且 path 都落在當前 PWD 子樹內 → 繼續
   - 否則 → 列出衝突請用戶裁決，**禁止**自動 cd
3. **偵測到 submodule pointer 變更而非實際內容變更** → 提示用戶 `cd` 進該 submodule 內重跑，**拒絕**在 superproject root 對 submodule pointer commit
4. detached HEAD / rebase / merge / cherry-pick / revert 中 → 警告當前不是常態 commit 時機，問用戶是否真要繼續。一律另跑 `git status --long`，看檔案清單之前的文字判斷（`-sb` 不印進行中的操作，不能用來判斷）；用戶要繼續 → 在 Step 3.5 預覽註明，例如「此 commit 會完成進行中的 merge」

---

## Step 1 — 收集變更

並行執行（本步、Step 3.5 與 Step 4 的指令都在 repo 根執行，不在根時用 `( cd '<repo 根>' && … )`）：

```bash
git status -sb
git diff --staged --stat
git diff --stat
git log --oneline -10                 # 看 commit 風格（判斷中英文）；尚無 commit 時報錯屬正常，語言用繁中
# 以下三份檔名清單一律看整個 repo，不隨 @path 限縮；改名會列成舊路徑 D + 新路徑 A
git -c core.quotePath=false diff --staged --ignore-submodules=none --name-status --no-renames   # 已 staged（含 submodule 指標）
git -c core.quotePath=false diff --ignore-submodules=dirty --name-status --no-renames           # 未 stage（submodule 只有內部未提交變更者不列，它不會被提交）
git -c core.quotePath=false ls-files --others --exclude-standard                                # 新檔（untracked）
```

這裡先不看檔案內容：內容一律在第 4 項取得 `tree=` 之後才看，掃描、預覽與提交的才會是同一份。

**路徑寫法**：路徑相對 repo 根、寫實際檔名（多個檔逐一分開包）。凡是代入指令單引號內的值（路徑、分支名、repo 根、訊息檔路徑），一律用單引號包，值裡的每個 `'` 都寫成 `'\''`，其他字元照原樣；不跳脫的話，值的後半段會被當成指令執行。清單中仍被雙引號包住的檔名（含 `"`、`\` 或控制字元）先還原跳脫再用。

依序處理：

1. **無法繼續的情形**：清單出現 `U`（衝突未解）→ 停下請用戶先解；範圍內沒有變更（`--staged` 則為沒有已 staged 的檔）→ 印「沒有可 commit 的變更」後結束；此時若 rebase / merge / cherry-pick / revert 仍在進行中（Step 0 第 4 條），再加印一行「<操作> 仍在進行中，本次範圍沒有可提交的變更；請依 `git status --long` 的提示自行完成或放棄」（`/commit` 不建立沒有檔案變更的 commit）
2. **提交清單**：預設為三份清單的全部檔；有 `@path` 只取 scope 內的；`--staged` 只取已 staged 的（與 `@path` 並用則取交集）。刪除的檔與改名的舊路徑都要列。新檔清單中以 `/` 結尾者是內嵌的 git repo，不納入並告知用戶
3. **已 staged 檢查**：先把已 staged 清單列給用戶。其中有不在提交清單的檔 → **停下**，列出這些檔，請用戶自行取消 stage 或改用能涵蓋它的範圍後重跑；不得一併提交，也不得自行 unstage（`git commit` 會提交整個 index）。`--no-commit` 時只列出、不停
4. **固定待提交內容**：依模式擇一執行，`base=`、`tree=`、`訊息檔=` 都記字面值（變數不跨 Bash call）

一般模式。`crgate` 由 ai-harness 提供，這裡用暫存 index 算出「提交清單全部 `git add` 後」的 tree，不動真實 index 與工作樹：

```bash
echo "base=$(git rev-parse -q --verify HEAD || git hash-object -t tree /dev/null)"
M=$(mktemp "${TMPDIR:-/tmp}/commit-msg.XXXXXX") && echo "訊息檔=$M" && crgate snap --msg-file "$M" -- <提交清單>
```

`--staged`。待提交內容就是目前的 index，同檔未 stage 的部分不提交，不用 `crgate`（它會模擬 `git add`，把未 stage 的部分也算進去）：

```bash
echo "base=$(git rev-parse -q --verify HEAD || git hash-object -t tree /dev/null)"
M=$(mktemp "${TMPDIR:-/tmp}/commit-msg.XXXXXX") && echo "訊息檔=$M" && echo "tree=$(git write-tree)"
```

帶 `--no-commit` → 不會 commit，不建訊息檔、不跑 `crgate`：只跑 `echo "base=…"` 那行，`<tree>` 留空；同時帶 `--staged` 時再跑 `git write-tree` 取得 `<tree>`。

`crgate snap` 的結果：

- rc 0 → 記下 `tree=`；這時的 `CRGATE=` 還沒綁定 message，不用。`NO-RUN` 表示沒有深度審查紀錄，屬正常
- 印 `skip-add=<檔>`（已 stage 為刪除，或上層目錄已換成 symlink、會隨它一起刪除）→ 仍在提交清單、預覽標「刪除」，但不列入 `<待 add 檔>`
- 印 `add-u=<檔>`（已追蹤、但位於被 ignore 的目錄）→ 不列入 `<待 add 檔>`，改列 `<add-u 檔>`
- `<待 add 檔>` = 提交清單扣掉以上兩種
- rc 3 → **停下**，原文列出 `INDEX …` 行，不得自行 unstage，請用戶處理後重跑：
  - `刪除但仍在磁碟`：做過 `git rm --cached`、檔案還在，一般模式會把它加回版控。要移出版控 → 加進 `.gitignore`，或用 `/commit --staged` 照 index 提交這筆刪除；不移出 → `git restore --staged -- '<檔>'`
  - `範圍外已 stage`、`其下有未列入的檔` 或「會帶入清單外的變更」→ 改用能涵蓋這些檔的範圍，或由用戶取消 stage
- rc 2 → 停下，回報錯誤原文
- 找不到 `crgate` → 停下，請用戶在 `~/.zshrc` 載入 ai-harness 的 `claude_start.sh`、從新的終端機重開 Claude Code；或自行 stage 後改用 `/commit --staged`（不需要 `crgate`）

5. **確認清單**：`<tree>` 有值時，以下列出的就是該 tree 的全部變更，也就是會進 commit 的內容，預覽以它為準：

```bash
git -c core.quotePath=false diff --ignore-submodules=none --name-status --no-renames '<base>' '<tree>'
```

`<tree>` 留空時改跑下面這行，只取其中屬於提交清單的檔，再加上提交清單中的新檔（untracked），合起來就是確認清單。檔案還在不在以這裡的標記為準，不要用「路徑存在」判斷：檔案換成同名目錄時路徑仍存在，但舊檔會標 `D`；submodule 指標在工作樹是目錄，但不會標 `D`：

```bash
git -c core.quotePath=false diff --ignore-submodules=dirty --name-status --no-renames '<base>'
```

與提交清單逐檔比對：

- 確認清單有、提交清單沒有 → 列清單之後又有檔案被 stage，還沒經過第 3 項與敏感檔名檢查：列出這些檔並從 Step 1 重跑；重跑後又出現 → 停下，告知用戶有其他程式正在改 index。帶 `--no-commit` 時不重跑：列出檔名、註明不在本次範圍且未掃描，並從確認清單剔除
- 提交清單有、確認清單沒有 → 該檔最後與 base 相同（例如 stage 後又改回原樣），或 `--staged` 時已被取消 stage：不會進 commit，也不用掃描，告知用戶後繼續。提交清單不必改，一般模式仍照原清單執行 Step 3.5 與 Step 4；預覽時註明這些檔沒有變更會提交
- 確認清單是空的 → 同第 1 項「沒有可 commit 的變更」，含進行中操作的提示

6. **看內容**：供 Step 2 掃描。`<掃描範圍>` = 確認清單中標記不是 `D` 的檔，扣掉檔名已命中敏感檔者（只報檔名，不印內容）。為空（只有刪除，或其餘都是敏感檔）→ 不跑下面的指令（不給路徑會印出全部檔案），直接到 Step 2 檢查檔名。`--diff-filter=d` 不可省：目錄換成同名檔時，少了它會連目錄下已刪除的檔一起印出。輸出被截斷 → 分檔重跑到看完為止

```bash
B='<base>'; T='<tree>'; set -- <掃描範圍>
git --literal-pathspecs diff --ignore-submodules=none --no-color --no-ext-diff --no-textconv --no-renames --diff-filter=d "$B" ${T:+"$T"} -- "$@"
# diff 只印 Binary files … differ 的檔：不含 NUL 就是文字檔（例如設了 -diff 屬性），強制印出內容
git --literal-pathspecs diff --ignore-submodules=none --no-ext-diff --no-renames --diff-filter=d --numstat -z "$B" ${T:+"$T"} -- "$@" |
while IFS= read -r -d '' line; do
  case "$line" in -*) f=${line#-?-?} ;; *) continue ;; esac
  if [ -n "$T" ]; then n=$(git cat-file blob "${T}:$f" | LC_ALL=C tr -dc '\000' | wc -c)
  elif [ -L "$f" ]; then continue   # 已改成 symlink：連結的指向上面的 diff 已印出，不讀目標
  else n=$(LC_ALL=C tr -dc '\000' < "$f" | wc -c); fi
  if [ "$n" -eq 0 ]; then git --literal-pathspecs diff --ignore-submodules=none --text --no-color --no-ext-diff --no-textconv --no-renames --diff-filter=d "$B" ${T:+"$T"} -- "$f"
  else printf '未掃描內容（二進位）: %s\n' "$f"; fi
done
```

`<tree>` 有值時，新檔全文已在上面的 diff 內；留空時 diff 看不到新檔，先把 `<掃描範圍>` 中的新檔代入下面這段分類（沒有新檔就不跑）：

```bash
set -- <掃描範圍中的新檔>
for f in "$@"; do
  if [ -L "$f" ]; then printf 'symlink: %s -> %s\n' "$f" "$(readlink -- "$f")"
  else printf '待讀: %s\n' "$f"; fi
done
```

- `symlink:` → 不得 `Read`，也不得用 `cat`、`grep` 等會跟隨連結的方式開啟：git 只提交連結的指向，目標可能是 repo 外或被 ignore 的金鑰檔。印出的指向就是它的全文，照 Step 2 掃描，不列為「未掃描內容」。連到檔案、連到目錄、懸空（目標不存在）都同樣處置，不必檢查目標，也不展開目錄
- `待讀:` → 逐一 `Read` 全文，二進位檔列為「未掃描內容」

---

## Step 2 — 最小安全閥掃描（commit 前唯一強制的內容檢查）

本指令**不跑**邏輯正確性 / 安全性 / 效能 / 語言條件等深度維度（那是 `/code-review` 的職責）。只掃以下三類「絕對不該進 commit」的內容，範圍是 Step 1 第 6 項印出的新增行與新檔全文，加上第 5 項確認清單中標記不是 `D` 的檔名；刪除的行、刪除的檔與命令列工具的正式輸出不算：

**🔴 必須移除的 debug 程式碼**：

```
console.log / console.debug / console.trace / console.dir
debugger
print() / pp() / dump() / var_dump() / dd() / print_r()
fmt.Println（debug 用）/ println!（Rust debug）
binding.pry / byebug / ipdb.set_trace()
```

**🔴 禁止 commit 的敏感檔案**：

```
.env / .env.*（除 .example / .sample / .template / .dist 範本）/ .envrc
credentials.json / secrets.yaml / *.pem / *.key / *.p12 / id_rsa 等 SSH 私鑰
含明文密碼 / API key / token / DB connection string 的設定檔
~/.aws / ~/.ssh / .npmrc 含 token
```

**🟡 提醒（不阻擋）**：

- merge conflict marker 殘留（`<<<<<<<` / `=======` / `>>>>>>>`）→ 通常是漏解，🟡 但提醒確認
- 大段被註解的程式碼 / `TODO` / `FIXME` → 列位置但不阻 commit

**處置規則**：
- 命中任一 🔴 → 列出檔案:行號 + 證據（密碼 / 金鑰只寫類型，值一律遮蔽，不得印出原文），**停下詢問用戶**「要先移除還是堅持 commit」，未得明確回覆前不執行 Step 4；檔案有修改 → 從 Step 1 重跑
- 只有 🟡 → 一行提醒後繼續
- 有「未掃描內容」的檔 → 逐一列出並註明內容沒掃過，預覽時一併列出；不得印下一條的「通過」，改印 `⚠️ 其餘檔案掃描通過，以上檔案內容未掃描` 後繼續
- 全部乾淨 → 印一行 `✅ 安全閥掃描通過，無 debug code / 敏感檔` 後繼續

`--no-commit` 時命中 🔴 也只列出、不詢問，接著跑 Step 3，輸出掃描結果 + 預覽 commit message 後即停，不進 Step 3.5、不執行 Step 4。

---

## Step 3 — 產出 Commit Message

### 3.0 語言（hard rule）

**commit message 一律繁體中文**：subject + body + footer 全繁中。例外：
- `type` 字本身保留英文（`feat` / `fix` / `refactor` ...）
- `scope` 若是模組英文名保留英文（`auth` / `api/users`）
- 該 repo 既有 commit history 全英文 → 用 `git log --oneline -20` 抽樣判斷，全英文則沿用英文以維持一致；只要混雜或多繁中即用繁中
- 技術名詞 / 函式名 / API 路徑 inline 保留原文

### 3.1 Subject line（首行）

格式：`<type>(<scope>): <繁中 subject>`

- **type**：feat / fix / docs / style / refactor / perf / test / build / ci / chore / revert
- **scope**：可選，受影響模組（如 `auth` / `api/users` / `db`）
- **subject**：繁中 30 字內、結尾不加句號

**🔴 寫 why 不寫 what 的鐵律**：

| ❌ 寫 what（diff 看得到） | ✅ 寫 why |
|---|---|
| `update user model` | `恢復 3a2f1b9 漏掉的 email 唯一性` |
| `add try-catch` | `避免付款 retry 造成雙重扣款` |
| `change timeout to 30s` | `涵蓋歐洲尖峰時段上游慢回應` |
| `refactor login` | `為 SAML rollout 解耦 SSO 與密碼登入` |

**自我檢查**：subject 拿掉後，光看 diff 能推得出原因嗎？能 → subject 在說廢話、必須改寫成「為什麼要這個變更」。
**完整 worked example**（Go 後端 / Vue 前端，從 diff 推 Why / Impact / Test plan 到最終 message）→ 見同目錄 `commit-examples.md`，寫不出 Why 段時才 Read。

### 3.2 Body（空一行後）

寫三段（「Why」必填，其餘缺項可省；trivial diff 可只留 Why）：

```
Why:
<這次變更要解決的問題 / 痛點 / 對齊的 spec / 上游決策。
若關聯 issue / PR / incident，引用 ID。>

What changed:
<這個 diff 在做什麼。bullet list，每點一句。
僅在 diff 不直觀時寫；trivial diff 此段可省。>

Impact / Risk:
<會影響哪些 caller / 模組 / 部署環節。
breaking change 必明寫；需要特定部署順序必標。>
```

### 3.3 Footer

- `BREAKING CHANGE: <描述>` — 一律觸發 major 版號
- `Refs: #123` / `Closes: #456` — issue / PR 連結
- **禁止**加 `Co-Authored-By: Claude` / `Generated by ...` 等 AI 標記（除非用戶明確要求）

### 3.4 自我 lint（送出前最後關卡）

呼叫 `git commit` 前對自己生成的 message 跑這份檢查：

- [ ] subject 符合 3.0 語言規則（繁中為主，技術名詞保留原文；repo 全英文時例外）
- [ ] subject 繁中 ≤ 30 字 / 英文 ≤ 50 字、無句號
- [ ] subject 不是「what 的同義改寫」（用 3.1 的自我檢查）
- [ ] body 每行 ≤ 72 字
- [ ] 「Why」段不為空
- [ ] breaking change 已標 footer
- [ ] 不含 AI 標記

任一項未過 → 重寫 message，不要硬送。

---

## Step 3.5 — Commit 授權 gate（hard rule，無例外）

Step 3 產出 message 後，先把全文寫入 Step 1 的訊息檔並取得 token（同一個 Bash call）：

```bash
cat >| '<訊息檔>' <<'COMMIT_MSG_EOF' &&
<type>(<scope>): <subject>

Why:
...

Impact / Risk:
...
COMMIT_MSG_EOF
[ "$(git rev-parse -q --verify HEAD || git hash-object -t tree /dev/null)" = '<base>' ] &&
out=$(crgate snap --msg-file '<訊息檔>' -- <提交清單>) && printf '%s\n' "$out" &&
printf '%s\n' "$out" | grep -qxF 'tree=<tree>' &&
echo "分支=$(git symbolic-ref -q HEAD)" || echo '與掃描時不同，不得預覽'
```

`--staged` 時，把 `out=` 與 `printf … | grep` 兩行換成下面兩行，印出的 `STAGED=` 就是 token：

```bash
[ "$(git write-tree)" = '<tree>' ] &&
echo "STAGED=$({ git symbolic-ref -q HEAD; git rev-parse -q --verify HEAD; git write-tree; git hash-object --no-filters '<訊息檔>'; } | git hash-object --stdin)" &&
```

印出「與掃描時不同」→ 掃描後內容或 HEAD 變了，從 Step 1 重跑。否則 token 與 `分支=` 記字面值（detached HEAD 時分支為空；預覽顯示原分支名，不加跳脫），**完整輸出下列預覽，然後停下**：

```
即將執行：
  git add <逐一列出，一行一個，含 新增/修改/刪除 標記；預覽前就已 staged 的另標「已 staged」>
  未納入（working tree 仍有變更）：<逐一列出，含 --staged 時同檔未 stage 的部分，無則寫「無」>
commit message 全文：<type>(<scope>): <subject> + <body 全文，不省略>
分支與 token：<分支> <CRGATE=… 或 STAGED=…>
```

然後**明確提問並停止**：「以上是否確認 commit？（需明確回覆 `commit` / `go` / `確認` / `授權`；「好」「嗯」「ok」一律視為**不**授權）」

- 未得明確授權 → **禁止**執行任何 `git add` / `git commit`
- 授權只對預覽的 token 有效：之後內容、message、HEAD 或分支有變，授權即作廢
- 用戶要求改 message 或增減檔案 → 改完**重跑本步預覽**，不得沿用先前授權；增減檔案須先從 Step 1 重跑
- Step 2 安全閥全綠時同樣要跑本步（全綠不是授權）；本步與 `/code-review` Step 6.5 的授權語意相同

---

## Step 4 — 執行 commit

以下在同一個 Bash call 執行。`<提交清單>` 含刪除的檔與改名的舊路徑；`<待 add 檔>` 或 `<add-u 檔>` 為空 → 刪掉對應的那行。`<分支>` 可能含 `'`、`;`、`$`，代入時照 Step 1「路徑寫法」跳脫（`refs/heads/don't` 寫成 `'refs/heads/don'\''t'`）：

```bash
[ "$(git symbolic-ref -q HEAD)" = '<分支>' ] &&
crgate snap --msg-file '<訊息檔>' -- <提交清單> | grep -xF 'CRGATE=<token>' &&   # 先核對，不符就不動 index
git --literal-pathspecs add -- <待 add 檔> &&   # 顯式列檔，禁止 git add -A / .（避免吃進 .env）
git --literal-pathspecs add -u -- <add-u 檔> &&
crgate verify '<token>' --msg-file '<訊息檔>' &&   # 核對真正要提交的 index
git commit -F '<訊息檔>' &&
git log -1 --stat &&                  # 驗證 commit 結果
{ [ "$(git rev-parse 'HEAD^{tree}')" = '<tree>' ] || echo 'hook 改了內容，與預覽不同：git diff --stat <tree> HEAD'; }
```

`--staged` 時不跑 `git add`，改用：

```bash
[ "$({ git symbolic-ref -q HEAD; git rev-parse -q --verify HEAD; git write-tree; git hash-object --no-filters '<訊息檔>'; } | git hash-object --stdin)" = '<token>' ] &&
git commit -F '<訊息檔>' &&
git log -1 --stat &&
{ [ "$(git rev-parse 'HEAD^{tree}')" = '<tree>' ] || echo 'hook 改了內容，與預覽不同：git diff --stat <tree> HEAD'; }
```

- 核對不符（沒有印出 `CRGATE=<token>`、`CRGATE MISMATCH`、或 `--staged` 的比對不成立；都沒有 commit）→ **授權作廢**，告知用戶，從 Step 1 重跑並重新取得授權；不得拿掉檢查硬送，也不得自行 unstage（`CRGATE MISMATCH` 時檔案已 `git add`，一併告知）
- 流程結束（已 commit 或用戶取消）→ `rm -f '<訊息檔>'`
- 印出「hook 改了內容」→ commit 已成立，列出差異檔由用戶裁決，不要自行 amend 或還原

**禁止**：
- `git add -A` / `git add .`（先 `git status` 過濾 untracked）
- `git commit --amend`（除非用戶明確要求 amend）
- `git commit --no-verify`（除非用戶明確要求略過 hooks）
- pre-commit hook 失敗 → 修問題後**新建** commit，不要 amend；修改前先告知用戶，修完（或 hook 已自行改檔）從 Step 1 重跑並重新取得授權
- `git push`（commit 授權不含 push）

---

## 與 /code-review 的差異

| 項目 | /commit | /code-review |
|---|---|---|
| 審查深度 | 最小安全閥（debug / 敏感檔） | 深度（邏輯 / 錯誤處理 / 完整性） |
| 安全審查 | 無 | OWASP |
| 效能審查 | 無 | 含 N+1 / cache / IO |
| 語言條件檢查 | 無 | 自動 detect 後套對應 |
| Commit message 品質 | Why/What/Impact 三段 | Why/What/Impact/Test plan 四段（Why 必填） |
| 適用 | 變更已確認、只要好 commit | 重要功能 / PR 前 |

---

## 注意事項

1. **不做深度 review**：要查邏輯 / 安全 / 效能改用 `/code-review`
2. **🔴 安全閥命中**：debug code / 敏感檔必須詢問用戶，不自動 commit
3. **不主動加 AI 標記**：commit message 預設不含 `Co-Authored-By: Claude`
4. **用戶決策權最終**：是否 commit、如何處理問題由用戶決定
