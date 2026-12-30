#!/usr/bin/env bash
# crcheck [lang:go] Go 閘門的 stub 測試（實跑 gofmt / vet / build / test）
# 用法：bash tests/crcheck-go.test.sh（repo 根執行，或任意 cwd）
# snapshot_restore_helpers 用替身；_crcheck_have 固定回 1，shellcheck / gitleaks 有沒有裝都不影響結果
# 需要本機 go；測試 module 無外部依賴、宣告 go 1.21
set -u
unset $(git rev-parse --local-env-vars)   # 從 git hook 執行時會繼承 GIT_DIR，測試 commit 會寫進使用者的 repo
unset CRCHECK_NO_EXEC CRCHECK_SEMGREP    # 個人環境設了就不會真的執行 go

HERE=$(cd "$(dirname "$0")/.." && pwd)
MOD="$HERE/claude_start.d/06-crcheck.zsh"
TMPD=$(mktemp -d)
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_CONFIG_HOME="$TMPD/xdg"   # 個人的全域 gitignore（例如忽略 CLAUDE.md）會改變測試結果
trap 'rm -rf -- "${TMPD:?}"' EXIT

pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "PASS: $1"; }
ng()  { fail=$((fail + 1)); echo "FAIL: $1"; }
has() { if printf '%s\n' "$1" | grep -qF -- "$2"; then ok "$3"; else ng "$3"; fi; }
hasnt() { if printf '%s\n' "$1" | grep -qF -- "$2"; then ng "$3"; else ok "$3"; fi; }
# 同一行同時含 $2 與 $3（例：「gofmt（.）」與「❌ FAIL」）
hasline() { if printf '%s\n' "$1" | grep -F -- "$2" | grep -qF -- "$3"; then ok "$4"; else ng "$4"; fi; }
tailline() { printf '%s\n' "$1" | grep -E '^═══ [0-9]+ FAIL' | tail -1; }

mkrepo() {  # $1=dir；git 僅在暫存目錄內操作
    mkdir -p "$1" && git -C "$1" init -q \
        && git -C "$1" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
}
commit_all() { git -C "$1" add -A && git -C "$1" -c user.name=t -c user.email=t@t commit -q -m "$2"; }

# $1=repo 目錄；$2=額外 zsh 片段（在 source 後、crcheck 前執行）；$3...=crcheck 參數
run_crcheck() {
    ( cd "$1" && TMPDIR="$TMPD" zsh -f -c '
        snapshot_restore_helpers() { :; }
        source "$1" || exit 99
        _crcheck_have() { return 1 }
        eval "$2"
        shift 2
        crcheck "$@"
    ' _ "$MOD" "${2:-}" "${@:3}" 2>&1 )
}

# $1=dir；$2=go.mod 宣告版本；commit 一個含 main.go + main_test.go 的 module（gofmt 乾淨）
mkgorepo() {
    mkrepo "$1"
    printf 'module example.com/x\n\ngo %s\n' "$2" > "${1:?}/go.mod"
    printf 'package main\n\nfunc add(a, b int) int { return a + b }\n\nfunc main() { println(add(1, 2)) }\n' > "${1:?}/main.go"
    printf 'package main\n\nimport "testing"\n\nfunc TestAdd(t *testing.T) {\n\tif add(1, 2) != 3 {\n\t\tt.Fatal("add")\n\t}\n}\n' > "${1:?}/main_test.go"
    commit_all "$1" go
}

[[ -r "$MOD" ]] || { echo "FAIL: 找不到 $MOD"; exit 1; }
zsh -n "$MOD" && ok "zsh -n 06-crcheck.zsh" || ng "zsh -n 06-crcheck.zsh"
command -v go >/dev/null 2>&1 || { echo "FAIL: 本測試需要 go"; exit 1; }
REALGO=$(command -v go)

# stub go：記錄 GOTOOLCHAIN 與參數到 $STUBLOG 後轉給真 go。
#   STUB_ENV="GOOS CGO_ENABLED CC" → 攔下 go env GOOS CGO_ENABLED CC 回假值（模擬 darwin / 無 cgo）
#   STUB_NOTEST=1 → go test 只記錄不執行（與宿主 OS / linker / C 編譯器無關）
STUB="$TMPD/stubbin"; mkdir -p "$STUB"
printf '#!/bin/sh\nexit 0\n' > "${STUB:?}/okcc"; printf '#!/bin/sh\nexit 1\n' > "${STUB:?}/badcc"
cat > "${STUB:?}/go" <<STUBEOF
#!/bin/sh
printf 'GOTOOLCHAIN=%s ARGS=%s\n' "\${GOTOOLCHAIN-<unset>}" "\$*" >> "\${STUBLOG:?}"
if [ -n "\${STUB_ENV-}" ] && [ "\$*" = "env GOOS CGO_ENABLED CC" ]; then
    printf '%s\n' \$STUB_ENV; exit 0
fi
[ -n "\${STUB_NOTEST-}" ] && [ "\$1" = test ] && exit 0
exec "$REALGO" "\$@"
STUBEOF
chmod +x "$STUB/go" "$STUB/okcc" "$STUB/badcc"
# 需實跑 go test 的 stub case 用宿主真實 GOOS：darwin 宿主模擬 cgo 可用（走 external linker），
# 否則 go1.22 內建 linker 產物缺 LC_UUID 會 dyld abort，FAIL 斷言因錯誤原因成立
if [ "$("$REALGO" env GOOS)" = darwin ]; then HOSTENV="darwin 1 $STUB/okcc"; else HOSTENV="linux 0 $STUB/okcc"; fi

# ── 1. 全綠：main.go 變更、有 _test.go ──
G="$TMPD/green"
mkgorepo "$G" 1.21
printf 'package main\n\nfunc add(a, b int) int { return a + b }\n\nfunc main() { println(add(2, 3)) }\n' > "${G:?}/main.go"
out=$(run_crcheck "$G")
has "$out" "[lang:go]" "全綠：輸出含 [lang:go]"
has "$out" "Detected: go" "全綠：Detected 行含 go"
hasline "$out" "Go 模組 ." "go.mod 宣告 go 1.21" "全綠：印出 go version 與 go.mod 宣告版本"
has "$out" "套件: ." "全綠：受影響套件 = ."
for st in gofmt vet build test; do
    hasline "$out" "${st}（.）" " OK" "全綠：$st OK"
done
# race 實跑或 Skipped 視宿主 cgo 而定；只斷言同一 label 存在且非 FAIL（固定 cgo 的斷言在 case 13）
if printf '%s\n' "$out" | grep -F "go test -race（.）" | grep -qE ' OK|Skipped'; then ok "全綠：race 行（OK 或 Skipped）"; else ng "全綠：race 行"; fi
if command -v staticcheck >/dev/null 2>&1; then
    hasline "$out" "staticcheck（.）" "OK" "全綠：staticcheck OK"
else
    hasline "$out" "staticcheck（.）" "Skipped" "全綠：無 staticcheck → Skipped"
fi
hasnt "$out" "❌ FAIL" "全綠：無 FAIL 行"
hasnt "$out" "無測試" "全綠：不報無測試"
hasnt "$out" "未執行任何 Go 檢查" "全綠：舊「只列建議指令」字樣已移除"
[[ "$(tailline "$out")" == "═══ 0 FAIL"* ]] && ok "全綠：末行 0 FAIL" || ng "全綠：末行 $(tailline "$out")"
[[ ! -e "$G/x" && ! -e "$G/example.com" ]] && ok "全綠：go build 不在 repo 留下產物" || ng "go build 留下產物"

# ── 2. gofmt 不合格 → FAIL ──
G="$TMPD/gofmt"
mkgorepo "$G" 1.21
printf 'package main\n\nfunc add(a, b int) int {   return a+b }\n\nfunc main() { println(add(1, 2)) }\n' > "${G:?}/main.go"
out=$(run_crcheck "$G")
hasline "$out" "gofmt（.）" "❌ FAIL" "gofmt 不合格 → FAIL"
has "$out" "↳ main.go" "gofmt FAIL 摘出檔名"
hasline "$out" "test（.）" " OK" "gofmt FAIL 後其餘步驟照跑（test OK）"

# ── 3. vet 失敗 → FAIL ──
G="$TMPD/vet"
mkgorepo "$G" 1.21
printf 'package main\n\nimport "fmt"\n\nfunc add(a, b int) int { return a + b }\n\nfunc main() { fmt.Printf("%%d\\n", "s") }\n' > "${G:?}/main.go"
out=$(run_crcheck "$G")
hasline "$out" "vet（.）" "❌ FAIL" "vet 失敗 → FAIL"
hasline "$out" "gofmt（.）" " OK" "vet case gofmt 仍 OK"

# ── 4. test 失敗 → FAIL ──
G="$TMPD/testfail"
mkgorepo "$G" 1.21
printf 'package main\n\nfunc add(a, b int) int { return a - b }\n\nfunc main() { println(add(1, 2)) }\n' > "${G:?}/main.go"
out=$(run_crcheck "$G")
hasline "$out" "test（.）" "❌ FAIL" "test 失敗 → FAIL"
hasline "$out" "build（.）" " OK" "test case build 仍 OK"
n=$(printf '%s\n' "$out" | awk '/test（.） .*FAIL/ { f = 1; next } f && /↳/ { c++; next } f { exit } END { print c + 0 }')
(( n >= 1 && n <= 5 )) && ok "test FAIL 輸出摘要 1–5 行（${n}）" || ng "test FAIL 摘要行數 $n"
code=0; ( cd "$G" && TMPDIR="$TMPD" zsh -f -c 'snapshot_restore_helpers() { :; }; source "$1"; _crcheck_have() { return 1 }; crcheck' _ "$MOD" >/dev/null 2>&1 ) || code=$?
(( code == 1 )) && ok "test FAIL → crcheck 回傳 1" || ng "test FAIL 回傳 $code"

# ── 5. 無 _test.go → WARN 無測試、無 FAIL ──
G="$TMPD/notest"
mkgorepo "$G" 1.21
git -C "$G" rm -q main_test.go && commit_all "$G" rmtest
printf 'package main\n\nfunc add(a, b int) int { return a + b }\n\nfunc main() { println(add(5, 6)) }\n' > "${G:?}/main.go"
out=$(run_crcheck "$G")
hasline "$out" "無測試（.）" "⚠ WARN" "無 _test.go → WARN 無測試"
hasnt "$out" "❌ FAIL" "無 _test.go → 無 FAIL"
[[ "$(tailline "$out")" == "═══ 0 FAIL"* ]] && ok "無測試：末行 0 FAIL" || ng "無測試：末行 $(tailline "$out")"

# ── 6. go.mod 宣告版本高於本機 → WARN、不下載 toolchain ──
G="$TMPD/toonew"
mkgorepo "$G" 1.99
printf 'package main\n\nfunc add(a, b int) int { return a + b }\n\nfunc main() { println(add(7, 8)) }\n' > "${G:?}/main.go"
LOG="$TMPD/toonew.log"; : > "${LOG:?}"
out=$(GOTOOLCHAIN=auto STUBLOG="$LOG" PATH="$STUB:$PATH" run_crcheck "$G")
hasline "$out" "go 版本低於 go.mod（.）" "⚠ WARN" "go.mod 宣告 1.99 → WARN 版本過低"
n=$(grep -c . "$LOG"); nl=$(grep -c '^GOTOOLCHAIN=local ' "$LOG")
(( n >= 3 && n == nl )) && ok "版本過高：stub 記錄 $n 次 go 呼叫全帶 GOTOOLCHAIN=local" || ng "GOTOOLCHAIN 傳遞：$nl/$n"
grep -q 'ARGS=test ' "$LOG" && ok "版本過高：stub 有記錄到 go test" || ng "stub 未記錄 go test"
hasnt "$out" "downloading" "版本過高：未觸發 toolchain 下載（外層 GOTOOLCHAIN=auto 亦然）"
hasline "$out" "vet（.）" "❌ FAIL" "版本過高：其餘步驟照跑、失敗照常判紅"

# ── 7. 子目錄 module：sub/go.mod，變更 sub/pkg/a.go → module ./sub、套件 ./pkg ──
G="$TMPD/submod"
mkrepo "$G"
mkdir -p "$G/sub/pkg"
printf 'module example.com/sub\n\ngo 1.21\n' > "${G:?}/sub/go.mod"
printf 'package pkg\n\nfunc A() int { return 1 }\n' > "${G:?}/sub/pkg/a.go"
printf 'package pkg\n\nimport "testing"\n\nfunc TestA(t *testing.T) {\n\tif A() != 2 {\n\t\tt.Fatal("A")\n\t}\n}\n' > "${G:?}/sub/pkg/a_test.go"
commit_all "$G" sub
printf 'package pkg\n\nfunc A() int { return 2 }\n' > "${G:?}/sub/pkg/a.go"
out=$(run_crcheck "$G")
has "$out" "Go 模組 ./sub" "子目錄 module 以最近 go.mod 為單位"
has "$out" "套件: ./pkg" "子目錄 module 只跑受影響套件 ./pkg"
hasnt "$out" "❌ FAIL" "子目錄 module 全綠"

# ── 8. go 不存在 → Skipped、不判紅 ──
G="$TMPD/green"
out=$(run_crcheck "$G" 'path=(${path:#${$(command -v go):h}}); hash -r')
hasline "$out" "Go 閘門" "找不到 go 指令" "無 go → Skipped 一行"
hasnt "$out" "❌ FAIL" "無 go → 無 FAIL"

# ── 9. 非 Go repo：無 go.mod、無 .go ──
N="$TMPD/plainrepo"
mkrepo "$N"
printf 'hello\n' > "${N:?}/README.txt"
commit_all "$N" txt
printf 'hello2\n' > "${N:?}/README.txt"
out2=$(run_crcheck "$N")
hasnt "$out2" "lang:go" "非 go repo 輸出不含 lang:go"
has "$out2" "═══ crcheck ═══" "非 go repo 仍正常輸出"

# ── 10. --help 區塊列表 ──
help=$(cd "$N" && zsh -f -c 'source "$1"; crcheck --help' _ "$MOD" 2>&1)
has "$help" "laravel / lang:go / batch" "--help 區塊列表含 lang:go"

# ── 11. 只改子 module 的 go.mod → 偵測到 go 並跑閘門（root 無 go.mod）──
G="$TMPD/submodonly"
mkrepo "$G"
mkdir -p "$G/sub/pkg"
printf 'module example.com/sub\n\ngo 1.21\n' > "${G:?}/sub/go.mod"
printf 'package pkg\n\nfunc A() int { return 1 }\n' > "${G:?}/sub/pkg/a.go"
printf 'package pkg\n\nimport "testing"\n\nfunc TestA(t *testing.T) {\n\tif A() != 1 {\n\t\tt.Fatal("A")\n\t}\n}\n' > "${G:?}/sub/pkg/a_test.go"
commit_all "$G" sub
printf '\n// touched\n' >> "${G:?}/sub/go.mod"
out=$(run_crcheck "$G")
has "$out" "Detected: go" "只改 sub/go.mod：Detected 含 go"
has "$out" "Go 模組 ./sub" "只改 sub/go.mod：閘門以 ./sub 執行"
has "$out" "套件: ./pkg" "只改 sub/go.mod：./... 經 go list 展開為 ./pkg"
hasline "$out" "test（./sub）" " OK" "只改 sub/go.mod：go test 實跑 OK"
hasnt "$out" "❌ FAIL" "只改 sub/go.mod：無 FAIL"

# ── 12. 只有 //go:build windows 檔的套件 → 不跑 vet/build/test、不 FAIL ──
G="$TMPD/winonly"
mkgorepo "$G" 1.21
mkdir -p "$G/win"
printf '//go:build windows\n\npackage win\n\nfunc W() int { return 1 }\n' > "${G:?}/win/w.go"
commit_all "$G" win
printf '//go:build windows\n\npackage win\n\nfunc W() int { return 2 }\n' > "${G:?}/win/w.go"
out=$(GOOS=linux run_crcheck "$G")
hasline "$out" "無可建置的 Go 檔（.）" "./win" "windows-only 套件 → Skipped 並列出 ./win"
hasline "$out" "gofmt（.）" " OK" "windows-only 套件：gofmt 仍檢查變更檔"
hasnt "$out" "vet（.）" "windows-only 套件：不跑 vet"
hasnt "$out" "❌ FAIL" "windows-only 套件：無 FAIL"
hasnt "$out" "無測試" "windows-only 套件：不判無測試"

# ── 13. cgo 不可用 → race Skipped（stub 模擬 linux 的 go env、攔下 go test，與宿主 OS / C 編譯器無關）──
G="$TMPD/green"
out=$(STUB_ENV="linux 0 $STUB/okcc" STUB_NOTEST=1 PATH="$STUB:$PATH" STUBLOG=/dev/null run_crcheck "$G")
hasline "$out" "go test -race（.）" "Skipped — 未檢查：" "CGO_ENABLED=0（cc 可用）→ race Skipped"
has "$out" "CGO_ENABLED=0" "race Skipped 說明含 CGO_ENABLED=0"
hasnt "$out" "❌ FAIL" "CGO_ENABLED=0：無 FAIL"
out=$(STUB_ENV="linux 1 $STUB/badcc" STUB_NOTEST=1 PATH="$STUB:$PATH" STUBLOG=/dev/null run_crcheck "$G")
hasline "$out" "go test -race（.）" "Skipped" "CGO_ENABLED=1 但 CC --version 失敗 → race Skipped"
if printf '%s\n' "$out" | grep -F 'race（.）' | grep -qvF 'go test -race（.）'; then ng "race label 不一致"; else ok "race 實跑與 Skipped 共用同一 label"; fi

# ── 14. darwin + cgo 可用 → go test / go test -race 帶 -ldflags=-linkmode=external（stub 模擬）──
LOG="$TMPD/darwin.log"; : > "${LOG:?}"
out=$(STUB_ENV="darwin 1 $STUB/okcc" STUB_NOTEST=1 STUBLOG="$LOG" PATH="$STUB:$PATH" run_crcheck "$G")
grep -q 'ARGS=test -ldflags=-linkmode=external \.$' "$LOG" && ok "darwin：go test 帶 external linker" || ng "darwin：go test 參數 $(grep 'ARGS=test' "$LOG" | head -2)"
grep -q 'ARGS=test -race -ldflags=-linkmode=external \.$' "$LOG" && ok "darwin：go test -race 帶 external linker" || ng "darwin：go test -race 參數"
hasline "$out" "go test -race（.）" " OK" "darwin + cgo：race 實跑（同一 label）"
LOG2="$TMPD/linux.log"; : > "${LOG2:?}"
STUB_ENV="linux 0 $STUB/okcc" STUB_NOTEST=1 STUBLOG="$LOG2" PATH="$STUB:$PATH" run_crcheck "$G" >/dev/null
grep -q 'linkmode' "$LOG2" && ng "非 darwin 不應帶 -linkmode" || ok "非 darwin / 無 cgo：不帶 -linkmode"

# ── 15. --staged：gofmt 看 index 內容，vet/build/test 印 note ──
G="$TMPD/staged"
mkgorepo "$G" 1.21
printf 'package main\n\nfunc add(a, b int) int {   return a+b }\n\nfunc main() { println(add(1, 2)) }\n' > "${G:?}/main.go"
git -C "$G" add main.go
printf 'package main\n\nfunc add(a, b int) int { return a + b }\n\nfunc main() { println(add(1, 2)) }\n' > "${G:?}/main.go"
out=$(run_crcheck "$G" "" --staged)
hasline "$out" "gofmt（.）" "❌ FAIL" "--staged：index 未 gofmt（工作樹已修）→ FAIL"
has "$out" "↳ main.go" "--staged：gofmt FAIL 摘出檔名"
has "$out" "vet / build / test 仍對工作樹執行" "--staged：印出工作樹 note"
printf 'package main\n\nfunc add(a, b int) int { return a + b }\n\nfunc main() { println(add(9, 2)) }\n' > "${G:?}/main.go"
git -C "$G" add main.go
printf 'package main\n\nfunc add(a, b int) int {   return a+b }\n\nfunc main() { println(add(9, 2)) }\n' > "${G:?}/main.go"
out=$(run_crcheck "$G" "" --staged)
hasline "$out" "gofmt（.）" " OK" "--staged：index 已 gofmt（工作樹未格式化）→ OK"

# ── 16. testdata/ 下的 .go 不 gofmt、不列為套件 ──
G="$TMPD/testdata"
mkgorepo "$G" 1.21
mkdir -p "$G/testdata"
printf 'package bad\n' > "${G:?}/testdata/x.go"
commit_all "$G" td
printf 'package   bad\nfunc  X( ) {}\n' > "${G:?}/testdata/x.go"
out=$(run_crcheck "$G")
hasnt "$out" "gofmt（.）" "testdata 變更：不跑 gofmt"
has "$out" "套件: ." "testdata 變更：算到含 testdata 的套件 ."
hasnt "$out" "❌ FAIL" "testdata 變更：無 FAIL"

# ── 17. darwin 且無 cgo → go test / race 不實跑、印未檢查（不 FAIL）；vet / build / gofmt 照跑 ──
G="$TMPD/testfail"   # case 4 的 repo：go test 實跑會 FAIL
LOG="$TMPD/darwin-nocgo.log"; : > "${LOG:?}"
out=$(STUB_ENV="darwin 0 $STUB/okcc" STUBLOG="$LOG" PATH="$STUB:$PATH" run_crcheck "$G")
hasline "$out" "test（.）" "Skipped — 未檢查：" "darwin 無 cgo：go test → 未檢查"
hasline "$out" "go test -race（.）" "Skipped — 未檢查：" "darwin 無 cgo：race → 未檢查"
has "$out" "LC_UUID" "darwin 無 cgo：說明含 LC_UUID"
grep -q 'ARGS=test' "$LOG" && ng "darwin 無 cgo：不應實跑 go test" || ok "darwin 無 cgo：go test 未實跑"
for st in gofmt vet build; do hasline "$out" "${st}（.）" " OK" "darwin 無 cgo：$st 照跑 OK"; done
hasnt "$out" "❌ FAIL" "darwin 無 cgo：無 FAIL"

# ── 18. 只有 _test.go 的套件（e2e）且 t.Fatal → 不跑 go build，但 vet / test 照跑、FAIL ──
G="$TMPD/e2e"
mkgorepo "$G" 1.21
mkdir -p "$G/e2e"
printf 'package e2e\n\nimport "testing"\n\nfunc TestE2E(t *testing.T) { t.Log("ok") }\n' > "${G:?}/e2e/e2e_test.go"
commit_all "$G" e2e
printf 'package e2e\n\nimport "testing"\n\nfunc TestE2E(t *testing.T) { t.Fatal("e2e") }\n' > "${G:?}/e2e/e2e_test.go"
out=$(STUB_ENV="$HOSTENV" STUBLOG=/dev/null PATH="$STUB:$PATH" run_crcheck "$G")
has "$out" "套件: ./e2e" "test-only 套件：列入套件"
has "$out" "TestE2E" "test-only 套件：FAIL 來自 TestE2E 的 t.Fatal（非 linker / dyld）"
hasline "$out" "build（.）" "Skipped" "test-only 套件：go build Skipped"
hasline "$out" "vet（.）" " OK" "test-only 套件：vet 照跑"
hasline "$out" "test（.）" "❌ FAIL" "test-only 套件 t.Fatal → test FAIL"
hasnt "$out" "無可建置的 Go 檔" "test-only 套件：不判無可建置"
[[ "$(tailline "$out")" != "═══ 0 FAIL"* ]] && ok "test-only 套件：末行 FAIL 計數 > 0" || ng "test-only 套件：末行 $(tailline "$out")"

# ── 19. 只改 go.mod（./...）、external test-only 套件失敗 → FAIL，build 只跑非測試套件 ──
G="$TMPD/modonly"
mkgorepo "$G" 1.21
mkdir -p "$G/it"
printf 'package it_test\n\nimport "testing"\n\nfunc TestIT(t *testing.T) { t.Fatal("it") }\n' > "${G:?}/it/it_test.go"
commit_all "$G" it
printf '\n// touched\n' >> "${G:?}/go.mod"
LOG="$TMPD/modonly.log"; : > "${LOG:?}"
out=$(STUB_ENV="$HOSTENV" STUBLOG="$LOG" PATH="$STUB:$PATH" run_crcheck "$G")
has "$out" "TestIT" "只改 go.mod：FAIL 來自 TestIT 的 t.Fatal（非 linker / dyld）"
has "$out" "套件: . ./it" "只改 go.mod：./... 展開含 test-only 套件 ./it"
hasline "$out" "build（.）" " OK" "只改 go.mod：build OK（排除 ./it）"
grep -q 'ARGS=build -o /dev/null \.$' "$LOG" && ok "只改 go.mod：go build 只帶非測試套件" || ng "go build 參數 $(grep 'ARGS=build' "$LOG")"
hasline "$out" "test（.）" "❌ FAIL" "只改 go.mod：test-only 套件失敗 → FAIL"

# ── 20. go version 取不到 → 不比較版本、不印 older 警告 ──
G="$TMPD/toonew"
out=$(run_crcheck "$G" 'go() { [[ "$*" == "env GOVERSION" ]] && return 1; command go "$@" }')
hasnt "$out" "go 版本低於 go.mod" "gv 空：不印版本過低 WARN"
has "$out" "go?；go.mod 宣告 go 1.99" "gv 空：版本顯示 go?"

echo "── $pass passed / $fail failed ──"
(( fail == 0 ))
