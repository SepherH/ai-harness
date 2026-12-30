---
disable-model-invocation: true
---

# Commit Message — Worked Examples（附錄）

由 `/code-review`（Step 6，見 `code-review-commit.md`）使用。**寫不出 Why 段、或不確定 subject 是不是在說 what 時才 Read 本檔**，一般情況照主檔規則直接產出即可。

---

## Example 1 — Go 後端

**Sample diff**：

```diff
--- a/src/inventory/restock.go
+++ b/src/inventory/restock.go
@@ -23,9 +23,12 @@ func (s *Service) Restock(itemID int64, qty int64) error {
-    n, _ := s.repo.GetStock(itemID)
-    n += qty
-    return s.repo.SetStock(itemID, n)
+    return s.repo.WithTx(func(tx Tx) error {
+        n, err := tx.GetStock(itemID)
+        if err != nil { return err }
+        return tx.SetStock(itemID, n+qty)
+    })
 }
```

**從 diff 推出三段**：

- **Why**（看 git log / issue / 同事的話 — 此例為虛構的 #123：同一品項同時補貨，庫存少加）：
  「兩筆並發 Restock 會 read-modify-write 同一品項庫存，後寫覆蓋前寫，造成庫存少加。#123 即此原因。」
- **Impact / Risk**：
  「Restock 路徑現在強制起 transaction，QPS 上限受 DB row lock 影響可能下降 5-10%（壓測 #pr-comment 已驗）。所有 caller 不需改，repo.WithTx 對外簽名一致。」
- **Test plan**：
  「新增 restock_test.go::TestConcurrentRestock 起 50 條 goroutine 同時 Restock、驗證最終庫存 = 50 × qty。以 #123 的重現步驟在新版跑過，不再發生。」

**最終 commit message**（繁中版）：

```
fix(inventory): 修復並發 Restock 少加庫存的 race condition

Why:
兩筆並發 Restock 在同一品項庫存上做 read-modify-write，後寫覆蓋前
寫，造成庫存少加。#123 即此原因。

Impact / Risk:
Restock 路徑現在包 transaction，contention 下 QPS 上限預估降 5-10%
（PR 內壓測已驗）。對外簽名不變，caller 無需改動。

Test plan:
- 新增 restock_test.go::TestConcurrentRestock（50 條 goroutine）。
- 以 #123 的重現步驟在新版跑過，不再發生。

Refs: #123
```

**對照英文版（僅在該 repo 既有 commit 全英文時使用）**：

```
fix(inventory): close race in concurrent Restock causing lost stock updates
（body 內容同上但全英文）
```

---

## Example 2 — Vue 前端

**Sample diff**：

```diff
--- a/src/components/OrderList.vue
+++ b/src/components/OrderList.vue
@@ -12,7 +12,7 @@
-  <div v-for="(order, idx) in orders" :key="idx">
+  <div v-for="order in orders" :key="order.id">
     <OrderRow :order="order" @update="onUpdate" />
   </div>
```

**從 diff 推三段**：

- **Why**：array index 當 `:key`，filter / reorder 時 Vue 錯誤重用 instance → OrderRow 展開狀態跟到錯的 row。重現於 #ticket-1024。
- **Impact / Risk**：僅內部 render identity 變動，對外 props/emits 不變。
- **Test plan**：手動驗證篩選後展開狀態 + Cypress `cypress/e2e/order-list-key.cy.ts`。

**最終 commit message**：

```
fix(order-list): 修復 v-for 用 index 當 key 造成展開狀態錯位

Why:
用 array index 當 :key 時，filter / reorder 會錯誤重用 instance，
OrderRow 的展開狀態跟到錯的 row。重現於 #ticket-1024。

Impact / Risk:
僅影響 OrderList 內部 render identity，對外 props/emits 不變。
已 grep 確認無 scoped slot / watcher 依賴 idx。

Test plan:
- 手動驗證篩選後展開狀態
- Cypress: cypress/e2e/order-list-key.cy.ts

Refs: #ticket-1024
```
