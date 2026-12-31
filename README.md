# ai-harness

Shell functions and slash commands for [Claude Code](https://claude.com/claude-code). Clone it, source one file from your `~/.zshrc`, and everything is available in new terminals. Docs and comments are in Traditional Chinese.

一組給 Claude Code 用的 shell 函式與 slash command。clone 後在 `~/.zshrc` 載入一個檔案就能用。

## 安裝

```zsh
git clone https://github.com/SepherH/ai-harness.git ~/ai-harness
echo 'source ~/ai-harness/claude_start.sh' >> ~/.zshrc
```

重開終端機，跑 `harness status` 看載入了什麼、還缺哪些工具。

需要 zsh（macOS 預設就是）、git 2.31 以上、jq、python3、curl、whois；dig 選用（`ipinfo` 查反向 DNS）。Windows 請用 WSL，尚未驗證。

## 它會做什麼

- 載入 `claude_start.d/` 裡的函式。不會動到你原有的函式與 alias：模組裡有函式跟你的同名，就整個模組不載入並告訴你是哪個；同名的 alias 以你的為準。
- 把 slash command 與 agent 逐檔連結到 `~/.claude/`。已有同名檔就略過，不覆蓋、不刪除。
- 載入時不連網、不用 sudo、不安裝東西、不自動更新。

## 目前有的功能

| 指令 | 用途 |
|---|---|
| `harness status` / `update` / `unlink` | 看狀態 / 更新（先列出變更再問） / 移除連結 |
| `whereami` | 印出 repo、submodule、分支與變更數 |
| `/code-review` | commit 前審查：機械檢查加一位獨立審查員，列出問題後等你決定；你明確同意才 commit |
| `/review-fix` | 審查後直接修必修的問題，修到再審通過；開頭會問一次要不要 commit，也可直接帶 `--fix-only`（不動 git）、`--commit` 或 `--push` |
| `/commit` | 快速 commit：先掃 debug 程式碼與敏感檔，再產生 commit message 給你看，你明確同意才 commit；不做深度審查、不 push |
| `crcheck` | 機械檢查：shell、Python、JS、PHP、JSON、YAML 等語法，金鑰，debug 殘留，Go 的 vet 與測試；也可單獨執行 |
| `ipinfo`、`/ipinfo` | 查單一 IP 的組織與位置 |
| `domaininfo`、`/domaininfo` | 查網域註冊資訊 |
| `/delegate` | 把重構拆成幾塊，派多個 subagent 同時做，中途可以改指令；沒指定切法時會先列出切分讓你確認 |
| `opus-worker`、`sonnet-worker`、`haiku-worker` | 三種 agent：需要判斷的工作、規則固定的批次工作、單次查詢。Claude 會依說明自動選用，也可以直接指名，用的是你自己的額度 |

## 第一次用 `/code-review`

在有未提交變更的 git repo 裡開 Claude Code，輸入 `/code-review --no-commit`，只出報告、不改檔也不 commit。習慣之後再用 `/code-review` 或 `/review-fix`。

- 用的是你自己的 Claude 額度。每次至少派一位 Opus 審查員，`/review-fix` 會多次再審，用量明顯較高。
- 報告與過程檔放在記錄目錄（`echo $CC_LOG_DIR`），不寫進你的專案。內容包含你的程式碼差異，請勿分享到公開場合。
- 專案自己的規則寫在它的 `CLAUDE.md`，審查會依它判斷。
- 建議安裝 `gitleaks` 與 `shellcheck`；沒有 `gitleaks` 時只用關鍵字比對金鑰，可能漏掉。
- `crcheck` 會執行專案裡的程式（例如 `go test`），也可能啟動 Docker 檢查 PHP 語法。審不信任的程式時設 `CRCHECK_NO_EXEC=1`。
- `semgrep` 要連網取得規則，預設不跑；要用就設 `CRCHECK_SEMGREP=1`。
- 登入 shell 是 bash 時（Linux、WSL 常見），在 `~/.zshrc` 加 `export CLAUDE_CODE_SHELL=$(command -v zsh)` 並從 zsh 啟動 `claude`，否則 Claude Code 會用 bash 執行指令、找不到這些函式。

## 選用 hooks

`hooks/` 裡的 hook 不會自動安裝，也不會動你的 `settings.json`。每支各自獨立，挑需要的用就好；詳細行為、限制與記錄檔看同目錄的同名 `.md`。

| hook | 事件 | 用途 |
|---|---|---|
| `ctx-nudge.sh` | Stop | 主對話的 context 超過 40 萬 token 時提醒你壓縮或換新 session |
| `model-downgrade-nudge.sh` | Stop | Claude Code 曾因安全機制把 Opus 換成別的模型、目前仍不是原本那個時，提醒你可以換回 |
| `tool-output-scan.sh` | PostToolUse | 掃描 `WebFetch`、Claude in Chrome 讀網頁（`get_page_text`、`read_page`）與 `Read`（只限 `~/Downloads/`、`~/untrusted/` 下的檔案）的輸出，疑似夾帶寫給模型的指令時提醒模型不要照做；只提醒、不擋 |

安裝：打開 `hooks/settings.example.json`，把要用的那個區塊（`{ … }`）加進 `~/.claude/settings.json` 裡 `hooks` 的同名事件陣列；repo 不在 `~/ai-harness` 時要改路徑。存檔後在 Claude Code 輸入 `/hooks` 確認有列出來。不用了就刪掉那個區塊。

- hook 自己出錯時（例如缺少它需要的 `python3`）不會擋你工作，會顯示一行 `<hook 名>：WARN …`。寫著「未檢查」或「未掃描」表示那次沒有檢查；`tool-output-scan.sh` 的其他 WARN 表示有掃，但沒有完整掃描（例如輸出過長時只掃前 200KB），或有命中但組不出完整提醒。例外：執行超過設定的 `timeout`（範例為 10 秒）會被 Claude Code 中止，這時不會有 WARN，操作照常放行。
- 記錄檔寫在 `$CC_LOG_DIR`。從沒有載入 `claude_start.sh` 的環境啟動 Claude Code 時沒有這個變數，就不寫檔：`ctx-nudge.sh` 與 `model-downgrade-nudge.sh` 會因此無法記住提醒過，符合條件時每次回覆結束都重複提醒；`tool-output-scan.sh` 只用它寫 log，掃描與提醒照常。

## 設定

| 想做的事 | 方法 |
|---|---|
| 放自己的 key 或覆寫 | 複製 `claude_start.local.example.sh` 為 `claude_start.local.sh`（不進版控） |
| 停用某個模組 | `export AI_HARNESS_DISABLE="08-netinfo-security"`，放在 `source` 之前 |
| 不要連結 slash command | `export AI_HARNESS_LINK=0`，放在 `source` 之前 |
| IP / 網域報告改放別處 | `export AI_HARNESS_HOME=<目錄>`，預設是這個 repo |
| 審查報告與記錄改放別處 | `export CC_LOG_DIR=<目錄>`，放在 `source` 之前 |
| 專案專屬的審查設定 | 在該專案放 `.claude/code-review.local.md`，格式見下 |

### 專案專屬的審查設定

`<專案>/.claude/code-review.local.md`，每行一個設定，都可省略；註解要自成一行：

```yaml
# 改到這些路徑時一定走完整審查
high_risk_paths:
  - app/Billing/
# 用哪個執行中的容器檢查 PHP 語法
php_container: my-php
# mv 與重導的空變數檢查也擋下（預設只警告）
varguard: strict
# 列在檢查結果裡的測試提示
test_hint: npm test
```

要加自己的機械檢查，建立 `claude_start.d/06-crcheck-project.zsh`（不進版控）定義 `_crcheck_project` 函式，寫法見 `06-crcheck.zsh` 內的說明。

## 加一個功能

- 函式：放進 `claude_start.d/` 對應的 `.zsh`，或新增一個 `NN-名稱.zsh`，不必改入口。
- slash command：放進 `cc-profiles/global/.claude/commands/`，重開終端機就會連結。
- 在 `tests/` 補測試。

這裡的程式會在每個人開終端機時執行，所以 PR 都要維護者看過才合併。不要放入金鑰、公司資訊或內部網址；`git config core.hooksPath .githooks` 可在 commit 前擋下金鑰（需要先安裝 [gitleaks](https://github.com/gitleaks/gitleaks)）。

## 授權

MIT
