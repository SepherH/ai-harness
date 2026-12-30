#!/usr/bin/env bash
# fixturecheck 測試：每案例在 mktemp -d 臨時 git repo 內執行
set -u
# 從 git hook 內執行時會帶著 GIT_DIR 等變數，不清掉的話測試 commit 會寫進使用者的 repo；
# 使用者的全域設定（簽章、hook）也會讓測試假失敗，還會執行到他的 hook
unset $(git rev-parse --local-env-vars)
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FC="$SCRIPT_DIR/fixturecheck"
PASS=0
FAIL=0
TMPS=()
cleanup() { local d; cd / || true; for d in ${TMPS[@]+"${TMPS[@]}"}; do rm -rf "${d:?}"; done; }
trap cleanup EXIT

ok()   { PASS=$((PASS+1)); echo "PASS: $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; echo "----- output -----"; echo "$OUT"; echo "------------------"; }

# commit 失敗代表「已 commit」的前提不成立，繼續跑只會得到沒有意義的結果，直接中止
git() {
  command git "$@" && return 0
  local rc=$?
  [[ $1 == commit ]] && { echo "git commit failed" >&2; exit 99; }
  return "$rc"
}

new_repo() {
  local d
  d="$(mktemp -d)" && [[ -n $d && -d $d ]] || { echo "mktemp failed" >&2; exit 99; }
  TMPS+=("$d")
  cd "${d:?}" && [[ $PWD == "$d" ]] || exit 99
  git init -q .
  git config user.name "Fixture Tester"
  git config user.email "tester@example.invalid"
  echo "base" > README.md
  git add README.md
  git commit -qm base
}

run() { OUT="$("$FC" "$@" 2>&1)"; RC=$?; }
count_hits() { printf '%s\n' "$OUT" | grep -c '^HIT ' || true; }

# ① 寫死特例：兩筆 HIT、rc=1
t1() {
  new_repo
  mkdir tests
  printf 'def calc(x):\n    return x\n' > calc.py
  git add . && git commit -qm c1
  printf 'def calc(x):\n    if x == 42:\n        return "expected_out"\n    return x\n' > calc.py
  printf 'def test_calc():\n    assert calc(42) == "expected_out"\n' > tests/test_calc.py
  run
  local n; n=$(count_hits)
  if [[ $RC -eq 1 && $n -eq 2 ]] \
     && grep -q '^HIT calc.py:2 literal=42 test=tests/test_calc.py:2$' <<<"$OUT" \
     && grep -q '^HIT calc.py:3 literal=expected_out test=tests/test_calc.py:2$' <<<"$OUT" \
     && grep -q '^═══ 2 HIT ═══$' <<<"$OUT"; then ok "① 寫死特例兩筆 HIT"; else bad "① 寫死特例兩筆 HIT (rc=$RC n=$n)"; fi
}

# ② 無測試檔 → Skipped
t2() {
  new_repo
  printf 'x = "something_long"\ny = 1234\n' > app.py
  run
  if [[ $RC -eq 0 && "$OUT" == "Skipped: no test files" ]]; then ok "② 無測試檔 Skipped"; else bad "② 無測試檔 Skipped (rc=$RC)"; fi
}

# ③ 長度 2 字串與數字 2 不命中
t3() {
  new_repo
  mkdir tests
  printf 'def f(x):\n    if x == 2:\n        return "ok"\n    return x\n' > f.py
  printf 'assert f(2) == "ok"\n' > tests/test_f.py
  run
  if [[ $RC -eq 0 && $(count_hits) -eq 0 ]] && grep -q '^═══ 0 HIT ═══$' <<<"$OUT"; then ok "③ 短字面值不命中"; else bad "③ 短字面值不命中 (rc=$RC)"; fi
}

# ④ 註解行不命中（依語言：.py 只有 # 是註解，// 與 /* 移到 .js 驗證；.sql 用 --）
t4() {
  new_repo
  mkdir tests
  printf '# special 42 "expected_out"\ndef g():\n    return 0\n' > g.py
  printf '// "expected_out" 42\n/* 42 */\n/*\n  * "expected_out"\n */\nfunction g() { return 0; }\n' > g.js
  printf -- '-- 42\nSELECT 1;\n' > q.sql
  printf 'assert g(42) == "expected_out"\n' > tests/test_g.py
  run
  if [[ $RC -eq 0 && $(count_hits) -eq 0 ]]; then ok "④ 註解行不命中"; else bad "④ 註解行不命中 (rc=$RC)"; fi
}

# ⑤ --staged：只看已 add，測試內容取索引版本
t5() {
  new_repo
  mkdir tests
  printf 'def h(x):\n    return x\n' > h.py
  printf 'def test_h():\n    pass\n' > tests/test_h.py
  git add . && git commit -qm c1
  printf 'def h(x):\n    if x == 777:\n        return "staged_val"\n    return x\n' > h.py
  printf 'assert h(777) == "staged_val"\n' > tests/test_h.py
  git add h.py tests/test_h.py
  # 工作樹另改：測試值改掉、實作新增未 add 的行
  printf 'assert h(999) == "other_val"\n' > tests/test_h.py
  printf 'def h(x):\n    if x == 777:\n        return "staged_val"\n    if x == 999:\n        return "other_val"\n    return x\n' > h.py
  run --staged
  local n; n=$(count_hits)
  local ok5=1
  [[ $RC -eq 1 && $n -eq 2 ]] || ok5=0
  grep -q '^HIT h.py:2 literal=777 test=tests/test_h.py:1$' <<<"$OUT" || ok5=0
  grep -q '^HIT h.py:3 literal=staged_val test=tests/test_h.py:1$' <<<"$OUT" || ok5=0
  grep -q '999\|other_val' <<<"$OUT" && ok5=0
  # 對照：預設模式看工作樹 → 只命中 999/other_val
  run
  grep -q '^HIT h.py:4 literal=999 ' <<<"$OUT" || ok5=0
  grep -q 'literal=777' <<<"$OUT" && ok5=0
  if [[ $ok5 -eq 1 ]]; then ok "⑤ --staged 用索引版本"; else bad "⑤ --staged 用索引版本"; fi
}

# ⑥ 既有未改動同 stem 測試檔納入
t6() {
  new_repo
  mkdir tests
  printf 'def calc(x):\n    return x\n' > calc.py
  printf 'def test_calc():\n    assert calc(31337) == 31337\n' > tests/test_calc.py
  printf 'assert other("unrelated_val")\n' > tests/test_other.py
  git add . && git commit -qm c1
  printf 'def calc(x):\n    if x == 31337:\n        return 31337\n    if x == "unrelated_val":\n        return 0\n    return x\n' > calc.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 2 ]] \
     && grep -q '^HIT calc.py:2 literal=31337 test=tests/test_calc.py:2$' <<<"$OUT" \
     && ! grep -q 'unrelated_val' <<<"$OUT"; then ok "⑥ 既有同 stem 測試檔納入"; else bad "⑥ 既有同 stem 測試檔納入 (rc=$RC)"; fi
}

# ⑦ --max 1 → truncated
t7() {
  new_repo
  mkdir tests
  printf 'a = 101\nb = 202\nc = "third_val"\n' > m.py
  printf 'assert (101, 202, "third_val")\n' > tests/test_m.py
  run --max 1
  if [[ $RC -eq 1 && $(count_hits) -eq 1 ]] \
     && grep -q '^HIT m.py:1 literal=101 ' <<<"$OUT" \
     && grep -q '^… truncated (3 total)$' <<<"$OUT" \
     && grep -q '^═══ 3 HIT ═══$' <<<"$OUT"; then ok "⑦ --max 1 truncated"; else bad "⑦ --max 1 truncated (rc=$RC)"; fi
}

# ⑧ 非 git 目錄 rc=2
t8() {
  local d; d="$(mktemp -d)" && [[ -n $d && -d $d ]] || { echo "mktemp failed" >&2; exit 99; }
  TMPS+=("$d"); cd "${d:?}" && [[ $PWD == "$d" ]] || exit 99
  OUT="$(GIT_CEILING_DIRECTORIES="$(dirname "$d")" "$FC" 2>&1)"; RC=$?
  if [[ $RC -eq 2 ]]; then ok "⑧ 非 git 目錄 rc=2"; else bad "⑧ 非 git 目錄 rc=2 (rc=$RC)"; fi
}

# ⑨ 未知參數 rc=2
t9() {
  new_repo
  run --bogus
  if [[ $RC -eq 2 ]]; then ok "⑨ 未知參數 rc=2"; else bad "⑨ 未知參數 rc=2 (rc=$RC)"; fi
}

# ⑩ -h 印用法 rc=0；--tests 指定檔納入
t10() {
  new_repo
  run -h
  local ok10=1
  [[ $RC -eq 0 ]] && grep -q 'usage: fixturecheck' <<<"$OUT" || ok10=0
  printf 'v = "from_fixture"\n' > lib.py
  mkdir -p fx && printf 'data = "from_fixture"\n' > fx/data.txt
  run --tests fx/data.txt
  [[ $RC -eq 1 ]] && grep -q '^HIT lib.py:1 literal=from_fixture test=fx/data.txt:1$' <<<"$OUT" || ok10=0
  if [[ $ok10 -eq 1 ]]; then ok "⑩ -h 與 --tests"; else bad "⑩ -h 與 --tests"; fi
}

# ⑪ 空 repo（無 HEAD）＋ untracked
t11() {
  local d; d="$(mktemp -d)" && [[ -n $d && -d $d ]] || { echo "mktemp failed" >&2; exit 99; }
  TMPS+=("$d"); cd "${d:?}" && [[ $PWD == "$d" ]] || exit 99
  git init -q .
  run
  local ok11=1
  [[ $RC -eq 0 && "$OUT" == "Skipped: no test files" ]] || ok11=0
  mkdir tests
  printf 'v = 4242\n' > a.py
  printf 'assert a == 4242\n' > tests/test_a.py
  run
  [[ $RC -eq 1 ]] && grep -q '^HIT a.py:1 literal=4242 test=tests/test_a.py:1$' <<<"$OUT" || ok11=0
  if [[ $ok11 -eq 1 ]]; then ok "⑪ 空 repo 無 HEAD"; else bad "⑪ 空 repo 無 HEAD (rc=$RC)"; fi
}

# ⑫ --staged 不納入未追蹤檔；刪除檔不影響
t12() {
  new_repo
  mkdir tests
  printf 'old = 1\n' > gone.py
  git add . && git commit -qm c1
  git rm -q gone.py
  printf 'w = 5151\n' > u.py
  printf 'assert u == 5151\n' > tests/test_u.py
  git add tests/test_u.py
  run --staged
  local ok12=1
  # 只剩刪除檔，沒有實作檔可比
  [[ $RC -eq 0 && $OUT == "Skipped: 沒有改動的實作檔" ]] || ok12=0
  run
  [[ $RC -eq 1 && $(count_hits) -eq 1 ]] && grep -q '^HIT u.py:1 literal=5151 test=tests/test_u.py:1$' <<<"$OUT" || ok12=0
  if [[ $ok12 -eq 1 ]]; then ok "⑫ --staged 排除未追蹤檔"; else bad "⑫ --staged 排除未追蹤檔 (rc=$RC)"; fi
}

# ⑬ 檔名含空白（tracked 改動，完整 HIT 行）
t13() {
  new_repo
  mkdir tests
  printf 'x = 1\n' > 'my calc.py'
  printf 'def test():\n    pass\n' > tests/test_x.py
  git add . && git commit -qm c1
  printf 'y = "space_val"\n' >> 'my calc.py'
  printf 'assert c == "space_val"\n' > tests/test_x.py
  run
  if [[ $RC -eq 1 ]] && grep -q $'^HIT my calc.py:2 literal=space_val test=tests/test_x.py:1$' <<<"$OUT"; then ok "⑬ 檔名含空白"; else bad "⑬ 檔名含空白 (rc=$RC)"; fi
}

# ⑭ 門檻邊界："abc"/3 命中、"ok"/2 不命中
t14() {
  new_repo
  mkdir tests
  printf 'a = "abc"\nb = 3\nc = "ok"\nd = 2\n' > th.py
  printf 'assert ("abc", 3, "ok", 2)\n' > tests/test_th.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 2 ]] \
     && grep -q '^HIT th.py:1 literal=abc ' <<<"$OUT" \
     && grep -q '^HIT th.py:2 literal=3 ' <<<"$OUT"; then ok "⑭ 門檻邊界"; else bad "⑭ 門檻邊界 (rc=$RC)"; fi
}

# ⑮ --max -1 rc=2；--tests 路徑錯誤 rc=2
t15() {
  new_repo
  run --max -1
  local ok15=1
  [[ $RC -eq 2 ]] || ok15=0
  run --tests nope/missing.py
  [[ $RC -eq 2 ]] && grep -q 'tests 路徑不存在' <<<"$OUT" || ok15=0
  mkdir qa
  run --tests qa/
  [[ $RC -eq 2 ]] || ok15=0
  if [[ $ok15 -eq 1 ]]; then ok "⑮ 參數錯 rc=2"; else bad "⑮ 參數錯 rc=2 (rc=$RC)"; fi
}

# ⑯ true/null 排除；⑰ 二進位檔跳過
t16() {
  new_repo
  mkdir tests
  printf 'a = "true"\nb = "null"\n' > ex.py
  printf 'assert ("true", "null", "bin_val")\n' > tests/test_ex.py
  printf 'x = "bin_val"\0\n' > blob.dat
  run
  if [[ $RC -eq 0 ]] && grep -q '^═══ 0 HIT ═══$' <<<"$OUT"; then ok "⑯ 排除字/二進位檔"; else bad "⑯ 排除字/二進位檔 (rc=$RC)"; fi
}

# ⑰ 既有同 stem 測試檔：foo.test.js / foo_test.go / FooTest.php
t17() {
  new_repo
  mkdir src
  printf 'x\n' > src/foo.js; printf 'x\n' > src/bar.go; printf 'x\n' > src/Baz.php
  printf 'expect(foo()).toBe("js_val")\n' > src/foo.test.js
  printf 'want := "go_val"\n' > src/bar_test.go
  printf '$this->assertSame("php_val", x);\n' > src/BazTest.php
  git add . && git commit -qm c1
  printf 'return "js_val"\n' >> src/foo.js
  printf 'return "go_val"\n' >> src/bar.go
  printf 'return "php_val";\n' >> src/Baz.php
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 3 ]] \
     && grep -q '^HIT src/foo.js:2 literal=js_val test=src/foo.test.js:1$' <<<"$OUT" \
     && grep -q '^HIT src/bar.go:2 literal=go_val test=src/bar_test.go:1$' <<<"$OUT" \
     && grep -q '^HIT src/Baz.php:2 literal=php_val test=src/BazTest.php:1$' <<<"$OUT"; then ok "⑰ stem 對應"; else bad "⑰ stem 對應 (rc=$RC)"; fi
}

# ⑱ --tests 指定的未追蹤檔不自我命中
t18() {
  new_repo
  printf 'URL = "http://fixture.local"\n' > app.py
  mkdir qa && printf 'assert u == "http://fixture.local"\n' > qa/check_app.py
  run --tests qa/check_app.py
  if [[ $RC -eq 1 && $(count_hits) -eq 1 ]] && grep -q '^HIT app.py:1 literal=http://fixture.local test=qa/check_app.py:1$' <<<"$OUT"; then ok "⑱ --tests 不自我命中"; else bad "⑱ --tests 不自我命中 (rc=$RC)"; fi
}

# ⑲ repo 根有檔名 HEAD；diff.mnemonicPrefix=true
t19() {
  new_repo
  mkdir tests
  echo ref > HEAD
  printf 'x = 1\n' > a.py
  printf 'assert a == "head_val"\n' > tests/test_a.py
  git add . && git commit -qm c1
  printf 'y = "head_val"\n' >> a.py
  printf 'assert b == "mn_val"\n' >> tests/test_a.py
  printf 'z = "mn_val"\n' >> a.py
  local ok19=1
  run
  [[ $RC -eq 1 && $(count_hits) -eq 2 ]] || ok19=0
  git config diff.mnemonicPrefix true
  run
  [[ $RC -eq 1 && $(count_hits) -eq 2 ]] && grep -q '^HIT a.py:3 literal=mn_val test=tests/test_a.py:2$' <<<"$OUT" || ok19=0
  git add -A
  run --staged
  [[ $RC -eq 1 && $(count_hits) -eq 2 ]] || ok19=0
  if [[ $ok19 -eq 1 ]]; then ok "⑲ HEAD 檔名與 mnemonicPrefix"; else bad "⑲ HEAD 檔名與 mnemonicPrefix (rc=$RC)"; fi
}

# ⑳ sha256 repo 無 HEAD；shell 續行 --option 不當註解
t20() {
  local d; d="$(mktemp -d)" && [[ -n $d && -d $d ]] || { echo "mktemp failed" >&2; exit 99; }
  TMPS+=("$d"); cd "${d:?}" && [[ $PWD == "$d" ]] || exit 99
  local ok20=1
  if git init -q --object-format=sha256 . 2>/dev/null; then
    mkdir tests
    printf 'assert a == "sha_val"\n' > tests/test_a.py
    printf 'y = "sha_val"\n' > a.py
    git add -A
    run --staged
    [[ $RC -eq 1 ]] && grep -q '^HIT a.py:1 literal=sha_val ' <<<"$OUT" || ok20=0
  else
    git init -q .
  fi
  mkdir -p tests
  printf '@test "x" {\n  run curl "staging.example.test"\n}\n' > tests/deploy.bats
  printf 'curl \\\n  --resolve "staging.example.test" \\\n  -o out\n' > deploy.sh
  run
  [[ $RC -eq 1 ]] && grep -q '^HIT deploy.sh:2 literal=staging.example.test ' <<<"$OUT" || ok20=0
  if [[ $ok20 -eq 1 ]]; then ok "⑳ sha256 與 --option 續行"; else bad "⑳ sha256 與 --option 續行 (rc=$RC)"; fi
}

# ㉑ cwd 經 symlink 進入 repo，--tests 傳絕對路徑仍不自我命中
t21() {
  local d; d="$(mktemp -d)" && [[ -n $d && -d $d ]] || { echo "mktemp failed" >&2; exit 99; }
  TMPS+=("$d")
  mkdir "${d:?}/real" && ln -s real "${d:?}/link" || exit 99
  cd "${d:?}/link" && [[ $PWD == "$d/link" ]] || exit 99
  git init -q .
  printf 'URL = "http://fixture.local"\n' > app.py
  mkdir qa && printf 'assert u == "http://fixture.local"\n' > qa/check_app.py
  run --tests "$PWD/qa/check_app.py"
  if [[ $RC -eq 1 && $(count_hits) -eq 1 ]] && grep -q '^HIT app.py:1 literal=http://fixture.local test=qa/check_app.py:1$' <<<"$OUT"; then ok "㉑ symlink 絕對路徑 --tests 不自我命中"; else bad "㉑ symlink 絕對路徑 --tests 不自我命中 (rc=$RC)"; fi
}

# ㉒ python -I 隔離：腳本同目錄植入 argparse.py 不得被載入
t22() {
  new_repo
  mkdir tests
  printf 'v = "iso_val"\n' > iso.py
  printf 'assert v == "iso_val"\n' > tests/test_iso.py
  local b; b="$(mktemp -d)" && [[ -n $b && -d $b ]] || { echo "mktemp failed" >&2; exit 99; }
  TMPS+=("$b")
  cp "$FC" "${b:?}/fixturecheck" && printf 'print("PLANTED")\nraise SystemExit(99)\n' > "${b:?}/argparse.py" || exit 99
  OUT="$("${b:?}/fixturecheck" 2>&1)"; RC=$?
  if [[ $RC -eq 1 ]] && ! grep -q PLANTED <<<"$OUT" && grep -q '^HIT iso.py:1 literal=iso_val ' <<<"$OUT"; then ok "㉒ -I 隔離植入模組"; else bad "㉒ -I 隔離植入模組 (rc=$RC)"; fi
}

# ㉓ git 執行期錯誤 → rc=3（不得為 1）
t23() {
  new_repo
  printf 'garbage' > .git/index
  run
  if [[ $RC -eq 3 ]] && grep -q 'git 執行失敗' <<<"$OUT"; then ok "㉓ git 錯誤 rc=3"; else bad "㉓ git 錯誤 rc=3 (rc=$RC)"; fi
}

# ㉔ * 開頭不再視為註解：*ptr 命中；區塊註解內「 * 」行靠 /* */ 狀態追蹤略過；
#    區塊註解外以「* 」開頭的續行（乘法放行首）現在也須命中（舊規則把它當註解，故斷言由 1 筆改為 2 筆）
t24() {
  new_repo
  mkdir tests
  printf '/*\n * 31337 "star_val"\n */\nvoid f(int *ptr) {\n*ptr = 31337;\nint y = 2\n    * 4242;\n}\n' > p.c
  printf 'assert p == 31337 and s == "star_val" and y == 4242\n' > tests/test_p.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 2 ]] && grep -q '^HIT p.c:5 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT p.c:7 literal=4242 ' <<<"$OUT"; then ok "㉔ * 開頭不當註解"; else bad "㉔ * 開頭不當註解 (rc=$RC)"; fi
}

# ㉕ (a) Python 以「* 」開頭的續行不是註解
t25() {
  new_repo
  mkdir tests
  printf 'def calc(base):\n    return 0\n' > calc.py
  git add . && git commit -qm c1
  printf 'def calc(base):\n    return (base\n    * 42)\n' > calc.py
  printf 'assert calc(1) == 42\n' > tests/test_calc.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 1 ]] && grep -q '^HIT calc.py:3 literal=42 test=tests/test_calc.py:1$' <<<"$OUT"; then ok "㉕ .py * 續行命中"; else bad "㉕ .py * 續行命中 (rc=$RC)"; fi
}

# ㉖ (b) C 的 #define 不是註解
t26() {
  new_repo
  mkdir tests
  printf '#define LIMIT 31337\n' > lim.c
  printf 'assert LIMIT == 31337\n' > tests/test_lim.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 1 ]] && grep -q '^HIT lim.c:1 literal=31337 ' <<<"$OUT"; then ok "㉖ .c #define 命中"; else bad "㉖ .c #define 命中 (rc=$RC)"; fi
}

# ㉗ (c) C 多行區塊註解內的行（含不以 * 起頭的中間行）不命中；註解外命中（tracked 改動走 diff 行號）
t27() {
  new_repo
  mkdir tests
  printf 'int x;\nvoid f(void) {\n}\n' > blk.c
  git add . && git commit -qm c1
  printf '/*\n * 31337 sample\n   limit 31337 sample\n */\nint x;\nvoid f(void) {\nx = 31337;\n}\n' > blk.c
  printf 'assert x == 31337\n' > tests/test_blk.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 1 ]] && grep -q '^HIT blk.c:7 literal=31337 ' <<<"$OUT"; then ok "㉗ .c 區塊註解追蹤"; else bad "㉗ .c 區塊註解追蹤 (rc=$RC)"; fi
}

# ㉘ (d) 依語言判 # 與 //：.sh 與 bash shebang 無副檔名檔的 # 是註解、.js 的 // 是註解；
#    .sh、python shebang 無副檔名檔、.py 的 // 不是註解須命中（拿掉 shebang 偵測或 .sh 會落到 other 而漏報）
t28() {
  new_repo
  mkdir tests
  printf 'echo hi\n# 31337\n// 31337\n' > run.sh
  printf '// 31337\nlet a = 1;\n' > app.js
  printf '#!/usr/bin/env bash\n# 31337\n' > tool
  printf '#!/usr/bin/env python3\ny = (100\n// 31337)\n' > pytool
  printf 'y = (100\n// 31337)\n' > div.py
  printf 'assert v == 31337\n' > tests/test_div.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 3 ]] && grep -q '^HIT div.py:2 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT pytool:3 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT run.sh:3 literal=31337 ' <<<"$OUT"; then ok "㉘ 依語言判 # 與 //"; else bad "㉘ 依語言判 # 與 // (rc=$RC)"; fi
}

# ㉙ .php 的 # 是註解，但 PHP 8 屬性 #[...] 不是，其中字面值須命中
t29() {
  new_repo
  mkdir tests
  printf '<?php\n# 31337\n#[Route("/v31337x")]\nfunction f() {}\n' > ctl.php
  printf '<?php\nassert(31337 == 1); $p = "/v31337x";\n' > tests/CtlTest.php
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 1 ]] && grep -q '^HIT ctl.php:3 literal=/v31337x ' <<<"$OUT"; then ok "㉙ PHP 屬性不算註解"; else bad "㉙ PHP 屬性不算註解 (rc=$RC)"; fi
}

# ㉚ 行首 /* 區塊語意：同行 */ 後有程式碼須命中；行中 /*（"" 內、// 之後）不開區塊；
#    行首 /* 開的多行區塊：開頭行、中間行、只剩 */ 的結尾行不命中，*/ 後接程式碼的結尾行命中
t30() {
  new_repo
  mkdir tests
  printf '/* note */ int x = 31337;\n/* end */\n' > same.c
  printf 's = "/*";\nint y = 31337;\n/* end */\n' > dq.c
  printf '// see /* x\nint z = 31337;\n/* end */\n' > sl.c
  printf '%s\n' 'int a;' '  /* 31337 open' '   limit 31337 mid' '   31337 */' 'int b = 31337;' '/*' ' x */ int w = 31337;' > blk.c
  printf 'assert v == 31337\n' > tests/test_blk.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 5 ]] && grep -q '^HIT same.c:1 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT dq.c:2 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT sl.c:2 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT blk.c:5 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT blk.c:7 literal=31337 ' <<<"$OUT"; then ok "㉚ 行首 /* 區塊語意"; else bad "㉚ 行首 /* 區塊語意 (rc=$RC)"; fi
}

# ㉛ JS 單引號、反引號（含跨行）內的行中 /* 不開區塊，其後程式碼行命中；未關閉區塊走檔尾保險（/* 起頭行略過，其餘照比）
t31() {
  new_repo
  mkdir tests
  printf "app.get('/api/*', h);\nconst a = 31337;\n/* end */\n" > sq.js
  printf 'const t = `/*`;\nconst b = 31337;\n/* end */\n' > tpl.js
  printf 'const m = `a /*\nb`;\nconst c = 31337;\n/* end */\n' > tml.js
  printf 'int a = 1;\n/* 31337 never closed\nint q = 31337;\n' > open.c
  printf 'assert v == 31337\n' > tests/test_str.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 4 ]] && grep -q '^HIT sq.js:2 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT tpl.js:2 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT tml.js:3 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT open.c:3 literal=31337 ' <<<"$OUT"; then ok "㉛ 字串內行中 /* 與未關閉區塊"; else bad "㉛ 字串內行中 /* 與未關閉區塊 (rc=$RC)"; fi
}

# ㉜ 含 \f（^L）的未追蹤檔：行號與區塊集合同一切行方式（g.c 守 block_comment_lines 切行）
t32() {
  new_repo
  mkdir tests
  printf '/* a */\n\f\nint x = 31337;\n/*\n 4242 note\n */\n' > ff.c
  printf '\f\n/* note */\nint x = 31337;\n' > g.c
  printf 'assert x == 31337 and y == 4242\n' > tests/test_ff.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 2 ]] && grep -q '^HIT ff.c:3 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT g.c:3 literal=31337 ' <<<"$OUT"; then ok "㉜ \\f 行號一致"; else bad "㉜ \\f 行號一致 (rc=$RC)"; fi
}

# ㉝ 副檔名表補齊：.cxx/.mts 的 # 不是註解；.pyi 與檔名 Makefile/Dockerfile/CMakeLists.txt 的 // 不是註解
t33() {
  new_repo
  mkdir tests
  printf '#define LIMIT 31337\n' > a.cxx
  printf 'class C {\n  #n = 31337;\n}\n' > b.mts
  printf 'y = (100\n// 31337)\n' > c.pyi
  printf 'X = 1 \\\n// 31337\n' > Makefile
  printf 'RUN true \\\n// 31337\n' > Dockerfile
  printf 'set(X 1\n// 31337)\n' > CMakeLists.txt
  printf 'assert v == 31337\n' > tests/test_ext.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 6 ]] && grep -q '^HIT a.cxx:1 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT b.mts:2 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT c.pyi:2 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT Makefile:2 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT Dockerfile:2 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT CMakeLists.txt:2 literal=31337 ' <<<"$OUT"; then ok "㉝ 副檔名/檔名表"; else bad "㉝ 副檔名/檔名表 (rc=$RC)"; fi
}

# ㉞ 含 \f 的已追蹤檔（parse_diff 行號）與測試檔（字面值行號）同樣以 \n 切行
t34() {
  new_repo
  mkdir tests
  printf 'int a = 0;\nint c = 0;\n' > t.c
  git add . && git commit -qm c1
  printf 'int a = 1;\f int b = 2;\nint c = 31337;\n' > t.c
  printf 'x = 1\f y = 2\nassert v == 31337\n' > tests/test_t.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 1 ]] \
     && grep -q '^HIT t.c:2 literal=31337 test=tests/test_t.py:2$' <<<"$OUT"; then ok "㉞ tracked/測試檔 \\f 行號"; else bad "㉞ tracked/測試檔 \\f 行號 (rc=$RC)"; fi
}

# ㉟ 不追蹤字串的回歸：Go raw string 內 `\`、Verilog `timescale、Rust 'static／Verilog 8'hFF 之後的程式碼行須命中；
#    行首 /* 的單行註解仍不命中
t35() {
  new_repo
  mkdir tests
  printf '%s\n' 'p = strings.ReplaceAll(p, `\`, "/")' 'sep := "`/*"' 'const LIMIT = 31337' '/* end */' > a3.go
  printf '%s\n' 'p = strings.ReplaceAll(p, `\`, "/")' '/* LIMIT 31337 documented */' 'func f() {}' > a1.go
  printf '%s\n' '`timescale 1ns/1ps' 'module m;' '/* LIMIT 31337 */' 'localparam W = 31337;' 'endmodule' > b.v
  printf '%s\n' "fn name(&self) -> &'static str { \"x\" } // don't glob /*" 'const LIMIT: u32 = 31337;' '/* end */' > c.rs
  printf '%s\n' "assign y = 8'hFF; // don't touch /api/*" 'localparam LIMIT = 31337;' '/* end */' > c2.sv
  printf '%s\n' "const PAT: &'static str = \"don't /* match\";" 'const LIMIT: u32 = 31337;' '/* end */' > d.rs
  printf 'assert v == 31337\n' > tests/test_lang.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 5 ]] && grep -q '^HIT a3.go:3 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT b.v:4 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT c.rs:2 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT c2.sv:2 literal=31337 ' <<<"$OUT" \
     && grep -q '^HIT d.rs:2 literal=31337 ' <<<"$OUT"; then ok "㉟ 反引號/撇號語言回歸"; else bad "㉟ 反引號/撇號語言回歸 (rc=$RC)"; fi
}

# ㊱ 區塊在「第一個」*/ 結束（第 1 行後段程式碼須命中）；開頭 /*/ 不算結束（其後區塊內的 4242 不得命中）；/**/ 後同行程式碼須命中
t36() {
  new_repo
  mkdir tests
  printf '/* c1 */ int v = 31337; /* c2 */\n/*/\nint hidden = 4242;\n*/\nint z = 5150;\n/**/ int e = 7777;\n' > m.c
  printf 'assert v in (31337, 4242, 5150, 7777)\n' > tests/test_m.py
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 3 ]] && grep -q '^HIT m.c:1 literal=31337 ' <<<"$OUT" && grep -q '^HIT m.c:5 literal=5150 ' <<<"$OUT" && grep -q '^HIT m.c:6 literal=7777 ' <<<"$OUT"; then ok "㊱ 第一個 */ 結束、/*/ 不自閉"; else bad "㊱ 第一個 */ 結束、/*/ 不自閉 (rc=$RC)"; fi
}

# ㊲ 以「++ 」起頭的新增行（diff 裡是 +++ ）是內容不是檔頭；「-- 」起頭的刪除行同理
t37() {
  new_repo
  mkdir tests
  printf 'x\n-- old\n' > a.c
  printf 'f(31337)\n' > tests/a.c
  git add . && git commit -qm c1
  printf 'x\n++ i;\n#define LIMIT 31337\n' > a.c
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 1 ]] && grep -q '^HIT a.c:3 literal=31337 test=tests/a.c:1$' <<<"$OUT"; then ok "㊲ ++ 起頭的新增行"; else bad "㊲ ++ 起頭的新增行 (rc=$RC)"; fi
}

# ㊳ 各語言常見的測試檔名與目錄名：只改實作時也要對得到（一列一組：實作 測試）
t38() {
  new_repo
  local impl tst n=0 ok38=1
  local pairs='lib/a1.rb spec/a1_spec.rb
pkg/a2.rb pkg/a2_spec.rb
app/a3.py app/tests.py
Sources/A4.swift Tests/A4Tests.swift
src/A5.java src/A5Test.java
src/A6.cs src/A6Tests.cs
src/a7.js spec/a7.js
src/a8.js __tests__/a8.js
src/a9.js test/a9.js
src/b1.js tests/b1.js
src/b2.js src/b2.spec.js
src/b3.js Tests/b3.js
src/b4.cs Calc.Tests/b4.cs'
  while read -r impl tst; do
    n=$((n+1))
    mkdir -p "$(dirname "$impl")" "$(dirname "$tst")"
    echo x > "$impl"; echo "f($((70000+n)))" > "$tst"
  done <<<"$pairs"
  git add . && git commit -qm c1
  n=0
  while read -r impl tst; do n=$((n+1)); echo "y = $((70000+n))" >> "$impl"; done <<<"$pairs"
  run
  n=0
  while read -r impl tst; do
    n=$((n+1))
    grep -qF "HIT $impl:2 literal=$((70000+n)) test=$tst:1" <<<"$OUT" || { ok38=0; echo "缺 $tst"; }
  done <<<"$pairs"
  if [[ $RC -eq 1 && $ok38 -eq 1 && $(count_hits) -eq $n ]]; then ok "㊳ 測試檔名與目錄名"; else bad "㊳ 測試檔名與目錄名 (rc=$RC)"; fi
}

# ㊴ 文件與資料檔的命中排在程式檔後面，不可佔滿 --max 名額
t39() {
  new_repo
  mkdir tests src
  printf '%s\n' 1001 1002 1003 > CHANGELOG.md
  printf '{"v": 1004}\n' > a.json
  printf 'x = 9999\n' > src/calc.py
  printf 'f(1001, 1002, 1003, 1004, 9999)\n' > tests/test_calc.py
  run --max 1
  if [[ $RC -eq 1 ]] && grep -q '^HIT src/calc.py:1 literal=9999 ' <<<"$OUT" && grep -q '^═══ 5 HIT ═══$' <<<"$OUT"; then ok "㊴ 程式檔排在文件前"; else bad "㊴ 程式檔排在文件前 (rc=$RC)"; fi
}

# ㊵ 指向 FIFO 的連結不可卡住；超過大小上限的檔要略過並說明
t40() {
  new_repo
  mkdir tests
  mkfifo p
  ln -s ../p tests/test_a.py
  printf 'v = 31337\n' > a.py
  local i pid ok40=1
  "$FC" > .git/out 2>&1 &
  pid=$!
  for ((i=0; i<100; i++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  kill -9 "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null; RC=$?
  OUT="$(cat .git/out)"
  [[ $RC -eq 0 ]] && grep -q '略過 tests/test_a.py（不是一般檔）' <<<"$OUT" || ok40=0
  rm tests/test_a.py
  yes 'v = 31337' | head -n 600000 > tests/test_a.py
  run
  [[ $RC -eq 0 ]] && grep -q '略過 tests/test_a.py（超過大小上限）' <<<"$OUT" || ok40=0
  git add tests/test_a.py a.py
  run --staged
  [[ $RC -eq 0 ]] && grep -q '略過 tests/test_a.py（超過大小上限）' <<<"$OUT" || ok40=0
  if [[ $ok40 -eq 1 ]]; then ok "㊵ 特殊檔與超大檔"; else bad "㊵ 特殊檔與超大檔 (rc=$RC)"; fi
}

# ㊶ 未預期的例外與輸出端提早關閉都是 rc=3，不可與「有命中」的 1 相同
t41() {
  new_repo
  local ok41=1 b
  b="$(mktemp -d)" && [[ -n $b && -d $b ]] || exit 99
  TMPS+=("$b")
  sed 's/^    args = ap.parse_args().*/    raise ValueError("boom")/' "$FC" > "${b:?}/fc" && chmod +x "${b:?}/fc"
  OUT="$("${b:?}/fc" 2>&1)"; RC=$?
  [[ $RC -eq 3 ]] && grep -q 'ValueError: boom' <<<"$OUT" && ! grep -q Traceback <<<"$OUT" || ok41=0
  "$FC" 2>"${b:?}/err" | true
  [[ ${PIPESTATUS[0]} -eq 3 && ! -s $b/err ]] || ok41=0
  if [[ $ok41 -eq 1 ]]; then ok "㊶ 例外 rc=3"; else bad "㊶ 例外 rc=3 (rc=$RC)"; fi
}

# ㊷ git 會加引號的檔名（雙引號、反斜線、tab）與中文檔名
t42() {
  new_repo
  mkdir tests
  local n ok42=1 names=('a"b' 'c\d' $'e\tf' '計算')
  for n in "${names[@]}"; do echo x > "$n.py"; echo x > "tests/test_$n.py"; done
  git add . && git commit -qm c1
  for n in "${names[@]}"; do echo 'v = "real_val"' >> "$n.py"; echo 'f("real_val")' >> "tests/test_$n.py"; done
  run
  [[ $RC -eq 1 && $(count_hits) -eq 4 ]] || ok42=0
  for n in 'a"b' 'c\d' 'e\x09f' '計算'; do grep -qF "HIT $n.py:2 literal=real_val " <<<"$OUT" || ok42=0; done
  if [[ $ok42 -eq 1 ]]; then ok "㊷ 特殊字元與中文檔名"; else bad "㊷ 特殊字元與中文檔名 (rc=$RC)"; fi
}

# ㊸ 使用者的 git 設定（textconv、外部 diff、強制上色）不可改變行號與結果
t43() {
  new_repo
  mkdir tests
  echo '*.py diff=j' > .gitattributes
  printf 'a\nb\n' > a.py
  echo 'f(31337)' > tests/test_a.py
  git add . && git commit -qm c1
  printf 'a\nb\nx=31337\n' > a.py
  local ok43=1 want='^HIT a.py:3 literal=31337 test=tests/test_a.py:1$'
  git config diff.j.textconv 'sed G'
  run; [[ $RC -eq 1 ]] && grep -q "$want" <<<"$OUT" || ok43=0
  git config --unset diff.j.textconv
  git config diff.external true
  run; [[ $RC -eq 1 ]] && grep -q "$want" <<<"$OUT" || ok43=0
  git config --unset diff.external
  git config color.ui always
  run; [[ $RC -eq 1 ]] && grep -q "$want" <<<"$OUT" || ok43=0
  if [[ $ok43 -eq 1 ]]; then ok "㊸ 不受使用者 diff 設定影響"; else bad "㊸ 不受使用者 diff 設定影響 (rc=$RC)"; fi
}

# ㊹ 被忽略的檔案（常放機密）不讀也不印
t44() {
  new_repo
  mkdir tests
  printf 'secret.env\n' > .gitignore
  printf 'KEY="top_secret_val"\n' > secret.env
  printf 'f("top_secret_val")\n' > tests/test_a.py
  run
  if [[ $RC -eq 0 ]] && ! grep -q top_secret <<<"$OUT"; then ok "㊹ 不讀被忽略的檔案"; else bad "㊹ 不讀被忽略的檔案 (rc=$RC)"; fi
}

# ㊺ 多個測試檔有同一字面值時，固定指向路徑排序在前的那個
t45() {
  new_repo
  mkdir tests
  echo x > b.py
  echo 'f(31337)' > tests/test_b.py
  echo x > tests/test_z.py
  git add . && git commit -qm c1
  echo 'v = 31337' >> b.py
  echo 'f(31337)' >> tests/test_z.py
  run
  if [[ $RC -eq 1 ]] && grep -q '^HIT b.py:2 literal=31337 test=tests/test_b.py:1$' <<<"$OUT"; then ok "㊺ 輸出順序固定"; else bad "㊺ 輸出順序固定 (rc=$RC)"; fi
}

# ㊻ 字面值中的控制字元改成可見寫法，不可原樣送到終端機
t46() {
  new_repo
  mkdir tests
  printf 'a = "\033[31mred"\n' > a.py
  printf 'f("\033[31mred")\n' > tests/test_a.py
  run
  if [[ $RC -eq 1 ]] && grep -qF 'literal=\x1b[31mred ' <<<"$OUT" && [[ $OUT != *$'\033'* ]]; then ok "㊻ 控制字元跳脫"; else bad "㊻ 控制字元跳脫 (rc=$RC)"; fi
}

# ㊼ 找不到 git 時要講明，不可說成不在 repo 內
t47() {
  new_repo
  local b py; b="$(mktemp -d)" && [[ -n $b && -d $b ]] || exit 99
  TMPS+=("$b")
  # 取直譯器本體：pyenv 之類的 python3 是 bash 腳本，PATH 清空後會找不到 bash
  py="$(python3 -c 'import sys; print(sys.executable)')"
  OUT="$(PATH="$b" "$py" -I "$FC" 2>&1)"; RC=$?
  if [[ $RC -eq 2 ]] && grep -q '找不到 git' <<<"$OUT"; then ok "㊼ 找不到 git"; else bad "㊼ 找不到 git (rc=$RC)"; fi
}

# ㊽ Skipped 的原因要分得清：有測試檔但對不上／沒有改動實作（沒有測試檔見 ②）
t48() {
  new_repo
  mkdir tests
  echo x > users.py
  echo 'f(31337)' > tests/test_api_users.py
  git add . && git commit -qm c1
  local ok48=1
  run
  [[ $RC -eq 0 && $OUT == "Skipped: 沒有改動的實作檔" ]] || ok48=0
  echo 'v = 31337' >> users.py
  run
  [[ $RC -eq 0 ]] && grep -q '^Skipped: .*對不上.*--tests' <<<"$OUT" || ok48=0
  if [[ $ok48 -eq 1 ]]; then ok "㊽ Skipped 原因"; else bad "㊽ Skipped 原因 (rc=$RC)"; fi
}

# ㊾ .gitattributes 設 -diff 的文字檔仍要比對；真正的二進位檔照舊略過
t49() {
  new_repo
  mkdir tests
  echo '*.py -diff' > .gitattributes
  echo x > a.py
  echo x > ':(top)c.py'  # git 會把開頭的冒號當成特殊語法
  printf 'x\0\n' > b.dat
  echo 'f(31337, "bin_val")' > tests/test_a.py
  git add . && git commit -qm c1
  echo 'v = 31337' | tee -a a.py >> ':(top)c.py'
  printf 'x\0\n"bin_val"\n' > b.dat
  run
  if [[ $RC -eq 1 && $(count_hits) -eq 2 ]] && grep -qF 'HIT :(top)c.py:2 literal=31337 ' <<<"$OUT" && grep -q '^HIT a.py:2 literal=31337 test=tests/test_a.py:1$' <<<"$OUT"; then ok "㊾ -diff 屬性"; else bad "㊾ -diff 屬性 (rc=$RC)"; fi
}

# ㊿ 本測試在 git hook 內（GIT_DIR 已設定）或使用者有全域 hook / 簽章時執行：
#    不可動到使用者的 repo、不可執行他的 hook。以自建的暫存 repo 當受害者，重跑本檔的 t6
t50() {
  new_repo
  local victim=$PWD before after out ok50=1
  before="$(git rev-parse HEAD; cat .git/config)"
  mkdir "$victim/.git/evil"
  printf '#!/bin/sh\necho ran >> "%s/.git/evil/log"\nexit 1\n' "$victim" > .git/evil/pre-commit
  chmod +x .git/evil/pre-commit
  printf '[core]\n\thooksPath = "%s/.git/evil"\n[commit]\n\tgpgsign = true\n[gpg]\n\tprogram = false\n' "$victim" > .git/evil/config
  cd / || exit 99
  OUT="$(GIT_DIR="$victim/.git" FIXTURECHECK_TEST_ONLY=t6 bash "$SCRIPT_DIR/fixturecheck.test.sh" 2>&1)" || ok50=0
  out=$OUT
  OUT="$out$(GIT_CONFIG_GLOBAL="$victim/.git/evil/config" FIXTURECHECK_TEST_ONLY=t6 bash "$SCRIPT_DIR/fixturecheck.test.sh" 2>&1)" || ok50=0
  after="$(git -C "$victim" rev-parse HEAD; cat "$victim/.git/config")"
  [[ $before == "$after" && ! -e $victim/.git/evil/log ]] || ok50=0
  if [[ $ok50 -eq 1 ]]; then ok "㊿ 不影響使用者的 repo 與 hook"; else bad "㊿ 不影響使用者的 repo 與 hook"; fi
}

# 51 說明中要列出不支援的字面值寫法
t51() {
  if grep -q '^限制：.*0x7a69.*31_337' "$FC"; then ok "51 說明列出限制"; else OUT=; bad "51 說明列出限制"; fi
}

# 52 檔名像測試檔的實作檔：另有測試檔在測它就要比對；沒有的（含 Test.java 本身）仍是測試檔
t52() {
  new_repo
  mkdir tests src
  local f ok52=1
  for f in job_spec.py src/LoadTest.java pod_spec.go src/Test.java lone_spec.rb; do echo x > "$f"; done
  for f in tests/test_job_spec.py src/LoadTestTest.java pod_spec_test.go; do echo 'f(31337)' > "$f"; done
  git add . && git commit -qm c1
  for f in job_spec.py src/LoadTest.java pod_spec.go src/Test.java lone_spec.rb; do echo 'y = 31337' >> "$f"; done
  run
  [[ $RC -eq 1 && $(count_hits) -eq 3 ]] || ok52=0
  for f in job_spec.py src/LoadTest.java pod_spec.go; do grep -q "^HIT $f:2 literal=31337 " <<<"$OUT" || ok52=0; done
  # 這三個也可能是測試檔，但有確定的測試檔可指時不可指向它們
  grep -qE 'test=(job_spec.py|src/LoadTest.java|pod_spec.go):' <<<"$OUT" && ok52=0
  # 只改這一個檔時，也要找得到沒改動的對應測試檔
  git checkout -q . && echo 'y = 31337' >> job_spec.py
  run
  [[ $RC -eq 1 ]] && grep -q '^HIT job_spec.py:2 literal=31337 test=tests/test_job_spec.py:1$' <<<"$OUT" || ok52=0
  # 對應的測試檔讀不到時只剩自己，不可印成 0 HIT
  rm tests/test_job_spec.py
  run
  [[ $RC -eq 0 && $OUT == "Skipped: 對應的測試檔都無法讀取" ]] || ok52=0
  # 由 --tests 指定、檔名本身看不出是測試的檔（沒有副檔名），同樣能說明 job_spec.py 是實作
  git rm -q --cached tests/test_job_spec.py
  mkdir qa && echo 'f(31337)' > qa/test_job_spec
  run --tests qa/test_job_spec
  [[ $RC -eq 1 ]] && grep -q '^HIT job_spec.py:2 literal=31337 test=qa/test_job_spec:1$' <<<"$OUT" || ok52=0
  if [[ $ok52 -eq 1 ]]; then ok "52 檔名像測試檔的實作檔"; else bad "52 檔名像測試檔的實作檔 (rc=$RC)"; fi
}

# 53 設了 -diff 的檔案改名：只有真的新增的行才比對
t53() {
  new_repo
  mkdir tests
  echo '*.py -diff' > .gitattributes
  local i; for ((i=5001; i<=5030; i++)); do echo "a = $i"; done > old.py
  printf 'x\0\n' > b.dat
  echo 'f(5007, 6006)' > tests/test_new.py
  git add . && git commit -qm c1
  git mv old.py new.py
  echo 'z = 6006' >> new.py
  printf 'x\0\n6006\n' > b.dat
  run
  local ok53=1
  [[ $RC -eq 1 && $(count_hits) -eq 1 ]] && grep -q '^HIT new.py:31 literal=6006 ' <<<"$OUT" || ok53=0
  # 使用者設定偵測複製時，複製來的舊行也不算新增；來源檔沒設 -diff 也一樣
  echo 'old.py diff' >> .gitattributes
  git config diff.renames copies
  git reset -q && git checkout -q -- old.py && cp new.py copy.py && mv new.py tests/ && git add -N copy.py
  echo 'b = 1' >> old.py
  run --tests tests/test_new.py
  [[ $RC -eq 1 && $(count_hits) -eq 1 ]] && grep -q '^HIT copy.py:31 literal=6006 ' <<<"$OUT" || ok53=0
  if [[ $ok53 -eq 1 ]]; then ok "53 -diff 檔改名"; else bad "53 -diff 檔改名 (rc=$RC)"; fi
}

# 54 輸出寫不進去時是 rc=3（以唯讀方式開啟的 stdout 模擬，macOS 沒有 /dev/full）
t54() {
  new_repo
  mkdir tests
  echo 'v = 31337' > a.py
  echo 'f(31337)' > tests/test_a.py
  local ok54=1
  OUT="$("$FC" 2>&1 1</dev/null)"; RC=$?
  [[ $RC -eq 3 ]] && grep -q '執行失敗' <<<"$OUT" || ok54=0
  "$FC" 1</dev/null 2<&1; RC=$?
  [[ $RC -eq 3 ]] || ok54=0
  "$FC" -h 2>/dev/null 1</dev/null; RC=$?
  [[ $RC -eq 3 ]] || ok54=0
  echo bad > .git/index
  "$FC" 1</dev/null 2<&1; RC=$?
  [[ $RC -eq 3 ]] || ok54=0
  if [[ $ok54 -eq 1 ]]; then ok "54 輸出失敗 rc=3"; else bad "54 輸出失敗 rc=3 (rc=$RC)"; fi
}

# 55 本測試不受使用者環境影響：預設的忽略檔（不歸 GIT_CONFIG_GLOBAL 管）、以 bash 腳本包裝的 python3
t55() {
  new_repo
  local d=$PWD py ok55=1
  mkdir -p xdg/git shim
  echo '*.py' > xdg/git/ignore
  py="$(python3 -c 'import sys; print(sys.executable)')"
  printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$py" > shim/python3
  chmod +x shim/python3
  OUT="$(XDG_CONFIG_HOME="$d/xdg" FIXTURECHECK_TEST_ONLY=t6 bash "$SCRIPT_DIR/fixturecheck.test.sh" 2>&1)" || ok55=0
  OUT="$OUT$(PATH="$d/shim:$PATH" FIXTURECHECK_TEST_ONLY=t47 bash "$SCRIPT_DIR/fixturecheck.test.sh" 2>&1)" || ok55=0
  if [[ $ok55 -eq 1 ]]; then ok "55 不受使用者環境影響"; else bad "55 不受使用者環境影響"; fi
}

# 56 真正的測試檔又有別的測試檔在測它（utils_test.go 配 test_utils_test.go）：仍要當測試比對
t56() {
  local ok56=1 c impl t other
  for c in 'utils.go utils_test.go test_utils_test.go' 'calc.py calc_test.py tests/test_calc_test.py' \
           'web/user.js web/user_test.js tests/test_user_test.py'; do
    read -r impl t other <<<"$c"
    new_repo
    mkdir tests web
    echo x > "$impl"; echo 'f(31337)' > "$t"; echo 'g()' > "$other"
    git add . && git commit -qm c1
    echo 'y=31337' >> "$impl"
    run
    [[ $RC -eq 1 && $(count_hits) -eq 1 ]] && grep -qF "HIT $impl:2 literal=31337 test=$t:1" <<<"$OUT" || ok56=0
    # 兩檔同時改動：測試檔自己新增的字面值不可和自己比對
    echo 'h(4242)' >> "$t"
    run
    [[ $RC -eq 1 && $(count_hits) -eq 1 ]] && grep -qF "HIT $impl:2 literal=31337 test=$t:1" <<<"$OUT" || ok56=0
    # 測試檔還沒 git add 也一樣
    git rm -q --cached "$t"
    run
    [[ $RC -eq 1 && $(count_hits) -eq 1 ]] && grep -qF "HIT $impl:2 literal=31337 test=$t:1" <<<"$OUT" || ok56=0
  done
  # 兩個分不清身分的檔有同一字面值：排在前面的來源是自己時，要改看下一個來源
  new_repo
  mkdir tests
  for c in cron job; do echo x > "${c}_spec.py"; echo 'g()' > "tests/test_${c}_spec.py"; done
  git add . && git commit -qm c1
  for c in cron job; do echo 'y=31337' >> "${c}_spec.py"; done
  run
  [[ $RC -eq 1 && $(count_hits) -eq 2 ]] && grep -q '^HIT cron_spec.py:2 literal=31337 test=job_spec.py:2$' <<<"$OUT" || ok56=0
  if [[ $ok56 -eq 1 ]]; then ok "56 測試檔另有測試"; else bad "56 測試檔另有測試 (rc=$RC)"; fi
}

# 57 只有測試檔改動（job_spec.py 看起來也是測試檔）時沒有東西可比，不可印成 0 HIT
t57() {
  new_repo
  mkdir tests
  echo x > job_spec.py; echo x > tests/test_jobs.py
  git add . && git commit -qm c1
  echo 'y=31337' >> job_spec.py; echo 'f(31337)' >> tests/test_jobs.py
  local ok57=1
  run
  [[ $RC -eq 0 && $OUT == "Skipped: 沒有改動的實作檔" ]] || ok57=0
  run --tests tests/test_jobs.py
  [[ $RC -eq 0 && $OUT == "Skipped: 沒有改動的實作檔" ]] || ok57=0
  # 有實作檔可比、只是沒命中，仍是 0 HIT
  echo 'z=1' > jobs.py
  run
  [[ $RC -eq 0 && $OUT == "═══ 0 HIT ═══" ]] || ok57=0
  if [[ $ok57 -eq 1 ]]; then ok "57 沒有實作檔可比"; else bad "57 沒有實作檔可比 (rc=$RC)"; fi
}

# 58 大量二進位檔與大量設了 -diff 的文字檔：不可超過指令列長度上限。
#    縮小堆疊上限會讓 Linux 的指令列上限降到 128 KB，不必建上萬個檔；macOS 的上限固定，此處只驗結果
t58() {
  new_repo
  mkdir tests p
  printf '*.py -diff\n*.txt -diff\n' > .gitattributes
  echo x > a.py
  echo 'f(31337, 7007)' > tests/test_a.py
  git add . && git commit -qm c1
  local i long; long="$(printf '%0200d' 0)"
  for ((i=0; i<700; i++)); do printf '\0' > "p/$long$i.png"; echo 'v = 7007' > "p/$long$i.txt"; done
  git add p
  echo 'y=31337' >> a.py
  OUT="$(ulimit -s 512; "$FC" --max 1 2>&1)"; RC=$?
  if [[ $RC -eq 1 ]] && grep -q '^HIT a.py:2 literal=31337 ' <<<"$OUT" && grep -q '^═══ 701 HIT ═══$' <<<"$OUT"; then
    ok "58 大量檔案"; else bad "58 大量檔案 (rc=$RC)"; fi
}

RES="$(mktemp)" && [[ -n $RES && -f $RES ]] || { echo "mktemp failed" >&2; exit 1; }
trap 'cleanup; rm -f "${RES:?}"' EXIT
# git 預設還會讀 ~/.config/git/ignore，使用者若忽略了測試用的檔名就會假失敗，所以指向空目錄
XDG_CONFIG_HOME="$(mktemp -d)" && [[ -n $XDG_CONFIG_HOME && -d $XDG_CONFIG_HOME ]] || { echo "mktemp failed" >&2; exit 1; }
export XDG_CONFIG_HOME
trap 'cleanup; rm -f "${RES:?}"; rm -rf "${XDG_CONFIG_HOME:?}"' EXIT
TESTS=(t1 t2 t3 t4 t5 t6 t7 t8 t9 t10 t11 t12 t13 t14 t15 t16 t17 t18 t19 t20 t21 t22 t23 t24 t25 t26 t27 t28 t29 t30 t31 t32 t33 t34 t35 t36
  t37 t38 t39 t40 t41 t42 t43 t44 t45 t46 t47 t48 t49 t50 t51 t52 t53 t54 t55 t56 t57 t58)
# 只跑指定案例（t50 用來重跑本檔）
[[ -n ${FIXTURECHECK_TEST_ONLY:-} ]] && TESTS=("$FIXTURECHECK_TEST_ONLY")
for t in "${TESTS[@]}"; do
  ( trap cleanup EXIT; $t; echo "$PASS $FAIL" >> "${RES:?}" )
  rc=$?
  if [[ $rc -eq 99 ]]; then echo "ABORT: $t 環境建置失敗（mktemp/cd/commit）" >&2; exit 1; fi
  if [[ $rc -ne 0 ]]; then echo "FAIL: $t 異常結束 (rc=$rc)"; echo "0 1" >> "${RES:?}"; fi
done
read -r PASS FAIL LINES < <(awk '{p+=$1; f+=$2; n++} END{print p+0, f+0, n+0}' "${RES:?}")
echo "PASS=$PASS FAIL=$FAIL"
[[ $LINES -eq ${#TESTS[@]} && $((PASS+FAIL)) -eq ${#TESTS[@]} && $FAIL -eq 0 ]] || { echo "結果彙總不完整或有失敗（lines=$LINES total=$((PASS+FAIL)) 預期 ${#TESTS[@]}）" >&2; exit 1; }
