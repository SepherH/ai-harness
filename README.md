# ai-harness

Shell functions and slash commands for [Claude Code](https://claude.com/claude-code). Clone it, source one file from your `~/.zshrc`, and everything is available in new terminals. Docs and comments are in Traditional Chinese.

一組給 Claude Code 用的 shell 函式與 slash command。clone 後在 `~/.zshrc` 載入一個檔案就能用。

## 安裝

```zsh
git clone https://github.com/SepherH/ai-harness.git ~/ai-harness
echo 'source ~/ai-harness/claude_start.sh' >> ~/.zshrc
```

重開終端機，跑 `harness status` 看載入了什麼、還缺哪些工具。

需要 zsh（macOS 預設就是）、git、jq、python3、curl、whois；dig 選用（`ipinfo` 查反向 DNS）。Windows 請用 WSL，尚未驗證。

## 它會做什麼

- 載入 `claude_start.d/` 裡的函式。不會動到你原有的函式與 alias：模組裡有函式跟你的同名，就整個模組不載入並告訴你是哪個；同名的 alias 以你的為準。
- 把 slash command 與 agent 逐檔連結到 `~/.claude/`。已有同名檔就略過，不覆蓋、不刪除。
- 載入時不連網、不用 sudo、不安裝東西、不自動更新。

## 目前有的功能

| 指令 | 用途 |
|---|---|
| `harness status` / `update` / `unlink` | 看狀態 / 更新（先列出變更再問） / 移除連結 |
| `whereami` | 印出 repo、submodule、分支與變更數 |
| `ipinfo`、`/ipinfo` | 查單一 IP 的組織與位置 |
| `domaininfo`、`/domaininfo` | 查網域註冊資訊 |

## 設定

| 想做的事 | 方法 |
|---|---|
| 放自己的 key 或覆寫 | 複製 `claude_start.local.example.sh` 為 `claude_start.local.sh`（不進版控） |
| 停用某個模組 | `export AI_HARNESS_DISABLE="08-netinfo-security"`，放在 `source` 之前 |
| 不要連結 slash command | `export AI_HARNESS_LINK=0`，放在 `source` 之前 |
| 報告改放別處 | `export AI_HARNESS_HOME=<目錄>`，預設是這個 repo |

## 加一個功能

- 函式：放進 `claude_start.d/` 對應的 `.zsh`，或新增一個 `NN-名稱.zsh`，不必改入口。
- slash command：放進 `cc-profiles/global/.claude/commands/`，重開終端機就會連結。
- 在 `tests/` 補測試。

這裡的程式會在每個人開終端機時執行，所以 PR 都要維護者看過才合併。不要放入金鑰、公司資訊或內部網址；`git config core.hooksPath .githooks` 可在 commit 前擋下金鑰（需要先安裝 [gitleaks](https://github.com/gitleaks/gitleaks)）。

## 授權

MIT
