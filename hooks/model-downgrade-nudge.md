# model-downgrade-nudge

Claude Code 的 Stop hook：Claude Code 曾因安全機制把 Opus 換成別的模型，而目前回覆的模型仍不是原本那個時，提醒你可以換回。只提醒，不擋，也不會自己切換模型。註冊方法見 README 的「選用 hooks」。需要 `python3`。

## 什麼時候會觸發

每次 Claude 回覆結束時讀整份 transcript，兩個條件都成立就提醒（子代理的紀錄不算）：①有 `model_refusal_fallback` 事件，且它的 `originalModel` 以 `claude-opus-` 開頭；有多筆時只看最後一筆，但沒有 `originalModel` 或它不是 `claude-` 開頭的模型名的不算；②最後一筆有模型名稱的 assistant 訊息，其模型以 `claude-` 開頭，且與上述原模型不同。比對時不計 `[1m]` 之類的後綴，也不計結尾的日期（`-YYYYMMDD` 或 `@YYYYMMDD`），例如 `claude-opus-4-5` 與 `claude-opus-4-5-20251101` 算同一個。

同一個 session 對同一個目前模型只提醒一次；換成另一個還沒提醒過的模型會再提醒，換回已提醒過的則不會。這裡比對的是名稱（不含 `[1m]` 之類的後綴），同一個模型帶日期與不帶日期算兩個。

## 輸出

`model-downgrade-nudge：本 session 曾因安全機制從 claude-opus-5 換走，目前回覆的模型是 claude-opus-4-8。要換回可輸入 /model claude-opus-5`

指令裡是原模型的全名，不是 `opus` 這種別名：別名所指的版本會隨時間與設定改變，不一定是原本那個。

## 故障時

永遠 exit 0，不影響 Claude Code。缺 `python3`、輸入不正確、transcript 讀取失敗時，會顯示一行 `model-downgrade-nudge：WARN …`，表示這次沒有檢查；原因沒排除前，每次回覆結束都會顯示。transcript 不存在不算故障：Claude Code 是非同步寫入它，也可以設定成不寫。

transcript 不是一般檔（例如 FIFO、目錄或裝置檔）時算讀取失敗，不讀它的內容，也不會卡住；檢查之後、開檔之前才被換成這些也一樣，在這段期間消失則當成不存在。transcript 是指向一般檔的 symlink 時照常讀，是懸空的 symlink 則算讀取失敗。路徑含中文等非 ASCII 字元時照常處理，不受語系影響。

## 寫了哪些檔

都在 `CC_LOG_DIR` 之下（`claude_start.sh` 會設定它），新建的檔與目錄只有你能讀。下列 log、目錄 `model-downgrade-nudge/`、狀態檔若是 symlink（含懸空）就不寫該項；後兩者是 symlink 時不去重、照樣提醒。執行途中才被換成 symlink 也一樣：檔案由開檔動作本身拒絕 symlink，目錄則在進入後確認不是經由 symlink。`CC_LOG_DIR` 本身是 symlink 則照常寫，路徑含空白或中文等非 ASCII 字元也一樣：

- `model-downgrade-nudge/<session_id>`：這個 session 已提醒過的模型，每行一個，不會自動清理，可以直接刪掉
- `model-downgrade-nudge.log`：每次提醒或 WARN 一行

狀態檔或 log 不是一般檔（例如 FIFO 或目錄）時不讀也不寫，不會卡住。

`CC_LOG_DIR` 未設或不是絕對路徑，或 zsh 載入不了 `zsh/system` 或 `zsh/stat` 模組時，完全不讀寫這些檔，也不會另外提示。這時，以及狀態檔無法讀寫或 session_id 含英數、`_`、`-` 以外的字元或超過 128 字元時，提醒照常，但每次回覆結束都會重複。

## 限制

- transcript 路徑無法轉成檔名時（含 NUL，或 JSON 裡有不成對的 `\ud800` 之類的跳脫），不檢查，顯示 transcript 讀取失敗的 WARN。
- transcript 的上層目錄是懸空的 symlink 時，當成 transcript 不存在：不檢查，也不會有 WARN。
- 事件名稱與 `originalModel` 欄位來自實際觀察到的 transcript，不是官方文件保證的格式；**格式若改變就不會提醒**，也不會有 WARN。
- 只看原模型是 Opus 的情況，從其他模型換走不提醒；最後一次是從其他模型換走時，更早從 Opus 換走的也不再提醒，包括先從 Opus 換到 Sonnet、再從 Sonnet 換走的情況。
- 最後一次事件的 `originalModel` 認不得（例如不是 `claude-` 開頭）時會略過它，仍依更早的事件提醒，這時提示的原模型可能不對。
- 提示的模型名不含 `[1m]` 之類的後綴；原本有用 `[1m]` 的話要自己加上。
- 多餘的提醒：換走之後你自己改用別的模型，仍會提醒，每個模型一次。
- 漏判：換回後又被換到已提醒過的模型，不會再提醒，即使這次的原模型是另一個 Opus。
- 漏判：名稱只差結尾日期就視為已換回，即使兩邊的日期不同，例如原為 `claude-opus-4-5-20251101`、目前為 `claude-opus-4-5-20260101`。
- 多餘的提醒：同一個模型的其他寫法認不得，會當成不同模型，例如 `claude-opus-4-5-20251101` 與 `claude-opus-4-5-20251101-v1:0`、`claude-opus-4-5@20251101` 與 `claude-opus-4-5@latest`、`claude-opus-4-20250514` 與 `claude-opus-4-0`。訊息會列出兩個名稱，看得出是同一個就不必切換。
- 狀態檔或 log 若是 hard link，分辨不出來，會照常在原檔尾端加一行（模型名，或 log 的一行）。只有能寫入 `CC_LOG_DIR` 的人做得到。
- `CC_LOG_DIR` 本身與它的上層允許是 symlink，所以執行途中被換掉時，會寫到換過之後的位置，或是已經進入、隨後被移走的原目錄，例如 log 與狀態檔分在兩處；狀態目錄恰好在建立之後、進入前後連同上層被換掉時，也可能這次不去重。寫的內容只有上述兩種，只加在檔尾，不會清掉原有內容，也不會有提示。只有能更動這些上層目錄的人做得到。
- 狀態目錄在進入之後才被移走或換掉時，這次的紀錄會寫在被移走的那個目錄，所以之後會再提醒一次。只有能寫入 `CC_LOG_DIR` 的人做得到。

## 測試

`./hooks/model-downgrade-nudge.test.sh`，結尾印通過與失敗數，有失敗時 exit 1。非 UTF-8 語系是用包裝過的 `python3` 模擬，不需要系統裝有特定語系；macOS 的檔名編碼固定是 UTF-8，在那裡只驗得到 hook 有沒有開啟 Python 的 UTF-8 模式，驗不到沒開時會讀不到中文路徑。以 root 執行時會略過檔案沒有讀寫權限的測試，並印出「略過」。
