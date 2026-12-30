---
description: 用 in-process subagent 做 master/slave 重構委派：master 派令、可隨時改令
---

用 in-process subagent 做 master/slave 重構委派：master 派令、隨時改令、命名可視化。底層 = `Agent` 工具（背景 spawn）+ `SendMessage`，無新 code、CC 原生能力。

## 使用方式

```
/delegate <重構任務描述>      # 分解任務並派送多個 slave subagent
/delegate                     # 互動：先問任務與切分方式
```

## Step 0：前置命名檢查（必做，決定 slave 的顯示名）

用你 context 已知的本 session 名當 slave label 前綴：

- 知道 master 的 session 名（已 `/rename`）→ 取 `<名>` 當前綴（例：`大哥帶小弟`）。
- 不確定 → **停下**問用戶要用什麼代號（或請用戶先 `/rename <代號>` 再 `/delegate`），slave 才能顯示 `<代號>-小弟N`。用戶不指定則用 `delegate` 當前綴。

## Step 1：切分任務

把重構切成 N 塊。用戶已指定塊數/檔案範圍則照辦；否則你依模組/檔案邊界合理切分，**逐塊列出待用戶確認**再派送。

## Step 2：spawn slave（命名繼承在此定死）

對每塊用 `Agent` 工具背景 spawn 一個 slave：
- `subagent_type`: `general-purpose`
- `description`（= 顯示 label）：`<master名>-小弟N`（N 從 1 起）
- `prompt` 必含四項：
  1. 該塊的**具體任務 + 檔案範圍 + 驗收標準**
  2. 「你是 `<master名>` 的 slave 小弟N。執行中隨時可能收到 master 改令，收到就立即 drain 並照新令執行」
  3. 「用 `SendMessage` 向 `main` 回報進度與完成，回報開頭標註自己的代號」
  4. 若涉及改檔：明確授權範圍與禁止事項（勿越界改別塊的檔）

spawn 後**記錄 agentId ↔ 代號 映射表**（改令定址用；agentId 不對用戶顯示）。

## Step 3：改令 / 追蹤（master 常駐職責）

- 用戶要改某 slave → 用 `SendMessage(to: <該 slave agentId>)` 送改令，slave 於 tool round 間 drain 執行。
- slave 回報經 `<agent-message>` / task-notification 進來 → 逐一彙整轉述給用戶。
- 全部完成 → 整合結果、回報總結。

## 限制備忘（照實講，勿誇大）

- **生命週期**：slave 綁 master session，master 關閉 → slave 全停。適合單一工作 session 內完成的重構，不適合跨天長跑。
- **label 固定**：slave label 於 spawn 時定死，master 事後 `/rename` 不回溯已 spawn 的 slave 顯示名（只能 SendMessage 內容層通知）。故務必**派送前**就 rename。
- **觀察粒度**：各 slave 的 label 已具名，但其 live tool 過程在各自 subagent 內，細節看它們 SendMessage 回報。
