# ctx-nudge

Claude Code 的 Stop hook：主對話的 context 用量超過門檻時，提醒你壓縮或換新 session。只提醒，不擋，也不會讓對話繼續。

註冊方法見 README 的「選用 hooks」。需要 `jq`。

## 什麼時候會觸發

每次 Claude 回覆結束時（包括被其他 Stop hook 要求繼續之後的那幾次），如果這個 session 還沒有「已提醒過」的標記檔，就讀 transcript 尾端 400 行，取最後一筆主對話（非子代理）的 assistant 訊息，把 `input_tokens`、`cache_read_input_tokens`、`cache_creation_input_tokens` 相加；**大於** 400000 就提醒。每個 session 只提醒一次。

門檻可用環境變數 `CTX_NUDGE_LIMIT` 改，接受 1 到 15 位、開頭不是 0 的整數；其他值一律當成 400000。

## 輸出

`ctx-nudge：目前 context 約 452000 token，已超過 400000。建議用 /compact 壓縮，或把進度寫成筆記後開新 session`

## 故障時

永遠 exit 0，不影響 Claude Code；例外只有「限制」寫的一種情況：zsh 載入不了 `zsh/system` 模組，transcript 又在途中被換成 FIFO 時會卡住。缺 `jq` 或 `tail`、輸入不正確、transcript 不可讀（包括上層目錄沒有進入權限，或路徑中有連不到目標的 symlink，或查完到開檔之間被換成不是一般檔的東西）、transcript 的檔名含非 ASCII 字元（見「限制」）或解析失敗時，會顯示一行 `ctx-nudge：WARN …`，表示這次沒有檢查；原因沒排除前，每次回覆結束都會顯示；例外是標記檔已存在（已提醒過）的 session：hook 不再讀 transcript，所以不會有 transcript 相關的 WARN。transcript 不存在（包括查完到開檔之間剛好被刪除）不算故障，不會顯示任何東西：Claude Code 是非同步寫入它，也可以設定成不寫。

## 寫了哪些檔

都在 `CC_LOG_DIR` 之下（`claude_start.sh` 會設定它），新建的檔與目錄只有你能讀。下列 log、目錄 `ctx-nudge/`、標記檔若是 symlink（含懸空）就不寫該項（`ctx-nudge/` 的例外見「限制」）；後兩者是 symlink 時不去重、照樣提醒。`CC_LOG_DIR` 本身是 symlink 則照常寫：

- `ctx-nudge/<session_id>`：已提醒過的標記，不會自動清理，可以直接刪掉
- `ctx-nudge.log`：每次提醒或 WARN 一行。它不是一般檔（例如 FIFO 或目錄）時不寫

`CC_LOG_DIR` 未設或不是絕對路徑，或 zsh 載入不了 `zsh/system` 模組時，完全不寫檔。這時，以及標記檔寫不進去時，提醒照常，但無法記住提醒過，所以超過門檻後每次回覆結束都會重複；其他 Stop hook 讓 Claude 繼續時，同一輪就可能重複好幾次。

## 限制

- 漏判：尾端 400 行內沒有主對話的 assistant 訊息時（例如剛好有大量工具結果），這次不提醒。
- 漏判：transcript 的寫入可能落後，讀到的可能是前一筆訊息的用量。
- 漏判：用 `/compact` 壓縮後又漲回門檻以上，同一個 session 不會再提醒。
- 用量是由 transcript 的欄位推估，不是 Claude Code 的正式數字；欄位名稱若改變，會算成 0 而不提醒。
- 目錄 `ctx-nudge/` 是不是 symlink，會在建立標記檔前、進入這個目錄之後再查一次；若恰好在進入時是 symlink，查之前又換回一般目錄，標記檔會建在連結指到的目錄，而且不會有提示。只有能寫入 `CC_LOG_DIR` 的人做得到；內容只有一個整數，也不會覆寫已有的檔。
- `ctx-nudge.log` 是不是一般檔，會在開檔前先查；若恰好在查完到開檔之間被換成 FIFO，不會卡住：沒有程式在讀它時，這一行 log 不寫；有程式在讀時，這一行會送給那個程式（FIFO 已滿就丟掉）；那個程式若又剛好在開檔後、寫入前離開，這一行同樣不寫。提醒或 WARN 都照常印出，結束碼仍是 0。這些情況都不會有提示。只有能寫入 `CC_LOG_DIR` 的人做得到。
- transcript 也是先查再開；若恰好在查完到開檔之間被換成 FIFO，會顯示 WARN，不會卡住。但 zsh 載入不了 `zsh/system` 模組時，只能直接開檔：這時若被換成 FIFO，hook 會卡住，直到有程式打開它寫入並關閉，或 hook 被 Claude Code 逾時終止；若是剛好被刪除，會顯示解析失敗的 WARN。只有能更動 transcript 所在目錄的人做得到。
- transcript 的檔名（路徑的最後一段）含非 ASCII 字元（例如中文）時，顯示 WARN，不檢查用量：zsh 5.9 的 `sysopen` 會開錯這種檔名，改用別的方式開檔又可能卡住。目錄含這種字元不受影響；zsh 載入不了 `zsh/system` 模組時本來就是直接開檔，也不受此限。Claude Code 自己取的 transcript 檔名只有 ASCII 字元。
- 用量超過 15 位數視為 transcript 異常，顯示 WARN。

## 測試

`./hooks/ctx-nudge.test.sh`，結尾印通過與失敗數，有失敗時 exit 1。測試會先清掉你設的 `CTX_NUDGE_LIMIT`，設過門檻也不影響結果。
