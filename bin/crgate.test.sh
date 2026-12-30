#!/usr/bin/env bash
# crgate 測試：每案在獨立臨時 git repo 內執行
# 用法：bash crgate.test.sh [組名...]；不帶參數 = 全跑，組名不存在 → rc 2
set -uo pipefail

# 不讀使用者的 git 設定（簽章、hook、忽略清單）；GIT_TEST_FSYNC=0：git 不等寫入磁碟，只影響速度
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TEST_FSYNC=0
# 隔離：不讓呼叫端（如 git hook）的 GIT_* 環境變數把操作導向外部 repo / index
# shellcheck disable=SC2046 # 逐字切開成變數名
unset $(git rev-parse --local-env-vars)
unset GIT_DEFAULT_HASH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CEILING_DIRECTORIES GIT_PREFIX \
  GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS CDPATH

# 專用 TMPDIR：所有臨時 repo 與 crgate 暫存 index 都落在這裡，結尾檢查無殘留。名稱刻意含空白與中文，暫存檔路徑少了引號才看得出來
TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/crgate 測試.XXXXXX") || { echo 'ABORT: mktemp 失敗' >&2; exit 2; }
[[ -n "$TEST_TMP" && -d "$TEST_TMP" ]] || { echo 'ABORT: mktemp 回傳無效路徑' >&2; exit 2; }
export TMPDIR="$TEST_TMP"
export CC_LOG_DIR="$TEST_TMP/log" # 不得寫到真正的 log 目錄
# crcheck 替身：預設全過；要測真正的載入路徑時在該案內 unset
export CRGATE_CRCHECK="$TEST_TMP/crcheck-ok"
unset P n FAKE_RC # 測試用到預設值的變數，不讓呼叫端的同名變數混進來
trap 'rm -rf "${TEST_TMP:?}"' EXIT

printf '#!/bin/sh\necho "═══ 0 FAIL / 0 WARN / fast-path: NO ═══"\n' >"${CRGATE_CRCHECK:?}" && chmod +x "$CRGATE_CRCHECK" || exit 2

# 測副本：使用者可能在 repo 內放了自訂檢查 06-crcheck-project.zsh，不能讓它影響結果；測試也要能放自己的而不寫進 repo
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" && mkdir -p "$TEST_TMP/inst/bin" "$TEST_TMP/inst/claude_start.d" &&
  cp "$SRC/bin/crgate" "$SRC/bin/crgate.test.sh" "${TEST_TMP:?}/inst/bin/" &&
  cp "$SRC/claude_start.d/06-crcheck.zsh" "${TEST_TMP:?}/inst/claude_start.d/" || abort '建立測試用副本失敗'
CRGATE="$TEST_TMP/inst/bin/crgate"
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL  %s%s\n' "$1" "${2:+ — $2}"; }
abort() { printf 'ABORT %s\n' "$*" >&2; exit 2; }

# 樣板 repo：只建一次，每案複製一份（macOS 建立行程很慢）
TEMPLATE="$TEST_TMP/template"
make_template() {
  mkdir "${TEMPLATE:?}" || return 1
  (
    cd "${TEMPLATE:?}" || exit 1
    git init -q . && rm -rf .git/hooks || exit 1
    git config user.name 'crgate test'
    git config user.email 'crgate-test@example.invalid'
    git config commit.gpgsign false
    git config core.excludesFile /dev/null # 不受使用者全域忽略清單影響
    printf 'a1\n' >a.txt
    printf 'b1\n' >b.txt
    printf 'c1\n' >c.txt
    git add a.txt b.txt c.txt
    git commit -qm base
  )
}
make_template || abort '建樣板 repo 失敗'

# 複製樣板成臨時 repo；印出路徑。路徑刻意含空白與方括號，少了引號（切開、或被當成樣式）才看得出來
new_repo() {
  local d
  d=$(mktemp -d "${TMPDIR:?}/crgate [ab] test.XXXXXX") || return 1
  [[ -n "$d" && -d "$d" ]] || return 1
  cp -Rp "${TEMPLATE:?}/." "${d:?}" && printf 'feat: test\n' >"${d:?}.msg" || return 1
  printf '%s' "$d"
}

cleanup_repo() { rm -rf "${1:?cleanup_repo: empty}" "${1:?}.msg"; }

token_of() { sed -n 's/^CRGATE=//p'; }

# expect_rc <名稱> <期望rc> <實際rc> [輸出]
expect_rc() {
  if [[ "$3" == "$2" ]]; then ok "$1"; else bad "$1" "rc=$3 期望 $2；輸出: ${4:-}"; fi
}

# run_case <名稱> <期望verify rc> <函式：在 repo 內於 snap 後執行的變動> [snap 檔案...]
run_case() {
  local name=$1 want=$2 mutate=$3; shift 3
  local d out tok rc
  d=$(new_repo) && [[ -n "$d" ]] || abort "$name: 建 repo 失敗"
  (
    cd "$d" || exit 99
    pre_snap_"$mutate" 2>/dev/null || true
    out=$("$CRGATE" snap --msg-file "$d.msg" -- "$@") || exit 98
    tok=$(printf '%s\n' "$out" | token_of)
    [[ -n "$tok" ]] || exit 97
    post_snap_"$mutate" "$d" || exit 96
    out=$("$CRGATE" verify "$tok" --msg-file "$d.msg"); rc=$?
    printf '%s\n' "$out" >"${d:?}.out"
    exit "$rc"
  )
  rc=$?
  local detail=""
  [[ -f "$d.out" ]] && detail=$(tr '\n' ' ' <"$d.out")
  if [[ "$rc" == "$want" ]]; then
    if [[ "$want" == 1 ]] && ! grep -q '^CRGATE MISMATCH' "$d.out"; then
      bad "$name" "rc 正確但未印 MISMATCH：$detail"
    elif [[ "$want" == 0 ]] && ! grep -qx 'CRGATE OK' "$d.out"; then
      bad "$name" "rc 正確但未印 OK：$detail"
    else
      ok "$name"
    fi
  else
    bad "$name" "rc=$rc 期望 ${want}；$detail"
  fi
  rm -f "${d:?}.out"
  cleanup_repo "$d"
}

# 每組一個函式，彼此不相依；結尾的排程會同時跑數組

# ⑫ index 與範圍 / 清單一致性（check、snap 的 rc 3）
# idx_case <名稱> <期望 rc> <期望輸出片段（空 = 不查）> <repo 內執行的 script>；script 最後一個指令的 rc 為準
idx_case() {
  local d out rc
  d=$(new_repo) && [[ -n "$d" ]] || abort "$1: 建 repo 失敗"
  out=$(cd "$d" && M="$d.msg" && export M CRGATE && bash -c "$4" 2>&1); rc=$?
  if [[ "$rc" == "$2" && ( -z "$3" || "$out" == *"$3"* ) ]]; then ok "$1"; else bad "$1" "rc=$rc 期望 $2／含「$3」；輸出: $out"; fi
  cleanup_repo "$d"
}
FLOW='tok=$("$CRGATE" snap --msg-file "$M" -- $L) || exit; adds=$(for f in $L; do grep -qxF -e "skip-add=$f" -e "add-u=$f" <<<"$tok" || echo "$f"; done); [ -z "$adds" ] || git --literal-pathspecs add -- $adds || exit; case $tok in *add-u=*) git --literal-pathspecs add -u -- $(sed -n s/^add-u=//p <<<"$tok") || exit ;; esac; "$CRGATE" verify "$(sed -n s/^CRGATE=//p <<<"$tok")" --msg-file "$M" && git commit -qF "$M" && git show --name-status --no-renames --format= HEAD | tr "\t\n" " ;"'

token_flow() {
  # ① 修改 a、snap、git add a → OK
  pre_snap_c1()  { printf 'a2\n' >a.txt; }
  post_snap_c1() { git add a.txt; }
  run_case '① snap 後 git add 同檔 → OK' 0 c1 a.txt

  # ② snap 後再改內容並 add → MISMATCH
  pre_snap_c2()  { printf 'a2\n' >a.txt; }
  post_snap_c2() { printf 'a3\n' >a.txt; git add a.txt; }
  run_case '② snap 後改內容再 add → MISMATCH' 1 c2 a.txt

  # ③ snap 後另 add 未列入的檔 → MISMATCH
  pre_snap_c3()  { printf 'a2\n' >a.txt; printf 'b2\n' >b.txt; }
  post_snap_c3() { git add a.txt b.txt; }
  run_case '③ 另 add 未列入檔 → MISMATCH' 1 c3 a.txt

  # ④ snap 後改 message → MISMATCH
  pre_snap_c4()  { printf 'a2\n' >a.txt; }
  post_snap_c4() { git add a.txt; printf 'feat: changed\n' >"${1:?}.msg"; }
  run_case '④ 改 message → MISMATCH' 1 c4 a.txt

  # ⑤ snap 後以相同內容 commit：tree 不變、只有 HEAD 前進 → MISMATCH
  pre_snap_c5()  { printf 'a2\n' >a.txt; }
  post_snap_c5() { git add a.txt && git commit -qm other; }
  run_case '⑤ HEAD 前進 → MISMATCH' 1 c5 a.txt

  # ⑦ 刪除已追蹤檔
  pre_snap_c7()  { rm -f b.txt; }
  post_snap_c7() { git add --all -- b.txt; }
  run_case '⑦ 刪除已追蹤檔 → OK' 0 c7 b.txt

  # ⑧ 未追蹤新檔
  pre_snap_c8()  { printf 'new\n' >new.txt; }
  post_snap_c8() { git add new.txt; }
  run_case '⑧ 未追蹤新檔 → OK' 0 c8 new.txt

  # ⑩ 檔名含空白
  pre_snap_c10()  { printf 'x\n' >'sp ace.txt'; }
  post_snap_c10() { git add 'sp ace.txt'; }
  run_case '⑩ 檔名含空白 → OK' 0 c10 'sp ace.txt'

  # ⑪ 在子目錄執行 snap/verify（index 路徑須正確解析）
  d=$(new_repo) && [[ -n "$d" ]] || abort '⑪ 建 repo 失敗'
  (
    mkdir -p "${d:?}/sub" && cd "${d:?}/sub" || exit 1
    printf 's\n' >s.txt
    tok=$("$CRGATE" snap --msg-file "$d.msg" -- s.txt | token_of) || exit 2
    [[ -n "$tok" ]] || exit 3
    git add s.txt
    "$CRGATE" verify "$tok" --msg-file "$d.msg" >/dev/null
  ) && ok '⑪ 子目錄 snap/verify → OK' || bad '⑪ 子目錄 snap/verify → OK'
  cleanup_repo "$d"

  # 已消失的路徑：重建同名檔與 SELF-NEW（與本組主題無關，放這裡是為了平衡各組時間）
  local acc='gone; cap 2 A -- a.txt n >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|n" >/dev/null || exit 8; '
  gate_case '已消失並認可後又建立同名檔 → 4，UNREVIEWED 且 UNRESOLVED' 4 'UNREVIEWED n（與第 2 輪 A 組送審的內容不同）' "$acc"'snp a.txt >/dev/null || exit 7; echo v2 >n; o=$(snp a.txt n); rc=$?; echo "$o"; [[ $o == *"UNRESOLVED r1-A-1 n:1"* ]] || exit 9; exit $rc'
  gate_case '已消失後重建成第 1 輪審過的內容，不退回第 1 輪 → 4' 4 'UNREVIEWED n（與第 2 輪 A 組送審的內容不同）' "$acc"'echo v1 >n; snp a.txt n'
  gate_case '已消失後重建、完整送審新內容並認可 → 0' 0 'CRGATE=' "$acc"'echo v2 >n; o=$(cap 3 A -- a.txt n) || exit; [[ $o != *GONE* ]] || exit 9; rvw 3 A DONE "review=r1-A-1|accept|n" >/dev/null || exit 8; snp a.txt n'
  gate_case '已消失後重建、送審新內容但沒有再認可 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 n:1' "$acc"'echo v2 >n; cap 3 A -- a.txt n >/dev/null; rvw 3 A DONE >/dev/null || exit 8; o=$(snp a.txt n); rc=$?; echo "$o"; [[ $o == *UNREVIEWED* ]] && exit 9; exit $rc'
  gate_case '--self：只在已消失那次審完的檔重建後仍印 SELF-NEW' 0 'SELF-NEW n' 'P=basic; echo v1 >n; cap 1 A -- n >/dev/null; rm n; cap 2 A -- n >/dev/null; rvw 2 A DONE >/dev/null || exit 8; echo v2 >n; cap 3 A -- n >/dev/null; slf 3 A'
  gate_case '--self：已消失的路徑不印 SELF-NEW' 0 '主控自審 第 2 輪 A 組' 'P=basic; echo v1 >n; cap 1 A -- n >/dev/null; echo x>a.txt; cap 1 B -- a.txt >/dev/null; rvw 1 B DONE >/dev/null || exit 8; rm n; cap 2 A -- a.txt n >/dev/null; o=$(slf 2 A) || exit; echo "$o"; [[ $o != *SELF-NEW* ]]'
}

token_env() {
  # ⑥ snap 不改變真實 index 與工作樹
  d=$(new_repo) && [[ -n "$d" ]] || abort '⑥ 建 repo 失敗'
  (
    cd "${d:?}" || exit 1
    printf 'a2\n' >a.txt; printf 'b2\n' >b.txt; printf 'x\n' >new.txt; rm -f c.txt
    git add b.txt
    before=$(git diff --cached --name-only)
    before_ls=$(git ls-files -s)
    before_wt=$(git status --porcelain)
    "$CRGATE" snap --msg-file "$d.msg" -- a.txt b.txt new.txt c.txt >/dev/null || exit 2
    after=$(git diff --cached --name-only)
    after_ls=$(git ls-files -s)
    after_wt=$(git status --porcelain)
    [[ "$before" == "$after" && "$before_ls" == "$after_ls" && "$before_wt" == "$after_wt" ]]
  ) && ok '⑥ snap 不改變真實 index / 工作樹' || bad '⑥ snap 不改變真實 index / 工作樹'
  cleanup_repo "$d"

  # snap 輸出格式（tree 行）與 verify 錯 token
  d=$(new_repo) && [[ -n "$d" ]] || abort '格式案 建 repo 失敗'
  (
    cd "${d:?}" || exit 1
    out=$("$CRGATE" snap --msg-file "$d.msg" -- a.txt) || exit 2
    grep -Eq '^CRGATE=[0-9a-f]{16}$' <<<"$out" || exit 3
    grep -Eq '^tree=[0-9a-f]{40,64}$' <<<"$out" || exit 4
    tok=$(token_of <<<"$out")
    for t in "${tok:4}" "${tok:2:8}" "${tok:0:12}" "0$tok" "${tok}0" "*"; do "$CRGATE" verify "$t" --msg-file "$d.msg" >/dev/null; [[ $? == 1 ]] || exit 5; done # 截斷、多字或萬用字元的 token 不算
    out=$("$CRGATE" verify 0000000000000000 --msg-file "$d.msg"); rc=$?
    [[ $rc == 1 ]] && grep -q '^expected=0000000000000000 actual=[0-9a-f]\{16\}$' <<<"$out"
  ) && ok 'snap 輸出格式 / verify expected-actual 行' || bad 'snap 輸出格式 / verify expected-actual 行'
  cleanup_repo "$d"

  # ⑨ rc 2 情境
  d=$(new_repo) && [[ -n "$d" ]] || abort '⑨ 建 repo 失敗'
  nd=$(mktemp -d "${TMPDIR:?}/crgate-nogit.XXXXXX") && [[ -n "$nd" && -d "$nd" ]] || abort '⑨ mktemp 失敗'
  printf 'm\n' >"${nd:?}/msg"
  (cd "$d" && "$CRGATE" snap -- a.txt >/dev/null 2>&1); expect_rc '⑨ snap 缺 --msg-file → rc2' 2 $?
  (cd "$d" && "$CRGATE" verify abc >/dev/null 2>&1); expect_rc '⑨ verify 缺 --msg-file → rc2' 2 $?
  (cd "$d" && "$CRGATE" snap --msg-file "$d.nope" -- a.txt >/dev/null 2>&1); expect_rc '⑨ msg 檔不存在 → rc2' 2 $?
  (cd "$d" && "$CRGATE" snap --msg-file "$d.msg" >/dev/null 2>&1); expect_rc '⑨ snap 無檔案 → rc2' 2 $?
  (cd "$d" && "$CRGATE" snap --msg-file "$d.msg" -- >/dev/null 2>&1); expect_rc '⑨ snap -- 後無檔案 → rc2' 2 $?
  (cd "$d" && "$CRGATE" verify --msg-file "$d.msg" >/dev/null 2>&1); expect_rc '⑨ verify 無 token → rc2' 2 $?
  (cd "$nd" && GIT_CEILING_DIRECTORIES="$(dirname "$nd")" "$CRGATE" snap --msg-file "$nd/msg" -- x >/dev/null 2>&1); expect_rc '⑨ 非 git 目錄 snap → rc2' 2 $?
  (cd "$nd" && GIT_CEILING_DIRECTORIES="$(dirname "$nd")" "$CRGATE" verify abc --msg-file "$nd/msg" >/dev/null 2>&1); expect_rc '⑨ 非 git 目錄 verify → rc2' 2 $?
  (cd "$d" && "$CRGATE" bogus >/dev/null 2>&1); expect_rc '⑨ 未知子指令 → rc2' 2 $?
  (cd "$d" && "$CRGATE" verify a b --msg-file "$d.msg" >/dev/null 2>&1); expect_rc '⑨ verify 兩個 token → rc2' 2 $?
  (cd "$d" && "$CRGATE" >/dev/null 2>&1); expect_rc '⑨ 沒有子指令 → rc2' 2 $?
  (cd "$d" && "$CRGATE" snap --bogus --msg-file "$d.msg" -- a.txt >/dev/null 2>&1); expect_rc '⑨ 未知參數 → rc2' 2 $?
  (cd "$d" && "$CRGATE" --help >/dev/null 2>&1); expect_rc '-h/--help → rc0' 0 $?

  # ⑨a msg 檔不可讀：chmod 000；若以 root 執行仍讀得到，改用不存在路徑（仍屬環境錯誤，須 rc2）
  unr="${d:?}.unreadable"
  printf 'm\n' >"${unr:?}"; chmod 000 "${unr:?}"
  if [[ -r "$unr" ]]; then
    rm -f "${unr:?}"; unr="${d:?}.unreadable-missing"   # root：chmod 000 擋不住，改用不存在路徑
  fi
  (cd "$d" && "$CRGATE" snap --msg-file "$unr" -- a.txt >/dev/null 2>&1); expect_rc '⑨a snap msg 檔不可讀 → rc2' 2 $?
  (cd "$d" && "$CRGATE" verify abc --msg-file "$unr" >/dev/null 2>&1); expect_rc '⑨a verify msg 檔不可讀 → rc2' 2 $?
  rm -f "${unr:?}"

  # ⑨b snap 時 TMPDIR 指向不存在目錄 → mktemp 失敗 → rc2，且真實 index 不被改動
  printf 'a2\n' >"${d:?}/a.txt"
  cp "${d:?}/.git/index" "${d:?}.idx" || abort '⑨b 複製 index 失敗'
  (cd "$d" && TMPDIR="${d:?}.no-such-tmpdir" "$CRGATE" snap --msg-file "$d.msg" -- a.txt >/dev/null 2>&1); expect_rc '⑨b snap TMPDIR 不存在 → rc2' 2 $?
  cmp "${d:?}.idx" "${d:?}/.git/index" && [[ -z "$(git -C "$d" diff --cached --name-only)" ]] \
    && ok '⑨b mktemp 失敗後真實 index 未改動' || bad '⑨b mktemp 失敗後真實 index 未改動'
  rm -f "${d:?}.idx"

  # ⑨c verify 的 --msg-file 指向目錄 → rc2
  (cd "$d" && "$CRGATE" verify abc --msg-file "$d" >/dev/null 2>&1); expect_rc '⑨c verify msg 檔為目錄 → rc2' 2 $?

  # ⑨d index 不可讀：chmod 000 .git/index → snap rc2 且輸出含「index 失敗」（由 require_pathspecs 或 cp 擋下）
  # 註：root 下 chmod 000 擋不住 cp；index 換成目錄則 [[ -f ]] 為假、不會走到 cp，故 root 時跳過此案
  idxf="${d:?}/.git/index"
  chmod 000 "${idxf:?}"
  if [[ -r "$idxf" ]]; then
    chmod 644 "${idxf:?}"
    ok '⑨d cp index 失敗（root 下 chmod 無效，跳過）'
  else
    out9d=$(cd "$d" && "$CRGATE" snap --msg-file "$d.msg" -- a.txt 2>&1); rc9d=$?
    chmod 644 "${idxf:?}"
    [[ $rc9d -eq 2 ]] && ok '⑨d snap index 不可讀 → rc2' || bad '⑨d snap index 不可讀 → rc2' "rc=$rc9d"
    [[ "$out9d" == *'index 失敗'* ]] && ok '⑨d 輸出含 cp index 失敗' || bad '⑨d 輸出含 cp index 失敗' "$out9d"
  fi
  cleanup_repo "$d"
  rm -rf "${nd:?}"

  # 空 repo（NOHEAD）：snap + add → OK
  d=$(mktemp -d "${TMPDIR:?}/crgate test.XXXXXX") && [[ -n "$d" && -d "$d" ]] || abort 'NOHEAD mktemp 失敗'
  (
    cd "${d:?}" || exit 1
    git init -q .
    printf 'm\n' >"${d:?}.msg"; printf 'x\n' >x.txt
    tok=$("$CRGATE" snap --msg-file "$d.msg" -- x.txt | token_of) || exit 2
    git add x.txt
    "$CRGATE" verify "$tok" --msg-file "$d.msg" >/dev/null
  ) && ok '空 repo（NOHEAD）snap/verify → OK' || bad '空 repo（NOHEAD）snap/verify → OK'
  cleanup_repo "$d"

  # 每條訊息逐字比對：m <rc> <crgate: 之後的整份輸出> <指令…>；n = rc 1 的「不接受，未記錄」
  local msg='m() { local rc=$1 w=$2 o r; shift 2; o=$("$@" 2>&1 >/dev/null); r=$?; [ $r = $rc ] && [ "$o" = "crgate: $w" ] || { printf "%s\n期望 rc=%s crgate: %s\n得到 rc=%s %s\n" "$*" "$rc" "$w" "$r" "$o" | sed s/CRGATE=/X/; exit 9; }; }; n() { local w=$1; shift; m 1 "不接受，未記錄: $w" "$@"; }; '
  gate_case '訊息逐字：參數錯誤都指名給錯的值 → 2' 0 '' "$msg"'C=$CRGATE; last() { local o rc; o=$("$@" 2>&1); rc=$?; tail -n 1 <<<"$o" >&2; return $rc; }; echo x >a.txt; mkdir d; echo 1 >d/x; ok1 a.txt; for c in check capture reviewed add waive snap; do m 2 "$c 未知參數: x y" "$C" $c "x y"; done; m 2 "verify 未知參數: -a" "$C" verify -a; m 2 "verify 多餘參數: b" "$C" verify a b; m 2 "--msg-file 需要參數" "$C" verify --msg-file; m 2 "message 檔不存在: no" "$C" snap --msg-file no -- a.txt; m 2 "缺少 --msg-file" "$C" snap -- a.txt; m 2 "缺少 --msg-file" "$C" verify x; m 2 "message 檔不存在: no" "$C" verify x --msg-file no; GIT_DIR="$M.no" m 2 "不在 git repo 內" last "$C" verify x --msg-file "$M"; GIT_DIR="$M.no" m 2 "不在 git repo 內" last "$C" check; m 2 "RUN_ID 須為 14 位數字: 1" "$C" snap --run 1; m 2 "此 run 還沒有送審紀錄: 30000000000000" "$C" waive --run 30000000000000 --kind user --id m-1 --reason r
    s() { "$C" snap --run $R --unreviewed "$1" --msg-file "$M" -- a.txt d; }; m 2 "--unreviewed 格式須為 <路徑>=<理由>: q" s q; m 2 "--unreviewed 路徑無效: /etc/q" s /etc/q=r; m 2 "--unreviewed 路徑不在提交清單的變更內（不接受萬用字元）: *" s "*=r"; m 2 "--unreviewed 不得是目錄: d" s d=r; m 2 "--unreviewed 路徑不在提交清單的變更內（不接受萬用字元）: b.txt" "$C" snap --run $R --unreviewed b.txt=r --msg-file "$M" -- b.txt
    m 2 "--round 須為正整數: 0" cap 0 A -- a.txt; m 2 "--group 只收英數、底線、連字號: A.b" cap 2 A.b -- a.txt; P=x m 2 "--policy 須為 strict 或 basic: x" cap 2 A -- a.txt; P=basic m 2 "同一 run 的 policy 不得變更（原為 strict）" cap 2 A -- a.txt; m 2 "第 1 輪 A 組已送審過" cap 1 A -- b.txt; m 2 "--delta-from: 第 7 輪沒有 B 組的送審紀錄" cap 2 B --delta-from 7 -- a.txt; m 2 "--out 已存在，不覆寫: $M" cap 2 B --out "$M" -- a.txt; m 2 "同一輪已有另一組送審此路徑: a.txt" cap 1 B -- a.txt; m 2 "路徑在 HEAD 與待提交內容都不存在，沒有登記過問題，且同一 run 從未送審過: no" cap 2 B --staged -- no;
    m 2 "--level 須為 RED 或 IMPORTANT: x" mreg a.txt:1 --level x; m 2 "--origin 須為 new 或 existing: x" mreg a.txt:1 --origin x; m 2 "--criterion 須為 D1–D7 / secret / go / rule / -: x" mreg a.txt:1 --criterion x; m 2 "--src 須為 main 或 codex: x" mreg a.txt:1 --src x; m 2 "--at 格式須為 <檔:行>: a.txt" mreg a.txt; for x in :1 a.txt: a.txt:1x; do m 2 "--at 格式須為 <檔:行>: $x" mreg $x; done; m 2 "--at 路徑無效: /etc/q" mreg /etc/q:1; m 2 "--kind 須為 existing 或 user: x" wv x m-1 r; m 2 "報告檔不存在或不可讀: $M.no" sub 1 A "$M.no"'
  gate_case '訊息逐字：不接受的報告、登記、忽略都指名是哪一筆 → 1；成功時的輸出也逐字相同' 0 '' "$msg"'eq() { [ "$1" = "$2" ] || { printf "得到：\n%s\n期望：\n%s\n" "$1" "$2"; exit 8; }; }; echo x >a.txt; eq "$(cap 1 A -- a.txt)" "RUN=$R ROUND=1 GROUP=A DIFF=$(sha_file "$M.d1A")"; eq "$(mreg a.txt:1)" "FINDING m-1 RED new D1 a.txt:1"; mreg b.txt:3 --criterion D3 --origin existing >/dev/null
    n "問題位置無效（HEAD、index、工作樹與先前紀錄都沒有這個檔）: no:1" mreg no:1; n "沒有這個編號: m-9" wv user m-9 r; n "判準 D3 不可忽略: m-2" wv user m-2 r; n "--kind existing 只收標 existing 的問題: m-1" wv existing m-1 r; n "此 crcheck 區塊不可忽略: crcheck:secret" wv user crcheck:secret r; n "crcheck 的 FAIL 只收 --kind user" wv existing crcheck:syntax r; n "沒有第 7 輪 B 組的送審紀錄" sub 7 B "$M"; n "主控自審只限 policy basic" slf 1 A
    f="finding=1|RED|new|D1"; k="$M.k"; mk "$k" 1 A DONE "$f|a.txt:1" "review=m-1|accept|a.txt"; e() { sed "$2" "$k" >"${M:?}.e"; n "$1" sub 1 A "$M.e"; }; e "run / round / group / diff 與送審紀錄不符: run=x" "s/^run=.*/run=x/"; for x in =x =PARTIALx =DONEx =xDONE =xPARTIAL; do e "status 行不合格式: status$x" "s/^status=.*/status$x/"; done; for x in DONE PARTIAL; do e "status 行不合格式: xstatus=$x" "s/^status=.*/xstatus=$x/"; done; e "檔案路徑須相對 repo 根目錄: $f|./a:1" "s/|a.txt:1/|.\/a:1/"; e "問題位置無效（HEAD、index、工作樹與先前紀錄都沒有這個檔）: $f|no:1" "s/|a.txt:1/|no:1/"; e "不認得的行: x" "s/^review=.*/x/"; e "不認得的行: $f|a.txt:" "s/|a.txt:1\$/|a.txt:/"; for x in 01 1000000000; do e "不認得的行: finding=$x|RED|new|D1|a.txt:1" "s/^finding=1/finding=$x/"; done; e "total 與實際筆數不符: total=x" "s/^total=.*/total=x/"; e "total 之後須為 CRGATE-END: x" "s/^CRGATE-END/x/"
    e "review 指到不存在的編號: m-9" "s/=m-1/=m-9/"; e "m-1 依據的檔不在本組送審路徑內: b.txt" "s/accept|a.txt/accept|b.txt/"; e "m-2 依據的檔沒有包含問題所在的檔: b.txt" "s/=m-1/=m-2/"; mk "$M.e" 1 A DONE "$f|a.txt:1" "$f|a.txt:2"; n "流水號重複: $f|a.txt:2" sub 1 A "$M.e"; mk "$M.e" 1 A DONE "review=m-1|accept|a.txt" "review=m-1|reject|a.txt"; n "m-1 又 accept 又 reject" sub 1 A "$M.e"
    eq "$(sub 1 A "$k")" "$(printf "%s\n" "REVIEWED RUN=$R ROUND=1 GROUP=A STATUS=DONE" "FINDING r1-A-1 RED new D1 a.txt:1")"; n "同一份報告已用過" sub 1 A "$k"; mk "$M.e" 1 A DONE "$f|a.txt:5"; n "流水號與本輪本組先前的報告重複，請接續編號: $f|a.txt:5" sub 1 A "$M.e"; eq "$(wv user r1-A-1 "r s")" "WAIVED r1-A-1（user：r s）"; echo >>"${M:?}.d1A"; n "送審的 diff 檔已變動或讀不到: $M.d1A" sub 1 A "$M"
    P=basic R=20260101000009; cap 1 B -- a.txt >/dev/null; n "同一 run 先前沒有 reviewer 審完過，不得主控自審" slf 1 B; rvw 1 B DONE >/dev/null; cap 2 B -- a.txt >/dev/null; m 2 "--accept 格式須為 <完整編號>=<檔>: x" slf 2 B --accept x; m 2 "--accept 路徑無效: /etc/q=z" slf 2 B --accept m-1=/etc/q=z'

  # 呼叫端環境的同名變數：把 crgate 內每個被指定過的變數名都設成 v 再執行，結果要和沒設時一樣
  local envw='wrap() { { echo "#!/usr/bin/env bash"; grep -oE "(^|[^A-Za-z0-9_\$-])[A-Za-z_][A-Za-z0-9_]*[+]?=" "$CRGATE" | grep -oE "[A-Za-z_][A-Za-z0-9_]*" | sort -u | grep -vxE "IFS|PATH|HOME|CDPATH|LC_ALL|GIT_INDEX_FILE|TMPDIR|CC_LOG_DIR|CRGATE_CRCHECK" | while read -r v; do printf "export %s=%q\n" "$v" "$1"; done; printf "%s\nexec %q \"\$@\"\n" "${2:-}" "$CRGATE"; } >"${M:?}.cp/w"; chmod +x "$M.cp/w"; }; '
  gate_case '呼叫端環境有同名變數：整個流程的輸出與紀錄都和沒設時相同，也不刪環境變數指到的檔 → 0' 0 '' "$DIM$envw"'mkdir "$M.cp"; for t in INDEX RAW DIFF REC; do echo 1 >"${M:?}.cp/${t:?}"; done; wrap b.txt "export TMP_INDEX=\"$M.cp/INDEX\" TMP_RAW=\"$M.cp/RAW\" TMP_DIFF=\"$M.cp/DIFF\" TMP_REC=\"$M.cp/REC\" KNOWN=typo VERDICTS=\"m-2 99 0 DONE accept	a.txt\""; mkdir d; echo 1 >d/x; sm sub; echo q >q.md; git add . 2>/dev/null; gc -m z; cp -Rp . "${M:?}.cp/base"
    flow() { P=basic; export CC_LOG_DIR="$M.cp/log$1"; G="$CC_LOG_DIR/code-review/gate/$R"; cp -Rp "$M.cp/base" "${M:?}.cp/r${1:?}"; cd "$M.cp/r$1" || exit 6; cap() { local r=$1 g=$2; shift 2; "$CRGATE" capture --run "$R" --round "$r" --group "$g" --policy basic --out "$CC_LOG_DIR/d$r$g" "$@"; }; rvw() { cp "$CC_LOG_DIR/d$1$2" "${M:?}.d${1:?}${2:?}"; mk "$CC_LOG_DIR/r$1$2" "$@"; sub "$1" "$2" "$CC_LOG_DIR/r$1$2"; }; mkdir "$CC_LOG_DIR"
      "$CRGATE" check; "$CRGATE" check --staged -- a.txt; echo w >b.txt; echo x >a.txt; echo v >n; printf "x\\0y" >bin; echo r >q.md; cap 1 A -- a.txt n bin; cap 1 B -- b.txt; git add b.txt; echo ww >b.txt; "$CRGATE" check --staged -- c.txt; cap 1 C --staged -- c.txt; git reset -q b.txt; cap 1 C -- c.txt; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" "finding=2|RED|new|D1|n:1" "finding=3|RED|existing|D1|d/x:1"; mreg q.md:2; mreg b.txt:5; snp a.txt b.txt; wv user m-2 r; mreg sub/k:1; mreg no:1; wv existing r1-A-3 r; wv user m-1 r; rm n; echo y >a.txt; cap 2 A --delta-from 1 -- a.txt n; cap 3 A -- a.txt bin n; cap 3 B -- typo; slf 3 A --accept r1-A-1=a.txt --accept r1-A-2=n
      snp a.txt bin q.md; "$CRGATE" snap --run $R --unreviewed q.md=r --msg-file "$M" -- a.txt bin q.md; mv d "${M:?}.cp/d${1:?}"; echo 1 >d; o=$("$CRGATE" snap --msg-file "$M" -- d d/x); echo "$o"; git add d; "$CRGATE" verify "$(sed -n s/^CRGATE=//p <<<"$o")" --msg-file "$M"; "$CRGATE" verify x --msg-file "$M"; recs; cat "$CC_LOG_DIR"/d*; ls -a "$G"; }
    a=$(flow 1 2>&1); b=$(CRGATE="$M.cp/w"; flow 2 2>&1); same "$(sed "s#/r2\$#/r1#; s#/log2/#/log1/#" <<<"$b" | grep -v "^report ")" "$(grep -v "^report " <<<"$a")"; [ "$(grep -c "^CRGATE=" <<<"$a")" = 2 ] && [ "$(grep -c "^CRGATE OK" <<<"$a")" = 1 ] && [[ $a != *tmp.* ]] || { echo "$a" | sed s/CRGATE=/X/; exit 8; }; for t in INDEX RAW DIFF REC; do [ -e "$M.cp/$t" ] || { echo "$t 被刪"; exit 7; }; done'
  gate_case '呼叫端環境有同名而且合格的變數：少給必填參數仍是 2，不拿環境的值來補 → 0' 0 '' "$envw"'mkdir "$M.cp"; cap 1 A -- a.txt >/dev/null; mreg a.txt:1 >/dev/null; mk "$M.rep" 1 A DONE; b=$(recs); wrap 1 "export run=$R group=A policy=strict out=\"$M.o\" files=a.txt report=\"$M.rep\" level=RED origin=new criterion=D1 at=a.txt:1 src=main kind=user id=m-1 reason=r MSG_FILE=\"$M\" gate_fp=x"; CRGATE="$M.cp/w"
    t() { local c=$1 k w=$2 x a skip; shift 2; for k in $w; do a=(); skip=0; for x; do if [ $skip = 1 ]; then skip=0; elif [ "$x" = "$k" ]; then [ "$k" = -- ] && break; skip=1; else a+=("$x"); fi; done; o=$("$CRGATE" $c "${a[@]}" 2>&1); [ $? = 2 ] || { echo "$c 少 $k: $o"; exit 9; }; done; }
    t capture "--run --round --group --policy --out --" --run $R --round 2 --group A --policy strict --out "$M.o" -- a.txt; t reviewed "--run --round --group --findings" --run $R --round 1 --group A --findings "$M.rep"; t add "--run --level --origin --criterion --at --src" --run $R --level RED --origin new --criterion D1 --at a.txt:1 --src main; t waive "--run --kind --id --reason" --run $R --kind user --id m-1 --reason r; t snap "--msg-file --" --msg-file "$M" -- a.txt; "$CRGATE" verify --msg-file "$M" 2>/dev/null; [ $? = 2 ] || exit 8; "$CRGATE" verify x 2>/dev/null; [ $? = 2 ] && [ "$b" = "$(recs)" ]'
}

index_a() {
  idx_case 'check 乾淨 → 0' 0 'CRGATE CHECK OK' 'echo x>a.txt; "$CRGATE" check -- a.txt'
  idx_case 'check 範圍外已 stage → 3' 3 '範圍外已 stage: b.txt' 'echo x>b.txt; git add b.txt; echo x>a.txt; "$CRGATE" check -- a.txt'
  idx_case 'check 未給範圍時不查範圍外 → 0' 0 '' 'echo x>b.txt; git add b.txt; "$CRGATE" check'
  idx_case 'check --staged 部分 stage → 3' 3 '只 stage 一部分: a.txt' 'echo x>a.txt; git add a.txt; echo y>a.txt; "$CRGATE" check --staged'
  idx_case 'check 無 --staged 時部分 stage 不擋 → 0' 0 '' 'echo x>a.txt; git add a.txt; echo y>a.txt; "$CRGATE" check'
  idx_case 'check rm --cached 仍在磁碟（中文檔名）→ 3' 3 '刪除但仍在磁碟: 中文.txt' 'echo 1>中文.txt; git add .; git commit -qm z; git rm -q --cached 中文.txt; "$CRGATE" check'
  idx_case 'check rm --cached 且已 ignore（取消追蹤）→ 0' 0 '' 'echo b.txt>.gitignore; git rm -q --cached b.txt; "$CRGATE" check'
  idx_case 'check 子目錄 cwd 相對路徑 → 3 只列範圍外' 3 '範圍外已 stage: a.txt' 'mkdir s; echo 1>s/x; echo 2>a.txt; git add .; cd s; "$CRGATE" check -- x'
  idx_case 'check 未知參數 → 2' 2 '' '"$CRGATE" check --bogus'
  idx_case 'snap 清單外已 stage → 3 且無 token' 3 '範圍外已 stage: b.txt' 'echo x>b.txt; git add b.txt; echo x>a.txt; o=$("$CRGATE" snap --msg-file "$M" -- a.txt); rc=$?; echo "$o"; [[ $o == *CRGATE=* ]] && exit 9; exit $rc'
  idx_case 'snap 清單內刪除但仍在磁碟 → 3' 3 '刪除但仍在磁碟: b.txt' 'git rm -q --cached b.txt; "$CRGATE" snap --msg-file "$M" -- b.txt'
  idx_case 'git mv 全流程可 commit' 0 'D a.txt;A n.txt;' "git mv a.txt n.txt; L='a.txt n.txt'; $FLOW"
  idx_case 'git mv 漏列舊路徑 → 3' 3 '範圍外已 stage: a.txt' 'git mv a.txt n.txt; "$CRGATE" snap --msg-file "$M" -- n.txt'
  idx_case 'git rm 全流程可 commit' 0 'D a.txt;' "git rm -q a.txt; echo dirty>b.txt; echo 1>n; L='a.txt'; $FLOW"
  idx_case '未 stage 的 rm 與修改全流程可 commit' 0 'D a.txt;M b.txt;' "rm a.txt; echo x>b.txt; L='a.txt b.txt'; $FLOW"
  idx_case '取消追蹤（ignore）全流程可 commit 為刪除' 0 'D b.txt;' "echo b.txt>.gitignore; git rm -q --cached b.txt; L='.gitignore b.txt'; $FLOW"
  idx_case '子目錄全流程可 commit' 0 'A s/x;' "mkdir s; echo 1>s/x; cd s; L='x'; $FLOW"
  idx_case '方括號檔名全流程可 commit' 0 'A [id].ts;' "echo 1>'[id].ts'; L='[id].ts'; set -f; $FLOW"
  idx_case '目錄當清單全流程可 commit' 0 'A s/x;A s/y;' "mkdir s; echo 1>s/x; echo 1>s/y; L='s'; $FLOW"
  idx_case '含空白的檔 rm --cached 仍在磁碟 → 3' 3 '刪除但仍在磁碟: 空 白' 'echo 1 >"空 白"; git add .; git commit -qm z; git rm -q --cached "空 白"; "$CRGATE" snap --msg-file "$M" -- "空 白"'
  idx_case '含空白的檔改成目錄、其下有未列入的檔 → 3' 3 '其下有未列入的檔: 空 白/x y' 'echo 1 >"空 白"; git add .; git commit -qm z; rm "空 白"; mkdir "空 白"; echo 1 >"空 白/x y"; "$CRGATE" snap --msg-file "$M" -- "空 白"'
  idx_case '含空白的檔部分 stage → 3' 3 '只 stage 一部分: 空 白' 'echo 1 >"空 白"; git add .; echo 2 >"空 白"; "$CRGATE" check --staged -- "空 白"'
  idx_case '已追蹤、位於被 ignore 目錄的檔（修改、刪除、巢狀、名稱含萬用字元與冒號、submodule）：印 add-u，照提示可 commit' 0 'M :i/x;M a.txt;M d/*;M d/:c;M d/s/m;D d/s/n;M d/sub;M p.log;' "mkdir -p d/s :i; git init -q d/sub; git -C d/sub -c user.name=t -c user.email=t@t commit -q --allow-empty -m i; for f in ./:i/x d/s/m d/s/n 'd/*' d/:c p.log; do echo 1 >\"\${f:?}\"; done; git --literal-pathspecs add . 2>/dev/null; git commit -qm z; printf 'd/\n:i/\n*.log\n' >.git/info/exclude; for f in ./:i/x d/s/m 'd/*' d/:c p.log a.txt; do echo 2 >\"\${f:?}\"; done; rm d/s/n; git -C d/sub -c user.name=t -c user.email=t@t commit -q --allow-empty -m j; L=':i/x d/s/m a.txt d/s/n p.log d/* d/:c d/sub'; set -f; [ \"\$(\"\$CRGATE\" snap --msg-file \"\$M\" -- \$L | grep add-u | tr '\n' ' ')\" = 'add-u=:i/x add-u=d/s/m add-u=d/s/n add-u=d/* add-u=d/:c add-u=d/sub ' ] || exit 9; $FLOW"
  idx_case '被 ignore 目錄下未追蹤的檔、目錄本身仍 → 2，不改用 add-u' 2 'git add（暫存 index）失敗' 'mkdir d; echo 1 >d/x; git add .; git commit -qm z; echo d/ >.git/info/exclude; echo 2 >d/x; echo 1 >d/n; for f in d d/n; do o=$("$CRGATE" snap --msg-file "$M" -- d/x $f 2>&1); [ $? = 2 ] && [[ $o != *CRGATE=* ]] || { echo "$f: $o"; exit 9; }; done; "$CRGATE" snap --msg-file "$M" -- d/n'
  idx_case '維度：11 種 stage 狀態逐一列出（三層子目錄執行、範圍以 ../ 與別名的絕對路徑給）→ 3' 3 '範圍外已 stage: 中 文' 'mkdir -p s/t/u d l; ln -s a.txt k; for f in "*" "[x]" "p:q=r|s" -m d/x l/x s/t/u/in s/t/abs; do echo 1 >"${f:?}"; done; git add .; git commit -qm z; T=$M.ln; ln -s "$(pwd -P)" "${T:?}"
    chmod +x ./-m; rm -r k l; echo 1 >k; ln -s a.txt l; rm "[x]"; echo 2 >"*"; echo 2 >"p:q=r|s"; echo 1 >"中 文"; echo 1 >a; echo 2 >a.txt; echo 2 >s/t/u/in; echo 2 >s/t/abs; git init -q sub; git -C sub -c user.name=t -c user.email=t@t commit -q --allow-empty -m i; git add -A 2>/dev/null
    cd s/t/u; o=$("$CRGATE" check -- in "$T/s/t/abs" ../../../a.txt); rc=$?; echo "$o"; [ "$(sed "s/^INDEX 範圍外已 stage: //" <<<"$o" | LC_ALL=C sort)" = "$(printf "%s\n" "*" -m "[x]" a k l l/x "p:q=r|s" sub "中 文" | LC_ALL=C sort)" ] || exit 9; exit $rc'
  gate_case '清單有多個檔、第一個刪除但仍在磁碟 → 3' 3 '刪除但仍在磁碟: b.txt' 'git rm -q --cached b.txt; echo x >a.txt; "$CRGATE" snap --msg-file "$M" -- b.txt a.txt'
  gate_case 'check --staged：範圍有多個檔、第一個部分 stage → 3' 3 '只 stage 一部分: a.txt' 'echo x >a.txt; echo x >b.txt; git add .; echo y >a.txt; "$CRGATE" check --staged -- a.txt b.txt'
  idx_case 'check --staged：第一個檔完整 stage、第二個只 stage 一部分 → 3' 3 '只 stage 一部分: b.txt' 'echo x >a.txt; echo x >b.txt; git add .; echo y >b.txt; "$CRGATE" check --staged'
  idx_case '第一個檔真的刪除、第二個刪除但仍在磁碟 → 3' 3 '刪除但仍在磁碟: b.txt' 'git rm -q a.txt; git rm -q --cached b.txt; "$CRGATE" snap --msg-file "$M" -- a.txt b.txt'
  gate_case 'check -- 後面沒有路徑：等同未給範圍，不查範圍外 → 0' 0 'CRGATE CHECK OK' 'echo x >b.txt; git add b.txt; "$CRGATE" check --'
  idx_case 'check --staged：範圍外的檔只報範圍外，不報只 stage 一部分 → 3' 3 '範圍外已 stage: b.txt' 'echo 1 >b.txt; git add b.txt; echo 2 >b.txt; o=$("$CRGATE" check --staged -- a.txt); rc=$?; echo "$o"; [ "$o" = "INDEX 範圍外已 stage: b.txt" ] || exit 9; exit $rc'
  gate_case 'check --staged：三個檔都完整 stage → 0' 0 'CRGATE CHECK OK' 'for f in a b c; do echo x >${f:?}.txt; done; git add .; "$CRGATE" check --staged'
}

index_b() {
  # ⑬ 同一秒內改成同大小的新內容，snap 必須看得到（sleep 跨過整秒，讓沒帶 -p 的暫存 index 必定漏看）
  idx_case '同秒同大小改動不漏看' 0 '' 'echo xx>a.txt; git add a.txt; echo yy>a.txt; sleep 1.1; t=$("$CRGATE" snap --msg-file "$M" -- a.txt | sed -n s/^tree=//p); [ "$(git cat-file -p "$t:a.txt")" = yy ]'
  idx_case 'check --staged 子目錄部分 stage → 3' 3 '只 stage 一部分: s/x' 'mkdir s; echo x>s/x; git add .; echo yy>s/x; cd s; "$CRGATE" check --staged'
  idx_case 'check 子目錄 rm --cached 仍在磁碟 → 3' 3 '刪除但仍在磁碟: s/x' 'mkdir s; echo x>s/x; git add .; git commit -qm z; git rm -q --cached s/x; cd s; "$CRGATE" check'
  idx_case 'check 範圍含 repo 外路徑 → 2' 2 '' 'echo x>b.txt; git add b.txt; "$CRGATE" check -- a.txt /etc/hosts'
  idx_case 'check 空字串範圍 → 2' 2 '' '"$CRGATE" check -- ""'
  idx_case 'check diff.relative 不影響 → 3' 3 '範圍外已 stage: b.txt' 'git config diff.relative true; mkdir s; echo x>b.txt; git add b.txt; cd s; "$CRGATE" check -- x'
  idx_case 'check submodule ignore=all 不影響 → 3' 3 '範圍外已 stage: sub' 'git init -q sub; git -C sub -c user.name=t -c user.email=t@t commit -q --allow-empty -m i; git add sub 2>/dev/null; git config -f .gitmodules submodule.sub.path sub; git config -f .gitmodules submodule.sub.url x; git config -f .gitmodules submodule.sub.ignore all; "$CRGATE" check -- a.txt'
  idx_case '檔改成目錄可 commit' 0 'D a.txt;A a.txt/x;' "git rm -q a.txt; mkdir a.txt; echo x>a.txt/x; git add .; L='a.txt a.txt/x'; $FLOW"
  idx_case '只改大小寫的 git mv 可 commit' 0 'D a.txt;' "git mv a.txt A.txt; L='a.txt A.txt'; $FLOW"
  idx_case '方括號範圍不涵蓋 a.txt → 3' 3 '範圍外已 stage: a.txt' 'echo x>a.txt; git add a.txt; "$CRGATE" check -- "[ab].txt"'
  idx_case '方括號清單只提交該檔' 0 'A [ab].txt;' "echo x>'[ab].txt'; echo evil>a.txt; L='[ab].txt'; set -f; $FLOW"
  idx_case '檔改成目錄、其下有未列入的未追蹤檔 → 3' 3 '其下有未列入的檔: a.txt/x' 'rm a.txt; mkdir a.txt; echo 1>a.txt/x; "$CRGATE" snap --msg-file "$M" -- a.txt'
  idx_case '檔改成目錄、其下未追蹤檔全列入可 commit' 0 'D a.txt;A a.txt/x;' "rm a.txt; mkdir a.txt; echo 1>a.txt/x; L='a.txt a.txt/x'; $FLOW"
  idx_case '同上，兩個子檔都列入、repo 內另有無關的未追蹤檔可 commit' 0 'D a.txt;A a.txt/x;A a.txt/y;' "rm a.txt; mkdir a.txt; echo 1>a.txt/x; echo 1>a.txt/y; echo 1>z; L='a.txt a.txt/x a.txt/y'; $FLOW"
  idx_case '目錄與其下的檔同時列入：不印 skip-add' 0 'tree=' 'mkdir s; echo 1>s/x; git add .; git commit -qm z; echo 2>s/x; o=$("$CRGATE" snap --msg-file "$M" -- s s/x) || exit; echo "$o"; [[ $o != *skip-add* ]]'
  idx_case 'snap 三種不一致同時存在：全部列出並說明不產生 token → 3' 3 'index 有清單外或矛盾的內容，不產生 token' 'echo 1>k; git add k; git commit -qm k; echo x>c.txt; git add c.txt; git rm -q --cached b.txt; rm a.txt; mkdir a.txt; echo 1>a.txt/x; o=$("$CRGATE" snap --msg-file "$M" -- a.txt b.txt k 2>&1); rc=$?; echo "$o"; for w in "範圍外已 stage: c.txt" "刪除但仍在磁碟: b.txt" "其下有未列入的檔: a.txt/x"; do [[ $o == *"$w"* ]] || exit 9; done; exit $rc'
  idx_case '檔名以 :(top) 開頭時只當檔名 → 不查 b.txt 的刪除' 3 '範圍外已 stage: b.txt' 'git rm -q --cached b.txt; o=$("$CRGATE" check -- ":(top)b.txt"); rc=$?; echo "$o"; [[ $o != *刪除但仍在磁碟* ]] || exit 9; exit $rc'
  idx_case 'git diff 失敗時 check → 2' 2 '' 'echo x>b.txt; git add b.txt; git config diff.orderFile nope; "$CRGATE" check -- a.txt'
  idx_case 'git diff 失敗時 snap → 2' 2 '' 'echo x>b.txt; git add b.txt; git config diff.orderFile nope; "$CRGATE" snap --msg-file "$M" -- a.txt'
  idx_case '刪除方括號與冒號開頭的檔名可 commit' 0 'D :c;D [ab].txt;' "echo 1>'[ab].txt'; echo 1>./:c; git add .; git commit -qm z; git --literal-pathspecs rm -q '[ab].txt' :c; L='[ab].txt :c'; set -f; $FLOW"
  idx_case 'check --staged 方括號檔不受 a.txt 影響 → 0' 0 'CRGATE CHECK OK' 'echo 1>"[ab].txt"; git --literal-pathspecs add "[ab].txt"; echo y>a.txt; "$CRGATE" check --staged'
  idx_case '刪除檔名含換行 → 2' 2 '檔名含換行' 'f=$(printf "n\nl.txt"); echo 1>"${f:?}"; git add .; git commit -qm z; git rm -q "${f:?}"; o=$("$CRGATE" snap --msg-file "$M" -- "$f" 2>&1); rc=$?; echo "$o"; [[ $o != *skip-add* ]] || exit 9; exit $rc'
  idx_case 'git mv 後舊路徑又有同名檔 → 3' 3 '刪除但仍在磁碟: a.txt' 'git mv a.txt n.txt; echo z>a.txt; "$CRGATE" check'
  idx_case '檔改成目錄、其下有未列入的已 stage 檔 → 3' 3 '其下有未列入的檔: a.txt/x' 'rm a.txt; mkdir a.txt; echo 1>a.txt/x; git add -A; "$CRGATE" snap --msg-file "$M" -- a.txt'
  idx_case '多個檔同時不一致：每一類都逐一列出 → 3' 3 '只 stage 一部分: p2' 'for f in p1 p2 p3 o1 o2 o3; do echo 1 >"${f:?}"; done; git add .; for f in p1 p2 p3; do echo 2 >"${f:?}"; done; git rm -q --cached a.txt b.txt c.txt; o=$("$CRGATE" check --staged -- a.txt b.txt c.txt p1 p2 p3); rc=$?; echo "$o"; [ "$o" = "$(printf "INDEX %s\n" "範圍外已 stage: "o1 "範圍外已 stage: "o2 "範圍外已 stage: "o3 "只 stage 一部分: "p1 "只 stage 一部分: "p2 "只 stage 一部分: "p3 "刪除但仍在磁碟: "a.txt "刪除但仍在磁碟: "b.txt "刪除但仍在磁碟: "c.txt)" ] || exit 9; exit $rc'
  idx_case '檔改成目錄、其下有同名的檔，全列入可 commit' 0 'D a.txt;A a.txt/a.txt;' "git rm -q a.txt; mkdir a.txt; echo 1>a.txt/a.txt; L='a.txt/a.txt a.txt'; $FLOW"
  idx_case '檔名是 * 的檔改成目錄：其下的檔不算同名檔還在，全列入可 commit' 0 'D *;A */x;' 'echo 1 >"*"; git add .; git commit -qm z; git --literal-pathspecs rm -q "*"; mkdir "*"; echo 1 >"*/x"; git init -q "*/r"; git -C "*/r" -c user.name=t -c user.email=t@t commit -q --allow-empty -m i; o=$("$CRGATE" check) || { echo "$o"; exit 9; }; rm -rf "./*/r"; o=$("$CRGATE" snap --msg-file "$M" -- "*" "*/x") || { echo "$o"; exit 8; }; git --literal-pathspecs add -- "*/x"; "$CRGATE" verify "$(sed -n s/^CRGATE=//p <<<"$o")" --msg-file "$M" && git commit -qF "$M" && git show --name-status --no-renames --format= HEAD | tr "\t\n" " ;"'
  idx_case '目錄 [ab] 改成 symlink、清單只有同樣式的 a 而漏列它 → 2' 2 'git add（暫存 index）失敗' 'mkdir "[ab]"; echo 1 >"[ab]/x"; git add .; git commit -qm z; rm -r "./[ab]"; ln -s a.txt "[ab]"; echo 1 >a; "$CRGATE" snap --msg-file "$M" -- a "[ab]/x"'
  idx_case '清單第二、第三個檔改成目錄，其下未列入的檔都列出（子目錄執行也印相對 repo 根的路徑）→ 3' 3 '其下有未列入的檔: b.txt/x' 'echo x>a.txt; rm b.txt c.txt; mkdir b.txt c.txt e; echo 1>b.txt/w; echo 1>b.txt/x; echo 1>c.txt/y; o=$("$CRGATE" snap --msg-file "$M" -- a.txt b.txt c.txt 2>&1); rc=$?; echo "$o"; [[ $o == *"檔: b.txt/w"* && $o == *"檔: c.txt/y"* ]] || exit 9; p=$(cd e; "$CRGATE" snap --msg-file "$M" -- ../a.txt ../b.txt ../c.txt 2>&1); [ "$o" = "$p" ] || { echo "$p"; exit 8; }; exit $rc'
  gate_case '檔案改成目錄、其下的檔只用 git add -N 登記 → 3' 3 '其下有未列入的檔: a.txt/new' 'rm a.txt; mkdir a.txt; echo ok >a.txt/k; echo x >a.txt/new; git add -N a.txt/new; "$CRGATE" snap --msg-file "$M" -- a.txt a.txt/k'
}

index_c() {
  idx_case '新檔 stage 後改成目錄、其下有未列入的檔 → 3' 3 '其下有未列入的檔: n/x' 'echo 1>n; git add n; rm n; mkdir n; echo 1>n/x; "$CRGATE" snap --msg-file "$M" -- n'
  idx_case '新檔 stage 後改成目錄、全列入可 commit' 0 'A n/x;' "echo 1>n; git add n; rm n; mkdir n; echo 1>n/x; L='n n/x'; $FLOW"
  idx_case '檔改成目錄、方括號檔不涵蓋未列入的 a → 3' 3 '其下有未列入的檔: a.txt/a' 'rm a.txt; mkdir a.txt; echo 1>"a.txt/[ab]"; echo 1>a.txt/a; "$CRGATE" snap --msg-file "$M" -- a.txt "a.txt/[ab]"'
  idx_case '檔改成目錄、其下只有 ignore 檔可 commit' 0 'D b.txt;' "echo 'b.txt/*'>.git/info/exclude; rm b.txt; mkdir b.txt; echo 1>b.txt/x; L='b.txt'; $FLOW"
  idx_case '刪除後同名路徑變成巢狀 repo → 3' 3 '刪除但仍在磁碟: a.txt' 'git rm -q a.txt; git init -q a.txt; git -C a.txt -c user.name=t -c user.email=t@t commit -q --allow-empty -m i; "$CRGATE" check'
  idx_case '新增 submodule 已 stage 可 commit' 0 'A sub;' "git init -q sub; git -C sub -c user.name=t -c user.email=t@t commit -q --allow-empty -m i; git add sub 2>/dev/null; L='sub'; $FLOW"
  idx_case '檔改成 submodule 已 stage 可 commit' 0 'a.txt;' "rm a.txt; git init -q a.txt; git -C a.txt -c user.name=t -c user.email=t@t commit -q --allow-empty -m i; git add a.txt 2>/dev/null; L='a.txt'; $FLOW"
  idx_case 'GIT_LITERAL_PATHSPECS=1 不影響範圍檢查 → 3' 3 '範圍外已 stage: b.txt' 'echo x>b.txt; git add b.txt; GIT_LITERAL_PATHSPECS=1 "$CRGATE" check -- a.txt'
  idx_case 'submodule 改成一般目錄、其下有未列入的未追蹤檔 → 3' 3 '其下有未列入的檔: sub/n' 'git init -q sub; git -C sub -c user.name=t -c user.email=t@t commit -q --allow-empty -m i; git add sub 2>/dev/null; git commit -qm s; mv sub/.git "${M:?}.git"; git rm -q --cached sub; echo 1>sub/n; "$CRGATE" snap --msg-file "$M" -- sub'
  idx_case 'submodule 改成一般目錄、全列入可 commit' 0 'D sub;A sub/n;' "git init -q sub; git -C sub -c user.name=t -c user.email=t@t commit -q --allow-empty -m i; git add sub 2>/dev/null; git commit -qm s; mv sub/.git \"\${M:?}.git\"; git rm -q --cached sub; echo 1>sub/n; L='sub sub/n'; $FLOW"
  idx_case 'GIT_ICASE_PATHSPECS=1 不影響範圍檢查 → 3' 3 '範圍外已 stage: A.TXT' 'git -c core.ignorecase=false update-index --add --cacheinfo "100644,$(git rev-parse HEAD:a.txt),A.TXT"; GIT_ICASE_PATHSPECS=1 "$CRGATE" check -- a.txt'
  idx_case '列出 HEAD 已有的目錄、其下有新檔 → 視為刻意納入整個目錄' 0 'A s/new;M s/y;' "mkdir s; echo 1>s/y; git add .; git commit -qm z; echo 2>s/y; echo 1>s/new; L='s'; $FLOW"
  idx_case '冒號開頭的檔改成目錄、其下有未列入的已 stage 檔 → 3' 3 '其下有未列入的檔: :x/n' 'echo 1>./:x; git --literal-pathspecs add :x; git commit -qm z; rm ./:x; mkdir ./:x; echo 1>./:x/n; git add -A; "$CRGATE" snap --msg-file "$M" -- :x'
  idx_case '目錄改成 symlink、全列入可 commit' 0 'A d;D d/x;D d/y;' "mkdir d; echo 1>d/x; echo 1>d/y; git add .; git commit -qm z; rm -r d; ln -s a.txt d; L='d/x d d/y'; $FLOW"
  idx_case '檔改成目錄、只列子檔漏列原檔 → 3' 3 '範圍外已 stage: a.txt' 'rm a.txt; mkdir a.txt; echo 1>a.txt/n; "$CRGATE" snap --msg-file "$M" -- a.txt/n'
  idx_case '冒號開頭的檔 rm --cached 仍在磁碟 → 3' 3 '刪除但仍在磁碟: :x' 'echo 1>./:x; git --literal-pathspecs add :x; git commit -qm z; git --literal-pathspecs rm -q --cached :x; "$CRGATE" snap --msg-file "$M" -- :x'
  idx_case '冒號開頭的檔部分 stage → 3' 3 '只 stage 一部分: :x' 'echo 1>./:x; git --literal-pathspecs add :x; echo 2>./:x; "$CRGATE" check --staged -- :x'
  idx_case '目錄改成 symlink、巢狀子檔全列入可 commit' 0 'A d;D d/s/y;' "mkdir -p d/s; echo 1>d/s/y; git add .; git commit -qm z; rm -r d; ln -s a.txt d; L='d d/s/y'; $FLOW"
  idx_case '目錄改成 symlink、漏列 symlink 本身 → 2' 2 'git add（暫存 index）失敗' 'mkdir d; echo 1>d/x; git add .; git commit -qm z; rm -r d; ln -s a.txt d; echo 2>b.txt; "$CRGATE" snap --msg-file "$M" -- b.txt d/x'
  idx_case '目錄改成 symlink、清單含不存在的路徑 → 2' 2 'git add（暫存 index）失敗' 'mkdir d; echo 1>d/x; git add .; git commit -qm z; rm -r d; ln -s a.txt d; "$CRGATE" snap --msg-file "$M" -- d d/x d/typo'
  idx_case '第二層目錄改成 symlink、全列入可 commit' 0 'D d/s/y;' "mkdir -p d/s; echo 1>d/s/y; git add .; git commit -qm z; rm -r d/s; ln -s ../a.txt d/s; L='d/s d/s/y'; $FLOW"
  idx_case '子目錄執行：新檔 stage 後改成目錄、其下有未列入的檔 → 3' 3 '其下有未列入的檔: s/n/x' 'mkdir s; cd s; echo 1 >n; git add n; rm n; mkdir n; echo 1 >n/x; "$CRGATE" snap --msg-file "$M" -- n'
  gate_case '目錄改成 symlink、只列了結尾相同的別的檔而漏列它 → 2' 2 'git add（暫存 index）失敗' 'mkdir d s; echo 1 >d/x; git add .; gc -m z; rm -r d; ln -s a.txt d; echo 1 >s/d; "$CRGATE" snap --msg-file "$M" -- s/d d/x'
  gate_case '刪除後同名目錄內另有同名的巢狀 repo：不算同名檔還在 → 0' 0 'CRGATE CHECK OK' 'git rm -q a.txt; mkdir a.txt; git init -q a.txt/a.txt; (cd a.txt/a.txt && gc --allow-empty -m i); "$CRGATE" check'
  idx_case 'check：含空白的檔 rm --cached 仍在磁碟 → 3' 3 '刪除但仍在磁碟: 空 白' 'echo 1 >"空 白"; git add .; git commit -qm z; git rm -q --cached "空 白"; "$CRGATE" check -- "空 白"'
  idx_case '含空白的檔改成目錄、其下有未列入的已 stage 檔 → 3' 3 '其下有未列入的檔: 空 白/x y' 'echo 1 >"空 白"; git add .; git commit -qm z; rm "空 白"; mkdir "空 白"; echo 1 >"空 白/x y"; git add -A; "$CRGATE" snap --msg-file "$M" -- "空 白"'
  idx_case '名稱含空白的檔 git rm 後改成目錄、其下有未列入的檔 → 3' 3 '其下有未列入的檔: 空 白/x' 'echo 1 >"空 白"; git add .; git commit -qm z; git rm -q "空 白"; mkdir "空 白"; echo 1 >"空 白/x"; "$CRGATE" snap --msg-file "$M" -- "空 白"'
  gate_case '目錄改成 symlink、其下名稱含空白的檔一起列入 → 0 且印 skip-add' 0 'skip-add=d/空 白' 'mkdir d; echo 1 >"d/空 白"; git add d; gc -m d; rm -r d; ln -s a.txt d; ok1 d "d/空 白" || exit 9; snp d "d/空 白"'
  # 還原暫存 index 時要保留時間：時間變新，git 會把「時間與大小都相同」的改動當成沒變
  idx_case '有 add-u 的檔、另一檔改動後時間與大小都相同：tree 仍是新內容 → 0' 0 'add-u=d/x' 'mkdir d; echo 1 >d/x; git add .; git commit -qm d; echo d/ >.git/info/exclude; echo 2 >d/x; git config core.trustctime false; git config core.checkStat minimal; touch -t 202001010000 a.txt; git update-index -q --refresh; echo a9 >a.txt; touch -t 202001010000 a.txt .git/index; o=$("$CRGATE" snap --msg-file "$M" -- a.txt d/x) || exit; echo "$o"; [ "$(git show "$(sed -n s/^tree=//p <<<"$o"):a.txt")" = a9 ]'
  idx_case '檔名首尾是空白、含反斜線：四種不一致都照原樣列出 → 3' 3 'INDEX 檔案改成目錄，其下有未列入的檔:  p\n / x\y ' 'p=" p\\n " o=" o\\n " d=" d\\n "; for f in "$p" "$o" "$d"; do echo 1 >"${f:?}"; done; git add .; git commit -qm z; for f in "$p" "$o"; do echo 2 >"${f:?}"; done; git add .; echo 3 >"${p:?}"; git rm -q --cached "${d:?}"; x=$("$CRGATE" check --staged -- "$p" "$d"); [ $? = 3 ] || exit 9; [ "$x" = "$(printf "INDEX %s\n" "範圍外已 stage: $o" "只 stage 一部分: $p" "刪除但仍在磁碟: $d")" ] || { echo "$x"; exit 8; }; rm "${p:?}"; mkdir "$p"; echo 1 >"${p:?}/ x\\y "; "$CRGATE" snap --msg-file "$M" -- "$p" "$o"'
  gate_case '四個 GIT_*_PATHSPECS 任一個設為 1：check、送審、snap 的輸出都不變；檔名以 :(top) 結尾只當檔名 → 0' 0 '' "$DIM"'mkdir d; echo 1 >d/x; echo 1 >"x:(top)"; git add .; gc -m d; echo d/ >.git/info/exclude; echo 2 >d/x; git rm -q --cached "x:(top)"; echo 2 >b.txt; git add b.txt; f() { "$CRGATE" check -- "x:(top)" d/x; [ $? = 3 ] || exit 9; cap $1 A -- d/x b.txt | sed s/=.*//; "$CRGATE" snap --msg-file "$M" -- d/x b.txt "x:(top)"; }; a=$(f 1 2>&1); same "$a" "$(printf "INDEX %s\n" "範圍外已 stage: b.txt" "刪除但仍在磁碟: x:(top)"; echo RUN; echo "INDEX 刪除但仍在磁碟: x:(top)"; echo "crgate: index 有清單外或矛盾的內容，不產生 token")"; o=$("$CRGATE" check -- "[x]:(top)"); [[ $o != *刪除但仍在磁碟* ]] || exit 8; i=1; for v in LITERAL GLOB NOGLOB ICASE; do i=$((i + 1)); same "$v $(export GIT_${v}_PATHSPECS=1; f $i 2>&1)" "$v $a"; done'
  gate_case '擋下的原因印在 stderr、清單印在 stdout；一項不符時不印 CHECK OK → 0' 0 '' "$DIM"'git rm -q --cached b.txt; o=$("$CRGATE" check); same "$? $o" "3 INDEX 刪除但仍在磁碟: b.txt"; o=$("$CRGATE" snap --msg-file "$M" -- b.txt 2>"${M:?}.e"); same "$? $o $(cat "$M.e")" "3 INDEX 刪除但仍在磁碟: b.txt crgate: index 有清單外或矛盾的內容，不產生 token"; git reset -q; echo 2 >c.txt; git add c.txt; o=$("$CRGATE" snap --msg-file "$M" -- a.txt 2>"${M:?}.e"); same "$? $o $(cat "$M.e")" "3 INDEX 範圍外已 stage: c.txt crgate: index 有清單外或矛盾的內容，不產生 token"; git reset -q --mixed; git checkout -q c.txt; rm a.txt; mkdir a.txt; echo 1 >a.txt/n; o=$("$CRGATE" snap --msg-file "$M" -- a.txt/n 2>"${M:?}.e"); same "$? $o $(cat "$M.e")" "3 INDEX 範圍外已 stage: a.txt crgate: git add 會帶入清單外的變更，不產生 token"; mv a.txt "${M:?}.cp"; git checkout -q a.txt
    echo x >c.txt; crc 1 "[syntax] c  ❌ FAIL"; o=$(snp c.txt 2>"${M:?}.e"); same "$? $o" "4 $(printf "UNREVIEWED c.txt（沒有完整送審過）\nMECHANICAL syntax")"; same "$(cat "$M.e")" "$(printf "[syntax] c  ❌ FAIL\ncrgate: 審查證據不足，不產生 token")"; git checkout -q c.txt; sm r; o=$("$CRGATE" snap --msg-file "$M" -- r 2>"${M:?}.e") || exit 8; same "$(sed "s/=.*//" <<<"$o" | xargs)" "CRGATE tree NO-RUN 未核對審查證據"; grep -q "embedded git repo" "$M.e" || exit 7; mkdir g; echo 1 >g/x; git add g; gc -m g; echo g/ >.git/info/exclude; echo 2 >g/x; same "$("$CRGATE" snap --msg-file "$M" -- g/x 2>/dev/null | sed "s/^CRGATE=.*/C/; s/^tree=.*/T/" | xargs)" "add-u=g/x C T NO-RUN 未核對審查證據"; git rm -q c.txt; same "$(cap 1 A -- c.txt 2>/dev/null | sed 1d)" ""'
  idx_case '名稱含空白的新檔 stage 後改成目錄、其下有未列入的檔 → 3' 3 '其下有未列入的檔: 空 白/x' 'echo 1 >"空 白"; git add "空 白"; rm "空 白"; mkdir "空 白"; echo 1 >"空 白/x"; "$CRGATE" snap --msg-file "$M" -- "空 白"'
  gate_case '名稱含空白的目錄改成 symlink、其下的檔一起列入 → 0 且印 skip-add' 0 'skip-add=連 結/x' 'mkdir "連 結"; echo 1 >"連 結/x"; git add .; gc -m d; rm "連 結/x"; rmdir "連 結"; ln -s a.txt "連 結"; ok1 "連 結" "連 結/x" || exit 9; snp "連 結" "連 結/x"'
  gate_case '目錄改成 symlink 而漏列它，只列了名稱較短的檔（dd 對 d、s/d 對 d）→ 2' 2 'git add（暫存 index）失敗' 'mkdir -p dd s/d; echo 1 >dd/x; echo 1 >s/d/x; git add .; gc -m z; rm -r dd s/d; ln -s a.txt dd; ln -s ../a.txt s/d; echo 1 >d; o=$("$CRGATE" snap --msg-file "$M" -- d dd/x 2>&1); [ $? = 2 ] || { echo "$o" | sed s/CRGATE=/X/; exit 9; }; "$CRGATE" snap --msg-file "$M" -- d s/d/x'
  gate_case '清單有上層目錄 d，其下的檔 d/f 改成目錄：新檔已由 d 涵蓋 → 0' 0 'CRGATE=' 'mkdir d; echo 1 >d/f; git add d; gc -m d; rm d/f; mkdir d/f; echo 1 >d/f/n; "$CRGATE" snap --msg-file "$M" -- d d/f'
  idx_case 'repo 還沒有 index、檔案被 ignore：先印 git 的原因、再印 git add 失敗 → 2' 2 'git add（暫存 index）失敗' 'git init -q s2; cd s2; echo n >.git/info/exclude; echo 1 >n; o=$("$CRGATE" snap --msg-file "$M" -- n 2>&1); rc=$?; echo "$o"; [[ $o != crgate:* && $o == *"crgate: git add（暫存 index）失敗" ]] || exit 9; exit $rc'
  idx_case '清單列了 symlink 與它背後未追蹤的檔 → 2，不當成已刪除而略過' 2 'git add（暫存 index）失敗' 'mkdir d; echo 1 >d/x; ln -s d l; "$CRGATE" snap --msg-file "$M" -- l l/x'
}

# ⑭ capture 與 snap --run。每案自己的 repo 與紀錄目錄
# gate_case <名稱> <期望 rc> <期望輸出片段（空 = 不查）> <repo 內執行的 script>；期望非 0 時輸出不得有 token
# script 可用：cap <輪> <組> [選項] -- <路徑>…（policy 由 P 決定，diff 寫到 $M.d<輪><組>）、
#   rev <輪> <組> [DONE|PARTIAL] [reviewer|self]（直接寫審完紀錄當替身）、snp <檔>…、
#   mk <報告檔> <輪> <組> <狀態> [finding= / review= 行]…（寫出合格的報告）、sub <輪> <組> <報告檔>（送報告）、rvw = mk + sub、
#   slf <輪> <組> [--accept …]（主控自審）、mreg <檔:行> [選項]（add 一筆 RED new D1）、wv <kind> <編號> <理由>、
#   norec <指令>（該指令若動到紀錄目錄則 exit 9）、fixed [accept|reject]（第 1 輪報 RED、改好後第 2 輪認可或退回）、
#   gone [檔]（第 1 輪 A 組送審 a.txt 與新檔並對新檔報 RED，再把新檔刪掉；預設檔名 n）、
#   crc <rc> [以 | 分隔的 FAIL 行]（crcheck 替身，收到的參數與 cwd 寫到 $M.args、$M.cwd）、
#   fake <指令> <參數樣式> [輸出]（參數符合樣式時該指令印出「輸出」後失敗）
GATE_LIB='
R=20260101000000; G="$CC_LOG_DIR/code-review/gate/$R"
defroot() { case $OSTYPE in linux*) echo "$HOME/.local/state/claude-start" ;; *) echo "$HOME/Library/Logs/claude-start" ;; esac; }
sha_file() { if command -v sha256sum >/dev/null 2>&1; then sha256sum <"$1" | cut -d" " -f1; else shasum -a 256 <"$1" | cut -d" " -f1; fi; }
cap() { local r=$1 g=$2; shift 2; "$CRGATE" capture --run "$R" --round "$r" --group "$g" --policy "${P:-strict}" --out "$M.d$r$g" "$@"; }
rev() { printf "review %s %s %s %s\n" "$1" "$2" "${3:-DONE}" "${4:-reviewer}" >>"${G:?}/reviews"; }
snp() { "$CRGATE" snap --run "$R" --msg-file "$M" -- "$@"; }
ok1() { cap 1 A -- "$@" >/dev/null && rev 1 A; }
gc() { git -c user.name=t -c user.email=t@t commit -q "$@"; }
subrepo() { git init -q sub; (cd sub && gc --allow-empty -m i); git add sub 2>/dev/null; }
rmobj() { local o; o=$(git rev-parse "$1") && : "${o:?}" && rm -f ".git/objects/${o:0:2}/${o:2}"; }
fake() {
  mkdir -p "$M.bin"
  printf "#!/usr/bin/env bash\ncase \"\$*\" in %s) printf %%b %q; exit \"\${FAKE_RC:-128}\" ;; esac\nexec %q \"\$@\"\n" "$2" "${3:-}" "$(command -v "$1")" >"${M:?}.bin/${1:?}"
  chmod +x "$M.bin/$1"; PATH="$M.bin:$PATH"; hash -r
}
mk() {
  local f=$1 r=$2 g=$3 s=$4 l a=0 b=0 c=0 d=0; shift 4
  {
    printf "# 審查說明\nCRGATE-REPORT v1\nrun=%s round=%s group=%s diff=%s\nstatus=%s\n" "$R" "$r" "$g" "$(sha_file "$M.d$r$g")" "$s"
    for l in ${1+"$@"}; do
      printf "%s\n" "$l"
      case "$l" in finding=*"|RED|"*) a=$((a + 1)) ;; finding=*"|IMPORTANT|"*) b=$((b + 1)) ;; finding=*"|GENERAL|"*) c=$((c + 1)) ;; finding=*"|BLUE|"*) d=$((d + 1)) ;; esac
    done
    printf "total=RED:%s,IMPORTANT:%s,GENERAL:%s,BLUE:%s\nCRGATE-END\nTOTAL: ok\n" $a $b $c $d
  } >"${f:?}"
}
sub() { "$CRGATE" reviewed --run $R --round "$1" --group "$2" --findings "$3"; }
rvw() { mk "$M.r$1$2" "$@" && sub "$1" "$2" "$M.r$1$2"; }
slf() { local r=$1 g=$2; shift 2; "$CRGATE" reviewed --run $R --round "$r" --group "$g" --self ${1+"$@"}; }
mreg() { local at=$1; shift; "$CRGATE" add --run $R --level RED --origin new --criterion D1 --src main --at "$at" ${1+"$@"}; }
wv() { "$CRGATE" waive --run $R --kind "$1" --id "$2" --reason "$3"; }
recs() { (cd "$G" && find . -type f | sort | while IFS= read -r f; do echo "$f"; cat "$f"; done); }
norec() { local b rc; b=$(recs); "$@"; rc=$?; [ "$b" = "$(recs)" ] || exit 9; exit $rc; }
fixed() {
  { echo x>a.txt; cap 1 A -- a.txt; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1"; echo y>a.txt; cap 2 A -- a.txt; rvw 2 A DONE "review=r1-A-1|${1:-accept}|a.txt"; } >/dev/null || exit 8
}
gone() {
  local f=${1:-n}
  { echo x>a.txt; echo v1 >"${f:?}"; cap 1 A -- a.txt "$f"; rvw 1 A DONE "finding=1|RED|new|D1|$f:1"; rm "${f:?}"; } >/dev/null || exit 8
}
crc() {
  local n=0
  [ -z "${2:-}" ] || n=$(printf "%s\n" "$2" | tr "|" "\n" | grep -c .)
  { printf "#!/usr/bin/env bash\necho \"\$*\" >%q; pwd -P >%q\n" "${M:?}.args" "${M:?}.cwd"
    [ -z "${2:-}" ] || printf "tr \"|\" \"\\\\n\" <<<%q\n" "$2"
    printf "echo \"═══ %s FAIL / 0 WARN / fast-path: NO ═══\"\n(exit %s)\n" "$n" "$1"; } >"${M:?}.crc"
  chmod +x "$M.crc"; export CRGATE_CRCHECK="$M.crc"
}
'
gate_case() {
  local d out rc
  d=$(new_repo) && [[ -n "$d" ]] || abort "$1: 建 repo 失敗"
  out=$(cd "$d" && M="$d.msg" && CC_LOG_DIR="$d.log" && export M CRGATE CC_LOG_DIR && bash -c "$GATE_LIB$4" 2>&1); rc=$?
  if [[ "$rc" != "$2" || ( -n "$3" && "$out" != *"$3"* ) ]]; then bad "$1" "rc=$rc 期望 $2／含「$3」；輸出: $out"
  elif [[ "$2" != 0 && "$out" == *CRGATE=* ]]; then bad "$1" "擋下卻印出 token；輸出: $out"
  else ok "$1"; fi
  rm -rf "${d:?}.log" "${d:?}.msg.bin" "${d:?}.msg.ln" "${d:?}.msg.cp"; rm -f "${d:?}".msg.*; cleanup_repo "$d"
}

# 認可的依據（接在 script 前面）。inn <目錄>：在該目錄的 repo 內提交目前內容；reg <檔>：第 1 輪對它報 RED；
#   acc <檔> <路徑>…：第 2 輪認可；again <路徑>…：第 3 輪審完、沒有新問題；only <檔>…：snap，不得有 UNREVIEWED
INN='inn() { (cd "$1" && git add -A && gc -m "$RANDOM$SECONDS"); }; reg() { { echo x >a.txt; cap 1 A -- a.txt; rvw 1 A DONE "finding=1|RED|new|secret|$1:1"; } >/dev/null || exit 8; }; acc() { local f=$1; shift; { cap 2 A -- "$@" && rvw 2 A DONE "review=r1-A-1|accept|$f"; } >/dev/null 2>&1 || exit 7; }; again() { { cap 3 A -- "$@" && rvw 3 A DONE; } >/dev/null 2>&1 || exit 6; }
    only() { o=$(snp "$@" 2>/dev/null); rc=$?; echo "$o"; [[ $o != *UNREVIEWED* ]] || exit 5; exit $rc; }; '

# 上層是連結或 submodule 的案例（接在 INN 後面）。old：第 1 輪對 n/f 報 RED 後移走 n，由各案改放連結或 submodule；worse [路徑…]：第 2 輪認可、e/k/f 改壞並審完，再 why；
#   why <依據的檔> <檔>…：snap，不得有 UNREVIEWED，stderr 須剛好一行原因
LNK='old() { mkdir -p e/s e/k n; echo i >e/s/i; echo ok >e/k/f; echo bad >n/f; reg n/f; rm n/f; rmdir n; }; worse() { [ "$(cat n/f)" = ok ] || exit 3; acc n/f a.txt e n "$@" n/f; echo bad >e/k/f; again a.txt e n "$@"; why n/f a.txt e n "$@"; }
    why() { local f=$1; shift; o=$(snp "$@" 2>"${M:?}.err"); rc=$?; echo "$o"; cat "$M.err"; [[ $o != *UNREVIEWED* ]] || exit 5; [ "$(grep -cxF "crgate: $f: 依據的檔上層是連結或 submodule：須把本次全部變更放在同一組重新認可" "$M.err")" = 1 ] || exit 2; exit $rc; }; '

# 多維度併案（名稱以「維度：」開頭）共用。same <實際> <期望>：不同就印出並 exit 9；sm <目錄>：建一個有 commit 的巢狀 repo
DIM='same() { [ "$1" = "$2" ] || { printf "得到：\n%s\n期望：\n%s\n" "$1" "$2"; exit 9; }; }; srt() { LC_ALL=C sort; }; sm() { git init -q "$1" && (cd "$1" && gc --allow-empty -m i); }; '

# 內容比對
gate_content() {
  # 問題位置的上層改變形態（與本組主題相近，放這裡是為了平衡各組時間）
  gate_case 'submodule 改成一般目錄：其下的檔可登記；認可它或 submodule 本身都綁定內容，改壞 → 4' 4 'UNRESOLVED r1-A-1 sub/f:1' "$INN"'mkdir sub; echo bad >sub/f; git init -q sub; inn sub; git add sub 2>/dev/null; gc -m s; mv sub/.git "${M:?}.ln"; git rm -q --cached sub; echo x >a.txt; cap 1 A -- a.txt sub sub/f >/dev/null; rvw 1 A DONE "finding=1|RED|new|secret|sub/f:1" "finding=2|RED|new|secret|sub:1" || exit 8
    echo ok >sub/f; cap 2 A -- a.txt sub sub/f >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|sub/f" "review=r1-A-2|accept|sub" >/dev/null || exit 7; snp a.txt sub sub/f >/dev/null || exit 9; echo worse >sub/f; again a.txt sub sub/f; o=$(only a.txt sub sub/f); rc=$?; echo "$o"; [[ $o == *"UNRESOLVED r1-A-2 sub:1"* ]] || exit 6; exit $rc'
  gate_case '已逐檔追蹤、上層另有 .git：送審過的檔（含刪除的）可登記、可認可，改壞 → 4' 4 'UNRESOLVED r1-A-1 d/x:1' "$INN"'mkdir d; echo 1 >d/x; echo 1 >d/y; git add d; gc -m d; git init -q d; echo bad >d/x; rm d/y; cap 1 A -- d/x d/y >/dev/null; rvw 1 A DONE "finding=1|RED|new|D5|d/x:1" "finding=2|RED|new|D5|d/y:1" || exit 8; echo ok >d/x; cap 2 A -- d/x d/y >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|d/x" "review=r1-A-2|accept|d/y" >/dev/null || exit 7; snp d/x d/y >/dev/null || exit 9; echo worse >d/x; again d/x d/y; only d/x d/y'
  gate_case '被 ignore 的巢狀 repo：照訊息登記後可送審（印 GONE）、可認可 → 0；之後納入 → 4' 4 'UNRESOLVED r1-A-1 o:1' "$INN"'mkdir o; echo bad >o/f; git init -q o; inn o; echo o >.git/info/exclude; reg o; for x in o o/ "$(git rev-parse --show-toplevel)/o"; do n=$((${n:-10} + 1)); [[ $(cap $n A --delta-from 1 -- "$x") == *"GONE o" ]] || exit 8; done; acc o a.txt o; snp a.txt >/dev/null || exit 9; : >.git/info/exclude; again a.txt o; only a.txt o'
  # 上層是連結或 submodule：不看指到哪裡，整個 tree 相同才算
  gate_case '認可時上層是 symlink（直接連結）：別的檔改壞 → 4 且印原因' 4 'UNRESOLVED r1-A-1 n/f:1' "$INN$LNK"'old; ln -s e/k n; worse'
  gate_case '認可時上層是 symlink（別名的絕對路徑）：別的檔改壞 → 4 且印原因' 4 'UNRESOLVED r1-A-1 n/f:1' "$INN$LNK"'old; ln -s "$(pwd -P)" "${M:?}.ln"; ln -s "$M.ln/e/k" n; worse'
  gate_case '認可時上層是 symlink（../r/e 繞出 repo 再回來）：別的檔改壞 → 4 且印原因' 4 'UNRESOLVED r1-A-1 n/f:1' "$INN$LNK"'old; t=$(pwd -P); ln -s "../${t##*/}/e/k" n; worse'
  gate_case '認可時上層是 symlink（經另一個連結再 ..）：別的檔改壞 → 4 且印原因' 4 'UNRESOLVED r1-A-1 n/f:1' "$INN$LNK"'old; ln -s e/s l; ln -s l/../k n; worse l'
  gate_case '認可時上層是 symlink（12 層連結鏈）：別的檔改壞 → 4 且印原因' 4 'UNRESOLVED r1-A-1 n/f:1' "$INN$LNK"'old; mkdir m; ln -s ../e/k m/1; for i in 2 3 4 5 6 7 8 9 10 11; do ln -s $((i - 1)) m/${i:?}; done; ln -s m/11 n; worse m'
  gate_case '認可時上層是 submodule：它沒變、別的檔改壞 → 4 且印原因' 4 'UNRESOLVED r1-A-1 n/f:1' "$INN$LNK"'old; mkdir n; echo ok >n/f; git init -q n; inn n; worse'
  gate_case '認可時上層是 symlink：整個 tree 相同 → 0；別的檔改了，全部變更放同一組重新認可 → 0' 0 'CRGATE=' "$INN$LNK"'old; ln -s e/k n; acc n/f a.txt e n n/f; again a.txt e n; snp a.txt e n >/dev/null || exit 9; echo ok2 >e/k/f; cap 4 A -- a.txt e n n/f >/dev/null; rvw 4 A DONE "review=r1-A-1|accept|n/f" >/dev/null; only a.txt e n'
  gate_case '目錄改名、原處留 symlink：連結與新位置分兩組認可 → 4 且印原因；照做放同一組 → 0' 0 'CRGATE=' "$INN$LNK"'mkdir d; echo 1 >d/x; git add d; gc -m d; echo bad >d/x; reg d/x; mv d e; echo ok >e/x; ln -s e d; cap 2 A -- a.txt d d/x >/dev/null; cap 2 B -- e/x >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|d/x" >/dev/null; rvw 2 B DONE >/dev/null; o=$(why d/x a.txt d d/x e/x); [ $? = 4 ] && [[ $o == *"UNRESOLVED r1-A-1 d/x:1"* ]] || { echo "$o"; exit 9; }; cap 3 A -- a.txt d d/x e/x >/dev/null; rvw 3 A DONE "review=r1-A-1|accept|d/x" >/dev/null; only a.txt d d/x e/x'
}

# 接上一組，分開只為了能同時跑
gate_content2() {
  gate_case '審完且內容相同 → 0 且有 token、無 NO-RUN' 0 'CRGATE=' 'echo x>a.txt; ok1 a.txt; o=$(snp a.txt) || exit; echo "$o"; [[ $o != *NO-RUN* ]] && [ "$(snp a.txt | grep -vc ^CRCHECK-OVERRIDE)" -eq 2 ]'
  gate_case '不帶 --run → 0 且只多一行 NO-RUN' 0 'NO-RUN 未核對審查證據' 'echo x>a.txt; git add a.txt; o=$("$CRGATE" snap --msg-file "$M" -- a.txt) || exit; echo "$o"; [ "$(wc -l <<<"$o")" -eq 3 ] && [ ! -e "$CC_LOG_DIR" ]'
  gate_case '帶 --run 的 token 可通過 verify' 0 'CRGATE OK' 'echo x>a.txt; ok1 a.txt; t=$(snp a.txt | sed -n s/^CRGATE=//p); git add a.txt; "$CRGATE" verify "$t" --msg-file "$M"'
  gate_case '沒有任何送審紀錄 → 4' 4 'UNREVIEWED a.txt（沒有完整送審過）' 'echo x>a.txt; snp a.txt'
  gate_case '送審了但沒有審完紀錄 → 4' 4 'UNREVIEWED a.txt（第 1 輪 A 組未審完）' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; snp a.txt'
  gate_case '審後被改（同大小）→ 4' 4 'UNREVIEWED a.txt（與第 1 輪 A 組送審的內容不同）' 'echo x>a.txt; ok1 a.txt; echo y>a.txt; snp a.txt'
  gate_case '審後只改執行權限 → 4' 4 'UNREVIEWED a.txt（與第 1 輪' 'echo x>a.txt; ok1 a.txt; chmod +x a.txt; snp a.txt'
  gate_case '送審後 HEAD 內只有執行權限被別人改動 → 4' 4 'UNREVIEWED a.txt（送審後 HEAD 內的內容已變動）' 'echo x>a.txt; ok1 a.txt; git update-index --cacheinfo "100755,$(git rev-parse HEAD:a.txt),a.txt"; gc -m m; snp a.txt'
  gate_case '清單外、沒有 stage 的改動不影響 → 0' 0 'CRGATE=' 'echo x>a.txt; ok1 a.txt; echo dirty>b.txt; echo n>n; snp a.txt'
  gate_case '使用者 git 設定不影響 snap --run 的核對：都審完 → 0；沒審過的檔與 submodule 照擋' 4 'UNREVIEWED sub（沒有完整送審過）' 'subrepo; git config -f .gitmodules submodule.sub.path sub; git config -f .gitmodules submodule.sub.url x; git config -f .gitmodules submodule.sub.ignore all; git config submodule.sub.ignore all; git config diff.ignoreSubmodules all; git config diff.relative true; git config diff.renames copies; git config color.ui always; git config color.diff always; git config core.abbrev 5; mkdir s; echo q>s/x; git mv b.txt s/b; cd s
    cap 1 A -- . ../b.txt >/dev/null; rev 1 A; o=$(snp . ../b.txt ../sub ../a.txt); [ $? = 4 ] || exit 9; git rm -qf --cached ../sub; mv ../sub "${M:?}.ln"; snp . ../b.txt >/dev/null || exit 8; echo x>../a.txt; o=$(snp . ../b.txt ../a.txt); [ $? = 4 ] && [[ $o == *"UNREVIEWED a.txt（"* ]] || exit 7; mv "${M:?}.ln" ../sub; snp . ../b.txt ../sub'
  gate_case '審後改名 → 4' 4 'UNREVIEWED n.txt（沒有完整送審過）' 'echo x>a.txt; ok1 a.txt; git mv a.txt n.txt; snp a.txt n.txt'
  gate_case '改名後送審 → 0' 0 'CRGATE=' 'git mv a.txt n.txt; ok1 a.txt n.txt; snp a.txt n.txt'
  gate_case '--staged 送審 index、工作樹另有改動 → 提交工作樹內容被擋' 4 'UNREVIEWED a.txt（與第 1 輪' 'echo x>a.txt; git add a.txt; echo y>a.txt; cap 1 A --staged -- a.txt >/dev/null; rev 1 A; grep -qx "+x" "$M.d1A" && ! grep -qx "+y" "$M.d1A" || exit 9; snp a.txt'
  gate_case '--staged 送審後工作樹改回 index 內容 → 0' 0 'CRGATE=' 'echo x>a.txt; git add a.txt; echo y>a.txt; cap 1 A --staged -- a.txt >/dev/null; rev 1 A; echo x>a.txt; snp a.txt'
  gate_case 'symlink 改指向 → 4' 4 'UNREVIEWED l（與第 1 輪' 'ln -s a.txt l; ok1 l; snp l >/dev/null || exit 9; rm l; ln -s b.txt l; snp l'
  gate_case '刪除已送審 → 0' 0 'CRGATE=' 'rm a.txt; ok1 a.txt; snp a.txt'
  gate_case '送審修改後改為刪除 → 4' 4 'UNREVIEWED a.txt（與第 1 輪' 'echo x>a.txt; ok1 a.txt; rm a.txt; snp a.txt'
  gate_case '送審刪除後檔案又出現 → 4' 4 'UNREVIEWED a.txt（與第 1 輪' 'rm a.txt; ok1 a.txt; echo x>a.txt; snp a.txt'
  gate_case '檔案改目錄、已送審 → 0' 0 'CRGATE=' 'rm a.txt; mkdir a.txt; echo 1>a.txt/x; ok1 a.txt; snp a.txt a.txt/x'
  gate_case '送審後檔案改目錄 → 4' 4 'UNREVIEWED a.txt/x（沒有完整送審過）' 'echo x>a.txt; ok1 a.txt; rm a.txt; mkdir a.txt; echo 1>a.txt/x; snp a.txt a.txt/x'
  gate_case 'submodule 已送審 → 0' 0 'CRGATE=' 'subrepo; ok1 sub; snp sub'
  gate_case 'submodule 送審後前進 → 4' 4 'UNREVIEWED sub（與第 1 輪' 'subrepo; ok1 sub; (cd sub && gc --allow-empty -m j); snp sub'
  gate_case 'submodule 刪除後送審（子目錄執行、ignore=all）→ 0' 0 'skip-add=../sub' 'subrepo; git config -f .gitmodules submodule.sub.path sub; git config -f .gitmodules submodule.sub.url x; git config -f .gitmodules submodule.sub.ignore all; git add .gitmodules; gc -m s; git rm -q --cached sub; mv sub "${M:?}.ln"; mkdir e; cd e; ok1 ../sub; grep -q "^-Subproject commit" "$M.d1A" || exit 9; snp ../sub'
  gate_case '目錄送審後多出新檔 → 4' 4 'UNREVIEWED s/y（沒有完整送審過）' 'mkdir s; echo 1>s/x; ok1 s; echo 1>s/y; snp s'
  gate_case '認可時上層是名稱含萬用字元的 symlink：指到的檔改壞 → 4' 4 'UNRESOLVED r1-A-1 [d]/n:1' "$INN"'mkdir "[d]" e; echo bad >"[d]/n"; reg "[d]/n"; rm "[d]/n"; rmdir "[d]"; ln -s e "[d]"; echo ok >e/n; acc "[d]/n" a.txt "[d]" e "[d]/n"; snp a.txt "[d]" e >/dev/null || exit 9; echo worse >e/n; again a.txt "[d]" e; only a.txt "[d]" e'
  gate_case '只改執行權限、從未送審 → 4' 4 'UNREVIEWED a.txt（沒有完整送審過）' 'chmod +x a.txt; snp a.txt'
  gate_case '認可後原檔變成目錄，在子目錄執行 snap：其下的檔改壞 → 4' 4 'UNRESOLVED r1-A-1 n:1' "$INN"'echo bad >n; reg n; rm n; mkdir n d; echo ok >n/x; acc n a.txt n; snp a.txt n/x >/dev/null || exit 9; echo bad >n/x; again a.txt n; cd d; only ../a.txt ../n/x'
  gate_case '認可後原檔變成目錄，其下的 submodule 設了 ignore = all 又前進 → 4' 4 'UNRESOLVED r1-A-1 n:1' "$INN"'echo bad >n; reg n; rm n; mkdir -p n/s; echo ok >n/s/f; git init -q n/s; inn n/s; for c in "-f .gitmodules" ""; do git config $c submodule.x.path n/s; git config $c submodule.x.url u; git config $c submodule.x.ignore all; done; acc n a.txt n n/s .gitmodules; snp a.txt n/s .gitmodules >/dev/null 2>&1 || exit 9; echo worse >n/s/f; inn n/s; again a.txt n/s .gitmodules; only a.txt n/s .gitmodules'
}

# 接上一組，分開只為了能同時跑
gate_content3() {
  gate_case '被 ignore 目錄下已追蹤的檔：子目錄執行也能送審、印 add-u，照提示 add 後 verify 通過；審後再改 → 4' 4 'UNREVIEWED d/x（與第 1 輪' 'mkdir -p d/s; echo 1 >d/x; echo 1 >d/s/y; git add .; gc -m z; echo d/ >.git/info/exclude; echo 2 >d/x; echo 2 >d/s/y; echo 2 >a.txt; cd d/s; ok1 y ../x ../../a.txt; grep -qx "+2" "$M.d1A" || exit 9; o=$(snp y ../x ../../a.txt) || exit 8; [ "$(grep = <<<"$o" | sed "s/=.*//" | xargs)" = "add-u add-u CRGATE tree" ] || { echo "$o"; exit 7; }; git add ../../a.txt; git --literal-pathspecs add -u -- $(sed -n "s/^add-u=//p" <<<"$o") || exit 6; "$CRGATE" verify "$(sed -n "s/^CRGATE=//p" <<<"$o")" --msg-file "$M" || exit 5; echo 3 >../x; snp y ../x ../../a.txt'
  gate_case '維度：12 種變化 × 特殊檔名 × 0–3 層，在三層子目錄執行：沒審 → 全列；審完 → 0；審後全改 → 全列' 0 '' "$DIM"'mkdir -p d/e/f d2f d2l; sm s2f; for f in "mod *" d/e/f/del -mode f2d d2f/x d/f2l f2s d2l/x; do echo 1 >"${f:?}"; done; ln -s a.txt l2f; git add . 2>/dev/null; gc -m z
    echo 1 >"d/e/f/new [x]?"; echo 1 >new; echo 1 >new.sh; echo 1 >"p:q=r|s"; rm -r d/e/f/del f2d d2f d/f2l l2f f2s d2l; mv s2f "${M:?}.cp"; echo 2 >"mod *"; chmod +x ./-mode; mkdir f2d; echo 1 >f2d/x; echo 1 >d2f; ln -s ../a.txt d/f2l; echo 1 >l2f; sm f2s; echo 1 >s2f; ln -s d d2l
    A=(new.sh "d/e/f/new [x]?" new "p:q=r|s" d/e/f/del "mod *" -mode f2d f2d/x d2f d2f/x d/f2l l2f f2s s2f d2l d2l/x); D=("${A[@]/#/../../../}"); cd d/e/f; un() { local w; w=$(printf "%s（$1\n" "${A[@]}" | srt); o=$(snp "${D[@]}" 2>/dev/null); rc=$?; same "$rc" 4; same "$(sed -n "s/^UNREVIEWED //p" <<<"$o" | srt)" "$w"; }
    un 沒有完整送審過）; ok1 "${D[@]}"; o=$(snp "${D[@]}") || { echo "$o"; exit 8; }
    cd ../../..; for f in "d/e/f/new [x]?" new new.sh "p:q=r|s" d/e/f/del "mod *" -mode f2d/x d2f l2f s2f; do echo 9 >"${f:?}"; done; (cd f2s && gc --allow-empty -m j); rm d/f2l d2l; echo 9 >d/f2l; mkdir d2l; echo 9 >d2l/x; rm -r f2d; ln -s a.txt f2d
    A=("d/e/f/new [x]?" new new.sh "p:q=r|s" d/e/f/del "mod *" -mode f2d d2f d/f2l l2f f2s s2f d2l/x); D=("${A[@]}"); git ls-files --error-unmatch f2d/x >/dev/null 2>&1 && exit 7; un "與第 1 輪 A 組送審的內容不同）"'
  gate_case '認可時上層是兩層目錄內的相對 symlink：指到的檔改壞 → 4' 4 'UNRESOLVED r1-A-1 k/m/n/f:1' "$INN"'mkdir -p k/m/n e; echo bad >k/m/n/f; reg k/m/n/f; rm k/m/n/f; rmdir k/m/n; ln -s ../../e k/m/n; echo ok >e/f; [ "$(cat k/m/n/f)" = ok ] || exit 10; acc k/m/n/f a.txt k e k/m/n/f; snp a.txt k e >/dev/null || exit 9; echo worse >e/f; again a.txt k e; only a.txt k e'
  gate_case '依據的檔是 symlink、指到的檔另有未列入的改動：不影響 → 0' 0 'CRGATE=' "$INN"'echo ok >t; git add t; gc -m t; ln -s t l; reg l; acc l a.txt l t; echo dirty >t; only a.txt l'
  gate_case '上層改成連結、另有 --unreviewed 的檔後來才改 → 0' 0 'UNREVIEWED-OK q.md（r）' 'mkdir d; echo 1 >d/x; echo q >q.md; git add .; gc -m d; echo 2 >d/x; cap 1 A -- d/x >/dev/null; rvw 1 A DONE "finding=1|RED|new|rule|d/x:1" >/dev/null || exit 8; mv d e; echo fixed >e/x; ln -s e d; cap 2 A -- d d/x e/x >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|d/x" >/dev/null || exit 8; echo done >>q.md; "$CRGATE" snap --run $R --unreviewed q.md=r --msg-file "$M" -- d d/x e/x q.md'
  gate_case '上層改成連結、另有 --unreviewed 的檔後來才改，在子目錄執行 → 0' 0 'UNREVIEWED-OK q.md（r）' 'mkdir d; echo 1 >d/x; echo q >q.md; git add .; gc -m d; echo 2 >d/x; cap 1 A -- d/x >/dev/null; rvw 1 A DONE "finding=1|RED|new|rule|d/x:1" >/dev/null || exit 8; mv d e; echo fixed >e/x; ln -s e d; cap 2 A -- d d/x e/x >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|d/x" >/dev/null || exit 8; echo done >>q.md; cd e; "$CRGATE" snap --run $R --unreviewed ../q.md=r --msg-file "$M" -- ../d ../d/x x ../q.md'
  gate_case '上層改成連結、--unreviewed 以外的檔改壞 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 d/x:1' 'mkdir d; echo 1 >d/x; echo q >q.md; git add .; gc -m d; echo 2 >d/x; cap 1 A -- d/x >/dev/null; rvw 1 A DONE "finding=1|RED|new|rule|d/x:1" >/dev/null || exit 8; mv d e; echo fixed >e/x; ln -s e d; cap 2 A -- d d/x e/x >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|d/x" >/dev/null || exit 8; echo done >>q.md; echo bad >e/x; cap 3 A -- d d/x e/x >/dev/null; rvw 3 A DONE >/dev/null || exit 7; o=$("$CRGATE" snap --run $R --unreviewed q.md=r --msg-file "$M" -- d d/x e/x q.md 2>&1); rc=$?; echo "$o"; [[ $o != *UNREVIEWED\ * && $o == *須把本次全部變更放在同一組* ]] || exit 6; exit $rc'
  gate_case '上層改成連結、無關的檔只用 git add -N 登記 → 0' 0 'CRGATE=' 'mkdir d; echo 1 >d/x; echo q >q.md; git add .; gc -m d; echo 2 >d/x; cap 1 A -- d/x >/dev/null; rvw 1 A DONE "finding=1|RED|new|rule|d/x:1" >/dev/null || exit 8; mv d e; echo fixed >e/x; ln -s e d; cap 2 A -- d d/x e/x >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|d/x" >/dev/null || exit 8; echo n >todo; git add -N todo; snp d d/x e/x'
  gate_case 'repo 的 .git 是檔（submodule 就是這種）：送審、snap、verify → 0' 0 'CRGATE OK' 'git init -q --separate-git-dir "$M.ln" . >/dev/null; [ -f .git ] || exit 9; echo x >a.txt; ok1 a.txt; o=$(snp a.txt) || { echo "$o"; exit 8; }; git add a.txt; "$CRGATE" verify "$(sed -n s/^CRGATE=//p <<<"$o")" --msg-file "$M"'
  gate_case '已消失的依據檔名含萬用字元：樣式相符的別檔改了不影響 → 0' 0 'CRGATE=' "$INN"'echo bad >"[ab].x"; echo 1 >a.x; reg "[ab].x"; rm "[ab].x"; acc "[ab].x" a.txt a.x "[ab].x"; echo 2 >a.x; again a.txt a.x; only a.txt a.x'
  gate_case '放行的是問題檔上層的連結：改指到壞檔仍要重新認可 → 4' 4 'UNRESOLVED r1-A-1 n/f:1' 'mkdir n e k; echo KEY=bad >n/f; echo KEY=bad >k/f; echo ok >e/f; echo 2 >a.txt; cap 1 A -- a.txt n/f >/dev/null; rvw 1 A DONE "finding=1|RED|new|secret|n/f:1" >/dev/null || exit 8; rm -r n; ln -s e n; cap 2 A -- a.txt n e/f k/f n/f >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|n/f" >/dev/null || exit 8; snp a.txt n e/f k/f >/dev/null || exit 9; rm n; ln -s k n; o=$("$CRGATE" snap --run $R --unreviewed n=r --msg-file "$M" -- a.txt n e/f k/f  2>&1); rc=$?; echo "$o"; [[ $o != *UNREVIEWED\ * ]] || exit 6; exit $rc'
  gate_case '放行的是問題檔上層的 submodule：內容改壞仍要重新認可 → 4' 4 'UNRESOLVED r1-A-1 n/f:1' 'mkdir n e k; echo KEY=bad >n/f; echo KEY=bad >k/f; echo ok >e/f; echo 2 >a.txt; cap 1 A -- a.txt n/f >/dev/null; rvw 1 A DONE "finding=1|RED|new|secret|n/f:1" >/dev/null || exit 8; rm -r n; git init -q n; (cd n; echo ok >f; git add f; gc -m i); cap 2 A -- a.txt n e/f k/f n/f >/dev/null 2>&1; rvw 2 A DONE "review=r1-A-1|accept|n/f" >/dev/null || exit 8; snp a.txt n e/f k/f >/dev/null 2>&1 || exit 9; (cd n; echo KEY=bad >f; gc -am w); o=$("$CRGATE" snap --run $R --unreviewed n=r --msg-file "$M" -- a.txt n e/f k/f  2>&1); rc=$?; echo "$o"; [[ $o != *UNREVIEWED\ * ]] || exit 6; exit $rc'

}

# 接上一組，分開只為了能同時跑
gate_content4() {
  # 依據檔的內容在別處時，只略過明列放行的那個檔。prep <檔>：第 1 輪對它報 RED、第 2 輪認可，當時 n 是目錄（n/k）、q.d 是指到 e 的連結（e/x、e/x.md）；
  #   more <檔>：第 3 輪審完；skip <放行的檔> <檔>…：snap，不得有 UNREVIEWED
  local skp='L="q.d e/x e/x.md n/k"; prep() { mkdir q.d; echo KEY=bad >n; echo KEY=bad >q.d/x; { cap 1 A -- n q.d/x; rvw 1 A DONE "finding=1|RED|new|secret|$1:1"; } >/dev/null || exit 8; rm n; mkdir n; echo ok >n/k; mv q.d e; echo ok >e/x; echo ok >e/x.md; ln -s e q.d; { cap 2 A -- $L q.d/x n; rvw 2 A DONE "review=r1-A-1|accept|$1"; } >/dev/null || exit 8; snp $L >/dev/null || exit 9; }
    more() { { cap 3 A -- "$1" && rvw 3 A DONE; } >/dev/null || exit 8; }; skip() { local u=$1; shift; o=$("$CRGATE" snap --run $R --unreviewed "$u=r" --msg-file "$M" -- "$@" 2>&1); rc=$?; echo "$o"; [[ $o != *UNREVIEWED\ * ]] || exit 6; exit $rc; }; '
  gate_case '依據檔現在是目錄，放行的是其下的檔：改壞仍要重新認可 → 4' 4 'UNRESOLVED r1-A-1 n:1' "$skp"'prep n; echo KEY=bad >n/k; skip n/k $L'
  gate_case '上層是連結，放行 e/x 不連帶略過 e/x.md → 4' 4 'UNRESOLVED r1-A-1 q.d/x:1' "$skp"'prep q.d/x; echo KEY=bad >e/x.md; more e/x.md; echo q >e/x; skip e/x $L'
  gate_case '上層是連結，放行名為 * 的檔不連帶略過其他檔 → 4' 4 'UNRESOLVED r1-A-1 q.d/x:1' "$skp"'prep q.d/x; echo KEY=bad >e/x; more e/x; echo q >"*"; skip "*" $L "*"'
  gate_case '上層是連結 q.d，放行的 q 不是它的上層 → 0' 0 'UNREVIEWED-OK q（r）' "$skp"'prep q.d/x; echo q >q; skip q $L q'
  gate_case '放行的是問題檔再上一層的連結（連結本身也在子目錄內）：改指到壞檔仍要重新認可 → 4' 4 'UNRESOLVED r1-A-1 d/n/s/f:1' 'mkdir -p d/n/s e/s k/s; echo KEY=bad >d/n/s/f; echo KEY=bad >k/s/f; echo ok >e/s/f; echo 2 >a.txt; cap 1 A -- a.txt d/n/s/f >/dev/null; rvw 1 A DONE "finding=1|RED|new|secret|d/n/s/f:1" >/dev/null || exit 8; rm -r d/n; ln -s ../e d/n; L="a.txt d/n e/s/f k/s/f"; cap 2 A -- $L d/n/s/f >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|d/n/s/f" >/dev/null || exit 8; snp $L >/dev/null || exit 9; rm d/n; ln -s ../k d/n; [ "$(cat d/n/s/f)" = KEY=bad ] || exit 10; o=$("$CRGATE" snap --run $R --unreviewed d/n=r --msg-file "$M" -- $L 2>&1); rc=$?; echo "$o"; [[ $o != *UNREVIEWED\ * ]] || exit 6; exit $rc'
  gate_case '上層是連結，放行 x 不連帶略過結尾相同的 e/x → 4' 4 'UNRESOLVED r1-A-1 q.d/x:1' "$skp"'prep q.d/x; echo KEY=bad >e/x; more e/x; echo q >x; skip x $L x'
  gate_case '上層目錄名稱含空白：認可時是 symlink、之後移除 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 中 文/f:1' "$INN"'mkdir "中 文"; echo bad >"中 文/f"; reg "中 文/f"; rm -r "中 文"; ln -s nowhere "中 文"; acc "中 文/f" a.txt "中 文" "中 文/f"; snp a.txt "中 文" >/dev/null || exit 9; rm "中 文"; again a.txt; only a.txt'
  gate_case '上層目錄名稱含空白：認可時不存在、之後出現 symlink → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 中 文/f:1' "$INN"'mkdir e "中 文"; echo bad >"中 文/f"; reg "中 文/f"; rm -r "中 文"; acc "中 文/f" a.txt "中 文/f"; snp a.txt >/dev/null || exit 9; echo bad >e/f; ln -s e "中 文"; again a.txt "中 文" e/f; only a.txt "中 文" e/f'
  gate_case '檔名含空白的檔認可後變成目錄、其下的檔改壞 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 中 文:1' "$INN"'echo bad >"中 文"; reg "中 文"; rm "中 文"; mkdir "中 文"; echo ok >"中 文/k"; acc "中 文" a.txt "中 文"; snp a.txt "中 文/k" >/dev/null || exit 9; echo bad >"中 文/k"; again a.txt "中 文"; only a.txt "中 文/k"'
  gate_case '上層是連結，放行名為 * 的檔後來改了 → 0' 0 'UNREVIEWED-OK *（r）' "$skp"'prep q.d/x; echo q >"*"; skip "*" $L "*"'
  gate_case '認可時上層是兩層的一般目錄，之後外層改成 symlink、指到的檔是壞的 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 d/e/f:1' "$INN"'mkdir -p d/e g/e; echo k >d/e/k; echo bad >d/e/f; reg d/e/f; rm d/e/f; acc d/e/f a.txt d d/e/f; snp a.txt d >/dev/null || exit 9; rm -r d; echo bad >g/e/f; ln -s g d; [ "$(cat d/e/f)" = bad ] || exit 10; again a.txt d g; only a.txt d g'
  gate_case '上層改成連結、多筆 --unreviewed 的檔後來都改了，在子目錄執行 → 0' 0 'UNREVIEWED-OK q3（r3）' 'mkdir d; echo 1 >d/x; for q in q1 q2 q3; do echo q >"${q:?}"; done; git add .; gc -m d; echo 2 >d/x; cap 1 A -- d/x >/dev/null; rvw 1 A DONE "finding=1|RED|new|rule|d/x:1" >/dev/null || exit 8; mv d e; echo fixed >e/x; ln -s e d; cap 2 A -- d d/x e/x >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|d/x" >/dev/null || exit 8; for q in q1 q2 q3; do echo done >>"${q:?}"; done; mkdir s; cd s; "$CRGATE" snap --run $R --unreviewed ../q1=r1 --unreviewed ../q2=r2 --unreviewed ../q3=r3 --msg-file "$M" -- ../d ../d/x ../e/x ../q1 ../q2 ../q3'
  gate_case '上層是連結，放行的 n 只與問題檔中間某層目錄同名 → 0' 0 'UNREVIEWED-OK n（r）' 'mkdir -p d/n e; echo KEY=bad >d/n/f; echo ok >e/f; echo 2 >a.txt; cap 1 A -- a.txt d/n/f >/dev/null; rvw 1 A DONE "finding=1|RED|new|secret|d/n/f:1" >/dev/null || exit 8; rm -r d/n; ln -s ../e d/n; L="a.txt d/n e/f"; cap 2 A -- $L d/n/f >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|d/n/f" >/dev/null || exit 7; snp $L >/dev/null || exit 9; echo q >n; "$CRGATE" snap --run $R --unreviewed n=r --msg-file "$M" -- $L n'
  gate_case '上層是連結，放行名稱含空白的檔後來改了 → 0' 0 'UNREVIEWED-OK 空 白（r）' "$skp"'prep q.d/x; echo q >"空 白"; skip "空 白" $L "空 白"'
  gate_case '認可時上層是一般目錄，之後變成 submodule：不能只看那個檔不存在就放行 → 4' 4 'UNRESOLVED r1-A-1 d/n:1' 'mkdir d; echo 1 >d/k; git add d; gc -m d; gone d/n; cap 2 A -- a.txt d d/n >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|d/n" >/dev/null || exit 9; snp a.txt >/dev/null || exit 8; mv d "${M:?}.cp"; git rm -rq --cached d; git init -q d; (cd d && echo KEY >n && git add n && gc -m i); git add d 2>/dev/null; L="a.txt d d/k"; cap 3 A -- a.txt d >/dev/null 2>&1 || exit 7; cap 3 B --staged -- d/k >/dev/null 2>&1; rvw 3 A DONE >/dev/null || exit 6; "$CRGATE" snap --run $R --unreviewed d/k=r --msg-file "$M" -- a.txt d 2>/dev/null'
  gate_case '認可時上層是名稱以冒號開頭的 symlink，之後移除 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 :n/f:1' '{ mkdir ./:n; echo x >a.txt; echo bad >./:n/f; cap 1 A -- a.txt :n/f; rvw 1 A DONE "finding=1|RED|new|secret|:n/f:1"; rm ./:n/f; rmdir ./:n; ln -s nowhere ./:n; git --literal-pathspecs add :n; git commit -qm z; cap 2 A -- a.txt :n :n/f; rvw 2 A DONE "review=r1-A-1|accept|:n/f"; } >/dev/null || exit 9; rm ./:n; { cap 3 A -- a.txt :n; rvw 3 A DONE; } >/dev/null || exit 8; o=$(snp a.txt :n); rc=$?; echo "$o"; [[ $o != *UNREVIEWED* && $o != *MECHANICAL* ]] || exit 7; exit $rc'
  gate_case 'repo 用 sha256 物件格式：送審、登記、認可、提交都可用 → 0' 0 'CRGATE=' 'git init -q --object-format=sha256 s && cd s && echo 1 >a && git add a && gc -m i || exit 9; { echo 2 >a; cap 1 A -- a && rvw 1 A DONE "finding=1|RED|new|D1|a:1" && echo 3 >a && cap 2 A -- a && rvw 2 A DONE "review=r1-A-1|accept|a"; } >/dev/null || exit 8; snp a'
  gate_case '上層是連結，放行名稱較長的 e/x.md、e/x 不連帶略過 e/x、x → 都是 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 q.d/x:1' "$skp"'prep q.d/x; echo KEY=bad >e/x; more e/x; echo q >e/x.md; o=$(skip e/x.md $L); [ $? = 4 ] && [[ $o == *"UNRESOLVED r1-A-1 q.d/x:1"* ]] || { echo "$o" | sed "s/CRGATE=/X/; s/UNRES/X/"; exit 7; }; echo ok >e/x; echo ok >e/x.md; echo KEY=bad >x; { cap 4 A -- $L x && rvw 4 A DONE; } >/dev/null || exit 5; echo q >e/x; skip e/x $L x'
  gate_case '已消失並認可的檔，同目錄排最後的是連結：上層仍是一般目錄，別的檔照常可改 → 0' 0 'CRGATE=' 'mkdir d; echo 1 >d/k; ln -s k d/z; git add d; gc -m d; gone d/n; echo 2 >b.txt; cap 2 A -- a.txt b.txt d/n >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|d/n" >/dev/null || exit 9; echo 3 >b.txt; cap 3 A -- b.txt >/dev/null; rvw 3 A DONE >/dev/null || exit 8; snp a.txt b.txt'
  gate_case '認可依據有兩個檔、其中一個已消失且上層是連結（排在前面、後面各一次）：指到的檔改壞 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 n/f:1' "$INN$LNK"'old; ln -s e/k n; r=0; for x in "n/f a.txt" "a.txt n/f"; do set -- $x; r=$((r + 10)); echo ok >e/k/f; { cap $r A -- a.txt e n n/f && rvw $r A DONE "review=r1-A-1|accept|$1" "review=r1-A-1|accept|$2"; } >/dev/null || exit 9; snp a.txt e n >/dev/null || exit 8; echo bad >e/k/f; { cap $((r + 1)) A -- a.txt e n && rvw $((r + 1)) A DONE; } >/dev/null || exit 7; o=$(why n/f a.txt e n); [ $? = 4 ] && [[ $o == *"UNRESOLVED r1-A-1 n/f:1"* ]] || { echo "$x: $o" | sed "s/CRGATE=/X/; s/UNRES/X/"; exit 6; }; done; echo "$o"; exit 4'
  gate_case '認可時外層目錄是 symlink（問題檔在第二層），之後移除連結、指到的檔改壞 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 d/n/f:1' "$INN"'mkdir -p d/n e/n; echo bad >d/n/f; reg d/n/f; rm -r d; echo ok >e/n/f; ln -s e d; acc d/n/f a.txt d e d/n/f; snp a.txt d e >/dev/null || exit 9; rm d; echo bad >e/n/f; again a.txt d e; only a.txt e'
}

# 輪次、分組與紀錄
gate_rounds() {
  gate_case '兩組各自審完 → 0' 0 'CRGATE=' 'echo x>a.txt; echo x>b.txt; cap 1 A -- a.txt >/dev/null; cap 1 B -- b.txt >/dev/null; rev 1 A; rev 1 B; snp a.txt b.txt'
  gate_case '兩組只審完一組 → 4 且只列未審的' 4 'UNREVIEWED b.txt（第 1 輪 B 組未審完）' 'echo x>a.txt; echo x>b.txt; cap 1 A -- a.txt >/dev/null; cap 1 B -- b.txt >/dev/null; rev 1 A; o=$(snp a.txt b.txt); rc=$?; echo "$o"; [[ $o == *"UNREVIEWED a.txt"* ]] && exit 9; exit $rc'
  gate_case '同輪不同組路徑重疊 → 2' 2 '同一輪已有另一組送審此路徑: s/x' 'mkdir s; echo 1>s/x; echo 1>s/y; cap 1 A -- s >/dev/null; cap 1 B -- s/x; rc=$?; [ -e "$M.d1B" ] && exit 9; exit $rc'
  gate_case '同輪重疊：對方組的第一、中間、最後一個檔（現存或已消失）都擋' 0 '' 'echo 1 >n1; echo 1 >n2; echo 1 >n3; cap 1 A -- . >/dev/null; rm n1 n2 n3; cap 2 A -- n1 n2 n3 a.txt b.txt c.txt >/dev/null || exit 8; for f in n1 n2 n3 a.txt b.txt c.txt; do o=$(cap 2 B -- $f 2>&1); [ $? = 2 ] && [[ $o == *"同一輪已有另一組送審此路徑: $f" ]] || { echo "$f: $o"; exit 9; }; done'
  gate_case '不同輪可重疊 → 0' 0 'ROUND=2' 'echo x>a.txt; cap 1 A -- a.txt; cap 2 B -- a.txt'
  gate_case '同輪兩組的路徑只是前綴相同、不算重疊 → 0' 0 'GROUP=B' 'echo 1>a.txt.sh; cap 1 A -- a.txt.sh >/dev/null; echo x>a.txt; cap 1 B -- a.txt'
  gate_case '重複 round+group → 2' 2 '第 1 輪 A 組已送審過' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; mv "${M:?}.d1A" "${M:?}.old"; cap 1 A -- b.txt'
  gate_case '輪次與組名完整比對：第 1 輪與第 10 輪、A 組與 AB 組互不相干' 4 'UNREVIEWED a.txt（第 1 輪 A 組未審完）' 'echo x>a.txt; echo x>b.txt; cap 10 A -- c.txt >/dev/null; cap 1 A -- a.txt >/dev/null || exit 8; cap 1 AB -- b.txt >/dev/null || exit 8; rev 1 AB; echo y>a.txt; cap 11 A --delta-from 1 -- a.txt >/dev/null || exit 8; rev 11 A; rev 10 A; grep -qx -- "-x" "$M.d11A" || exit 7; cap 12 C --delta-from 1 -- a.txt 2>/dev/null && exit 6; echo x>a.txt; o=$(snp a.txt b.txt); rc=$?; echo "$o"; [[ $o != *b.txt* ]] || exit 9; exit $rc'
  gate_case '組名完整比對：同輪 BA 組審完不算 A 組審完 → 4' 4 'UNREVIEWED a.txt（第 1 輪 A 組未審完）' 'echo x >a.txt; echo x >b.txt; cap 11 A -- c.txt >/dev/null; for x in "2 A" "2 BA"; do cap 12 ${x#* } --delta-from ${x% *} -- a.txt 2>/dev/null && exit 9; done; cap 12 A --delta-from 1 -- a.txt 2>/dev/null && exit 7; cap 1 BA -- b.txt >/dev/null; cap 12 A --delta-from 1 -- a.txt 2>/dev/null && exit 5; cp "$M.d11A" "${M:?}.d1A"; (norec rvw 1 A DONE >/dev/null 2>&1); [ $? = 1 ] || exit 6; mv "${M:?}.d1A" "${M:?}.t"; cap 1 A -- a.txt >/dev/null || exit 8; rev 1 BA; snp a.txt b.txt'
  gate_case '路徑完整比對：a.txt 與 s/a.txt 同輪分兩組、下一輪同組，都審完 → 0' 0 'CRGATE=' 'mkdir s; echo q >s/a.txt; git add s; gc -m s; echo q2 >s/a.txt; echo x >a.txt; { cap 1 A -- s/a.txt && cap 1 B -- a.txt && cap 2 A -- a.txt s/a.txt; } >/dev/null || exit 8; mreg a.txt:1 >/dev/null; rvw 2 A DONE "review=m-1|accept|a.txt" >/dev/null || exit 9; snp a.txt s/a.txt'
  gate_case '超過 10 份送審紀錄：同輪重疊與認可依據都只看該份紀錄' 0 'GROUP=Z' 'echo x>a.txt; echo x>b.txt; cap 1 A -- b.txt >/dev/null; cap 90 A -- a.txt >/dev/null; for i in 2 3 4 5 6 7 8 9; do sed "1s/^capture 1 /capture $i /" "$G/captures/r1-A" >"${G:?}/captures/r${i:?}-A"; done; sed "1s/^capture 90 /capture 95 /" "$G/captures/r90-A" >"${G:?}/captures/r95-A"; cap 2 Z -- a.txt || exit; mreg a.txt:1 >/dev/null; cp "$M.d1A" "${M:?}.d2A"; o=$(rvw 2 A DONE "review=m-1|accept|a.txt" 2>&1); [ $? = 1 ] && [[ $o == *"不在本組送審路徑內: a.txt"* ]]'
  gate_case 'policy 變更 → 2' 2 'policy 不得變更' 'cap 1 A -- a.txt >/dev/null; P=basic; cap 2 A -- a.txt'
  gate_case '不同 repo 同 RUN_ID capture → 2' 2 'RUN_ID 已屬於另一個 repo' 'cap 1 A -- a.txt >/dev/null; git init -q o; cd o; echo 1>f; cap 2 A -- f'
  gate_case '另一個 repo 的路徑只是前綴相同 → 2' 2 'RUN_ID 已屬於另一個 repo' 'git init -q o; git init -q o2; echo 1 >o/f; echo 1 >o2/f; cd o2; cap 1 A -- f >/dev/null || exit 9; cd ../o; cap 2 A -- f'
  gate_case '不同 repo 同 RUN_ID snap → 2' 2 'RUN_ID 已屬於另一個 repo' 'cap 1 A -- a.txt >/dev/null; git init -q o; cd o; echo 1>f; snp f'
  gate_case '終審未完成（PARTIAL）不退回更早一次 → 4' 4 'UNREVIEWED a.txt（第 2 輪 A 組未審完）' 'echo x>a.txt; ok1 a.txt; cap 2 A -- a.txt >/dev/null; rev 2 A PARTIAL; snp a.txt'
  gate_case '終審沒有審完紀錄不退回更早一次 → 4' 4 'UNREVIEWED a.txt（第 2 輪 A 組未審完）' 'echo x>a.txt; ok1 a.txt; cap 2 A -- a.txt >/dev/null; snp a.txt'
  gate_case '輪次以數值比大小（10 > 9）→ 4' 4 'UNREVIEWED a.txt（第 10 輪 A 組未審完）' 'echo x>a.txt; cap 9 A -- a.txt >/dev/null; rev 9 A; cap 10 A -- a.txt >/dev/null; snp a.txt'
  gate_case '同組多筆審完紀錄以最後一筆為準 → 4' 4 '未審完' 'echo x>a.txt; ok1 a.txt; rev 1 A PARTIAL; snp a.txt'
  gate_case 'PARTIAL 後補 DONE → 0' 0 'CRGATE=' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rev 1 A PARTIAL; rev 1 A DONE; snp a.txt'
  gate_case '審完紀錄可帶 TAB 後的其他欄位 → 0' 0 'CRGATE=' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; printf "review 1 A DONE reviewer\tmore data\n" >>"${G:?}/reviews"; snp a.txt'
  gate_case 'delta 不算送審證據 → 4' 4 'UNREVIEWED a.txt（與第 1 輪 A 組' 'echo x>a.txt; ok1 a.txt; echo y>a.txt; cap 2 A --delta-from 1 -- a.txt >/dev/null; rev 2 A; snp a.txt'
  gate_case 'delta 的 diff 為上一輪 → 這次' 0 '-x' 'echo x>a.txt; cap 1 A -- a.txt; echo y>a.txt; cap 2 A --delta-from 1 -- a.txt; cat "$M.d2A"; grep -qx -- "+y" "$M.d2A" && ! grep -q a1 "$M.d2A"'
  gate_case 'delta 只比同組、指定輪不存在 → 2' 2 '第 1 輪沒有 B 組的送審紀錄' 'cap 1 A -- a.txt >/dev/null; cap 2 B --delta-from 1 -- a.txt'
  gate_case 'strict 不採計主控自審 → 4' 4 'strict 不採計' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rev 1 A DONE self; snp a.txt'
  gate_case 'basic 採計主控自審 → 0' 0 'CRGATE=' 'P=basic; echo x>a.txt; cap 1 A -- a.txt >/dev/null; rev 1 A DONE self; snp a.txt'
  gate_case '無關 commit 使 HEAD 前進 → 0' 0 'CRGATE=' 'echo x>a.txt; ok1 a.txt; echo z>b.txt; git add b.txt; git commit -qm o; snp a.txt'
  gate_case '同檔已被別人 commit 過 → 4' 4 'UNREVIEWED a.txt（送審後 HEAD 內的內容已變動）' 'echo x>a.txt; ok1 a.txt; echo z>a.txt; git commit -qam o; echo x>a.txt; snp a.txt'
  gate_case '送審後該檔在 HEAD 被別人刪除 → 4' 4 'UNREVIEWED a.txt（送審後 HEAD 內的內容已變動）' 'echo x>a.txt; ok1 a.txt; git rm -q --cached a.txt; git commit -qm o; snp a.txt'
  gate_case '送審時是新檔、之後別人先 commit 同名檔 → 4' 4 'UNREVIEWED n（送審後 HEAD 內的內容已變動）' 'echo x >n; ok1 n; echo other >n; git add n; git commit -qm o; echo x >n; snp n'
  gate_case '維度：送審後別人 commit 了 8 種變化（特殊檔名、三層、在三層子目錄執行、symlink、submodule、檔改目錄），逐一列出 → 4' 4 'UNREVIEWED z（送審後 HEAD 內的內容已變動）' "$DIM"'mkdir -p d/e/f; W="-m:=|[x]*"; for f in d/e/f/x "中 文" "$W" l s g; do echo 1 >"${f:?}"; done; git add .; gc -m z; b=$(git rev-parse HEAD); A=(a.txt d/e/f/x "中 文" "$W" l s g z); w() { for f in "${A[@]}"; do echo 5 >"${f:?}"; done; }; w; echo 5 >c.txt; ok1 "${A[@]}" c.txt; snp "${A[@]}" c.txt >/dev/null || exit 8
    echo 6 >a.txt; echo 6 >d/e/f/x; rm "中 文" l s g; git update-index --chmod=+x -- "$W"; echo 1 >"${W:?}"; ln -s a.txt l; sm s; mkdir g; echo 1 >g/x; echo 6 >z; git add -A -- a.txt d "中 文" l s g z 2>/dev/null; gc -m o; rm -r l s g; w; git rm -qr --cached g; gc -m p; o=$(cd d/e/f; snp "${A[@]/#/../../../}" ../../../c.txt 2>/dev/null); rc=$?; echo "$o"; same "$(grep "^UN" <<<"$o" | srt)" "$(printf "UNREVIEWED %s（送審後 HEAD 內的內容已變動）\n" "${A[@]}" | srt)"; exit $rc'
  gate_case '維度：commit 之後同一 run 續審：舊送審不算、認可仍有效；三層子目錄以別名、../../、./ 給也算同輪重疊 → 0' 0 'CRGATE=' 'ln -s "$(pwd -P)" "${M:?}.ln"; mkdir -p s/t/u; echo 1 >s/t/u/f; fixed; git add a.txt; gc -m z; echo x >b.txt; o=$(snp b.txt 2>/dev/null); [ $? = 4 ] && [[ $o != *UNRESOLVED* ]] || exit 9; echo z >a.txt; o=$(snp a.txt 2>/dev/null); [[ $o == *"UNREVIEWED a.txt（送審後 HEAD"* ]] || exit 8; echo y >a.txt; cap 3 A -- b.txt s/t/u/f >/dev/null; rvw 3 A DONE >/dev/null; cd s/t/u; for f in "$M.ln/b.txt" ../../../b.txt ./../../t/../../b.txt "$M.ln/s" f; do o=$(cap 3 B -- "$f" 2>&1); [ $? = 2 ] && [[ $o == *同一輪已有另一組送審此路徑* ]] || { echo "$f: $o"; exit 7; }; done; for i in 4 10; do cap $i A -- ../../../c.txt >/dev/null; done; snp ../../../b.txt f'
  gate_case 'policy 由 basic 改 strict → 2' 2 'policy 不得變更' 'P=basic; cap 1 A -- a.txt >/dev/null; P=strict; cap 2 A -- a.txt'
  gate_case '組名含底線與連字號：送審、登記、認可、忽略 → 0' 0 'CRGATE=' 'echo x >a.txt; g=in_dex-2; cap 1 $g -- a.txt >/dev/null || exit 9; rvw 1 $g DONE "finding=1|RED|new|D1|a.txt:1" "finding=2|RED|new|D1|a.txt:2" >/dev/null || exit 8; cap 12 $g -- a.txt >/dev/null; rvw 12 $g DONE "review=r1-$g-1|accept|a.txt" "finding=12|IMPORTANT|new|-|a.txt:2" >/dev/null || exit 7; wv user r1-$g-2 r >/dev/null || exit 6; wv user r12-$g-12 r >/dev/null || exit 5; snp a.txt'
  gate_case '送審刪除並 commit 後，同一 run 又新增同名檔、審完 → 0' 0 'CRGATE=' 'rm a.txt; ok1 a.txt; snp a.txt >/dev/null || exit 9; git rm -q --cached a.txt; gc -m d; echo new >a.txt; cap 2 A -- a.txt >/dev/null; rvw 2 A DONE >/dev/null || exit 8; snp a.txt'
  gate_case '同輪兩組都送審同一個現存、名稱含空白的檔 → 2' 2 '同一輪已有另一組送審此路徑: 中 文' 'echo 1 >"中 文"; cap 1 A -- "中 文" >/dev/null; cap 1 B -- "中 文"'
  gate_case '只送審過空目錄（紀錄內沒有任何檔）：登記、審完、自審、再送審都照常 → 0' 0 'CRGATE=' 'P=basic; mkdir e; echo x >a.txt; cap 1 A -- e >/dev/null || exit 9; mkdir x; echo 1 >x/y; mreg a.txt:1 >/dev/null && (mreg x/y:1 >/dev/null) && wv user m-2 r >/dev/null || exit 8; rvw 1 A DONE "finding=1|GENERAL|new|-|a.txt:1" >/dev/null || exit 7; o=$(sub 1 A "$M.r1A" 2>&1); [[ $o == *同一份報告已用過* ]] || exit 6; cap 2 A -- e >/dev/null || exit 5; o=$(slf 2 A 2>&1) && [ "$(wc -l <<<"$o" | xargs)" = 2 ] || { echo "$o"; exit 4; }; o=$(snp a.txt 2>&1); [ $? = 4 ] && [[ $o == *"UNREVIEWED a.txt（沒有完整送審過）"*"UNRESOLVED m-1 a.txt:1"* ]] || { echo "$o"; exit 3; }; cap 3 A -- a.txt >/dev/null; rvw 3 A DONE "review=m-1|accept|a.txt" >/dev/null || exit 2; snp a.txt'
  gate_case '檔名含 TAB：只登記過問題的檔刪除後仍認得；同輪另一組給同一個檔 → 2' 2 '同一輪已有另一組送審此路徑: t	x	y' 'f=$(printf "t\tx\ty"); g=$(printf "u\tx\ty"); echo 1 >"${f:?}"; echo 1 >"${g:?}"; cap 1 A -- a.txt "$g" >/dev/null; mreg "$f:1" >/dev/null || exit 9; rm "${f:?}" "${g:?}"; o=$(cap 2 A -- "$f" "$g") || exit 8; [ "$(sed 1d <<<"$o")" = "$(printf "GONE %s\n" "$f" "$g")" ] || { echo "$o"; exit 7; }; echo 1 >"${f:?}"; cap 3 A -- "$f" >/dev/null || exit 6; cap 3 B -- a.txt "$f"'
  gate_case '清單內的檔都沒有變更（bash 3.2 的空陣列）：照常核對並放行 → 0' 0 'CRGATE=' 'ok1 a.txt; snp a.txt b.txt'
  gate_case '完整送審還沒審完、之後又有增量送審：指出沒審完的是完整那一輪 → 4' 4 'UNREVIEWED a.txt（第 1 輪 A 組未審完）' 'echo x >a.txt; { cap 1 A -- a.txt; cap 2 A --delta-from 1 -- a.txt; } >/dev/null || exit 9; snp a.txt'
  gate_case '較短的輪次、組名、檔名不算較長的那一個：第 1 輪對 10、11 輪，A 組對 AB、BA 組，a.txt 對 a.txt.sh、s/a.txt → 4' 4 'UNREVIEWED a.txt（第 13 輪 BA 組未審完）' 'mkdir s; for f in a.txt a.txt.sh s/a.txt; do echo x >${f:?}; done; cap 1 A -- a.txt >/dev/null; cap 1 B -- a.txt.sh s/a.txt >/dev/null || exit 9; rvw 1 A DONE >/dev/null || exit 8; echo y >a.txt; t() { local o; cap $1 $2 -- a.txt >/dev/null || exit 7; o=$(snp a.txt 2>/dev/null); [ $? = 4 ] && [ "$o" = "UNREVIEWED a.txt（第 $1 輪 $2 組未審完）" ] || { echo "$1 $2: $o" | sed "s/CRGATE=/X/; s/13 輪/X/"; exit 6; }; }; t 10 A; t 11 A; for x in "12 AB" "13 BA"; do cap ${x% *} A -- b.txt >/dev/null && rev ${x% *} A || exit 5; t $x; done; for x in "20 AB 1" "20 BA 1" "20 A 100" "20 A 21"; do set -- $x; o=$(cap $1 $2 --delta-from $3 -- a.txt 2>&1); [ $? = 2 ] && [[ $o == *"第 $3 輪沒有 $2 組的送審紀錄" ]] || { echo "$x: $o"; exit 4; }; done; snp a.txt'
  gate_case '另一個 repo 的路徑較長、開頭或結尾相同 → 2' 2 'RUN_ID 已屬於另一個 repo' 'git init -q o; git init -q o2; echo 1 >o/f; echo 1 >o2/f; cd o; cap 1 A -- f >/dev/null || exit 9; t=$(pwd -P); mkdir -p "$M.cp/repo=$(dirname "$t")"; git init -q "$M.cp/repo=$t"; cd "$M.cp/repo=$t"; echo 1 >f; o=$(cap 2 A -- f 2>&1); [ $? = 2 ] && [[ $o == *"RUN_ID 已屬於另一個 repo: $t" ]] || { echo "$o" | sed s/RUN_ID/X/; exit 8; }; cd "$t/../o2"; cap 3 A -- f'
  gate_case '送審 12 筆：第 11 號（第 9 輪）不混用 1 號（第 10 輪）的檔：不能當依據，同輪另一組也不算重疊 → 0' 0 'GROUP=B' 'export LC_ALL=C; for i in 1 2 3 4 5 6 7 8 9 11 12; do cap $i A -- c.txt >/dev/null; done; cap 10 A -- b.txt >/dev/null; mreg b.txt:1 >/dev/null; [ "$(ls "$G/captures" | sed -n "2p;12p" | xargs)" = "r10-A r9-A" ] || exit 9; o=$(norec rvw 9 A DONE "review=m-1|accept|b.txt" 2>&1); [ $? = 1 ] && [[ $o == *"不在本組送審路徑內: b.txt" ]] || { echo "$o"; exit 8; }; cap 9 B -- b.txt'
  gate_case '同輪三組：與第二組重疊也擋；同輪另一組排在前面時，仍找得到本組的上一輪 → 2' 2 '同一輪已有另一組送審此路徑: b.txt' 'cap 9 B -- b.txt >/dev/null; cap 10 A -- a.txt >/dev/null; cap 10 B --delta-from 9 -- b.txt >/dev/null || exit 9; cap 10 C -- b.txt'
}

# 路徑、diff 內容、--out、--unreviewed
gate_paths() {
  gate_case '子目錄執行：紀錄存相對 toplevel 的路徑 → 0' 0 'CRGATE=' 'mkdir s; echo 1>s/x; echo x>a.txt; cd s; ok1 x ../a.txt; grep -q "	s/x$" "$G/captures/r1-A" && grep -q "	a.txt$" "$G/captures/r1-A" || exit 9; cd ..; snp s/x a.txt'
  gate_case '子目錄執行：--out 以 cwd 解讀' 0 '' 'mkdir s; cd s; "$CRGATE" capture --run $R --round 1 --group A --policy basic --out o.diff -- ../a.txt && [ -f o.diff ] && grep -q "/s/o.diff$" "$G/captures/r1-A"'
  gate_case '無 HEAD：送審後 → 0' 0 'CRGATE=' 'git update-ref -d HEAD; git rm -qr --cached .; ok1 a.txt; grep -qx "+a1" "$M.d1A" || exit 9; snp a.txt'
  gate_case '無 HEAD：審後被改 → 4' 4 'UNREVIEWED a.txt（與第 1 輪' 'git update-ref -d HEAD; git rm -qr --cached .; ok1 a.txt; echo x>a.txt; snp a.txt'
  gate_case '中文與空白檔名 → 0，diff 內檔名不跳脫' 0 'CRGATE=' 'echo 1>"中 文.txt"; ok1 "中 文.txt"; grep -q "中 文.txt" "$M.d1A" || exit 9; snp "中 文.txt"'
  gate_case '中文與空白檔名審後被改 → 4' 4 'UNREVIEWED 中 文.txt（與第 1 輪' 'echo 1>"中 文.txt"; ok1 "中 文.txt"; echo 2>"中 文.txt"; snp "中 文.txt"'
  gate_case '檔名含 TAB：照常送審，但 crcheck 查不到 → 4' 4 '或控制字元的檔名: t' 'f=$(printf "t\tb\t.x"); echo 1>"${f:?}"; ok1 "$f"; o=$(snp "$f"); rc=$?; echo "$o"; [[ $o != *UNREVIEWED* ]] || exit 9; exit $rc'
  gate_case '方括號路徑不涵蓋 a.txt' 4 'UNREVIEWED a.txt（沒有完整送審過）' 'echo 1>"[ab].txt"; echo x>a.txt; ok1 "[ab].txt"; snp "[ab].txt" a.txt'
  # 比對時右側少了引號，檔名會被當成萬用字元樣式：以下各案都有「樣式相符、但不是同一個」的檔名、路徑或編號
  gate_case '--unreviewed 只放行 a.txt，[ab].txt 不連帶放行 → 4' 4 'UNREVIEWED [ab].txt（沒有完整送審過）' 'echo x >a.txt; echo x >"[ab].txt"; "$CRGATE" snap --run $R --unreviewed a.txt=r --msg-file "$M" -- a.txt "[ab].txt"'
  gate_case 'a.txt 與 [ab].txt 同輪分兩組、下一輪同組，都審完並認可 → 0' 0 'CRGATE=' 'echo x >a.txt; echo y >"[ab].txt"; { cap 1 A -- a.txt && cap 1 B -- "[ab].txt" && mreg "[ab].txt:1" && cap 2 A -- a.txt "[ab].txt" && rvw 2 A DONE "review=m-1|accept|[ab].txt"; } >/dev/null || exit 8; snp a.txt "[ab].txt"'
  gate_case '只有 a.txt 時，[ab].txt 不算送審過、登記過、可當依據，也不能放行' 0 '' 't() { local rc=$1 w=$2 o; shift 2; o=$("$@" 2>&1); [ $? = $rc ] && [[ $o == *"$w"* ]] || { echo "$*: $o"; exit 9; }; }; echo x >a.txt; mkdir a; echo 1 >a/x; cap 1 A -- a.txt >/dev/null; mreg b.txt:1 >/dev/null
    t 2 "git add（暫存 index）失敗" cap 2 A -- "[ab].txt"; t 2 從未送審過 cap 2 A --staged -- "[ab].txt"; t 1 都沒有這個檔 mreg "[ab].txt:1"; t 2 "不在提交清單的變更內" "$CRGATE" snap --run $R --unreviewed "[ab]=r" --msg-file "$M" -- a
    echo 1 >"[ab].txt"; mreg "[ab].txt:1" >/dev/null || exit 8; cap 2 B -- a.txt b.txt >/dev/null; t 1 "不在本組送審路徑內: [ab].txt" rvw 2 B DONE "review=m-2|accept|[ab].txt"; t 1 "沒有包含問題所在的檔: [ab].txt" rvw 2 B DONE "review=m-2|accept|a.txt"'
  gate_case 'repo 路徑與 submodule 名稱含萬用字元：照常送審、登記' 0 'CRGATE=' 'mkdir "[r]"; cd "[r]"; git init -q .; mkdir d sub; ln -s d l; for f in a d/x sub/f; do echo 1 >${f:?}; done; git init -q "s?b"; (cd "s?b" && gc --allow-empty -m i); git add "s?b" 2>/dev/null; cap 1 A -- a d/x l >/dev/null || exit 9; mreg sub/f:1 || exit 7; o=$(mreg l/x:1 2>&1); [[ $o == *"須寫 d/x）"* ]] || { echo "$o"; exit 6; }; wv user m-1 r >/dev/null; rvw 1 A DONE >/dev/null || exit 5; git rm -q --cached -f "s?b"; echo 1 >n; cap 2 N -- n >/dev/null; rm n; [[ $(cap 3 N --delta-from 2 -- "$PWD") == *"GONE n" ]] || exit 4; "$CRGATE" snap --run $R --unreviewed "$(pwd -P)/a=r" --msg-file "$M" -- a d/x l'
  gate_case '參數含萬用字元：編號、輪次、組名、上一輪都只認完全相同的' 0 '' 't() { local rc=$1 w=$2 o; shift 2; o=$(norec "$@" 2>&1); [ $? = $rc ] && [[ $o == *"$w"* ]] || { echo "$*: $o"; exit 9; }; }; P=basic; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; mreg a.txt:1 >/dev/null; t 1 "沒有這個編號: m-?" wv user "m-?" r; t 1 "不存在的編號: m-?" slf 1 A --accept "m-?=a.txt"; t 1 "沒有第 ? 輪 A 組" slf "?" A; t 1 "沒有第 1 輪 ? 組" slf 1 "?"; t 2 "第 ? 輪沒有 A 組的送審紀錄" cap 2 A --delta-from "?" -- a.txt'
  gate_case '標為二進位或舊版含 NUL 的方括號檔名：不影響名稱相近的檔，內容都剛好送出一次（根目錄與子目錄）' 0 '' 'mkdir s; cd s; printf "x\0y" >"[zy]"; cp "[zy]" ./:n; echo 1 >z; echo 1 >a; git add -A .; gc -m z; printf "\\[ab\\] -diff\n" >>../.git/info/attributes; echo SEE1 >"[zy]"; echo SEE2 >z; echo SEE3 >"[ab]"; echo SEE4 >a; echo SEE5 >./:n; r=0; for p in . s; do r=$((r + 1)); cap $r A -- $p >/dev/null || exit 8; for w in 1 2 3 4 5; do [ "$(grep -ac "^+SEE$w\$" "$M.d${r}A")" -eq 1 ] || { cat "$M.d${r}A"; exit 9; }; done; ! grep -aq "^Binary" "$M.d${r}A" || exit 7; cd ..; done'
  gate_case 'capture 路徑含換行 → 2' 2 '檔名含換行' 'cap 1 A --staged -- "$(printf "n\nl")"'
  gate_case 'capture 目錄內檔名含換行 → 2' 2 '檔名含換行' 'mkdir s; echo 1>"s/$(printf "n\nl")"; cap 1 A -- s'
  gate_case 'snap --run 新檔名含換行 → 2' 2 '檔名含換行' 'f=$(printf "n\nl"); echo 1>"${f:?}"; snp "$f"'
  gate_case '--out 已存在 → 2 且不覆寫' 2 '不覆寫' 'echo keep>"${M:?}.d1A"; cap 1 A -- a.txt; rc=$?; [ "$(cat "$M.d1A")" = keep ] && [ ! -e "$G/captures/r1-A" ] || exit 9; exit $rc'
  gate_case '--out 是失效的 symlink → 2' 2 '不覆寫' 'ln -s "$M.none" "${M:?}.d1A"; cap 1 A -- a.txt'
  gate_case 'DIFF 等於 diff 檔的 sha256' 0 '' 'echo x>a.txt; o=$(cap 1 A -- a.txt); echo "$o"; [ "$o" = "RUN=$R ROUND=1 GROUP=A DIFF=$(sha_file "$M.d1A")" ]'
  gate_case 'capture 不改動真實 index 與工作樹' 0 '' 'echo x>a.txt; echo n>n; git add b.txt; b=$(git ls-files -s; git status --porcelain); cap 1 A -- a.txt n >/dev/null || exit 9; cap 1 B --staged -- b.txt >/dev/null || exit 9; [ "$b" = "$(git ls-files -s; git status --porcelain)" ]'
  gate_case '使用者 git 設定不影響 diff' 0 '' 'printf "f1\n1\n2\n3\n\n4\n5\n">c.txt; gc -m c c.txt; printf "f1\n1\n2\n3\n\nX\n5\n">c.txt; echo x>a.txt; git mv b.txt "中.txt"; cap 1 A -- a.txt b.txt c.txt "中.txt" >/dev/null
    git config diff.noprefix true; git config color.ui always; git config diff.external /bin/false; git config diff.renames copies; git config diff.context 0; git config diff.suppressBlankEmpty true; printf "中.txt\nc.txt\n">"${M:?}.order"; git config diff.orderFile "$M.order"; git config core.abbrev 5; git config diff.mnemonicPrefix true; git config core.quotePath true
    printf "*.txt -diff\nc.txt diff=z\n">"${M:?}.attr"; git config diff.z.xfuncname "^(f.*)\$"; git config core.attributesFile "$M.attr"
    GIT_DIFF_OPTS=-u0 GIT_EXTERNAL_DIFF=/bin/false cap 2 A -- a.txt b.txt c.txt "中.txt" >/dev/null || exit 8; cmp "$M.d1A" "$M.d2A" && grep -q "^diff --git a/a.txt b/a.txt" "$M.d1A"'
  gate_case '--unreviewed 合法放行 → 0 且印 UNREVIEWED-OK' 0 'UNREVIEWED-OK q.md（佇列檔=不審）' 'echo x>a.txt; echo q>q.md; ok1 a.txt; o=$("$CRGATE" snap --run $R --unreviewed "q.md=佇列檔=不審" --msg-file "$M" -- a.txt q.md) || exit; echo "$o"; [[ $o == *CRGATE=* ]]'
  gate_case '--unreviewed 只放行指定的檔 → 4' 4 'UNREVIEWED a.txt（' 'echo x>a.txt; echo q>q.md; "$CRGATE" snap --run $R --unreviewed q.md=r --msg-file "$M" -- a.txt q.md'
  gate_case '--unreviewed 只放行 s/a.txt，結尾相同的 a.txt 不連帶放行 → 4' 4 'UNREVIEWED a.txt（沒有完整送審過）' 'mkdir s; echo q >s/a.txt; echo x >a.txt; "$CRGATE" snap --run $R --unreviewed s/a.txt=r --msg-file "$M" -- a.txt s/a.txt'
  gate_case '--unreviewed 完整比對路徑：q.md 不連帶放行 q.md.sh → 4' 4 'UNREVIEWED q.md.sh（' 'echo q>q.md; echo q>q.md.sh; "$CRGATE" snap --run $R --unreviewed q.md=r --msg-file "$M" -- q.md q.md.sh'
  gate_case '--unreviewed 多筆都採計並都印出；q.md.sh 不連帶放行 q.md → 4' 4 'UNREVIEWED q.md（' 'echo q>q.md; echo q>q.md.sh; echo x>a.txt; s() { "$CRGATE" snap --run $R --unreviewed q.md.sh=r1 --unreviewed a.txt=r2 "$@"; }; s --msg-file "$M" -- q.md q.md.sh a.txt; rc=$?; o=$(s --unreviewed q.md=r3 --msg-file "$M" -- q.md q.md.sh a.txt) || exit 9; [ "$(grep -c "^UNREVIEWED-OK" <<<"$o")" -eq 3 ] || exit 8; exit $rc'
  gate_case '--unreviewed 路徑只是某個變更的前綴 → 2' 2 '不在提交清單的變更內' 'echo q>q.md; "$CRGATE" snap --run $R --unreviewed q=r --msg-file "$M" -- q.md'
  gate_case '--unreviewed 以 cwd 解讀相對路徑 → 0' 0 'UNREVIEWED-OK s/q（r）' 'mkdir -p s/t; echo q>s/q; cd s/t; "$CRGATE" snap --run $R --unreviewed ./../q=r --msg-file "$M" -- ../q'
  gate_case '--unreviewed 不在提交清單 → 2' 2 '不在提交清單的變更內' 'echo x>a.txt; echo x>b.txt; ok1 a.txt; "$CRGATE" snap --run $R --unreviewed b.txt=r --msg-file "$M" -- a.txt'
  gate_case '--unreviewed 只與某個變更的結尾相同 → 2' 2 '不在提交清單的變更內' 'mkdir s; echo x>s/a.txt; "$CRGATE" snap --run $R --unreviewed a.txt=r --msg-file "$M" -- s/a.txt'
  gate_case '--unreviewed 是目錄 → 2' 2 '不得是目錄' 'mkdir s; echo 1>s/x; "$CRGATE" snap --run $R --unreviewed s=r --msg-file "$M" -- s'
  gate_case '--unreviewed 是萬用字元 → 2' 2 '不接受萬用字元' 'echo x>a.txt; "$CRGATE" snap --run $R --unreviewed "*.txt=r" --msg-file "$M" -- a.txt'
  gate_case '--unreviewed 路徑在 repo 外 → 2' 2 '--unreviewed 路徑無效' 'echo x>a.txt; "$CRGATE" snap --run $R --unreviewed ../a.txt=r --msg-file "$M" -- a.txt'
  gate_case '--unreviewed 絕對路徑在 repo 外 → 2' 2 '--unreviewed 路徑無效' 'echo x>a.txt; "$CRGATE" snap --run $R --unreviewed /etc/hosts=r --msg-file "$M" -- a.txt'
  gate_case '--unreviewed 絕對路徑在 repo 內 → 0' 0 'UNREVIEWED-OK a.txt（r）' 'echo x>a.txt; "$CRGATE" snap --run $R --unreviewed "$(git rev-parse --show-toplevel)/a.txt=r" --msg-file "$M" -- a.txt'
  gate_case '--unreviewed 取不到 cwd 位置 → 2' 2 '無法取得目前目錄' 'echo x>a.txt; fake git "*--show-prefix*"; "$CRGATE" snap --run $R --unreviewed a.txt=r --msg-file "$M" -- a.txt'
  gate_case '--unreviewed 缺理由 → 2' 2 '格式須為' 'echo x>a.txt; "$CRGATE" snap --run $R --unreviewed a.txt= --msg-file "$M" -- a.txt'
  gate_case '--unreviewed 未帶 --run → 2' 2 '只能與 --run 併用' 'echo x>a.txt; "$CRGATE" snap --unreviewed a.txt=r --msg-file "$M" -- a.txt'
  gate_case '--unreviewed 在三層子目錄用 ../ 只放行上一層的檔 → 4' 4 'UNREVIEWED s/q（沒有完整送審過）' 'mkdir -p s/t/u; echo 1 >s/q; echo 1 >s/t/q; cd s/t/u; o=$("$CRGATE" snap --run $R --unreviewed ../q=r --msg-file "$M" -- ../q ../../q 2>/dev/null); rc=$?; echo "$o"; [[ $o != *"UNREVIEWED s/t/q"* ]] || exit 9; exit $rc'
  gate_case '維度：--unreviewed 放行 11 種檔（刪除、權限、symlink、submodule、目錄下、特殊檔名、經別名、../../），重複給的也收 → 0；拿掉第一、中間、最後一個 → 只列這三個' 0 '' "$DIM"'ln -s "$(pwd -P)" "${M:?}.ln"; mkdir -p s/t/u s/a.txt; sm sub; q=$(printf "\47"); for f in "p:q|r" "*" "?" -x "中 文" "it${q}s" s/t/u/n s/a.txt/k; do echo 1 >"${f:?}"; done; ln -s a.txt l; rm b.txt; chmod +x c.txt; cd s/t/u
    A=(../../../b.txt ../../../c.txt ../../../l "$M.ln/sub" "$M.ln/s/t/u/n" "../../../p:q|r" "../../../*" "../../../?" ../../../-x "../../../中 文" "../../../it${q}s" ../../a.txt/k); go() { local i a=(); for ((i = 0; i < ${#A[@]}; i++)); do [[ " $1 " == *" $i "* ]] || a+=(--unreviewed "${A[i]}=理=由$i"); done; o=$("$CRGATE" snap --run $R "${a[@]}" --unreviewed ./n=again --msg-file "$M" -- "${A[@]}" 2>/dev/null); rc=$?; }
    go 99; same "$rc" 0; same "$(sed -n "s/^UNREVIEWED-OK //p" <<<"$o")" "$(printf "%s\n" "b.txt（理=由0）" "c.txt（理=由1）" "l（理=由2）" "sub（理=由3）" "s/t/u/n（理=由4）" "p:q|r（理=由5）" "*（理=由6）" "?（理=由7）" "-x（理=由8）" "中 文（理=由9）" "it${q}s（理=由10）" "s/a.txt/k（理=由11）" "s/t/u/n（again）")"; go "0 6 11"; same "$rc" 4; same "$(grep "^UNREV.*（沒" <<<"$o" | srt)" "$(printf "UNREVIEWED %s（沒有完整送審過）\n" "*" b.txt s/a.txt/k)"'
  gate_case '--unreviewed 的別名指到 repo 外、別名本身、循環的連結 → 2' 2 '--unreviewed 路徑無效' 'echo x >a.txt; mkdir "$M.cp"; ln -s "$M.cp" "${M:?}.ln"; ln -s "$M.t" "${M:?}.t"; ln -s "$(pwd -P)" "${M:?}.u"; for f in "$M.t/a.txt" "$M.u" "$M.u/../a.txt" "$M.ln/a.txt"; do "$CRGATE" snap --run $R --unreviewed "$f=r" --msg-file "$M" -- a.txt; [ $? = 2 ] || exit 9; done; exit 2'
  gate_case '--unreviewed 指到「原為檔案、現在是目錄」的路徑 → 2' 2 '--unreviewed 不得是目錄: a.txt' 'rm a.txt; mkdir a.txt; echo x >a.txt/k; echo x >a.txt/z; "$CRGATE" snap --run $R --unreviewed a.txt=r --msg-file "$M" -- a.txt a.txt/k a.txt/z'

  # dir：d 原為目錄（只有 d/x），已刪掉，由各案改放別的東西
  local dir='mkdir d; echo 1 >d/x; git add d; gc -m d; rm -r d; echo 2 >b.txt; ok1 b.txt; go() { "$CRGATE" snap --run $R --unreviewed d=r --unreviewed d/x=r --msg-file "$M" -- b.txt d d/x; }; '
  gate_case '--unreviewed 原為目錄、改成 symlink → 0' 0 'UNREVIEWED-OK d（r）' "$dir"'ln -s a.txt d; go'
  gate_case '--unreviewed 原為目錄、改成一般檔 → 0' 0 'UNREVIEWED-OK d（r）' "$dir"'echo new >d; go'
  gate_case '--unreviewed 原為目錄、改成 submodule → 0' 0 'UNREVIEWED-OK d（r）' "$dir"'git rm -rq --cached d; git init -q d; (cd d; gc --allow-empty -m i); go'
  gate_case '--unreviewed 是整個刪掉的目錄 → 2' 2 '--unreviewed 不得是目錄: d' "$dir"'"$CRGATE" snap --run $R --unreviewed d=r --msg-file "$M" -- b.txt d/x'
  gate_case '放行的是問題檔上層、由目錄改成的連結：改指到壞檔仍要重新認可 → 4' 4 'UNRESOLVED r1-A-1 d/x:1' 'mkdir d e k; echo 1 >d/x; git add d; gc -m d; echo KEY=bad >d/x; echo KEY=bad >k/x; echo ok >e/x; { cap 1 A -- d/x; rvw 1 A DONE "finding=1|RED|new|secret|d/x:1"; } >/dev/null || exit 8; rm -r d; ln -s e d; { cap 2 A -- d d/x e/x k/x; rvw 2 A DONE "review=r1-A-1|accept|d/x"; } >/dev/null || exit 8; snp d d/x e/x k/x >/dev/null || exit 9; rm d; ln -s k d; o=$("$CRGATE" snap --run $R --unreviewed d=r --msg-file "$M" -- d d/x e/x k/x 2>&1); rc=$?; echo "$o"; [[ $o != *UNREVIEWED\ * ]] || exit 6; exit $rc'
  gate_case '--unreviewed 放行的檔與別的目錄開頭或結尾相同 → 0' 0 'UNREVIEWED-OK n（r）' 'mkdir -p nn s/n; echo 1 >nn/x; echo 1 >s/n/x; echo q >n; ok1 nn s; "$CRGATE" snap --run $R --unreviewed n=r --msg-file "$M" -- n nn s'
  gate_case '標為二進位、舊版含 NUL 的檔名含空白：內容都剛好送出一次 → 0' 0 '' 'printf "x\\0y" >"空 白"; echo 1 >"中 文"; git add .; gc -m z; printf "中?文 -diff\\n" >>.git/info/attributes; echo SEE1 >"空 白"; echo SEE2 >"中 文"; echo SEE3 >a.txt; cap 1 A -- . >/dev/null || exit 8; for w in 1 2 3; do [ "$(grep -ac "^+SEE$w\$" "$M.d1A")" -eq 1 ] || { cat "$M.d1A"; exit 9; }; done; ! grep -aq "^Binary" "$M.d1A" && [ "$(tr -dc "\000" <"$M.d1A" | wc -c)" -eq 0 ]'
  gate_case '刪除標為二進位的文字檔與含 NUL 的檔、名稱都含空白：前者送出內容、後者印 BINARY → 0' 0 '' 'printf "x\\0y" >"空 白"; echo OLD >"中 文"; git add .; gc -m z; printf "中?文 -diff\\n" >>.git/info/attributes; rm "空 白" "中 文"; o=$(cap 1 A -- .) || exit 8; [ "$(sed 1d <<<"$o")" = "BINARY 空 白" ] && grep -qx -- "-OLD" "$M.d1A"'
  gate_case '檔名首尾是空白、含 TAB 與反斜線：報告、認可、忽略、放行、已消失都對得到同一個檔 → 0' 0 'CRGATE=' "$DIM"'t=$(printf "\t"); a=" a\\n${t}b "; k=" k "; echo 1 >"${a:?}"; echo 1 >"${k:?}"; { cap 1 A -- "$a" "$k" && rvw 1 A DONE "finding=1|RED|new|D1|$a:1" "finding=2|RED|new|D1|$k:2" "finding=3|RED|existing|D1|$a:3"; } >"${M:?}.o" || exit 9; same "$(tail -n 3 "$M.o")" "$(printf "FINDING r1-A-%s:%s\n" "1 RED new D1 $a" 1 "2 RED new D1 $k" 2 "3 RED existing D1 $a" 3)"
    same "$(wv existing r1-A-3 " x\\n${t}y ")" "WAIVED r1-A-3（existing： x\\n${t}y ）"; rm "${a:?}"; echo 2 >"${k:?}"; same "$(cap 2 A -- "$a" "$k" | sed 1d)" "GONE $a"; rvw 2 A DONE "review=r1-A-1|accept|$a" "review=r1-A-2|accept|$k" >/dev/null || exit 8; o=$(snp "$k") || { echo "$o"; exit 7; }; same "$(sed "1,2d; /^CRCHECK-OVERRIDE/d" <<<"$o")" "WAIVED r1-A-3 $a:3（existing： x\\n${t}y ）"; echo "$o"
    echo 3 >"${a:?}"; o=$(snp "$a" "$k" 2>/dev/null); [ $? = 4 ] || exit 6; same "$o" "$(printf "%s\n" "UNREVIEWED ${a}（與第 2 輪 A 組送審的內容不同）" "UNRESOLVED r1-A-1 $a:1" "MECHANICAL crcheck（無法檢查含雙引號、反斜線或控制字元的檔名: ${a}）")"'
  gate_case '檔名含 TAB 與反斜線、是二進位：主控自審印 BINARY 與 SELF-NEW；刪掉後可放行不審 → 0' 0 '' "$DIM"'P=basic; t=$(printf "\t"); a=" a\\n${t}b "; echo x >a.txt; ok1 a.txt; printf "x\\0y" >"${a:?}"; same "$(cap 2 A -- "$a" | sed 1d)" "BINARY $a"; same "$(slf 2 A | sed 1d)" "$(printf "%s\n" "主控自審 第 2 輪 A 組" "SELF-NEW $a")"; git add .; gc -m z; mkdir d; echo 1 >"d/${a:?}"; git add .; gc -m y; rm -r d; echo 1 >d; o=$("$CRGATE" snap --run $R --unreviewed "d=r" --unreviewed "d/$a= r${t}=x " --msg-file "$M" -- d "d/$a") || { echo "$o"; exit 9; }; same "$(sed "1,2d; /^CRCHECK-OVERRIDE/d" <<<"$o")" "$(printf "%s\n" "UNREVIEWED-OK d（r）" "UNREVIEWED-OK d/${a}（ r${t}=x ）")"'
  gate_case 'repo 路徑首尾是空白、含反斜線，檔名以 .. 開頭或結尾；--out 與報告都給相對路徑，換目錄後仍讀得到 → 0' 0 'CRGATE=' 'mkdir "$M.cp"; d="$M.cp/ r\\n "; cp -Rp . "${d:?}"; cd "$d" || exit 9; mkdir -p s/..x s/.y s/z.. ... w; echo w/ >>.git/info/exclude; N=(s/..x/..a s/.y/.b s/z../c.. .../d); for f in "${N[@]}"; do echo 1 >"${f:?}"; done; cd w; q=$(printf " o\\\\n\t "); "$CRGATE" capture --run $R --round 1 --group A --policy strict --out "./$q" -- .. >/dev/null || exit 8; cp "$q" "${M:?}.d1A"; i=0; set --; for f in "${N[@]}"; do i=$((i + 1)); set -- "$@" "finding=$i|RED|new|D1|$f:1"; done; mk "r$q" 1 A DONE "$@"; o=$(sub 1 A "./r$q" 2>&1) || { echo "$o"; exit 7; }; o=$(sub 1 A "./r$q" 2>&1); [[ $o == *同一份報告已用過* ]] || { echo "$o"; exit 2; }; cd ..; o=$(snp a.txt "${N[@]}" 2>&1); [ $? = 4 ] && [[ $o != *REPORT-CHANGED* ]] || { echo "$o" | sed s/CRGATE=/X/; exit 6; }
    mv s ... "${M:?}.cp/"; echo x >a.txt; o=$(cap 2 A -- a.txt "${N[@]}") || exit 5; [ "$(sed 1d <<<"$o")" = "$(printf "GONE %s\n" "${N[@]}")" ] || { echo "$o"; exit 4; }; i=0; set --; for f in "${N[@]}"; do i=$((i + 1)); set -- "$@" "review=r1-A-$i|accept|$f"; done; rvw 2 A DONE "$@" >/dev/null || exit 3; cd w; snp ../a.txt'
  gate_case '檔名含 040000 的檔改成目錄、其下有未列入的檔 → 3' 3 '其下有未列入的檔: k 040000 k/x' 'k="k 040000 k"; echo 1 >"${k:?}"; git add .; gc -m z; git rm -q "${k:?}"; mkdir "$k"; echo 1 >"${k:?}/x"; "$CRGATE" snap --msg-file "$M" -- "$k"'
  gate_case '檔名含 TAB：現存的檔可認可；reviewer 看過的檔改由主控自審時不印 SELF-NEW → 0' 0 '主控自審 第 3 輪 A 組' 'P=basic; f=$(printf "t\tx y"); echo 1 >"${f:?}"; cap 1 A -- "$f" >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|$f:1" >/dev/null || exit 9; echo 2 >"${f:?}"; cap 2 A -- "$f" >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|$f" >/dev/null || exit 8; o=$(snp "$f" 2>/dev/null); [ "$o" = "MECHANICAL crcheck（無法檢查含雙引號、反斜線或控制字元的檔名: ${f}）" ] || { echo "$o" | sed s/CRGATE=/X/; exit 7; }; echo 3 >"${f:?}"; cap 3 A -- "$f" >/dev/null; o=$(slf 3 A) || exit 6; echo "$o"; [[ $o != *SELF-NEW* ]] || exit 5; rm "${f:?}"; echo x >a.txt; cap 4 A -- a.txt "$f" >/dev/null; slf 4 A --accept "r1-A-1=$f" >/dev/null || exit 4; o=$(snp a.txt) || exit 3; [[ $o == *"主控自審認可 r1-A-1 $f:1"* ]]'
  gate_case '--unreviewed 給經過別名（symlink）的絕對路徑：認得是同一個檔 → 0' 0 'UNREVIEWED-OK a.txt（r）' 'ok1 b.txt; echo x >a.txt; ln -s "$PWD" "${M:?}.ln"; "$CRGATE" snap --run $R --unreviewed "$M.ln/a.txt=r" --msg-file "$M" -- a.txt'
  gate_case '只審過或只放行 a.txt：名稱較長的 a.txt.sh、s/a.txt 不連帶算數 → 4' 4 'UNREVIEWED s/a.txt（沒有完整送審過）' 'mkdir s; rm a.txt; git rm -q --cached a.txt; gc -m z; for f in a.txt a.txt.sh s/a.txt; do echo x >${f:?}; done; ok1 a.txt; t() { o=$("$@" 2>/dev/null); rc=$?; [ "$(grep -cE "^UNREVIEWED (a.txt.sh|s/a.txt)（沒" <<<"$o")" = 2 ] || { echo "$o" | sed s/UNREV/X/; exit 9; }; }; t "$CRGATE" snap --run $R --unreviewed a.txt=r --msg-file "$M" -- a.txt a.txt.sh s/a.txt; for f in a.txt.sh s/a.txt; do p=$("$CRGATE" snap --run $R --unreviewed $f=r --msg-file "$M" -- a.txt 2>&1); [ $? = 2 ] && [[ $p == *不在提交清單的變更內* ]] || { echo "$f: $p" | sed s/CRGATE=/X/; exit 8; }; done; t snp a.txt a.txt.sh s/a.txt; echo "$o"; exit $rc'
  gate_case '--unreviewed、--at 的路徑經過 repo 外的別名（檔名含空白也是）→ 0' 0 'UNREVIEWED-OK a.txt（r）' 'ln -s "$PWD" "${M:?}.ln"; cap 1 A -- b.txt >/dev/null; echo x >a.txt; echo 1 >"空 白"; [ "$(mreg "$M.ln/空 白:1")" = "FINDING m-1 RED new D1 空 白:1" ] || exit 9; wv user m-1 r >/dev/null; ln -s "$PWD/a.txt" "${M:?}.cp"; (norec mreg "$M.cp:1") >/dev/null 2>&1; [ $? = 2 ] || exit 8; "$CRGATE" snap --run $R --unreviewed "$M.ln/a.txt=r" --msg-file "$M" -- a.txt'
  gate_case '檔名結尾剛好是 repo 的絕對路徑、連結指到 repo 外含同一段路徑的目錄：都不當成 repo 內 → 0' 0 'FINDING m-1 RED new D1 x' 't=$(git rev-parse --show-toplevel); mkdir -p "x${t%/*}" "$M.cp$t/d"; echo 1 >"x${t:?}"; ln -s "$M.cp$t/d" l; cap 1 A -- a.txt >/dev/null; o=$(norec mreg l/x:1 2>&1); [[ $o == *"上層目錄 l 是 symlink，須寫 l）"* ]] || { echo "$o"; exit 9; }; mreg "x$t:1"'
  gate_case '--unreviewed、--accept 給三筆，不合格的在第一、中間、最後一筆：都 → 2，不沿用前一筆的判定，也不記錄' 0 '' 'P=basic; mkdir s; echo 1 >s/x; for f in a b c; do echo x >${f:?}.txt; done; t() { local w=$1 b=$2 i j a; shift 2; for i in 1 2 3; do a=(); for j in 1 2 3; do if [ $i = $j ]; then a+=("$o" "$b"); else a+=("$o" "$g"); fi; done; m=$("$@" "${a[@]}" ${T[@]+"${T[@]}"} 2>&1); [ $? = 2 ] && [[ $m == *"$w"* && $m != *CRGATE=* ]] || { echo "$i $b: $m"; exit 9; }; done; }; o=--unreviewed g=a.txt=r; T=(--msg-file "$M" -- a.txt b.txt c.txt s); for x in "格式須為|b.txt" "格式須為|b.txt=" "路徑無效|/etc/q=r" "不得是目錄: s|s=r" "不在提交清單的變更內（不接受萬用字元）: typo|typo=r"; do t "${x%%|*}" "${x#*|}" "$CRGATE" snap --run $R; done
    T=(); cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null; cap 2 A -- a.txt >/dev/null; b=$(recs); o=--accept g=r1-A-1=a.txt; for x in "格式須為|r1-A-1" "路徑無效|r1-A-1=/etc/q"; do t "${x%%|*}" "${x#*|}" slf 2 A; done; [ "$b" = "$(recs)" ]'
}

# 紀錄損毀、物件遺失、git 失敗、參數錯誤：一律不得放行
gate_broken() {
  local pre='echo x>a.txt; ok1 a.txt; ' c="\"\$G/captures/r1-A\""
  gate_case '送審紀錄被截斷 → 4' 4 '（送審紀錄損毀 r1-A）' "$pre"'sed "\$d" '"$c"'>"${M:?}.t"; cat "$M.t" >'"$c"'; snp a.txt'
  gate_case '送審紀錄中間少一行 → 4' 4 '（送審紀錄損毀 r1-A）' "$pre"'sed 2d '"$c"'>"${M:?}.t"; cat "$M.t" >'"$c"'; snp a.txt'
  gate_case '送審紀錄首行損毀 → 4' 4 '（送審紀錄損毀 r1-A）' "$pre"'sed "1s/full/none/" '"$c"'>"${M:?}.t"; cat "$M.t" >'"$c"'; snp a.txt'
  gate_case '送審紀錄內容行損毀 → 4' 4 '（送審紀錄損毀 r1-A）' "$pre"'sed "2s/^head/hexd/" '"$c"'>"${M:?}.t"; cat "$M.t" >'"$c"'; snp a.txt'
  gate_case '送審紀錄 end 後還有內容 → 4' 4 '（送審紀錄損毀 r1-A）' "$pre"'echo junk >>'"$c"'; snp a.txt'
  gate_case '送審紀錄檔名與內容不符 → 4' 4 '（送審紀錄損毀 r2-A）' "$pre"'cp '"$c"' "$G/captures/r2-A"; rev 2 A; snp a.txt'
  gate_case '空的送審紀錄 → 4' 4 '（送審紀錄損毀 r2-A）' "$pre"': >"${G:?}/captures/r2-A"; snp a.txt'
  gate_case '送審紀錄 end 後還有合格的行 → 4' 4 '（送審紀錄損毀 r1-A）' "$pre"'sed -n 3p '"$c"' >"${M:?}.t"; cat "$M.t" >>'"$c"'; snp a.txt'
  gate_case '較新的送審紀錄讀不到、不退回更早一次 → 4' 4 'UNREVIEWED a.txt（' "$pre"'cap 2 A -- a.txt >/dev/null; chmod 000 "$G/captures/r2-A"; snp a.txt'
  gate_case '審完紀錄有不認得的行 → 4' 4 '（審完紀錄損毀）' "$pre"'echo "review 1 A OK reviewer" >>"${G:?}/reviews"; snp a.txt'
  gate_case '審完紀錄最後一行沒寫完 → 4' 4 '（審完紀錄損毀）' "$pre"'printf "review 1 A DONE reviewer" >>"${G:?}/reviews"; snp a.txt'
  gate_case 'run 檔損毀 → 4' 4 '（run 檔損毀）' "$pre"'printf "crgate-run v1\npolicy=none\nrepo=$PWD\n" >"${G:?}/run"; snp a.txt'
  gate_case 'run 檔版本不符 → 4' 4 '（run 檔損毀）' "$pre"'printf "crgate-run v9\npolicy=strict\nrepo=$PWD\n" >"${G:?}/run"; snp a.txt'
  gate_case 'run 檔被截斷 → 4' 4 '（run 檔損毀）' "$pre"'echo "crgate-run v1" >"${G:?}/run"; snp a.txt'
  gate_case '缺少 run 檔 → 4' 4 '（缺少 run 檔）' "$pre"'rm "${G:?}/run"; snp a.txt'
  gate_case '紀錄損毀時 capture 拒絕追加 → 2' 2 '拒絕追加' "$pre"'rm "${G:?}/run"; cap 2 A -- a.txt'
  gate_case '送審 tree 物件遺失 → 4' 4 '送審 tree 物件已遺失' "$pre"'rmobj "$(sed -n "1s/	.*//p" '"$c"' | cut -d" " -f6)"; snp a.txt'
  gate_case '送審 tree 的子目錄物件遺失 → 4' 4 '送審 tree 物件已遺失' 'mkdir s; echo 1>s/x; ok1 s; rmobj "$(sed -n "1s/	.*//p" '"$c"' | cut -d" " -f6):s"; mkdir e; o=$(cd e; snp ../s 2>/dev/null); [ $? = 4 ] && [[ $o == *物件已遺失* ]] || exit 9; snp s'
  gate_case 'delta 的上一輪 tree 遺失 → 2 且無紀錄' 2 '產生 diff 失敗' 'echo x>a.txt; ok1 a.txt; rmobj "$(sed -n "1s/	.*//p" '"$c"' | cut -d" " -f6)"; echo y>a.txt; cap 2 A --delta-from 1 -- a.txt; rc=$?; [ ! -e "$G/captures/r2-A" ] && [ ! -e "$M.d2A" ] || exit 9; exit $rc'
  gate_case 'snap 讀待提交變更時 git 失敗 → 2' 2 '讀取待提交變更失敗' "$pre"'echo y>a.txt; fake git "*--cached\ --raw*"; snp a.txt'
  gate_case 'snap 讀到不完整的 git 輸出 → 2' 2 'git diff 輸出不完整' "$pre"'export FAKE_RC=0; fake git "*--cached\ --raw*" ":100644 100644 x y M\0"; snp a.txt'
  gate_case 'snap 讀到無法解析的 git 輸出 → 2' 2 '無法解析 git diff 輸出' "$pre"'export FAKE_RC=0; fake git "*--cached\ --raw*" "junk\0a.txt\0"; snp a.txt'
  gate_case 'capture 讀 tree 時 git 失敗 → 2 且無紀錄' 2 '讀取 tree 失敗' 'fake git "*diff-tree\ -r\ --raw*"; cap 1 A -- a.txt; rc=$?; [ ! -e "$G/captures/r1-A" ] && [ ! -e "$M.d1A" ] || exit 9; exit $rc'
  gate_case 'capture write-tree 失敗 → 2' 2 'git write-tree 失敗' 'fake git write-tree; cap 1 A -- a.txt'
  gate_case 'capture --staged 有未解衝突 → 2' 2 '未解衝突' 'o=$(git rev-parse HEAD:a.txt); printf "0 0000000000000000000000000000000000000000\ta.txt\n100644 $o 1\ta.txt\n100644 $o 2\ta.txt\n" | git update-index --index-info; cap 1 A --staged -- a.txt'
  gate_case '送審紀錄放不上去 → 2 且收回 --out' 2 '寫入送審紀錄失敗' 'fake ln "*captures/*"; cap 1 A -- a.txt; rc=$?; [ ! -e "$M.d1A" ] || exit 9; exit $rc'
  gate_case '同時有別的行程以另一個 policy 建立 run → 2' 2 'policy 不得變更' 'mkdir "$M.bin"; printf "#!/usr/bin/env bash\nprintf \"crgate-run v1\\\\npolicy=basic\\\\nrepo=%s\\\\n\" >\"\${2:?}\"; exit 1\n" "$(git rev-parse --show-toplevel)" >"${M:?}.bin/ln"; chmod +x "$M.bin/ln"; PATH="$M.bin:$PATH" cap 1 A -- a.txt'
  gate_case '紀錄目錄內 mktemp 失敗 → 2' 2 'mktemp 失敗' 'fake mktemp "*/gate/*"; cap 1 A -- a.txt'
  gate_case '計算 diff sha256 失敗 → 2' 2 '計算 diff sha256 失敗' 'fake sha256sum "*"; fake shasum "*"; cap 1 A -- a.txt'
  gate_case '取不到空樹 id → 2' 2 '無法取得空樹 id' 'fake git "*hash-object*"; cap 1 A -- a.txt'
  gate_case 'capture 產生 diff 的任何一段失敗 → 2 且無紀錄' 0 '' 'printf "x\0y" >z; git add z; gc -m z; echo t>z; echo x>a.txt; echo y>b.txt; echo "b.txt -diff" >>.git/info/attributes; p=$PATH; n=0; for w in "*--numstat*" "*\ -p\ [0-9a-f]*" "*--text\ *{tree}*" "*--text\ 4b82*" "*ls-tree\ --full-tree*" "*cat-file*"; do PATH=$p; fake git "$w"; cap 1 A -- a.txt b.txt z >"${M:?}.o" 2>&1; [ $? = 2 ] && grep -qE "產生 diff 失敗|讀取 tree 失敗|讀取內容失敗" "$M.o" && [ ! -e "$G/captures/r1-A" ] && [ ! -e "$M.d1A" ] || { echo "$w"; cat "$M.o"; exit 9; }; n=$((n + 1)); done; [ $n = 6 ]'
  gate_case 'snap / add / reviewed 途中指令失敗 → 2，沒有 token 也沒有新紀錄' 0 '' "$pre"'p=$PATH; mk "$M.rep" 1 A DONE; t() { local c=$1 w=$2 m=$3; shift 3; PATH=$p; hash -r; b=$(recs); fake $c "$w"; o=$("$@" 2>&1); rc=$?; PATH=$p; hash -r; rm "${M:?}.bin/${c:?}"; [ $rc = 2 ] && [[ $o == *"$m"* && $o != *CRGATE=* ]] && [ "$b" = "$(recs)" ] || { echo "$c $w: $rc $o"; exit 9; }; }
    t git "*--git-path*" "無法取得 index 路徑" snp a.txt; t cp "*" "cp index 失敗" snp a.txt; t git write-tree "git write-tree 失敗" snp a.txt; t git "*--numstat*" "讀取待提交變更失敗" snp a.txt
    if command -v sha256sum >/dev/null; then t sha256sum "*" "讀取 message 檔失敗" snp a.txt; else t shasum "*" "讀取 message 檔失敗" snp a.txt; fi
    mkdir s; echo 1>s/n; t mktemp "*/gate/*" "mktemp 失敗" mreg a.txt:1; t mkdir "*/manual" "無法建立紀錄目錄" mreg a.txt:1; t git "*-s\ -z\ --full-name\ --\ :\(top\)" "讀取 index 失敗" mreg s/n:1; t git "*--others*icase*" "讀取 index 失敗" mreg s/n:1; t cat "*rep" "讀取報告失敗" sub 1 A "$M.rep"'
  gate_case 'run 檔建不起來 → 2' 2 'run 檔無法建立' 'fake ln "*/run"; cap 1 A -- a.txt'
  gate_case '紀錄目錄建不起來 → 2' 2 '無法建立紀錄目錄' ': >"${CC_LOG_DIR:?}"; cap 1 A -- a.txt'
  gate_case '比對依據的檔時 git 失敗 → 2，沒有 token' 2 '讀取 tree 失敗' 'mkdir d; echo x >a.txt; echo x >d/n; cap 1 A -- a.txt d/n >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|d/n:1" >/dev/null || exit 8; rm d/n; cap 2 A -- a.txt d/n >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|d/n" >/dev/null || exit 8; snp a.txt >/dev/null || exit 9; p=$PATH; fake git "*ls-tree\ --full-tree\ *\ --\ d"; o=$(snp a.txt 2>&1); [ $? = 2 ] && [[ $o == *"讀取 tree 失敗"* && $o != *CRGATE=* ]] || { echo "$o" | sed s/CRGATE=/T=/; exit 7; }; PATH=$p; fake git "diff-index*\ $(head -n 1 "$G/captures/r2-A" | cut -d" " -f6)\ *"; snp a.txt'
  gate_case '紀錄目錄內多了目錄、或子目錄讀不進去：一律當成損毀，不放行 → 0' 0 '' 'ok1 a.txt; mreg a.txt:1 >/dev/null; wv user m-1 r >/dev/null; snp a.txt >/dev/null || exit 9; mkdir "$M.cp"; b=$CC_LOG_DIR; i=0; new() { i=$((i + 1)); export CC_LOG_DIR="$M.cp/$i"; cp -Rp "$b" "${CC_LOG_DIR:?}"; G="$CC_LOG_DIR/code-review/gate/$R"; }; t() { o=$(snp a.txt 2>&1); [ $? = 4 ] && [[ $o == *損毀* ]] || { echo "$1: $o" | sed s/CRGATE=/X/; exit 8; }; }
    for d in captures/r9-Z manual/2 waives/2; do new; mkdir "$G/$d"; t $d; done; for d in run; do new; mv "${G:?}/${d:?}" "${CC_LOG_DIR:?}/x"; mkdir "$G/$d"; t $d; done; for d in manual waives; do for p in 600 300; do new; chmod $p "$G/$d"; if [ $p = 600 ] && [ ! -x "$G/$d" ] || { [ $p = 300 ] && [ ! -r "$G/$d" ]; }; then t "$d $p"; fi; chmod 700 "$G/$d"; done; done'
  gate_case '暫存檔或空樹建不出來 → 2，不是別的回傳碼' 0 '' 'ok1 a.txt; echo x >b.txt; cap 2 A -- b.txt >/dev/null; mk "$M.rep" 2 A DONE; p=$PATH; t() { o=$("$@" 2>&1); r=$?; [ $r = 2 ] || { echo "$*: rc=$r $o" | sed s/CRGATE=/X/; exit 9; }; }; fake mktemp "*crgate-tmp*"; t snp b.txt; t cap 3 A -- b.txt; t sub 2 A "$M.rep"; PATH=$p; fake git "hash-object*"; t cap 3 A -- b.txt
    ln -s "$(PATH=$p command -v git)" "${M:?}.bin/g0"; mv "${M:?}.bin/git" "${M:?}.bin/g1"; for i in 1 2 3 4; do printf "#!/usr/bin/env bash\necho x >>%q\n[ \$(wc -l <%q) != $i ] || exit 1\nexec %q \"\$@\"\n" "$M.n$i" "$M.n$i" "$(PATH=$p command -v mktemp)" >"${M:?}.bin/mktemp"; hash -r; t cap 3 A -- b.txt; done; PATH=$p; hash -r; cap 3 A -- b.txt >/dev/null'
  gate_case '紀錄檔讀不到、變成空檔、結尾行重複，policy=basic 那行前後多字：一律當成損毀 → 0' 0 '' 'P=basic; echo x >a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|existing|D1|a.txt:1" >/dev/null; mreg a.txt:1 >/dev/null; for i in r1-A-1 m-1; do wv user $i r >/dev/null; done; cap 2 A -- a.txt >/dev/null; slf 2 A >/dev/null; snp a.txt >/dev/null || exit 9; mkdir "$M.cp"; b=$CC_LOG_DIR; [ -e "$G/reports/2" ] || exit 7; i=0; new() { i=$((i + 1)); export CC_LOG_DIR="$M.cp/$i"; cp -Rp "$b" "${CC_LOG_DIR:?}"; G="$CC_LOG_DIR/code-review/gate/$R"; }; t() { o=$("$CRGATE" snap --run $R --unreviewed a.txt=r --msg-file "$M" -- a.txt 2>&1); [ $? = 4 ] && [[ $o == *損毀* ]] || { echo "$1: $o" | sed s/CRGATE=/X/; exit 8; }; }
    for f in run reviews captures/r1-A reports/1 manual/1 waives/1; do new; chmod 000 "$G/$f"; [ -r "$G/$f" ] || t "$f 讀不到"; [ $f = reviews ] || { new; : >"${G:?}/${f:?}"; t "$f 空檔"; }; done; for f in captures/r1-A reports/1; do new; tail -n 1 "$G/$f" >"${M:?}.t"; cat "$M.t" >>"${G:?}/${f:?}"; t "$f 結尾行重複"; done; new; sed "1s/ DONE / PARTIAL /" "$b/code-review/gate/$R/reports/2" >"${G:?}/reports/2"; t "自審首行與審完紀錄不符"; for x in "s/^policy=basic/&x/" "s/^policy=basic/x&/" "s/^policy=.*/policy=strictx/" "s/^policy=.*/xpolicy=strict/"; do new; sed "$x" "$b/code-review/gate/$R/run" >"${G:?}/run"; t "$x"; done'
  gate_case '沒有任何 commit、以及核對認可時，空樹建不出來 → 2' 0 '' 'fixed; p=$PATH; fake git "hash-object*"; snp a.txt >/dev/null 2>&1; [ $? = 2 ] || exit 9; PATH=$p; hash -r; git checkout -q --orphan z; snp a.txt b.txt c.txt >/dev/null 2>&1; [ $? = 4 ] || exit 8; PATH="$M.bin:$p"; hash -r; snp a.txt b.txt c.txt >/dev/null 2>&1; [ $? = 2 ]'
  gate_case 'add、waive 寫入失敗（如磁碟寫滿）→ 2，不留下寫一半的紀錄，之後仍可登記' 0 'WAIVED m-1' 'full() { local o; o=$(trap "" XFSZ; ulimit -f $1; shift; "$@" 2>&1); [ $? = 2 ] && [[ $o == *"crgate: 寫入紀錄失敗" ]] || { echo "$o"; exit 9; }; }; cap 1 A -- a.txt >/dev/null; full 0 mreg a.txt:1; mreg a.txt:1 >/dev/null || exit 8; full 1 wv user m-1 "$(printf %02000d 0)"; wv user m-1 r'
  gate_case 'reviewed 寫到一半失敗（問題、認可各一次）→ 2，不當成成功、也不生效，之後仍可登記' 0 'STATUS=DONE' 'lim() { (trap "" XFSZ; ulimit -f 1; "$@" >/dev/null 2>&1); [ $? = 2 ] || exit 9; [ ! -e "$G/reviews" ] || [ "$(wc -l <"$G/reviews")" -eq "$n" ] || exit 7; }; P=basic; g=$(printf "%0200d" 0); echo x >a.txt; cap 1 $g -- a.txt >/dev/null || exit 6; set --; for i in 1 2 3 4 5 6 7 8 9; do set -- "$@" "finding=$i|RED|new|D1|a.txt:1"; done; mk "$M.rep" 1 $g DONE "$@"; n=0; lim sub 1 $g "$M.rep"; sub 1 $g "$M.rep" >/dev/null || exit 8; cap 2 A -- a.txt >/dev/null; set --; for i in 1 2 3 4 5 6 7 8 9; do set -- "$@" --accept "r1-$g-$i=a.txt"; done; n=1; lim slf 2 A "$@"; slf 2 A "$@"'
  # 替身讓暫存紀錄檔在指定那一步變成唯讀（下一次呼叫 git 就恢復），只有那一次寫入會失敗
  gate_case '紀錄寫到一半失敗（送審的每種行、報告、登記、忽略）→ 2，不留任何紀錄' 0 '' 'ro() { local t=$1 p; p=$(command -v "$t"); mkdir -p "$M.bin"; if [ $t = git ]; then printf "#!/usr/bin/env bash\ncase \"\$*\" in \$PAT) m=400 ;; *) m=600 ;; esac\nchmod \$m %q/tmp.* 2>/dev/null\nexec %q \"\$@\"\n" "$G" "$p"; else printf "#!/usr/bin/env bash\nf=\$(%q \"\$@\") || exit\ncase \"\$f\" in %q/tmp.*) [ -n \"\${PAT-}\" ] || chmod 400 \"\$f\" ;; esac\necho \"\$f\"\n" "$p" "$G"; fi >"${M:?}.bin/${t:?}"; chmod +x "$M.bin/$t"; PATH="$M.bin:$PATH"; hash -r; };
    w() { local b o r; b=$(recs 2>/dev/null); o=$("$@" 2>&1); r=$?; [ "$r" = 2 ] && [[ $o == *"crgate: 寫入紀錄失敗" ]] && [ "$b" = "$(recs 2>/dev/null)" ] || { echo "$* → $r"; echo "$o"; exit 9; }; }
    echo x >a.txt; echo 1 >n; echo 1 >n2; cap 1 B -- b.txt >/dev/null; export PAT=-; ro git; PAT="*--show-prefix*"; w cap 5 A --staged -- .; PAT=-; cap 1 A -- a.txt n n2 >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null; cap 2 A -- a.txt >/dev/null; mk "$M.r" 2 A DONE "finding=1|RED|new|D1|a.txt:2" "review=r1-A-1|accept|a.txt"; mkdir "$M.cp"; mv n n2 "${M:?}.cp"; for p in "*-O/dev/null -p *" "*:(literal)n" "*--raw*^{tree}*"; do PAT=$p; w cap 3 A -- a.txt n n2; done; PAT=; ro mktemp; w sub 2 A "$M.r"; w mreg a.txt:3; w wv user r1-A-1 r'
  gate_case '登記與忽略的目錄已建立但還是空的（中途中斷留下）：不算損毀 → 0' 0 'CRGATE=' 'echo x >a.txt; ok1 a.txt; mkdir "$G/manual" "$G/waives"; snp a.txt'
}

# 參數錯誤
gate_args() {
  gate_case '被 ignore 目錄下已追蹤的檔：git add -u 失敗 → 2 且無送審紀錄、無 diff' 2 'git add -u（暫存 index）失敗' 'mkdir d; echo 1 >d/x; git add d; gc -m d; echo d/ >.git/info/exclude; echo 2 >d/x; fake git "*\ add\ -u\ *"; cap 1 A -- d/x; rc=$?; [ ! -e "$G" ] && [ ! -e "$M.d1A" ] || exit 9; exit $rc'
  gate_case '被 ignore 目錄下已追蹤的檔名含換行：不印會被誤讀的 add-u → 2' 2 '檔名含換行，不支援' 'mkdir d; f=$(printf "d/n\nb.txt"); echo 1 >"${f:?}"; git add d; gc -m d; echo d/ >.git/info/exclude; echo 2 >"${f:?}"; o=$("$CRGATE" snap --msg-file "$M" -- "$f" 2>&1); rc=$?; echo "$o"; [[ $o != *add-u=* ]] || exit 9; exit $rc'
  gate_case '--out 目錄不存在 → 2 且無紀錄' 2 '寫入 --out 失敗' '"$CRGATE" capture --run $R --round 1 --group A --policy basic --out no/o -- a.txt; rc=$?; [ ! -e "$G/captures/r1-A" ] || exit 9; exit $rc'
  gate_case 'TMPDIR 不存在 → 2' 2 'mktemp 失敗' 'TMPDIR=/nonexistent cap 1 A --staged -- a.txt'
  gate_case 'capture repo 外路徑 → 2' 2 '路徑無效' 'cap 1 A -- /etc/hosts'
  gate_case 'capture 空字串路徑 → 2' 2 '空字串' 'cap 1 A -- ""'
  gate_case 'capture 不存在的路徑 → 2' 2 'git add（暫存 index）失敗' 'cap 1 A -- typo'
  gate_case 'capture 無路徑 → 2' 2 '至少一個路徑' 'cap 1 A --'
  gate_case 'capture 未知參數 → 2' 2 'capture 未知參數: --bogus' 'cap 1 A --bogus -- a.txt'
  gate_case '每個子指令少給任何一個必填參數 → 2 且訊息指名該參數；格式多一個字也不收' 0 '' 'cap 1 A -- a.txt >/dev/null; mreg a.txt:1 >/dev/null; b=$(recs)
    t() { local c=$1 k w=$2; shift 2; for k in $w; do local a=() skip=0 x; for x; do if [ $skip = 1 ]; then skip=0; continue; fi; if [ "$x" = "--$k" ]; then skip=1; continue; fi; a+=("$x"); done; o=$("$CRGATE" $c "${a[@]}" 2>&1); [ $? = 2 ] && [[ $o == *"$k"* || $k == run && $o == *RUN_ID* ]] && [[ $o != *用法* ]] || { echo "$c 少 $k: $o"; exit 9; }; done; }
    t capture "run round group policy out" --run $R --round 2 --group A --policy strict --out "$M.o" -- a.txt; t reviewed "run round group findings" --run $R --round 1 --group A --findings "$M"; t add "run level origin criterion at src" --run $R --level RED --origin new --criterion D1 --at a.txt:1 --src main; t waive "run kind id reason" --run $R --kind user --id m-1 --reason r
    for x in x$R ${R}1; do o=$(R=$x; cap 2 A -- a.txt 2>&1); [ $? = 2 ] && [[ $o == *RUN_ID* ]] || exit 8; done; for x in "2x A" "2 A.b"; do cap $x -- a.txt >/dev/null 2>&1; [ $? = 2 ] || exit 7; done; [ "$b" = "$(recs)" ]'
  gate_case '--staged 給現存目錄下不存在的路徑 → 2' 2 '從未送審過: s/typo' 'mkdir s; echo 1>s/x; git add s; o=$(cap 1 A --staged -- "[ab].txt" 2>&1); [ $? = 2 ] && [[ $o == *"從未送審過: [ab].txt"* ]] || exit 9; cap 1 A --staged -- s/typo'
  gate_case '選項缺參數 → 2；剛好給完參數時不誤報' 2 '--round 需要參數' 'for w in "capture --run --round --group --policy --delta-from --out" "reviewed --run --round --group --findings --accept" "add --run --level --origin --criterion --at --src" "waive --run --kind --id --reason" "snap --run --msg-file --unreviewed"; do set -- $w; c=$1; shift; for f; do o=$("$CRGATE" $c $f 2>&1); [ $? = 2 ] && [[ $o == *"$f 需要參數"* ]] || exit 9; o=$("$CRGATE" $c $f 1 2>&1); [[ $o != *需要參數* ]] || exit 8; done; done; "$CRGATE" capture --round'
  gate_case 'capture 缺 --out → 2' 2 '缺少 --out' '"$CRGATE" capture --run $R --round 1 --group A --policy basic -- a.txt'
  gate_case 'capture --out 含換行 → 2' 2 '--out 路徑含換行' '"$CRGATE" capture --run $R --round 1 --group A --policy basic --out "$(printf "x\ny")" -- a.txt'
}

# 接上一組，分開只為了能同時跑
gate_args2() {
  gate_case 'capture RUN_ID 不是 14 位數字 → 2' 2 'RUN_ID 須為 14 位數字' 'R=../../x; cap 1 A -- a.txt'
  gate_case 'snap RUN_ID 不是 14 位數字 → 2' 2 'RUN_ID 須為 14 位數字' 'R=2026; snp a.txt'
  gate_case 'snap --run 空值 → 2' 2 'RUN_ID 須為 14 位數字' '"$CRGATE" snap --run "" --msg-file "$M" -- a.txt'
  gate_case 'snap --run 缺參數 → 2' 2 '--run 需要參數' '"$CRGATE" snap --run'
  gate_case 'snap --unreviewed 缺參數 → 2' 2 '--unreviewed 需要參數' '"$CRGATE" snap --run $R --unreviewed'
  gate_case 'capture --round 不是正整數 → 2' 2 '--round 須為正整數' 'cap 01 A -- a.txt'
  gate_case 'capture --group 含不允許字元 → 2' 2 '--group 只收' 'cap 1 ../A -- a.txt'
  gate_case 'capture --policy 不合法 → 2' 2 '--policy 須為' 'P=none; cap 1 A -- a.txt'
  gate_case 'capture --delta-from 空值 → 2' 2 '--delta-from 需要輪次' 'cap 1 A --delta-from "" -- a.txt'
  gate_case 'capture repo 路徑含換行 → 2' 2 'repo 路徑含換行' 'o=$(printf "o\no"); git init -q "$o"; cd "$o"; echo 1>f; cap 1 A -- f'
  gate_case 'help 列出 capture 與 rc 4' 0 'crgate capture --run' 'o=$("$CRGATE" --help); echo "$o"; [[ $o == *"/ 4 "* ]]'

  # 已消失的路徑：HEAD 與待提交內容都沒有，但同一 run 先前送審過
  gate_case '新檔報 RED 後刪除：再送審、認可 → 0，且印 GONE、紀錄有 gone 行' 0 'CRGATE=' 'gone; o=$(cap 2 A -- a.txt n) || exit; [ "$(sed 1d <<<"$o")" = "GONE n" ] && grep -qx "gone	n" "$G/captures/r2-A" || exit 9; rvw 2 A DONE "review=r1-A-1|accept|n" >/dev/null || exit 8; snp a.txt'
  gate_case '同上，--staged 送審 → 0' 0 'CRGATE=' 'gone; git add a.txt; o=$(cap 2 A --staged -- a.txt n) || exit; [ "$(sed 1d <<<"$o")" = "GONE n" ] || exit 9; rvw 2 A DONE "review=r1-A-1|accept|n" >/dev/null || exit 8; snp a.txt'
  gate_case '同上，--self --accept → 0' 0 'CRGATE=' 'P=basic; gone; cap 2 A -- a.txt n >/dev/null || exit 8; slf 2 A --accept r1-A-1=n >/dev/null || exit 9; snp a.txt'
  gate_case '新檔報 RED 後加進 .gitignore、檔案留在磁碟：印 GONE、可認可 → 0' 0 'CRGATE=' 'echo KEY >k; { cap 1 A -- k; rvw 1 A DONE "finding=1|RED|new|secret|k:1"; } >/dev/null || exit 8; echo k >.gitignore; o=$(cap 2 A -- .gitignore k) || exit; [ "$(sed 1d <<<"$o")" = "GONE k" ] || exit 9; rvw 2 A DONE "review=r1-A-1|accept|k" >/dev/null || exit 7; snp .gitignore'
  gate_case '已消失未認可 → 4' 4 'UNRESOLVED r1-A-1 n:1' 'gone; cap 2 A -- a.txt n >/dev/null; rvw 2 A DONE >/dev/null || exit 8; snp a.txt'
  gate_case '新檔 git add 後才從磁碟刪除：也記為已消失' 0 'GONE n' 'gone; echo v1 >n; git add n; rm n; cap 2 A -- n'
  gate_case '已消失的路徑可只憑先前的已消失紀錄或 delta 再送審；同路徑給兩次只記一次' 0 'ROUND=4' 'gone; cap 2 A --delta-from 1 -- n ./n >"${M:?}.o" || exit; [ "$(grep -c "^GONE n\$" "$M.o")" -eq 1 ] && grep -qx -- "-v1" "$M.d2A" || exit 9; rm "${G:?}/captures/r1-A" "${G:?}/reviews"; cap 3 A -- n && cap 4 A -- n'
  gate_case '從未送審過的不存在路徑（同 run 已有別的紀錄）→ 2 且無紀錄' 2 'git add（暫存 index）失敗' 'gone; norec cap 2 A -- a.txt typo'
  gate_case '從未送審過的不存在路徑，--staged → 2 且無紀錄' 2 '從未送審過: typo' 'gone; cap 2 A --staged -- a.txt typo; rc=$?; [ ! -e "$G/captures/r2-A" ] && [ ! -e "$M.d2A" ] || exit 9; exit $rc'
  gate_case '不存在的路徑只是已知檔的前綴 → 2；當問題位置 → 1' 2 '從未送審過: nn' 'gone nnn; (norec mreg nn:1); [ $? = 1 ] || exit 9; cap 2 A --staged -- nn'
  gate_case '已消失的多個檔都記下，前綴相同的檔不混淆' 0 'ROUND=3' 'mkdir d; for f in d/n d/nn dn; do echo 1 >"${f:?}"; done; cap 1 A -- d dn >/dev/null; echo k >nnn; rm d/n d/nn; o=$(cap 2 A -- d) || exit; [ "$(sed 1d <<<"$o")" = "$(printf "GONE d/n\nGONE d/nn")" ] || exit 9; rm dn; echo 1 >dnn; cap 3 B -- d/nn dnn >/dev/null || exit 8; o=$(cap 3 A -- d/n dn) || exit; echo "$o"; [ "$(sed 1d <<<"$o")" = "$(printf "GONE d/n\nGONE dn")" ] && grep -qx "end 2" "$G/captures/r3-A" || exit 7; o=$(cap 4 A --staged -- d/nn d/n dn dnn) || exit; [ "$(sed 1d <<<"$o")" = "$(printf "GONE d/nn\nGONE d/n\nGONE dn\nGONE dnn")" ] || exit 6; o=$(cap 5 A -- dn dnn) || exit; [ "$(sed 1d <<<"$o")" = "GONE dn" ]'
  gate_case '問題位置是已消失的檔：同一 run 先前送審過就收' 0 'FINDING m-1 RED new D1 n:5' 'gone; mreg n:5'
  gate_case '已消失的路徑寫成目錄（結尾 /）→ 2' 2 '從未送審過: n/' 'gone; cap 2 A --staged -- n/'
  gate_case '別組認可已消失的檔 → 1 且不記錄' 1 '依據的檔不在本組送審路徑內: n' 'gone; cap 2 A -- n >/dev/null; cap 2 B -- a.txt >/dev/null || exit 8; norec rvw 2 B DONE "review=r1-A-1|accept|n"'
  gate_case '同輪兩組都送審同一個已消失的檔 → 2' 2 '同一輪已有另一組送審此路徑: n' 'gone; cap 2 A -- n >/dev/null || exit 8; cap 2 B -- a.txt n; rc=$?; [ ! -e "$M.d2B" ] || exit 9; exit $rc'
  gate_case '同輪已有別組記為已消失，重建後送審 → 2' 2 '同一輪已有另一組送審此路徑: n' 'gone; cap 2 A -- n >/dev/null || exit 8; echo v2 >n; cap 2 B -- n'
  gate_case '已消失：子目錄執行、中文與方括號檔名 → 0' 0 'CRGATE=' 'mkdir s; f="s/[中] 文.txt"; gone "$f"; echo v1 >"s/中 文.txt"; cd s; o=$(cap 2 A -- ../a.txt "[中] 文.txt") || exit; [ "$(sed 1d <<<"$o")" = "GONE $f" ] || exit 9; rvw 2 A DONE "review=r1-A-1|accept|$f" >/dev/null || exit 8; cd ..; snp a.txt'
  gate_case '沒有設 CC_LOG_DIR：紀錄放在預設位置，送審、登記、snap → 0' 0 'CRGATE=' 'unset CC_LOG_DIR; export HOME="$M.cp"; mkdir "$HOME"; echo x >a.txt; cap 1 A -- a.txt >/dev/null || exit 9; [ -f "$(defroot)/code-review/gate/$R/captures/r1-A" ] || exit 8; rvw 1 A DONE >/dev/null || exit 7; snp a.txt'
  gate_case '沒有設 CC_LOG_DIR：預設紀錄目錄依 OSTYPE 分 Linux 與 macOS → 0' 0 '' 'unset CC_LOG_DIR; echo x >a.txt; for p in linux-gnu:.local/state darwin23:Library/Logs; do export HOME="$M.cp/${p%%:*}"; mkdir -p "${HOME:?}"; OSTYPE=${p%%:*} "$CRGATE" capture --run "$R" --round 1 --group A --policy strict --out "${M:?}.d${p%%:*}" -- a.txt >/dev/null || exit 9; [ -f "$HOME/${p#*:}/claude-start/code-review/gate/$R/captures/r1-A" ] || exit 8; done'
  gate_case '被 ignore 目錄下已追蹤的檔與名稱含空白的檔一起送審、提交 → 0' 0 'add-u=d/x' 'mkdir d; echo 1 >d/x; git add d; gc -m d; echo d/ >.git/info/exclude; echo 2 >d/x; echo 1 >"空 白"; ok1 d/x "空 白" || exit 9; snp d/x "空 白"'
  gate_case '參數名前後多一個字 → 一律 2 且說是未知參數，不當成那個參數' 0 '' 'cap 1 A -- a.txt >/dev/null; mreg a.txt:1 >/dev/null; b=$(recs); for w in "check -- --staged" "capture -- --staged --run --round --group --policy --delta-from --out" "reviewed --self --run --round --group --findings --accept" "add --run --level --origin --criterion --at --src" "waive --run --kind --id --reason" "snap -- --run --msg-file --msg-file= --unreviewed" "verify --msg-file"; do set -- $w; c=$1; shift; for f; do for x in "${f}x" "-$f"; do [ "$f" != --msg-file= ] || x=-$f; o=$("$CRGATE" $c "$x" 1 2>&1); [ $? = 2 ] && [[ $o == *"$c 未知參數: $x" ]] || { echo "$c $x: $o"; exit 9; }; done; done; done
    for x in checkx xcheck capturex xcapture reviewedx xreviewed addx xadd waivex xwaive snapx xsnap verifyx xverify -hx --helpx x-h x--help; do o=$("$CRGATE" "$x" 2>&1 >/dev/null); [ $? = 2 ] && [[ $o == "crgate: 未知子指令: $x"* ]] || { echo "$x: $o"; exit 8; }; done; [ "$b" = "$(recs)" ] && same() { [ "$1" = "$2" ]; } && same "$("$CRGATE" -h 2>/dev/null)" "$("$CRGATE" --help 2>/dev/null)" && [ -n "$("$CRGATE" -h)" ]'
  gate_case '沒有設 TMPDIR；--msg-file=<檔> 的寫法：送審、snap、verify 都可用 → 0' 0 'CRGATE OK' 'unset TMPDIR; echo x >a.txt; ok1 a.txt; o=$("$CRGATE" snap --run $R --msg-file="$M" -- a.txt) || exit; git add a.txt; (export TMPDIR= CC_LOG_DIR= HOME="$M.cp"; mkdir "$HOME"; cap 2 A -- a.txt >/dev/null && [ -d "$(defroot)/code-review/gate/$R" ] && "$CRGATE" snap --msg-file "$M" -- a.txt >/dev/null) || exit 9; "$CRGATE" verify --msg-file="$M" "$(sed -n s/^CRGATE=//p <<<"$o")"'
  gate_case '組名、輪次、流水號、RUN_ID 的邊界字元都收得到，並可一路認可到 snap；輪次 10 位數 → 2' 0 'CRGATE=' 'R=01234567890189; G="$CC_LOG_DIR/code-review/gate/$R"; g=-_09AZaz; echo x >a.txt; cap 190 $g -- a.txt >/dev/null && rvw 190 $g DONE "finding=190|RED|new|D1|a.txt:1" "finding=999999999|IMPORTANT|new|D7|a.txt:09" >/dev/null || exit 9; for i in 1 2 3 4 5 6 7 8 9 10; do mreg a.txt:$i >/dev/null || exit 8; done; echo y >a.txt; o=$(cap 1000000000 $g -- a.txt 2>&1); [ $? = 2 ] || exit 7; cap 999999999 $g -- a.txt >/dev/null || exit 6; set --; for i in 1 2 3 4 5 6 7 8 9 10; do set -- "$@" "review=m-$i|accept|a.txt"; done; rvw 999999999 $g DONE "$@" "review=r190-$g-190|accept|a.txt" "review=r190-$g-999999999|accept|a.txt" "finding=901|RED|new|D1|a.txt:1" >/dev/null || exit 5; wv user r999999999-$g-901 r >/dev/null || exit 4; snp a.txt'
  gate_case '判準、等級、來源、可忽略的區塊逐一登記與忽略；前後多一個字都不收 → 0' 0 '' 'cap 1 A -- a.txt >/dev/null; n=0; for c in D1 D2 D3 D4 D5 D6 D7 secret go rule -; do for l in RED IMPORTANT; do n=$((n + 1)); mreg a.txt:$n --criterion $c --level $l --origin existing --src codex >/dev/null || exit 9; o=$(wv existing m-$n r 2>&1); r=$?; case $c in D3|D7|secret|go|rule) [ $r = 1 ] ;; *) [ $r = 0 ] ;; esac || { echo "$c: $o"; exit 8; }; done; for x in "x$c" "${c}x"; do mreg a.txt:1 --criterion "$x" >/dev/null 2>&1; [ $? = 2 ] || exit 7; done; done; for c in D0 D8 "" d1; do mreg a.txt:1 --criterion "$c" >/dev/null 2>&1; [ $? = 2 ] || exit 6; done
    for c in syntax varguard conflict laravel semgrep; do wv user crcheck:$c r >/dev/null || exit 5; for x in crcheck:x$c crcheck:${c}x xcrcheck:$c crcheck:crcheck:$c; do (norec wv user $x r) >/dev/null 2>&1; [ $? = 1 ] || { echo "$x"; exit 4; }; done; done; for x in "--level xRED" "--level REDx" "--level xIMPORTANT" "--level IMPORTANTx" "--origin xnew" "--origin newx" "--origin xexisting" "--origin existingx" "--src xmain" "--src mainx" "--src xcodex" "--src codexx"; do mreg a.txt:1 $x >/dev/null 2>&1; [ $? = 2 ] || { echo "$x"; exit 3; }; done; for x in xuser userx xexisting existingx; do wv $x m-1 r >/dev/null 2>&1; [ $? = 2 ] || exit 3; done; for P in xstrict strictx xbasic basicx; do R=20260101000009; cap 2 A -- a.txt >/dev/null 2>&1; [ $? = 2 ] || exit 2; done'
  gate_case 'index 有未解衝突：verify、capture --staged → 2' 2 'git write-tree 失敗（index 可能有未解衝突）' 'h=$(git rev-parse HEAD:a.txt); git rm -q --cached a.txt; printf "100644 %s %s\ta.txt\n" $h 1 $h 2 | git update-index --index-info; o=$(cap 1 A --staged -- b.txt 2>&1); [ $? = 2 ] && [[ $o == *"write-tree 失敗"* ]] || { echo "$o"; exit 9; }; "$CRGATE" verify x --msg-file "$M"'
  gate_case '第一次送審時 run 檔剛被另一個 capture 搶先建立：policy 相同照常送審，不同 → 2 且不留 --out；--out 是目錄或懸空連結時不綁定 run' 2 '同一 run 的 policy 不得變更（原為 strict）' 'mkdir "$M.bin"; r=$(command -v ln); printf "#!/usr/bin/env bash\ncase \"\$2\" in */run) printf \"crgate-run v1\\\\npolicy=strict\\\\nrepo=%%s\\\\n\" %q >\"\${2:?}\"; exit 1 ;; esac\nexec %q \"\$@\"\n" "$(git rev-parse --show-toplevel)" "$r" >"${M:?}.bin/ln"; chmod +x "$M.bin/ln"; PATH="$M.bin:$PATH"; hash -r; o=$(cap 1 A -- a.txt 2>&1) && [[ $o == RUN=* ]] || { echo "$o"; exit 9; }; R=20260101000009; mkdir "$M.cp"; ln -s nowhere "${M:?}.ln"; for o in "$M.cp" "$M.ln"; do cap 2 A --out "$o" -- a.txt 2>/dev/null; [ $? = 2 ] && [ ! -e "$CC_LOG_DIR/code-review/gate/$R/run" ] || exit 8; done; P=basic cap 2 A -- a.txt; rc=$?; [ ! -e "$M.d2A" ] || exit 7; exit $rc'
  gate_case '檢查之後 --out 才被別的行程建立 → 2，不覆寫也不刪除' 2 '寫入 --out 失敗' 'mkdir "$M.bin"; printf "#!/usr/bin/env bash\necho OTHER >%q\nexec %q \"\$@\"\n" "$M.d1A" "$(command -v mktemp)" >"${M:?}.bin/mktemp"; chmod +x "$M.bin/mktemp"; echo x >a.txt; PATH="$M.bin:$PATH"; hash -r; cap 1 A -- a.txt; rc=$?; [ "$(cat "$M.d1A")" = OTHER ] || exit 9; exit $rc'
  gate_case '--staged 給 repo 內指回根目錄、還沒 stage 的連結：不當成目錄略過 → 2 且無紀錄' 2 '從未送審過: loop' 'ln -s . loop; cap 1 A --staged -- a.txt loop; rc=$?; [ ! -e "$G/captures/r1-A" ] && [ ! -e "$M.d1A" ] || exit 9; exit $rc'
  gate_case '失敗時印出 git 與 crcheck 自己的訊息，看得出是哪個路徑、為什麼 → 4' 4 'boom-detail' 'o=$(cap 1 A -- a.txt typo 2>&1); [ $? = 2 ] && [[ $o == *typo*"git add（暫存 index）失敗" ]] || { echo "$o"; exit 9; }; echo x >a.txt; ok1 a.txt; printf "#!/bin/sh\necho boom-detail\necho end\nexit 7\n" >"${M:?}.crc"; chmod +x "$M.crc"; CRGATE_CRCHECK="$M.crc" snp a.txt'
  gate_case 'reviewed、add、waive 的 --run 不是 14 位數字（含路徑）→ 2 且不記錄' 2 'RUN_ID 須為 14 位數字' 'cap 1 A -- a.txt >/dev/null; mreg a.txt:1 >/dev/null; b=$(recs); R="$R/../$R"; mk "$M.rep" 1 A DONE; t() { o=$("$@" 2>&1); [ $? = 2 ] && [[ $o == *"RUN_ID 須為 14 位數字: $R" ]] || { echo "$*: $o" | sed s/RUN_ID/X/; exit 9; }; }; t sub 1 A "$M.rep"; t mreg a.txt:2; t wv user m-1 r; [ "$b" = "$(recs)" ] || exit 8; wv user m-1 r'
  gate_case '--run 放在最後也收：capture、reviewed、add、waive → 0' 0 'WAIVED m-1' 'echo x >a.txt; "$CRGATE" capture --round 1 --group A --policy strict --out "$M.d1A" --run $R -- a.txt >/dev/null || exit 9; mk "$M.rep" 1 A DONE; "$CRGATE" reviewed --round 1 --group A --findings "$M.rep" --run $R >/dev/null || exit 8; "$CRGATE" add --level RED --origin new --criterion D1 --src main --at a.txt:1 --run $R >/dev/null || exit 7; "$CRGATE" waive --kind user --id m-1 --reason r --run $R'
  gate_case '--msg-file、--out 給 /dev/null（不是一般檔）→ 2 且無紀錄' 2 '--out 已存在，不覆寫: /dev/null' 'echo x >a.txt; o=$("$CRGATE" snap --msg-file /dev/null -- a.txt 2>&1); [ $? = 2 ] && [[ $o == *"message 檔不存在: /dev/null" ]] || { echo "$o" | sed s/CRGATE=/X/; exit 9; }; "$CRGATE" capture --run $R --round 1 --group A --policy strict --out /dev/null -- a.txt; rc=$?; [ ! -e "$G" ] || exit 8; exit $rc'
  gate_case '使用者的 diff.indentHeuristic 不影響 diff → 0' 0 '' 'printf "%s\n" 1 2 a "" b 3 4 >c.txt; gc -m c c.txt; printf "%s\n" 1 2 a "" b a "" b 3 4 >c.txt; cap 1 A -- c.txt >/dev/null || exit 9; git config diff.indentHeuristic false; cap 2 A -- c.txt >/dev/null || exit 8; cmp "$M.d1A" "$M.d2A"'
  gate_case '被 ignore 目錄下已追蹤的檔名含換行，前後另有正常的檔 → 2，沒有 token' 2 '檔名含換行，不支援' 'mkdir d; f=$(printf "d/n\nb.txt"); echo 1 >"${f:?}"; echo 1 >d/a; echo 1 >d/z; git add d; gc -m d; echo d/ >.git/info/exclude; echo 2 >"${f:?}"; echo 2 >d/a; echo 2 >d/z; o=$("$CRGATE" snap --msg-file "$M" -- a.txt d/a "$f" d/z 2>&1); rc=$?; echo "$o"; [[ $o != *CRGATE=* ]] || exit 9; exit $rc'
  gate_case '已 stage 為刪除的檔名含換行，前後另有正常的檔 → 2，沒有 token' 2 '檔名含換行，不支援' 'f=$(printf "n\nl"); echo 1 >"${f:?}"; git add .; gc -m z; git rm -q b.txt c.txt "${f:?}"; o=$("$CRGATE" snap --msg-file "$M" -- b.txt "$f" c.txt 2>&1); rc=$?; echo "$o"; [[ $o != *CRGATE=* ]] || exit 9; exit $rc'
  gate_case 'capture --staged：清單中間的路徑是空字串 → 2，不當成整個 repo' 2 '路徑不得為空字串' 'echo x >b.txt; git add .; cap 1 A --staged -- a.txt "" c.txt; rc=$?; [ ! -e "$M.d1A" ] || exit 9; exit $rc'
  gate_case 'reviewed / add / waive 的 RUN_ID 多一個斜線（會指到同一個紀錄目錄）→ 2 且指名它' 2 '' 'cap 1 A -- a.txt >/dev/null; mreg a.txt:1 >/dev/null; for c in "reviewed --round 1 --group A --self" "add --level RED --origin new --criterion D1 --src main --at a.txt:1" "waive --kind user --id m-1 --reason r"; do o=$("$CRGATE" $c --run "$R/" 2>&1); [ $? = 2 ] && [ "$o" = "crgate: RUN_ID 須為 14 位數字: $R/" ] || { echo "$o"; exit 9; }; done; exit 2'
}

# 已消失的路徑（續）：以目錄送審；以及二進位檔
gate_gone() {
  gate_case '現存目錄沒有可送審的檔、已刪除的目錄：行為不變 → 0 且無 GONE' 0 'ROUND=2' 'mkdir e s; echo v1 >s/x; git add s; git commit -qm z; cap 1 A --staged -- e && cap 1 B -- e || exit; rm -r s; o=$(cap 2 A -- s) || exit; echo "$o"; [[ $o != *GONE* ]] && grep -q "^head .*	s/x$" "$G/captures/r2-A"'
  gate_case '以目錄送審：其下已刪除的新檔也記為已消失、可認可 → 0' 0 'CRGATE=' 'mkdir d; echo k >d/k; echo v1 >d/n; { cap 1 A -- d && rvw 1 A DONE "finding=1|RED|new|D1|d/n:1"; } >/dev/null || exit 8; rm d/n; o=$(cap 2 A -- d) || exit; [ "$(sed 1d <<<"$o")" = "GONE d/n" ] || exit 9; rvw 2 A DONE "review=r1-A-1|accept|d/n" >/dev/null || exit 8; snp d/k'
  gate_case '以 repo 根送審（..、絕對路徑、經 symlink、.）：已刪除的新檔也記為已消失、可認可 → 0' 0 'CRGATE=' 'gone; t=$(git rev-parse --show-toplevel); ln -s "$t" "${M:?}.ln"; mkdir e; cd e; r=1; for p in .. "$t" "$M.ln"; do r=$((r + 1)); o=$(cap $r A -- "$p") || exit; [ "$(sed 1d <<<"$o")" = "GONE n" ] || exit 9; done; cd ..; o=$(cap 5 A -- .) || exit; [ "$(sed 1d <<<"$o")" = "GONE n" ] || exit 7; rvw 5 A DONE "review=r1-A-1|accept|n" >/dev/null || exit 8; snp a.txt'
  gate_case '送審過的新檔改成同名目錄：檔案本身記為已消失、可認可 → 0' 0 'CRGATE=' 'gone; mkdir n; echo k >n/n; o=$(cap 2 A -- a.txt n) || exit; [ "$(sed 1d <<<"$o")" = "GONE n" ] || exit 9; rvw 2 A DONE "review=r1-A-1|accept|n" >/dev/null || exit 8; snp a.txt n/n'
  gate_case '問題所在的檔從未送審就被刪除：明列、以目錄送審都記為已消失，認可 → 0' 0 'CRGATE=' 'mkdir d; echo k >d/key; { echo x >a.txt; cap 1 A -- a.txt; rvw 1 A DONE "finding=1|RED|new|rule|d/key:1"; } >/dev/null || exit 8; rm d/key; for r in "2 d/key" "3 d"; do o=$(cap ${r% *} A -- a.txt ${r#* }) || exit; [ "$(sed 1d <<<"$o")" = "GONE d/key" ] || exit 9; done; rvw 3 A DONE "review=r1-A-1|accept|d/key" >/dev/null || exit 8; snp a.txt'
  gate_case '兩個從未送審的檔都有問題又都被刪除：兩個都記為已消失' 0 '' 'mkdir d; echo k >d/k1; echo k >d/k2; { cap 1 A -- a.txt; mreg d/k1:1; mreg d/k2:1; } >/dev/null || exit 8; rm d/k1 d/k2; o=$(cap 2 A -- d/k1 d/k2 2>&1) || { echo "$o"; exit 9; }; [ "$(sed 1d <<<"$o")" = "$(printf "GONE d/k1\nGONE d/k2")" ]'
  gate_case '以目錄送審：同輪別組已送審其下已消失的檔 → 2' 2 '同一輪已有另一組送審此路徑: d/n' 'mkdir d; echo k >d/k; echo v1 >d/n; cap 1 A -- d >/dev/null; rm d/n; cap 2 A -- d/n >/dev/null || exit 8; cap 2 B -- d'
  gate_case '已消失的檔與別的檔結尾相同：各自判定，不互相混淆' 0 '' 'mkdir -p d x/d x/k; for f in n k d/n d/k x/d/n x/k/z xd; do echo 1 >"${f:?}"; done; cap 1 A -- d k n x xd >/dev/null; rm n k d/n x/d/n xd; t() { local w=$1 o; shift; o=$(cap "$@" 2>&1) && [ "$(sed 1d <<<"$o" | sed "s/^GONE //" | xargs)" = "$w" ] || { echo "$*: $o"; exit 9; }; }
    t "d/n n k" 2 A -- d/n n d/k k x/k; t "x/d/n d/n" 3 A -- x/d/n d/n; t n 3 B -- n; t d/n 4 A -- d; t "d/n k n x/d/n xd" 5 A -- .; echo 1 >d/only; cap 6 A -- d/only >/dev/null; (norec mreg only:1 >/dev/null 2>&1); [ $? = 1 ]'
  gate_case '已消失的檔名含萬用字元：與樣式相符的別檔各自判定' 0 '' 't() { local w=$1 o; shift; o=$(cap "$@" 2>&1) || { echo "$*: $o"; exit 9; }; o=$(sed -n "s/^GONE //p" <<<"$o" | LC_ALL=C sort | tr "\n" ";"); [ "$o" = "$w" ] || { echo "$*: $o"; exit 8; }; }
    mkdir d "[ab]" a c; for f in ax "[ab]x" d/ax "d/[ab]x" a/x b "[ab]/k" c/x "[cd]"; do echo 1 >"${f:?}"; done; cap 1 A -- . >/dev/null; rm ax "[ab]x" "d/[ab]x" a/x b "[cd]"
    t "ax;" 2 A -- ax; t "[ab]x;" 2 B -- "[ab]x"; t "[ab]x;ax;" 3 A -- ax "[ab]x"; t "" 3 B -- "[ab]"; t "d/[ab]x;" 3 C -- d; echo 1 >ax; t "[ab]x;" 4 A -- ax "[ab]x"; t "[cd];" 4 B -- c/x "[cd]"'
  gate_case '--staged 給經過 symlink 的目錄：git 不認得，不當成實際目錄記為已消失' 0 'ROUND=2' 'mkdir -p d/e; echo 1 >d/e/k; echo 1 >d/e/n; git add .; gc -m z; echo 1 >d/e/m; cap 1 A -- d >/dev/null; rm d/e/m; ln -s d l; o=$(cap 2 A --staged -- a.txt l/e) || exit; echo "$o"; [[ $o != *GONE* ]]'
  gate_case '判定已消失時 git 失敗 → 2 且無紀錄' 2 '讀取 tree 失敗' 'gone; fake git "*--name-only*"; cap 2 A --staged -- n; rc=$?; [ ! -e "$G/captures/r2-A" ] || exit 9; exit $rc'
  gate_case '挑選路徑時 git 失敗 → 2' 2 '讀取 index 失敗' 'gone; fake git "*:\(top,literal\)n"; cap 2 A -- n'
  gate_case 'gitattributes 標為二進位的文字檔仍送出全文，真正的二進位檔不送' 0 '' 'printf "a.txt -diff\n中.txt binary\n" >>.git/info/attributes; echo SEE1 >a.txt; echo SEE2 >中.txt; printf "x\0y" >z; echo SEE3 >p.txt; cap 1 A -- a.txt 中.txt z p.txt >/dev/null || exit; for w in SEE1 SEE2 SEE3; do [ "$(grep -ac "^+$w\$" "$M.d1A")" -eq 1 ] || exit 9; done; [ "$(grep -ac "^diff --git" "$M.d1A")" -eq 4 ] && [ "$(grep -c "^Binary files" "$M.d1A")" -eq 1 ]'
  gate_case 'gitattributes 標為二進位：子目錄執行、--delta-from、刪除的檔也送出全文' 0 '' 'echo "* -diff" >>.git/info/attributes; mkdir d; echo ONE >d/x; cd d; cap 1 A -- x >/dev/null || exit; echo TWO >x; cap 2 A --delta-from 1 -- x >/dev/null || exit; grep -q "^-ONE" "$M.d2A" && grep -q "^+TWO" "$M.d2A" || exit 9; rm ../a.txt; cap 3 A -- ../a.txt >/dev/null || exit; ! grep -q "^Binary" "$M.d3A" && grep -q "^-" "$M.d3A"'
  gate_case '舊版含 NUL、新版是文字：送出新版全文，不印 BINARY' 0 'CRGATE=' 'printf "x\0y" >z; cp z w; git add .; git commit -qm z; echo "w -diff" >>.git/info/attributes; echo SEE1 >z; echo SEE2 >w; o=$(cap 1 A -- z w) || exit; [[ $o != *BINARY* ]] && ! grep -q "^Binary" "$M.d1A" || exit 9; for w in SEE1 SEE2; do [ "$(grep -c "^+$w\$" "$M.d1A")" -eq 1 ] || exit 7; done; rvw 1 A DONE >/dev/null; o=$(snp z w) || exit; echo "$o"; [[ $o != *BINARY* ]]'
  gate_case '舊版含 NUL、新版是文字：沒改的行也送出，且 diff 不含 NUL' 0 '' 'printf "k1\nk2\nk3\nk4\nk5\nk6\n\0\n" >w; git add w; gc -m w; printf "k1\nk2\nk3\nk4\nk5\nk6\nend\n" >w; cap 1 A -- w >/dev/null || exit; [ "$(grep -c "^+k[1-6]\$" "$M.d1A")" -eq 6 ] && [ "$(tr -dc "\000" <"$M.d1A" | wc -c)" -eq 0 ]'
  gate_case '新版或刪除前的舊版含 NUL：capture 與 snap 都印 BINARY，文字檔不印' 0 'CRGATE=' 'printf "x\0y" >z; git add .; git commit -qm z; rm z; printf "1\0" >"新 檔"; echo "* -diff" >>.git/info/attributes; echo x >a.txt; rm b.txt; w=$(printf "BINARY z\nBINARY 新 檔"); o=$(cap 1 A -- .) || exit; [ "$(sed 1d <<<"$o")" = "$w" ] || exit 9; rvw 1 A DONE >/dev/null; o=$(snp a.txt b.txt z "新 檔") || exit; echo "$o"; [ "$(grep BINARY <<<"$o")" = "$w" ]'
  gate_case '一次刪除多個二進位與標為二進位的文字檔：各印一次 BINARY，文字內容都送出' 0 '' 'for f in y z; do printf "x\0y" >"${f:?}"; done; echo "[bc].txt -diff" >>.git/info/attributes; git add .; gc -m z; rm y z b.txt c.txt; o=$(cap 1 A -- .) || exit; [ "$(sed 1d <<<"$o")" = "$(printf "BINARY y\nBINARY z")" ] || exit 9; [ "$(grep -c "^Binary files" "$M.d1A")" -eq 2 ] && [ "$(grep -c "^-[bc]1\$" "$M.d1A")" -eq 2 ]'
  gate_case '含 NUL 的檔改成 submodule：照常送審 → 0' 0 'CRGATE=' 'printf "x\0y" >sub; git add sub; git commit -qm z; git rm -q sub; subrepo; o=$(cap 1 A -- sub) || exit; [[ $o != *BINARY* ]] && grep -q "^+Subproject commit" "$M.d1A" || exit 9; rev 1 A; snp sub'
  gate_case '經 symlink 的絕對路徑：指到現存、新增、已刪除的檔與 submodule → 0，不存在的 → 2' 0 'ROUND=1' 'ln -s "$PWD" "${M:?}.ln"; subrepo; git config submodule.sub.ignore all; git config -f .gitmodules submodule.sub.path sub; git config -f .gitmodules submodule.sub.url x; echo 1 >n; git add n; git rm -q b.txt; for f in n b.txt sub; do cap 3 $f --staged -- "$M.ln/$f" 2>/dev/null || { [ $f = b.txt ] && cap 3 b --staged -- "$M.ln/$f"; } || exit 8; done; echo x>a.txt; git add a.txt; o=$(cap 2 A --staged -- "$M.ln/typo" 2>&1); [ $? = 2 ] && [[ $o == *從未送審過* ]] || exit 9; cap 1 A --staged -- "$M.ln/a.txt"'
  gate_case '維度：11 個已消失的檔（特殊檔名、symlink、submodule、三層），以 ../../ 、絕對、別名路徑給，重複出現只記一次；隔多輪與 commit 後仍認得' 0 'CRGATE=' "$DIM"'ln -s "$(pwd -P)" "${M:?}.ln"; mkdir -p s/t/u; sm sub; ln -s a.txt l; q=$(printf "\47"); N=("p:q=r|s" "*" "[x]" -x "it${q}s" "中 文" s/t/u/n s/n n); for f in "${N[@]}"; do echo 1 >"${f:?}"; done; echo x >a.txt; cap 1 A -- . >/dev/null; rvw 1 A DONE "finding=1|RED|new|secret|p:q=r|s:1" "finding=2|RED|new|secret|sub:1" "finding=3|RED|new|secret|s/t/u/n:9" >/dev/null || exit 8; for f in "${N[@]}" l; do rm -- "${f:?}"; done; mv sub "${M:?}.cp"; git add a.txt; gc -m z; echo k >s/t/u/k; for i in 2 9; do cap $i A -- c.txt >/dev/null; done
    cd s/t/u; D=("${N[@]/#/../../../}"); o=$(cap 11 A -- n "$M.ln/sub" "${D[@]}" "$M.ln/s/n" "$(cd ../../..; pwd -P)/l" ../../../sub "${D[8]}" ../../../b.txt) || { echo "$o"; exit 7; }; same "$(sed 1d <<<"$o" | srt)" "$(printf "GONE %s\n" "${N[@]}" sub l | srt)"; rvw 11 A DONE "review=r1-A-1|accept|p:q=r|s" "review=r1-A-2|accept|sub" "review=r1-A-3|accept|s/t/u/n" >/dev/null || exit 6; echo y >../../../b.txt; cap 12 A -- ../../../b.txt >/dev/null; rvw 12 A DONE >/dev/null; snp ../../../b.txt'
  gate_case '檔名含冒號、只登記過問題就被刪除：印 GONE、可認可 → 0' 0 'CRGATE=' 'echo k >p:q; echo x >a.txt; cap 1 A -- a.txt >/dev/null; mreg p:q:1 >/dev/null || exit 9; rm p:q; o=$(cap 2 A -- a.txt p:q 2>&1) || { echo "$o"; exit 8; }; [ "$(sed 1d <<<"$o")" = "GONE p:q" ] || exit 7; rvw 2 A DONE "review=m-1|accept|p:q" >/dev/null || exit 6; snp a.txt'
  gate_case '問題在 git add -N 的檔、決定不提交：index 組認可 → 0' 0 'CRGATE=' 'echo k >key; git add -N key; echo 2 >a.txt; cap 1 A -- a.txt key >/dev/null; rvw 1 A DONE "finding=1|RED|new|secret|key:1" >/dev/null || exit 8; cap 2 A -- a.txt >/dev/null; rvw 2 A DONE >/dev/null || exit 8; [[ $(cap 2 I --staged -- key) == *"GONE key"* ]] || exit 7; rvw 2 I DONE "review=r1-A-1|accept|key" >/dev/null || exit 6; snp a.txt'
  gate_case '以目錄送審：只有開頭相同的別的目錄，其下已消失的檔不記進來，另一組可送審 → 0' 0 'GONE dn/x' 'mkdir d dn; echo 1 >d/k; echo 1 >dn/x; echo 1 >dn/k; cap 1 A -- d dn >/dev/null; rm dn/x; o=$(cap 2 A -- d) || exit 8; [[ $o != *GONE* ]] || { echo "$o" | sed s/GONE/X/; exit 9; }; cap 2 B -- dn'
  gate_case '已消失的檔與同組現存目錄只有開頭相同：仍記為已消失 → 0' 0 'GONE n' 'mkdir nn; echo 1 >nn/x; echo 1 >n; cap 1 A -- n nn >/dev/null; rm n; cap 2 A -- n nn'
  gate_case '同輪兩組都送審同一個已消失、名稱含空白的檔 → 2；同一組給兩次只記一次' 2 '同一輪已有另一組送審此路徑: 中 文' 'gone "中 文"; o=$(cap 2 A -- "中 文" "./中 文") || exit 8; [ "$(sed 1d <<<"$o")" = "GONE 中 文" ] || { echo "$o" | sed s/同一輪/X/; exit 9; }; cap 2 B -- a.txt "中 文"'
  gate_case '以目錄送審：先前送審過、名稱含空白的檔仍在，不印 GONE → 0' 0 'ROUND=2' 'mkdir d; echo 1 >"d/中 文"; cap 1 A -- d >/dev/null; o=$(cap 2 A -- d) || exit; echo "$o"; [[ $o != *GONE* ]]'
  # 紀錄依檔名順序載入（r1 r10 r11 r12 r2 … r9）：第 10 輪是 1 號、第 9 輪是 11 號，編號只比結尾就會混在一起
  gate_case '送審 12 筆：1 號與 11 號紀錄不混用（自審的新檔、reviewer 看過與否、認可的內容）→ 0' 0 'CRGATE=' "$DIM"'P=basic; for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo 1 >f${i:?}; done; cp b.txt "${M:?}.b"; echo x >a.txt; cap 1 A -- f1 a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null || exit 9; for i in 2 3 4 5 6 7 8 11; do cap $i A -- f$i >/dev/null; done; echo z >a.txt; echo 2 >b.txt; cap 9 A -- f9 a.txt b.txt >/dev/null; echo y >a.txt; cat "$M.b" >b.txt; cap 10 A -- f10 a.txt b.txt >/dev/null; echo 3 >b.txt; cap 12 A -- f12 b.txt >/dev/null; same "$(slf 10 A | sed 1,2d)" "SELF-NEW f10"; rvw 10 A DONE "review=r1-A-1|accept|a.txt" >/dev/null || exit 8; same "$(slf 12 A | sed 1,2d | sort)" "$(printf "SELF-NEW %s\n" b.txt f12)"; snp a.txt b.txt f12'
  gate_case '檔名就叫 head、tree 而沒有列入送審：刪除、修改都不會被當成送審過 → 4' 4 'UNREVIEWED tree（沒有完整送審過）' 'echo 1 >head; echo 1 >tree; git add head tree; gc -m z; ok1 a.txt; rm head; echo 2 >tree; o=$(snp head tree); rc=$?; echo "$o"; [[ $o == *"UNREVIEWED head（沒有完整送審過）"* ]] || exit 9; exit $rc'
  gate_case '已消失的檔，上層目錄名稱含 160000、120000：不當成 submodule 或連結，別的檔照常可改 → 0' 0 'CRGATE=' 'd="k 120000 160000 k"; mkdir "$d"; echo 1 >"${d:?}/k"; gone "$d/n"; echo ok >b.txt; cap 2 A -- a.txt b.txt "$d" "$d/n" >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|$d/n" >/dev/null || exit 8; echo z >b.txt; cap 3 A -- b.txt >/dev/null; rvw 3 A DONE >/dev/null || exit 7; snp a.txt b.txt "$d"'
  gate_case '字面比不到、但 git 認得還在的檔（macOS 檔名正規化，以替身模擬）：不記為已消失 → 0' 0 'ROUND=2' 'gone; export FAKE_RC=0; fake git "diff-tree*--name-only*:\(literal\)n" n; o=$(cap 2 A --staged -- a.txt n) || exit; echo "$o"; [[ $o != *GONE* ]]'
  gate_case '字面比不到、只在這次內容裡的新檔（macOS 檔名正規化，以替身模擬）：照常送審 → 0' 0 'ROUND=1' 'export FAKE_RC=0; fake git "diff-tree*--name-only*\ $(git write-tree)\ --\ :\(literal\)zz" zz; o=$(cap 1 A --staged -- zz) || { echo "$o"; exit 9; }; echo "$o"; [[ $o != *GONE* ]]'
  gate_case '已消失的檔與名稱較短的檔各自判定：現存的 n 不遮住 nn、z/n；送審過的 n 不讓 nn、z/n 變成認得 → 0' 0 '' 't() { local w=$1 o; shift; o=$(cap "$@" 2>&1) && [ "$(sed 1d <<<"$o" | sed "s/^GONE //" | xargs)" = "$w" ] || { echo "$*: $o"; exit 9; }; }; f() { for x in nope z/n; do o=$(norec mreg $x:1 2>&1); [ $? = 1 ] && [[ $o == *都沒有這個檔* ]] || { echo "$1 $x: $o"; exit 8; }; o=$(cap 90 A --staged -- $x 2>&1); [ $? = 2 ] && [[ $o == *從未送審過* ]] || { echo "$1 $x: $o"; exit 7; }; done; }; mkdir -p z d/z/d nd s/n; echo 1 >n; cap 1 A -- n >/dev/null; f 現存; rm n; cap 2 A -- n >/dev/null; f 已消失
    echo 1 >nd/k; echo 1 >s/n/k; t "" 3 A -- nd s/n; echo 1 >n; for x in nn z/n d/n d/nn d/z/d/n; do echo 1 >"${x:?}"; done; cap 4 A -- . >/dev/null; rm nn z/n d/nn d/z/d/n; t "nn z/n" 5 A -- n nn z/n; t "d/nn d/z/d/n" 5 B -- d; rm n; t n 6 A -- n; t "nn z/n" 6 B -- nn z/n; t "n nn z/n" 7 A -- n nn z/n'
  gate_case 'repo 內有與 repo 同名的目錄、檔：不當成 repo 根 → 0' 0 'FINDING m-1 RED new D1 a b:1' 'mkdir -p "$M.cp/a b/a b" "$M.cp/z/a b"; cd "$M.cp/a b"; git init -q .; echo 1 >"a b/k"; echo 1 >n; git add "a b"; gc -m i; cap 1 A -- . >/dev/null; rm n; o=$(cap 2 A -- "a b") && [[ $o != *GONE* ]] || { echo "$o"; exit 9; }; cd "$M.cp/z/a b"; git init -q .; echo 1 >"a b"; R=20260101000009; cap 1 B -- "a b" >/dev/null || exit 8; mreg "a b:1"'
  gate_case '檔名正規化後認得還在的檔排在前面（以替身模擬）：後面已消失的檔仍記下 → 0' 0 'GONE m' 'gone; echo 1 >m; cap 2 B -- m >/dev/null; rm m; export FAKE_RC=0; fake git "diff-tree*--name-only*:\(literal\)n" n; o=$(cap 3 A --staged -- a.txt n m) || exit; echo "$o"; [ "$(sed 1d <<<"$o")" = "GONE m" ]'
  gate_case '檔名正規化：只在 HEAD 內還有的已刪除檔也認得（以替身模擬）→ 0' 0 'ROUND=1' 'git rm -q a.txt; export FAKE_RC=0; fake git "diff-tree*--name-only*^{tree}\ --\ :\(literal\)zz" zz; o=$(cap 1 A --staged -- zz) || exit; echo "$o"; [[ $o != *GONE* ]]'
  gate_case '以目錄送審（結尾帶 /、/.、..、目前目錄的絕對路徑）：只管這個目錄，同輪另一組仍可送審別處已消失的檔 → 0' 0 'GROUP=B' 'mkdir -p s/t; echo 1 >s/t/k; git add s; gc -m s; echo 1 >s/m; cap 1 Z -- s/m >/dev/null; gone; rm s/m; r=1; t() { r=$((r + 1)); o=$(cap $r A -- "$1") && [ "$(sed 1d <<<"$o")" = "GONE s/m" ] || { echo "$1: $o"; exit 9; }; }; t s; t s/; t s/.; cd s; t "$(pwd)"; t "$(pwd -P)"; cd t; t ..; cap $r B -- ../../n'
  gate_case '指到 repo 根的連結排在別的檔後面：已刪除的新檔也記為已消失 → 0' 0 'GONE n' 'gone; ln -s "$(pwd -P)" "${M:?}.ln"; cap 2 A -- a.txt "$M.ln"'
  gate_case '存在的檔後面接著不存在的目錄、或沒 stage 的檔（前面的檔名是萬用字元）→ 2，不沿用前一個的結果' 2 '同一 run 從未送審過: b1' 'echo 1 >"b*"; git add "b*"; echo 1 >b1; for f in no/ b1; do o=$(cap 1 A --staged -- a.txt "b*" $f 2>&1); r=$?; echo "$o"; [ $r = 2 ] || exit 9; done; exit 2'
  gate_case '送審過的檔（名稱含空白）變成被 ignore 的同名目錄，結尾帶不帶斜線都 → 0 且印 GONE' 0 'GONE 空 白' 'echo 1 >"空 白"; cap 1 A -- "空 白" >/dev/null; mv "空 白" "${M:?}.cp"; mkdir "空 白"; echo 1 >"空 白/x"; echo "空 白/" >.git/info/exclude; echo x >a.txt; cap 2 A -- a.txt "空 白" >/dev/null || exit 9; cap 3 A -- a.txt "空 白/"'
}

# reviewed：每種壞報告 → rc 1 且紀錄目錄一個位元都沒變
# bad_case <名稱> <期望輸出片段> <對報告檔 $F 動手腳的 script>；報告原本合格（r1-A 一筆 RED、認可 m-1）
bad_case() {
  gate_case "壞報告：$1 → 1 且不記錄" 1 "$2" 'echo x>a.txt; echo x>b.txt; cap 1 A -- a.txt >/dev/null; cap 1 B -- b.txt >/dev/null; mreg a.txt:1 >/dev/null; F="$M.rep"
    mk "$F" 1 A DONE "finding=1|RED|new|D1|a.txt:1" "review=m-1|accept|a.txt"; ed() { sed "$@" "$F" >"${F:?}.t" && cat "$F.t" >"${F:?}"; }
    '"$3"'
    norec sub 1 A "$F"'
}
report_bad() {
  gate_case '壞報告對照組：未動手腳的報告 → 0 且印完整編號' 0 'FINDING r1-A-1 RED new D1 a.txt:1' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; mreg a.txt:1; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" "review=m-1|accept|a.txt"'
  bad_case '沒有機器區塊' '沒有完整的機器區塊' 'echo "TOTAL: 0" >"${F:?}"'
  gate_case '壞報告：各欄位多一個字、路徑寫法、不相鄰的重複流水號 → 都是 1 且不記錄；同級多筆的 total 照算' 0 'STATUS=DONE' 'echo x>a.txt; mkdir s; echo 1>s/x; cap 1 A -- a.txt s >/dev/null; mreg a.txt:1 >/dev/null; b=$(recs); F="$M.rep"; mk "$M.ok" 1 A DONE "finding=1|RED|new|D1|a.txt:1" "review=m-1|accept|a.txt"
    t() { o=$(sub 1 A "$F" 2>&1); [ $? = 1 ] && [[ $o == *"$1"* ]] || { echo "$1: $o"; exit 9; }; }; e() { sed "$1" "$M.ok" >"${F:?}"; t "$2"; }
    e "s/^CRGATE-REPORT v1/&0/" 不是剛好一個; e "s/^run=.*/&0/" 與送審紀錄不符; e "s/^status=.*/&X/" "status 行不合格式"; e "s/^total=.*/&0/" "total 與實際筆數不符"; e "s/^CRGATE-END/&X/" "total 之後須為"; e "s/accept|a.txt/accept|a.tx/" "不在本組送審路徑內: a.tx"
    e "/^finding=/s/\$/x/" 不認得的行; e "s/^CRGATE-REPORT/  &/" 不是剛好一個; e "s/^run=/x&/" 與送審紀錄不符; e "s/^finding=/x&/" 不認得的行; e "s/^review=/x&/" 不認得的行; e "s/^total=/&&/" "total 與實際筆數不符"; e "s/^CRGATE-END/x&/" "total 之後須為"
    for f in s//x s/./x s/../a.txt /a.txt s/x/; do e "s#|a.txt:1#|$f:1#" "檔案路徑須相對 repo 根目錄"; done; mk "$F" 1 A DONE "finding=1|RED|new|D1|a.txt:1" "finding=2|RED|new|D1|a.txt:1" "finding=1|RED|new|D1|a.txt:1"; t 流水號重複; [ "$b" = "$(recs)" ] || exit 8
    set --; n=0; for l in RED IMPORTANT GENERAL BLUE; do for i in 1 2; do n=$((n + 1)); set -- "$@" "finding=$n|$l|new|-|a.txt:$n"; done; done; rvw 1 A DONE "$@"'
  bad_case '兩個機器區塊' '不是剛好一個' 'cat "$F" >"${F:?}.t"; cat "$F.t" >>"${F:?}"'
  gate_case '說明文字的句中提到區塊標記：照收；多筆問題依序逐筆印出' 0 '' 'cap 1 A -- a.txt b.txt >/dev/null; mk "$M.rep" 1 A DONE "finding=2|RED|new|D1|a.txt:7" "finding=1|BLUE|existing|-|b.txt:8" "finding=3|GENERAL|new|go|a.txt:9"; { echo "以下 CRGATE-REPORT v1 為機器區塊"; cat "$M.rep"; echo "見 CRGATE-END 之前"; } >"${M:?}.r"; o=$(sub 1 A "$M.r") || { echo "$o"; exit 9; }; echo "$o"; [ "$o" = "$(printf "%s\n" "REVIEWED RUN=$R ROUND=1 GROUP=A STATUS=DONE" "FINDING r1-A-2 RED new D1 a.txt:7" "FINDING r1-A-1 BLUE existing - b.txt:8" "FINDING r1-A-3 GENERAL new go a.txt:9")" ]'
  gate_case '多行 review= 逐行核對：第一、中間、最後一行有錯都拒收' 0 '' 'cap 1 A -- a.txt >/dev/null; for i in 1 2 3; do mreg a.txt:$i >/dev/null; done; for i in 1 2 3; do set --; for j in 1 2 3; do if [ $i = $j ]; then set -- "$@" "review=m-9|accept|a.txt"; else set -- "$@" "review=m-$j|accept|a.txt"; fi; done; o=$(norec rvw 1 A DONE "$@" 2>&1); [ $? = 1 ] && [[ $o == *"不存在的編號: m-9"* ]] || { echo "$i: $o"; exit 9; }; done'
  bad_case '區塊沒有結尾' '沒有完整的機器區塊' 'ed "/^CRGATE-END/,\$d"'
  bad_case '區塊外多一個縮排的結尾' '不是剛好一個' 'echo "  CRGATE-END" >>"${F:?}"'
  bad_case '版本不符' '不是剛好一個' 'ed "s/^CRGATE-REPORT v1/CRGATE-REPORT v2/"'
  bad_case '有不認得的行' '不認得的行: note=hi' 'ed "s/^status=.*/&@note=hi/" ; tr "@" "\n" <"$F" >"${F:?}.t"; cat "$F.t" >"${F:?}"'
  bad_case '區塊內有空行' '不認得的行' 'ed "/^finding=/G"'
  bad_case '等級不合法' '不認得的行: finding=1|HIGH' 'ed "s/|RED|/|HIGH|/"'
  bad_case '判準不合法' '不認得的行: finding=' 'ed "s/|D1|/|D8|/"'
  bad_case '行號不是數字' '不認得的行: finding=' 'ed "s/a.txt:1\$/a.txt:x/"'
  bad_case '檔案路徑不是相對 repo 根' '檔案路徑須相對 repo 根目錄' 'ed "s#|a.txt:1#|./a.txt:1#"'
  bad_case '問題位置是目錄' '問題位置無效（是目錄，須指到檔案）: finding=1|RED|new|D1|s:1' 'mkdir s; echo 1 >s/x; ed "s/|a.txt:1\$/|s:1/"'
  bad_case '問題位置是只剩 HEAD 內有的目錄' '問題位置無效（是目錄，須指到檔案）: finding=1' 'mkdir s; echo 1 >s/x; git add s; git commit -qm s; git rm -qr s; ed "s/|a.txt:1\$/|s:1/"'
  bad_case '問題位置哪裡都沒有' '都沒有這個檔）: finding=1|RED|new|D1|typo:1' 'ed "s/|a.txt:1\$/|typo:1/"'
  bad_case 'status 不合法' 'status 行不合格式' 'ed "s/^status=.*/status=OK/"'
  bad_case '流水號重複' '流水號重複' 'mk "$F" 1 A DONE "finding=1|RED|new|D1|a.txt:1" "finding=1|BLUE|new|-|a.txt:2"'
  bad_case 'total 不符' 'total 與實際筆數不符' 'ed "s/RED:1/RED:0/"'
  bad_case '缺 total' '不認得的行: CRGATE-END' 'ed "/^total=/d"'
  bad_case 'total 之後還有問題' 'total 之後須為 CRGATE-END' 'ed "/^total=/{p;s/.*/finding=2|RED|new|D1|a.txt:2/;}"'
  gate_case '壞報告：第二筆的流水號被重複 → 1 且不記錄' 1 '流水號重複' 'cap 1 A -- a.txt b.txt >/dev/null; norec rvw 1 A DONE "finding=1|BLUE|new|-|a.txt:1" "finding=2|RED|new|D1|a.txt:2" "finding=2|RED|new|D1|b.txt:3"'
  gate_case '維度：11 筆問題照收（檔名含 : = | 空白、萬用字元、引號，三層）；重複的流水號在第一、中間、最後 → 1 且不記錄' 0 'FINDING r1-A-11 RED new D1 s/t/u/n:11' "$DIM"'mkdir -p s/t/u; q=$(printf "\47"); N=("p:q=r|s" "p:q" "*" "[x]" -x "it${q}s\"" "中 文" "review=m-1|accept|x" n s/n s/t/u/n); F=(); i=0; for f in "${N[@]}"; do i=$((i + 1)); [ $i -gt 8 ] || echo 1 >"${f:?}"; echo 1 >"${f:?}"; F+=("finding=$i|RED|new|D1|$f:$i"); done; cap 1 A -- . >/dev/null; b=$(recs); mk "$M.ok" 1 A DONE "${F[@]}"
    for x in 2:1 6:5 11:10 11:1; do sed "s/^finding=${x%:*}|/finding=${x#*:}|/" "$M.ok" >"${M:?}.rep"; o=$(sub 1 A "$M.rep" 2>&1); [ $? = 1 ] && [[ $o == *流水號重複* ]] || { echo "$x: $o"; exit 9; }; done; same "$(recs)" "$b"; o=$(sub 1 A "$M.ok") || { echo "$o"; exit 8; }; echo "$o"; same "$(sed 1d <<<"$o")" "$(i=0; for f in "${N[@]}"; do i=$((i + 1)); echo "FINDING r1-A-$i RED new D1 $f:$i"; done)"'
  bad_case 'total 行被截短' 'total 與實際筆數不符: total=RED:1' 'ed "s/^total=.*/total=RED:1/"'
}

# 壞報告：與紀錄對不上的；以及紀錄檔本身損毀
report_refs() {
  bad_case 'run 對不上' 'run / round / group / diff 與送審紀錄不符' 'ed "s/^run=[0-9]*/run=20250101000000/"'
  bad_case 'round 對不上' 'run / round / group / diff 與送審紀錄不符' 'ed "s/round=1/round=2/"'
  bad_case 'group 對不上' 'run / round / group / diff 與送審紀錄不符' 'ed "s/group=A/group=B/"'
  bad_case 'diff 對不上' 'run / round / group / diff 與送審紀錄不符' 'ed "s/diff=...../diff=00000/"'
  bad_case '送審的 diff 檔已變動' '送審的 diff 檔已變動或讀不到' 'echo >>"${M:?}.d1A"'
  bad_case '送審的 diff 檔不見了' '送審的 diff 檔已變動或讀不到' 'rm "${M:?}.d1A"'
  bad_case 'review 指到不存在的編號' 'review 指到不存在的編號: r9-A-1' 'ed "s/^review=m-1/review=r9-A-1/"'
  bad_case 'review 指到本報告自己的問題' 'review 指到不存在的編號: r1-A-1' 'ed "s/^review=m-1/review=r1-A-1/"'
  bad_case '依據的檔不在本組' '不在本組送審路徑內: b.txt' 'ed "s/|accept|a.txt/|accept|b.txt/"'
  bad_case '依據的檔沒包含問題所在檔' '沒有包含問題所在的檔: b.txt' 'mreg b.txt:1 >/dev/null; ed "s/^review=m-1/review=m-2/"'
  gate_case '壞報告：依據的檔只是所在檔的前綴相同 → 1 且不記錄' 1 '沒有包含問題所在的檔: a.txt' 'echo x>a.txt; echo x>a.txt.sh; cap 1 A -- a.txt a.txt.sh >/dev/null; mreg a.txt:1 >/dev/null; norec rvw 1 A DONE "review=m-1|accept|a.txt.sh"'
  gate_case '壞報告：依據的檔只是與所在檔結尾相同 → 1 且不記錄' 1 '沒有包含問題所在的檔: a.txt' 'mkdir s; echo q >s/a.txt; echo x >a.txt; cap 1 A -- a.txt s/a.txt >/dev/null; mreg a.txt:1 >/dev/null; cap 1 B -- b.txt >/dev/null; cap 2 A -- s/a.txt >/dev/null; o=$(norec rvw 2 A DONE "review=m-1|accept|a.txt" 2>&1); [ $? = 1 ] && [[ $o == *"不在本組送審路徑內: a.txt"* ]] || exit 9; norec rvw 1 A DONE "review=m-1|accept|s/a.txt"'
  gate_case '同一份報告認可 r1-A-1、退回 r1-A-10 → 0；只有 AB 組送審時不收 A 組的報告' 0 'STATUS=DONE' 'echo x>a.txt; cap 1 AB -- b.txt >/dev/null; cp "$M.d1AB" "${M:?}.d1A"; o=$(rvw 1 A DONE 2>&1); [ $? = 1 ] && [[ $o == *"沒有第 1 輪 A 組的送審紀錄"* ]] || exit 9; rm "${M:?}.d1A"; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=10|RED|new|D1|a.txt:2" "finding=1|RED|new|D1|a.txt:1" || exit; cap 2 A -- a.txt >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|a.txt" "review=r1-A-10|reject|a.txt"'
  gate_case '只有 r1-A-10 時，認可與忽略 r1-A-1 都是不存在的編號 → 1 且不記錄' 1 'review 指到不存在的編號: r1-A-1' 'cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=10|RED|new|D1|a.txt:2" >/dev/null || exit 8; o=$(norec wv user r1-A-1 r 2>&1); [ $? = 1 ] && [[ $o == *"沒有這個編號: r1-A-1"* ]] || exit 9; cap 2 A -- a.txt >/dev/null; norec rvw 2 A DONE "review=r1-A-1|accept|a.txt"'
  bad_case '同一編號又認可又退回' '又 accept 又 reject' 'ed "s/^review=.*/&@review=m-1|reject|a.txt/"; tr "@" "\n" <"$F" >"${F:?}.t"; cat "$F.t" >"${F:?}"'
  gate_case '壞報告：同一份報告已用過 → 1 且不記錄' 1 '同一份報告已用過' 'cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null || exit 8; cp "$M.r1A" "${M:?}.copy"; norec sub 1 A "$M.copy"'
  gate_case '三份報告（第一行就是區塊開頭）都登記後，每一份再送都算已用過 → 1 且不記錄' 1 '同一份報告已用過' 'cap 1 A -- a.txt >/dev/null; for i in 1 2 3; do mk "$M.p$i" 1 A PARTIAL "finding=$i|BLUE|new|-|a.txt:$i"; sed 1d "$M.p$i" >"${M:?}.t"; cat "$M.t" >"${M:?}.p${i:?}"; sub 1 A "$M.p$i" >/dev/null || exit 8; done; for i in 1 2; do o=$(norec sub 1 A "$M.p$i" 2>&1); [ $? = 1 ] && [[ $o == *已用過* ]] || exit 9; done; norec sub 1 A "$M.p3"'
  gate_case '壞報告：流水號與同輪同組先前的報告重複 → 1 且不記錄' 1 '請接續編號' 'cap 1 A -- a.txt >/dev/null; rvw 1 A PARTIAL "finding=1|RED|new|D1|a.txt:1" >/dev/null || exit 8; norec rvw 1 A DONE "finding=1|RED|new|D1|a.txt:2"'
  gate_case '沒有對應的送審紀錄 → 1 且不記錄' 1 '沒有第 2 輪 A 組的送審紀錄' 'cap 1 A -- a.txt >/dev/null; mk "$M.rep" 1 A DONE; norec sub 2 A "$M.rep"'
  gate_case '別組認可 → 1 且不記錄' 1 'r1-A-1 依據的檔不在本組送審路徑內: a.txt' 'echo x>a.txt; echo x>b.txt; cap 1 A -- a.txt >/dev/null; cap 1 B -- b.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null || exit 8; norec rvw 1 B DONE "review=r1-A-1|accept|a.txt"'
  gate_case '報告內容不會被執行' 0 'STATUS=DONE' ': >"\$(touch pwned)\`touch pwned\`%s%n"; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|BLUE|new|-|\$(touch pwned)\`touch pwned\`%s%n:1" || exit; [ ! -e pwned ] && grep -qF "%s%n:1" "$G/reports/1"'
  local pre='echo x>a.txt; ok1 a.txt; '
  # hurt <期望片段> <檔> <sed 式或 -a 要加在檔尾的文字>：弄壞一份紀錄後 waive 須拒絕追加，再還原
  local hurt='hurt() { cp "$G/$2" "${M:?}.keep"; if [ "$3" = -a ]; then printf "%b" "$4" >>"${G:?}/${2:?}"; else sed "$3" "$M.keep" >"${G:?}/${2:?}"; cmp -s "$M.keep" "$G/$2" && { echo "沒弄壞: $3"; exit 9; }; fi
    o=$(wv user m-1 r 2>&1); [ $? = 2 ] && [[ $o == *"$1，拒絕追加"* ]] || { echo "$2 $3: $o"; exit 9; }; cat "$M.keep" >"${G:?}/${2:?}"; }; '
  gate_case '送審紀錄與 run 檔的各種損毀都拒收' 0 'WAIVED m-1' "$hurt$pre"'mreg a.txt:1 >/dev/null; b="送審紀錄損毀 r1-A"; hurt "$b" captures/r1-A "s/^end 2/end 20/"; hurt "$b" captures/r1-A "\$d"; hurt "$b" captures/r1-A -a junk; hurt "$b" captures/r1-A "2s/	.*//"; hurt "$b" captures/r1-A "1s/	.*/	x/"
    cp "$G/captures/r1-A" "${G:?}/captures/r1-AB"; o=$(wv user m-1 r 2>&1); [ $? = 2 ] && [[ $o == *"送審紀錄損毀 r1-AB"* ]] || exit 8; rm "${G:?}/captures/r1-AB"
    hurt "run 檔損毀" run "1s/v1/v10/"; hurt "run 檔損毀" run "3s/=/=x/"; wv user m-1 r'
  gate_case '報告紀錄的各種損毀都拒收' 0 'WAIVED r1-A-1' "$hurt"'fixed; b="審完紀錄損毀"; f=reports/1; mkdir "$G/reports/d"; hurt "$b" $f "s/^end 1/end 10/"; hurt "$b" $f "\$d"; hurt "$b" $f -a junk; hurt "$b" $f -a "finding r1-A-2 RED new D1\ta.txt:1\n"; hurt "$b" $f "2s/	.*//"; hurt "$b" $f "2s/r1-A-1/r1-AB-1/"; hurt "$b" $f "2s/r1-A-1/r2-A-1/"; hurt "$b" $f "2s/finding/finding2/"
    hurt "$b" $f "1s/ [0-9a-f]*	/ abc	/"; hurt "$b" $f "1s/	.*//"; hurt "$b" $f "1s/\( [0-9a-f]*\)	/\1\1	/"; hurt "$b" $f "1s/report 1 A/report 1 B/"; hurt "$b" reviews "s/report=1/report=x/"; hurt "$b" reviews "s#report=1#report=./1#"; hurt "$b" reviews "s/report=1/report=9/"; mv "${G:?}/captures/r1-A" "${M:?}.c"; o=$(wv user r1-A-1 r 2>&1); [ $? = 2 ] && [[ $o == *"$b"* ]] || exit 6; mv "${M:?}.c" "${G:?}/captures/r1-A"; hurt "$b" reviews "s/1 A/1 B/"; hurt "$b" reviews -a "junk"
    sed "s/reviewer/self/" "$G/reviews" >"${M:?}.t"; cat "$M.t" >"${G:?}/reviews"; for i in 1 2; do sed "1s/reviewer [0-9a-f]*/self -x/" "$G/reports/$i" >"${M:?}.t"; cat "$M.t" >"${G:?}/reports/${i:?}"; done; o=$(wv user r1-A-1 r 2>&1); [ $? = 2 ] && [[ $o == *"$b"* ]] || exit 7
    for i in 1 2; do sed "1s/self -x/self -/" "$G/reports/$i" >"${M:?}.t"; cat "$M.t" >"${G:?}/reports/${i:?}"; done; wv user r1-A-1 r'
  gate_case '每種紀錄的每一行，行首或欄位尾多一個字都拒收' 0 '' "$hurt"'fixed; mreg a.txt:1 >/dev/null; wv user m-1 r >/dev/null; for x in "run 檔:run" "送審紀錄:captures/r1-A" "審完紀錄:reviews" "審完紀錄:reports/1" "審完紀錄:reports/2" "手動登記紀錄:manual/1" "忽略紀錄:waives/1"; do f=${x#*:}; n=$(wc -l <"$G/$f"); [ $n -ge 1 ] || exit 8; b="${x%%:*}損毀"; [ "${x%%:*}" != 送審紀錄 ] || b="$b r1-A"; for ((i = 1; i <= n; i++)); do hurt "$b" $f "${i}s/^/x/"; ! sed -n "${i}p" "$G/$f" | grep -q "	" || hurt "$b" $f "${i}s/	/x	/"; done; done'
  gate_case '手動登記與忽略紀錄的各種損毀都拒收，目錄權限不全也是' 0 'WAIVED m-1' "$hurt$pre"'mreg a.txt:1 >/dev/null; wv user m-1 r >/dev/null; for k in manual:手動登記 waives:忽略; do b="${k#*:}紀錄損毀"; f="${k%:*}/1"; hurt "$b" $f -a "\n"; hurt "$b" $f -a "more"; hurt "$b" $f "s/	.*//"; hurt "$b" $f "s/m*[a-z]*\( [a-zA-Z]\)/x\1/"; done
    [ "$(id -u)" = 0 ] || for m in 100 400; do chmod $m "$G/manual"; o=$(wv user m-1 r 2>&1); rc=$?; chmod 755 "$G/manual"; [ $rc = 2 ] && [[ $o == *"手動登記紀錄損毀"* ]] || exit 8; done; wv user m-1 r'
  gate_case '維度：11 份送審、報告、手動登記、忽略紀錄，弄壞或拿掉第一、中間、最後一份都拒收；特殊檔名讀得回來' 0 'WAIVED m-1' "$DIM$hurt"'N="p:q=r|s *[x]"; echo 1 >"${N:?}"; cap 1 A -- a.txt "$N" >/dev/null; rvw 1 A DONE "finding=1|BLUE|new|-|$N:1" >/dev/null; mreg "$N:1" >/dev/null; wv user m-1 "$N" >/dev/null; cd "$G"; for i in 2 3 4 5 6 7 8 9 10 11; do sed "1s/ 1 / $i /" captures/r1-A >"captures/r${i:?}-A"; sed "1s/ 1 / $i /; s/r1-A/r$i-A/" reports/1 >"reports/${i:?}"; sed "1!d; s/ 1 / $i /; s/=1/=$i/" reviews >"${M:?}.t"; cat "$M.t" >>"${G:?}/reviews"; sed "s/:1\$/:$i/" manual/1 >"manual/${i:?}"; sed "s/m-1 /m-$i /" waives/1 >"waives/${i:?}"; done; cd "$OLDPWD"; b=$(recs)
    for i in 1 6 11; do hurt "送審紀錄損毀 r$i-A" captures/r$i-A "\$d"; hurt 審完紀錄損毀 reports/$i "s/^finding/x/"; hurt 審完紀錄損毀 reviews "${i}s/DONE/OK/"; hurt 手動登記紀錄損毀 manual/$i "s/RED/BLUE/"; hurt 忽略紀錄損毀 waives/$i "s/user/x/"; for k in captures/r$i-A:審完 reports/$i:審完 manual/$i:手動登記 waives/$i:忽略; do f=${k%:*}; [ $i = 11 ] && [[ $f == [mw]* ]] && continue; mv "${G:?}/${f:?}" "${M:?}.t"; o=$(wv user m-1 r 2>&1); rc=$?; mv "${M:?}.t" "${G:?}/${f:?}"; [ $rc = 2 ] && [[ $o == *"${k#*:}紀錄損毀"* ]] || { echo "$k: $o"; exit 9; }; done; done; [ "$(recs)" = "$b" ] || exit 7; snp "$N" >/dev/null || exit 8; wv user m-1 r'
  gate_case '依據的檔名稱較短（問題在 a.txt.sh、s/a.txt，依據寫 a.txt），或組內只有名稱較短的檔 → 1 且不記錄' 1 '不在本組送審路徑內: s/a.txt' 'mkdir s; echo 1 >a.txt.sh; echo 1 >s/a.txt; cap 1 A -- a.txt a.txt.sh s/a.txt >/dev/null; mreg a.txt.sh:1 >/dev/null; mreg s/a.txt:1 >/dev/null; t() { o=$(norec "$@" 2>&1); [ $? = 1 ] && [[ $o == *"$w" ]] || { echo "$*: $o" | sed s/本組/X/; exit 9; }; }; w="沒有包含問題所在的檔: a.txt.sh"; t rvw 1 A DONE "review=m-1|accept|a.txt"; w="沒有包含問題所在的檔: s/a.txt"; t rvw 1 A DONE "review=m-2|accept|a.txt"; cap 2 A -- a.txt >/dev/null; w="不在本組送審路徑內: a.txt.sh"; t rvw 2 A DONE "review=m-1|accept|a.txt.sh"; norec rvw 2 A DONE "review=m-2|accept|s/a.txt"'
  gate_case '紀錄行被截短也拒收：結尾行、報告首行、送審紀錄的檔名 → 0' 0 'WAIVED m-1' "$hurt"'fixed; mreg a.txt:1 >/dev/null; for f in captures/r1-A:"送審紀錄損毀 r1-A" reports/1:審完紀錄損毀; do for x in "s/^end [0-9]*/end/" "s/^end [0-9]*//" "s/^end //"; do hurt "${f#*:}" "${f%%:*}" "$x"; done; done; hurt 審完紀錄損毀 reports/1 "1s/^report //"; cap 3 AB -- b.txt >/dev/null; for f in r3-A 3-AB; do mv "${G:?}/captures/r3-AB" "${G:?}/captures/${f:?}"; o=$(wv user m-1 r 2>&1); [ $? = 2 ] && [[ $o == *"送審紀錄損毀 ${f}，拒絕追加"* ]] || { echo "$f: $o"; exit 8; }; mv "${G:?}/captures/${f:?}" "${G:?}/captures/r3-AB"; done; k="$M.k"; mk "$k" 3 AB DONE; for x in "s/^\(run=.*\) diff=.*/\1/" "s/^run=//"; do sed "$x" "$k" >"${M:?}.e"; o=$(sub 3 AB "$M.e" 2>&1); [ $? = 1 ] && [[ $o == *"與送審紀錄不符"* ]] || { echo "$x: $o"; exit 7; }; done; wv user m-1 r'
  gate_case '一份報告認可三筆問題，依據有錯的在第一、中間、最後一筆（不在本組、沒包含所在檔、又認可又退回）：都拒收且指名是哪一筆' 0 '' 'cap 1 A -- a.txt c.txt >/dev/null; for i in 1 2 3; do mreg a.txt:$i >/dev/null; done; for x in "b.txt|依據的檔不在本組送審路徑內: b.txt" "c.txt|依據的檔沒有包含問題所在的檔: a.txt" "reject|又 accept 又 reject"; do for i in 1 2 3; do set --; for j in 1 2 3; do g=a.txt; [ $i != $j ] || [ "${x%%|*}" = reject ] || g=${x%%|*}; set -- "$@" "review=m-$j|accept|$g"; [ $i != $j ] || [ "${x%%|*}" != reject ] || set -- "$@" "review=m-$j|reject|a.txt"; done; o=$(norec rvw 1 A DONE "$@" 2>&1); [ $? = 1 ] && [[ $o == *"m-$i ${x#*|}"* ]] || { echo "$i $x: $o"; exit 9; }; done; done'
  gate_case '一份報告有三筆問題，不合格的在第一、中間、最後一筆（路徑寫法、在 submodule 內、沒有這個檔、流水號與先前的報告重複）：都拒收且指名是哪一筆' 0 '' 'subrepo; echo 1 >sub/f; cap 1 A -- a.txt >/dev/null; mk "$M.p1" 1 A PARTIAL "finding=9|RED|new|D1|a.txt:9"; sub 1 A "$M.p1" >/dev/null || exit 8; for x in "./a.txt|檔案路徑須相對 repo 根目錄" "sub/f|在 submodule 內，須寫 sub" "typo|都沒有這個檔" "9|請接續編號"; do for i in 1 2 3; do set --; for j in 1 2 3; do n=$j; f=a.txt; [ $i != $j ] || case $x in 9*) n=9 ;; *) f=${x%%|*} ;; esac; set -- "$@" "finding=$n|RED|new|D1|$f:$j"; [ $i != $j ] || w="finding=$n|RED|new|D1|$f:$j"; done; mk "$M.p2" 1 A DONE "$@"; o=$(norec sub 1 A "$M.p2" 2>&1); [ $? = 1 ] && [[ $o == *"${x#*|}"*"$w" ]] || { echo "$i $x: $o"; exit 9; }; done; done'
}

# 問題與認可的判定
report_flow() {
  gate_case '報告 DONE 且沒有問題 → 0' 0 'CRGATE=' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; snp a.txt'
  gate_case '報告有 RED 未處理 → 4' 4 'UNRESOLVED r1-A-1 a.txt:3' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:3" >/dev/null; snp a.txt'
  gate_case '報告有 IMPORTANT 未處理 → 4' 4 'UNRESOLVED r1-A-1 a.txt:3' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|IMPORTANT|existing|-|a.txt:3" >/dev/null; snp a.txt'
  gate_case '只有 GENERAL 與 BLUE → 0' 0 'CRGATE=' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|GENERAL|new|D1|a.txt:3" "finding=2|BLUE|new|-|a.txt:3" >/dev/null; snp a.txt'
  gate_case 'PARTIAL 記下問題但不算審完 → 4' 4 'UNREVIEWED a.txt（第 1 輪 A 組未審完）' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A PARTIAL "finding=1|RED|new|D1|a.txt:1" || exit 8; o=$(snp a.txt); rc=$?; echo "$o"; [[ $o == *"UNRESOLVED r1-A-1 a.txt:1"* ]] || exit 9; exit $rc'
  gate_case 'PARTIAL 的問題在補審 DONE 後仍要處理 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A PARTIAL "finding=1|RED|new|D1|a.txt:1" >/dev/null; mk "$M.r2" 1 A DONE; sub 1 A "$M.r2" >/dev/null || exit 8; o=$(snp a.txt); rc=$?; echo "$o"; [[ $o == *UNREVIEWED* ]] && exit 9; exit $rc'
  gate_case 'PARTIAL 報告的認可不採計 → 4' 4 'UNRESOLVED m-1 a.txt:1' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; mreg a.txt:1 >/dev/null; rvw 1 A PARTIAL "review=m-1|accept|a.txt" >/dev/null; mk "$M.r2" 1 A DONE; sub 1 A "$M.r2" >/dev/null || exit 8; snp a.txt'
  gate_case '報告事後被改 → 4' 4 'REPORT-CHANGED' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; snp a.txt >/dev/null || exit 8; echo >>"${M:?}.r1A"; snp a.txt'
  gate_case '報告事後被移走 → 4' 4 'REPORT-CHANGED' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; rm "${M:?}.r1A"; snp a.txt'
  gate_case '兩份報告都登記後改動較早的一份 → 4' 4 'r1A' 'fixed; echo >>"${M:?}.r1A"; o=$(snp a.txt); rc=$?; echo "$o"; [[ $o == *"REPORT-CHANGED $M.r1A"* ]] || exit 9; exit $rc'
  gate_case '兩份報告都登記後改動較晚的一份 → 4' 4 'REPORT-CHANGED' 'fixed; echo >>"${M:?}.r2A"; o=$(snp a.txt); rc=$?; echo "$o"; [[ $o == *"REPORT-CHANGED $M.r2A"* && $o != *r1A* ]] || exit 9; exit $rc'
  gate_case '修好並認可 → 0' 0 'CRGATE=' 'fixed; snp a.txt'
  gate_case '認可後倒回修復 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'fixed; echo x>a.txt; snp a.txt'
  gate_case '認可後倒回修復、該內容另有審完的終審 → 仍 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'fixed; echo x>a.txt; cap 3 A -- a.txt >/dev/null; rvw 3 A DONE >/dev/null; o=$(snp a.txt); rc=$?; echo "$o"; [[ $o == *UNREVIEWED* ]] && exit 9; exit $rc'
  gate_case '修好但沒有認可 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null; echo y>a.txt; cap 2 A -- a.txt >/dev/null; rvw 2 A DONE >/dev/null; snp a.txt'
  gate_case '退回（reject）→ 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'fixed reject; snp a.txt'
  gate_case '先認可、後一輪退回 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'fixed; cap 3 A -- a.txt >/dev/null; rvw 3 A DONE "review=r1-A-1|reject|a.txt" >/dev/null; snp a.txt'
  gate_case '先認可、後一輪沒審完但已退回 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'fixed; cap 3 A -- a.txt >/dev/null; rvw 3 A PARTIAL "review=r1-A-1|reject|a.txt" >/dev/null; snp a.txt'
  gate_case '先退回、後一輪認可 → 0' 0 'CRGATE=' 'fixed reject; cap 3 A -- a.txt >/dev/null; rvw 3 A DONE "review=r1-A-1|accept|a.txt" >/dev/null; snp a.txt'
  gate_case '較早輪次的報告晚到，不蓋過較新輪次的退回 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null; cap 2 A -- a.txt >/dev/null; cap 3 A -- a.txt >/dev/null; rvw 3 A DONE "review=r1-A-1|reject|a.txt" >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|a.txt" >/dev/null || exit 8; snp a.txt'
  gate_case '同一輪先認可、後記的退回 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'fixed; mk "$M.r2" 2 A DONE "review=r1-A-1|reject|a.txt"; sub 2 A "$M.r2" >/dev/null || exit 8; snp a.txt'
  gate_case '同一輪 PARTIAL 退回、補審 DONE 認可 → 0' 0 'CRGATE=' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null; echo y>a.txt; cap 2 A -- a.txt >/dev/null; rvw 2 A PARTIAL "review=r1-A-1|reject|a.txt" >/dev/null; mk "$M.r2" 2 A DONE "review=r1-A-1|accept|a.txt"; sub 2 A "$M.r2" >/dev/null || exit 8; snp a.txt'
  gate_case '編號完整比對：只忽略 r1-A-10，r1-A-1 仍要處理 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" "finding=10|RED|new|D1|a.txt:2" >/dev/null; wv user r1-A-10 r >/dev/null || exit 8; snp a.txt'
  gate_case '忽略理由、檔名內含別筆的編號，不算忽略或認可那一筆 → 4' 4 'UNRESOLVED m-1 a.txt:1' 'echo x>a.txt; echo x>"m-1 x"; cap 1 A -- a.txt "m-1 x" >/dev/null; mreg a.txt:1 >/dev/null; mreg "m-1 x:1" >/dev/null; mreg a.txt:3 >/dev/null; wv user m-3 "同 m-1 一起" >/dev/null || exit 9; rvw 1 A DONE "review=m-2|accept|m-1 x" >/dev/null || exit 8; o=$(snp a.txt "m-1 x"); rc=$?; echo "$o"; [ "$(grep -c UNRESOLVED <<<"$o")" -eq 1 ] || exit 7; exit $rc'
  gate_case '檔名內含別筆的編號：忽略時判準看對的那筆、同一份報告認可兩筆互不干擾' 0 '' 'echo x>a.txt; echo x>"m-1 x"; cap 1 A -- a.txt "m-1 x" >/dev/null; rvw 1 A PARTIAL "finding=1|RED|new|D1|m-1 x:1" >/dev/null || exit 9; mreg a.txt:1 --criterion secret >/dev/null; (norec wv user m-1 r 2>/dev/null); [ $? = 1 ] || exit 8; mk "$M.p" 1 A DONE "review=m-1|reject|a.txt" "review=r1-A-1|accept|m-1 x"; sub 1 A "$M.p"'
  gate_case '超過 10 份送審紀錄：認可依據、同輪重疊都只看該份紀錄（第 2 份與第 12 份）→ 0' 0 'CRGATE=' 'fixed; cap 3 A -- c.txt >/dev/null; for x in 4-A 5-A 6-A 7-A 8-A 9-A 9-B 9-C; do sed "1s/^capture 3 A /capture ${x%-*} ${x#*-} /" "$G/captures/r3-A" >"${G:?}/captures/r${x:?}"; done; echo x>b.txt; cap 9 D -- a.txt b.txt >/dev/null; [ "$(ls "$G/captures" | sed -n 12p)" = r9-D ] || exit 9; rvw 9 D DONE >/dev/null || exit 8; snp a.txt b.txt || exit 7; cap 2 Z -- b.txt >/dev/null'
  gate_case '第一次送審、只有一個新檔，同一輪登記並認可 → 0' 0 'CRGATE=' 'echo 1 >n; cap 1 A -- n >/dev/null; mreg n:1 --level IMPORTANT --src codex --origin existing >/dev/null || exit 9; rvw 1 A DONE "review=m-1|accept|n" >/dev/null || exit 8; snp n'
  gate_case '報告給相對路徑：之後從別的目錄 snap 仍讀得到 → 0；讀不到的報告 → 2' 0 'CRGATE=' 'echo x>a.txt; mkdir e; cap 1 A -- a.txt >/dev/null; mk e/rep 1 A DONE; chmod 000 e/rep; [ -r e/rep ] || { sub 1 A e/rep 2>/dev/null; [ $? = 2 ] || exit 9; }; chmod 644 e/rep; sub 1 A e/rep >/dev/null || exit 8; cd e; snp ../a.txt'
  gate_case '檔名含冒號：登記、認可 → 0' 0 'CRGATE=' 'echo x >p:q; cap 1 A -- p:q >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|p:q:1" >/dev/null || exit 9; echo y >p:q; cap 2 A -- p:q >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|p:q" || exit 8; snp p:q'
  gate_case 'GENERAL、BLUE 排在必修項前面、中間：後面的 RED、IMPORTANT 都要處理 → 4' 4 'UNRESOLVED r1-A-3 a.txt:3' 'echo x >a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|GENERAL|new|D1|a.txt:1" "finding=2|BLUE|new|-|a.txt:2" "finding=3|RED|new|D1|a.txt:3" "finding=4|BLUE|new|-|a.txt:4" "finding=5|IMPORTANT|new|-|a.txt:5" >/dev/null || exit 8; o=$(snp a.txt); rc=$?; echo "$o"; [[ $o == *"UNRESOLVED r1-A-5 a.txt:5"* ]] || exit 9; exit $rc'
  gate_case '報告最後一行沒有換行：照收 → 0' 0 'CRGATE=' 'echo x >a.txt; cap 1 A -- a.txt >/dev/null; mk "$M.r" 1 A DONE; printf %s "$(sed "/^TOTAL/d" "$M.r")" >"${M:?}.r2"; [ "$(tail -c 1 "$M.r2")" = D ] || exit 9; sub 1 A "$M.r2" >/dev/null || exit 8; snp a.txt'
  gate_case '兩份報告都被改動：兩份都列出 → 4' 4 'REPORT-CHANGED' 'fixed; for i in 1 2; do echo >>"${M:?}.r${i:?}A"; done; o=$(snp a.txt 2>/dev/null); rc=$?; echo "$o"; [ "$(grep REPORT <<<"$o")" = "$(printf "REPORT-CHANGED %s\n" "$M.r1A" "$M.r2A")" ] || exit 9; exit $rc'
  gate_case 'reviewed：計算報告雜湊時失敗 → 2 且不記錄' 2 '計算報告 sha256 失敗' 'cap 1 A -- a.txt >/dev/null; mk "$M.r" 1 A DONE; t=sha256sum; command -v $t >/dev/null || t=shasum; mkdir "$M.bin"; printf "#!/usr/bin/env bash\ncat >%q\n! grep -q ^CRGATE-REPORT %q || exit 3\nexec %q \"\$@\" <%q\n" "$M.in" "$M.in" "$(command -v $t)" "$M.in" >"${M:?}.bin/${t:?}"; chmod +x "$M.bin/$t"; PATH="$M.bin:$PATH"; hash -r; norec sub 1 A "$M.r"'
}

# 問題與認可的判定（續）：認可的依據、紀錄損毀
report_more() {
  gate_case '編號完整比對：只認可 r1-A-10，r1-A-1 仍要處理 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" "finding=10|RED|new|D1|a.txt:2" >/dev/null; cap 2 A -- a.txt >/dev/null; rvw 2 A DONE "review=r1-A-10|accept|a.txt" >/dev/null || exit 8; snp a.txt'
  gate_case '問題與認可隔兩輪仍成立 → 0' 0 'CRGATE=' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null; echo y>a.txt; cap 2 A -- a.txt >/dev/null; rvw 2 A DONE >/dev/null; cap 3 A -- a.txt >/dev/null; rvw 3 A DONE "review=r1-A-1|accept|a.txt" >/dev/null; cap 4 A -- a.txt >/dev/null; rvw 4 A DONE >/dev/null; snp a.txt'
  gate_case '認可依據兩個檔、另一檔後來變動 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'echo x>a.txt; echo x>b.txt; cap 1 A -- a.txt b.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null; cap 2 A -- a.txt b.txt >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|a.txt" "review=r1-A-1|accept|b.txt" >/dev/null; snp a.txt b.txt >/dev/null || exit 8; echo z>b.txt; cap 3 A -- a.txt b.txt >/dev/null; rvw 3 A DONE >/dev/null; snp a.txt b.txt'
  gate_case '認可依據兩個檔、先列的檔後來變動 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'echo x>a.txt; echo x>b.txt; cap 1 A -- a.txt b.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null; cap 2 A -- a.txt b.txt >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|a.txt" "review=r1-A-1|accept|b.txt" >/dev/null || exit 8; echo z>a.txt; cap 3 A -- a.txt b.txt >/dev/null; rvw 3 A DONE >/dev/null; snp a.txt b.txt'
  gate_case '以改執行權限修好並認可，之後權限改回去 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 a.txt:1' 'echo x >a.txt; { cap 1 A -- a.txt; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1"; chmod +x a.txt; cap 2 A -- a.txt; rvw 2 A DONE "review=r1-A-1|accept|a.txt"; chmod -x a.txt; cap 3 A -- a.txt; rvw 3 A DONE; } >/dev/null || exit 8; o=$(snp a.txt); rc=$?; echo "$o"; [[ $o != *UNREVIEWED* ]] || exit 9; exit $rc'
  gate_case '以刪除檔案修復並認可 → 0' 0 'CRGATE=' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null; rm a.txt; cap 2 A -- a.txt >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|a.txt" >/dev/null; snp a.txt'
  gate_case 'delta 報出的問題仍要處理 → 4' 4 'UNRESOLVED r2-A-1 a.txt:1' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; cap 2 A --delta-from 1 -- a.txt >/dev/null; rvw 2 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null; cap 3 A -- a.txt >/dev/null; rvw 3 A DONE >/dev/null; snp a.txt'
  gate_case 'delta 的認可不採計 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null; cap 2 A --delta-from 1 -- a.txt >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|a.txt" >/dev/null || exit 8; snp a.txt'
  gate_case '認可那次的送審 tree 遺失 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'fixed; echo n>n; cap 3 A -- a.txt n >/dev/null; rvw 3 A DONE >/dev/null; rmobj "$(sed -n "1s/	.*//p" "$G/captures/r2-A" | cut -d" " -f6)"; o=$(snp a.txt n); rc=$?; echo "$o"; [[ $o == *UNREVIEWED* ]] && exit 9; exit $rc'
  gate_case '全部檔都放行不審，問題仍要處理 → 4' 4 'UNRESOLVED m-1 a.txt:1' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; mreg a.txt:1 >/dev/null; "$CRGATE" snap --run $R --unreviewed a.txt=r --msg-file "$M" -- a.txt'
  gate_case '全部檔都放行不審，紀錄損毀仍擋 → 4' 4 '審完紀錄損毀' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; echo junk >>"${G:?}/reviews"; "$CRGATE" snap --run $R --unreviewed a.txt=r --msg-file "$M" -- a.txt'
  gate_case '報告紀錄被截斷 → 4' 4 '（審完紀錄損毀）' 'fixed; sed "\$d" "$G/reports/1" >"${M:?}.t"; cat "$M.t" >"${G:?}/reports/1"; snp a.txt'
  gate_case '報告紀錄不見了 → 4' 4 '（審完紀錄損毀）' 'fixed; rm "${G:?}/reports/1"; snp a.txt'
  gate_case '報告紀錄與審完紀錄不符 → 4' 4 '（審完紀錄損毀）' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A PARTIAL >/dev/null; sed s/PARTIAL/DONE/ "$G/reviews" >"${M:?}.t"; cat "$M.t" >"${G:?}/reviews"; snp a.txt'
  gate_case '手動登記紀錄缺號 → 4' 4 '（手動登記紀錄損毀）' 'echo x>a.txt; ok1 a.txt; mreg a.txt:1 >/dev/null; mreg a.txt:2 >/dev/null; rm "${G:?}/manual/1"; snp a.txt'
  gate_case '手動登記紀錄格式不符 → 4' 4 '（手動登記紀錄損毀）' 'echo x>a.txt; ok1 a.txt; mreg a.txt:1 >/dev/null; printf "finding GREY new D1 main\ta.txt:1\n" >"${G:?}/manual/2"; snp a.txt'
  gate_case '忽略紀錄格式不符 → 4' 4 '（忽略紀錄損毀）' 'echo x>a.txt; ok1 a.txt; mkdir "$G/waives"; printf "waive m-1 nobody\tr\n" >"${G:?}/waives/1"; snp a.txt'
  gate_case '手動登記目錄讀不到 → 4' 4 '（手動登記紀錄損毀）' 'echo x>a.txt; ok1 a.txt; mreg a.txt:1 >/dev/null; chmod 000 "$G/manual"; snp a.txt; rc=$?; chmod 755 "$G/manual"; exit $rc'
  gate_case '忽略紀錄損毀 → 4' 4 '（忽略紀錄損毀）' 'echo x>a.txt; ok1 a.txt; mreg a.txt:1 >/dev/null; wv user m-1 r >/dev/null; echo more >>"${G:?}/waives/1"; snp a.txt'
  gate_case '寫審完紀錄失敗 → 2，留下的檔不生效、同一份報告可重送' 4 'UNRESOLVED r1-A-1 a.txt:1' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; : >"${G:?}/reviews"; chmod 444 "$G/reviews"; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1"; [ $? = 2 ] && [ -e "$G/reports/1" ] || exit 9; o=$(snp a.txt); [[ $o == *"未審完"* && $o != *UNRESOLVED* ]] || exit 8; chmod 644 "$G/reviews"; sub 1 A "$M.r1A" || exit 7; snp a.txt'
  gate_case '讀待提交內容時 git 失敗 → 2' 2 '讀取待提交內容失敗' 'fixed; fake git "diff-index\ --cached\ --ita-invisible-in-index\ --raw*"; snp a.txt'
  gate_case '認可依據兩個檔、另一檔後來被刪除 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 a.txt:1' 'echo x >a.txt; { cap 1 A -- a.txt b.txt; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1"; echo fix >b.txt; cap 2 A -- a.txt b.txt; rvw 2 A DONE "review=r1-A-1|accept|a.txt" "review=r1-A-1|accept|b.txt"; } >/dev/null || exit 8; snp a.txt b.txt >/dev/null || exit 9; rm b.txt; { cap 3 A -- a.txt b.txt; rvw 3 A DONE; } >/dev/null || exit 7; o=$(snp a.txt b.txt); rc=$?; echo "$o"; [[ $o != *UNREVIEWED* ]] || exit 6; exit $rc'
  gate_case '維度：認可依據 11 個檔（特殊檔名、三層）；第一個改權限、中間改成 symlink、最後改成目錄，各自 → 4；都還原 → 0' 0 'CRGATE=' "$DIM"'mkdir -p s/t/u; q=$(printf "\47"); N=(-x "p:q=r|s" "*" "[x]" "it${q}s" "中 文" "空 白" n n.sh s/n s/t/u/n); for f in "${N[@]}"; do echo 1 >"${f:?}"; done; V=("${N[@]/#/review=r1-A-1|accept|}"); cap 1 A -- "${N[@]}" >/dev/null; rvw 1 A DONE "finding=1|RED|new|secret|s/t/u/n:1" >/dev/null || exit 8; cap 2 A -- "${N[@]}" >/dev/null; rvw 2 A DONE "${V[@]}" >/dev/null || exit 7
    bad() { o=$(snp "${N[@]}" "$@" 2>/dev/null); same "$? $(grep UNRESOLVED <<<"$o")" "4 UNRESOLVED r1-A-1 s/t/u/n:1"; }; chmod +x ./-x; bad; chmod -x ./-x; rm "中 文"; ln -s n "中 文"; bad; rm "中 文"; echo 1 >"中 文"; rm s/t/u/n; mkdir s/t/u/n; echo 1 >s/t/u/n/k; bad s/t/u/n/k; rm -r s/t/u/n; echo 1 >s/t/u/n; cd s/t/u; snp "${N[@]/#/../../../}"'
  gate_case '先有增量的認可、再有完整送審的認可 → 0' 0 'CRGATE=' 'fixed reject; cap 3 A --delta-from 2 -- a.txt >/dev/null; rvw 3 A DONE "review=r1-A-1|accept|a.txt" >/dev/null || exit 8; cap 4 A -- a.txt >/dev/null; rvw 4 A DONE "review=r1-A-1|accept|a.txt" >/dev/null || exit 9; snp a.txt'
  gate_case '先有沒審完的認可、補審再認可 → 0' 0 'CRGATE=' 'echo x >a.txt; cap 1 A -- a.txt >/dev/null; mreg a.txt:1 >/dev/null; rvw 1 A PARTIAL "review=m-1|accept|a.txt" >/dev/null || exit 8; mk "$M.r2" 1 A DONE "review=m-1|accept|a.txt"; sub 1 A "$M.r2" >/dev/null || exit 9; snp a.txt'
  gate_case '認可、增量再認可、之後退回 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'fixed; cap 3 A --delta-from 2 -- a.txt >/dev/null; rvw 3 A DONE "review=r1-A-1|accept|a.txt" >/dev/null || exit 8; cap 4 A -- a.txt >/dev/null; rvw 4 A DONE "review=r1-A-1|reject|a.txt" >/dev/null || exit 9; snp a.txt'
  gate_case '較舊輪次的認可晚到、之後新一輪退回 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'fixed; cap 3 A -- a.txt >/dev/null; rvw 3 A DONE "review=r1-A-1|accept|a.txt" >/dev/null; mk "$M.l" 2 A DONE "review=r1-A-1|accept|a.txt"; echo >>"${M:?}.l"; sub 2 A "$M.l" >/dev/null || exit 8; cap 4 A -- a.txt >/dev/null; rvw 4 A DONE "review=r1-A-1|reject|a.txt" >/dev/null || exit 9; snp a.txt'
  gate_case '認可後原檔變成目錄、其下的檔改壞：不印要放同一組的原因 → 4' 4 'UNRESOLVED r1-A-1 n:1' 'echo bad >n; cap 1 A -- n >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|n:1" >/dev/null || exit 8; rm n; mkdir n; echo ok >n/k; cap 2 A -- n n/k >/dev/null; rvw 2 A DONE "review=r1-A-1|accept|n" >/dev/null || exit 8; echo ok2 >n/k; cap 3 A -- n/k >/dev/null; rvw 3 A DONE >/dev/null || exit 8; o=$(snp n/k 2>&1); rc=$?; echo "$o"; [[ $o != *同一組* ]] || exit 7; exit $rc'
  gate_case '完整認可之後另有增量、沒審完的認可（內容不同）：依據仍是完整那次 → 0；內容是沒審完那次、又放行不審 → 4' 4 'UNRESOLVED r1-A-1 a.txt:1' 'fixed; { echo z >a.txt; cap 3 A --delta-from 2 -- a.txt; rvw 3 A DONE "review=r1-A-1|accept|a.txt"; echo y >a.txt; } >/dev/null || exit 9; snp a.txt >/dev/null || exit 7; echo z >a.txt; cap 4 A -- a.txt >/dev/null; rvw 4 A PARTIAL "review=r1-A-1|accept|a.txt" >/dev/null || exit 6; "$CRGATE" snap --run $R --unreviewed a.txt=r --msg-file "$M" -- a.txt'
  gate_case '以刪除 a.txt.sh、s/a.txt 修好並認可，同組名稱較短的 a.txt 仍在：不混用內容 → 0' 0 'CRGATE=' 'mkdir s; echo x >a.txt; echo 1 >a.txt.sh; echo 1 >s/a.txt; { cap 1 A -- . && rvw 1 A DONE "finding=1|RED|new|D1|a.txt.sh:1" "finding=2|RED|new|D1|s/a.txt:1"; rm a.txt.sh s/a.txt; cap 2 A -- a.txt a.txt.sh s/a.txt && rvw 2 A DONE "review=r1-A-1|accept|a.txt.sh" "review=r1-A-2|accept|s/a.txt"; } >/dev/null || exit 9; snp a.txt'
  gate_case 'add、waive 的紀錄檔放不上去、只留下空目錄：之後仍可登記、忽略、snap → 0' 0 'WAIVED m-1' 'echo x >a.txt; ok1 a.txt; p=$PATH; no() { local w=$1; shift; fake ln "*/$w/*"; o=$("$@" 2>&1); [ $? = 2 ] && [[ $o == *寫入紀錄失敗* ]] && [ -d "$G/$w" ] && [ -z "$(ls -A "$G/$w")" ] || { echo "$w: $o"; exit 9; }; PATH=$p; hash -r; }; no manual mreg a.txt:1; mreg a.txt:1 >/dev/null || exit 8; no waives wv user m-1 r; wv user m-1 r >/dev/null || exit 7; snp a.txt'
}

# 主控自審與 reviewed 的參數
self_review() {
  gate_case '--self：basic、full、先前有 reviewer 審完 → 0 並標主控自審' 0 '主控自審 第 2 輪 A 組' 'P=basic; echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; echo y>a.txt; cap 2 A -- a.txt >/dev/null; o=$(slf 2 A) || exit; echo "$o"; [[ $o != *SELF-NEW* ]] || exit 9; o=$(snp a.txt) || exit; [[ $o == *"主控自審 a.txt（第 2 輪 A 組）"* && $o != *SELF-NEW* ]]'
  gate_case '--self：strict → 1 且不記錄' 1 '只限 policy basic' 'cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; cap 2 A -- a.txt >/dev/null; norec slf 2 A'
  gate_case '--self：delta → 1 且不記錄' 1 '不收 delta' 'P=basic; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; cap 2 A --delta-from 1 -- a.txt >/dev/null; norec slf 2 A'
  gate_case '--self：先前沒有 reviewer 審完 → 1 且不記錄' 1 '先前沒有 reviewer 審完過' 'P=basic; cap 1 A -- a.txt >/dev/null; rvw 1 A PARTIAL >/dev/null; cap 2 A -- a.txt >/dev/null; norec slf 2 A'
  gate_case '--self：第一次沒審完、第二次 reviewer 審完 → 0；第 10 輪的第一個檔是新檔也印 SELF-NEW' 0 'SELF-NEW 0' 'P=basic; cap 2 A -- a.txt >/dev/null; rvw 2 A PARTIAL >/dev/null; cap 3 A -- a.txt >/dev/null; rvw 3 A DONE >/dev/null || exit 8; echo 1 >0; cap 10 A -- 0 >/dev/null; slf 10 A'
  gate_case '--self：先前只有 delta 審完 → 1 且不記錄' 1 '先前沒有 reviewer 審完過' 'P=basic; cap 1 A -- a.txt >/dev/null; cap 2 A --delta-from 1 -- a.txt >/dev/null; rvw 2 A DONE >/dev/null; cap 3 A -- a.txt >/dev/null; norec slf 3 A'
  gate_case '--self：diff 檔已變動 → 1 且不記錄' 1 '送審的 diff 檔已變動' 'P=basic; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; cap 2 A -- a.txt >/dev/null; echo >>"${M:?}.d2A"; norec slf 2 A'
  gate_case '--self：reviewer 沒看過的檔印 SELF-NEW、沒變更的不印' 0 'SELF-NEW s/n' 'P=basic; mkdir s; echo 1>s/old; git add .; git commit -qm z; echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; echo 1>s/n; cap 2 A -- a.txt s >/dev/null; o=$(slf 2 A) || exit; echo "$o"; [ "$(grep -c SELF-NEW <<<"$o")" -eq 1 ] || exit 9; o=$(snp a.txt s) || exit; [[ $o == *"SELF-NEW s/n"* ]]'
  gate_case '--self：先前列入送審但沒有變更的檔不算看過，印 SELF-NEW' 0 'SELF-NEW b.txt' 'P=basic; echo x>a.txt; cap 1 A -- a.txt b.txt >/dev/null; rvw 1 A DONE >/dev/null; echo y>a.txt; echo y>b.txt; cap 2 A -- a.txt b.txt >/dev/null; o=$(slf 2 A) || exit; [ "$(grep SELF-NEW <<<"$o")" = "SELF-NEW b.txt" ] || exit 9; snp a.txt b.txt'
  gate_case '--self：樣式相符的別檔審過、沒變更或已列出，仍各自印 SELF-NEW' 0 '' 'P=basic; echo x >a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null || exit 8; echo z >"[ab].txt"; cp b.txt "b?txt"; echo y >c.txt; echo z >"c?txt"; cap 2 A -- . >/dev/null; o=$(slf 2 A | grep SELF-NEW | LC_ALL=C sort); echo "$o"; [ "$o" = "$(printf "SELF-NEW %s\n" "[ab].txt" "b?txt" c.txt "c?txt")" ]'
  gate_case '--self：先前只改執行權限的檔算看過，不印 SELF-NEW；結尾相同的檔不算' 0 'SELF-NEW x' 'P=basic; mkdir s; echo 1>s/x; chmod +x a.txt; cap 1 A -- a.txt s >/dev/null; rvw 1 A DONE >/dev/null; echo y>a.txt; echo 2>x; cap 2 A -- a.txt x >/dev/null; o=$(slf 2 A) || exit; echo "$o"; [ "$(grep SELF-NEW <<<"$o")" = "SELF-NEW x" ]'
  gate_case '--self：刪除的檔，reviewer 看過的不印、沒看過的印 SELF-NEW' 0 'SELF-NEW c.txt' 'P=basic; rm b.txt; cap 1 A -- b.txt >/dev/null; rvw 1 A DONE >/dev/null; rm c.txt; cap 2 A -- b.txt c.txt >/dev/null; o=$(slf 2 A) || exit; echo "$o"; [[ $o != *"SELF-NEW b.txt"* ]]'
  gate_case '--self：檔名互為前後綴、內容與別檔相同的新檔都各自印出 SELF-NEW' 0 'STATUS=DONE' 'P=basic; echo k >n.old; echo 1 >x.sh; git add .; gc -m z; echo x >a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; rm x.sh; echo k >n; mkdir a; echo 2 >a/x; echo 3 >x; cap 2 A -- a n n.old x x.sh >/dev/null; o=$(slf 2 A) || exit; echo "$o"; [ "$(grep SELF-NEW <<<"$o")" = "$(printf "SELF-NEW %s\n" x.sh a/x n x)" ]'
  gate_case '--self：多個檔、多筆認可與忽略都逐筆印出；檔名前綴相同不算看過；沒變更的檔不印' 0 'CRGATE=' 'P=basic; echo 1>0; echo 1>1; git add 0 1; gc -m z; echo x>a.txt; echo x>b.txt.sh; cap 1 A -- a.txt b.txt.sh >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" "finding=2|RED|new|D1|a.txt:2" "finding=3|RED|existing|D1|a.txt:3" "finding=4|RED|existing|D1|a.txt:4" >/dev/null; for i in 3 4; do wv existing r1-A-$i r >/dev/null || exit 8; done; echo y>a.txt; echo y>b.txt; echo y>c.txt; rev 7 Z; cap 2 A -- 0 1 a.txt b.txt c.txt >/dev/null; o=$(slf 2 A --accept r1-A-1=a.txt --accept r1-A-2=a.txt) || exit; [ "$(grep SELF-NEW <<<"$o")" = "$(printf "SELF-NEW b.txt\nSELF-NEW c.txt")" ] || exit 9; rm b.txt.sh; o=$(snp a.txt b.txt c.txt) || exit; echo "$o"; for w in "SELF-NEW ":2 "主控自審 ":3 "主控自審認可 ":2 "WAIVED ":2; do [ "$(grep -c "^${w%:*}" <<<"$o")" -eq ${w##*:} ] || { echo "$w"; exit 7; }; done'
  gate_case '--self --accept：所在檔不在本次提交內也印主控自審認可' 0 '主控自審認可 r1-A-1 b.txt:1' 'P=basic; echo x>a.txt; cap 1 A -- a.txt b.txt >/dev/null; rvw 1 A DONE "finding=1|RED|existing|D7|b.txt:1" "finding=2|RED|new|D1|a.txt:1" >/dev/null; cap 2 A -- a.txt >/dev/null; rvw 2 A DONE "review=r1-A-2|accept|a.txt" >/dev/null; cap 3 S -- b.txt >/dev/null; slf 3 S --accept r1-A-1=b.txt >/dev/null || exit 8; o=$(snp a.txt) || exit; echo "$o"; [ "$(grep -c 主控自審認可 <<<"$o")" -eq 1 ]'
  gate_case '--self --accept 的路徑以 cwd 解讀 → 0' 0 'CRGATE=' 'P=basic; mkdir s; echo 1>s/x; cap 1 A -- s/x >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|s/x:1" >/dev/null; cd s; echo 2>x; cap 2 A -- x >/dev/null; slf 2 A --accept r1-A-1=x >/dev/null || exit 8; snp x'
  gate_case '--self --accept 認可問題 → 0' 0 'CRGATE=' 'P=basic; echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|a.txt:1" >/dev/null; echo y>a.txt; cap 2 A -- a.txt >/dev/null; slf 2 A --accept r1-A-1=a.txt || exit; snp a.txt'
  gate_case '--self --accept 編號不存在 → 1 且不記錄' 1 '不存在的編號: r7-A-1' 'P=basic; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; cap 2 A -- a.txt >/dev/null; norec slf 2 A --accept r7-A-1=a.txt'
  gate_case '--self 與 --findings 併用 → 2' 2 '不得與 --findings 併用' 'cap 1 A -- a.txt >/dev/null; slf 1 A --findings x'
  gate_case '--accept 沒有 --self → 2' 2 '只能與 --self 併用' '"$CRGATE" reviewed --run $R --round 1 --group A --findings x --accept m-1=a'
  gate_case 'reviewed 報告檔不存在 → 2' 2 '報告檔不存在或不可讀' 'cap 1 A -- a.txt >/dev/null; sub 1 A nope'
  gate_case 'reviewed 缺輪次 → 2' 2 '需要 --round 與 --group' 'cap 1 A -- a.txt >/dev/null; "$CRGATE" reviewed --run $R --group A --self'
  gate_case 'reviewed 缺 --findings 與 --self → 2' 2 '需要 --findings 或 --self' 'cap 1 A -- a.txt >/dev/null; "$CRGATE" reviewed --run $R --round 1 --group A'
  gate_case 'reviewed 報告路徑含換行 → 2' 2 '報告路徑含換行' 'cap 1 A -- a.txt >/dev/null; f="$M.$(printf "x\ny")"; mk "$f" 1 A DONE; sub 1 A "$f"; rc=$?; rm "${f:?}"; exit $rc'
  gate_case '--accept 格式不符 → 2' 2 '--accept 格式須為' 'P=basic; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; cap 2 A -- a.txt >/dev/null; slf 2 A --accept m-1'
  gate_case '--accept 路徑在 repo 外 → 2' 2 '--accept 路徑無效' 'P=basic; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; cap 2 A -- a.txt >/dev/null; slf 2 A --accept m-1=../x'
  gate_case '--self --accept：檔名含等號 → 0' 0 'CRGATE=' 'P=basic; echo x >p=q; cap 1 A -- p=q >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|p=q:1" >/dev/null || exit 9; echo y >p=q; cap 2 A -- p=q >/dev/null; slf 2 A --accept r1-A-1=p=q || exit 8; snp p=q'
  gate_case '維度：--accept 11 筆（特殊檔名、../../、別名、三層、重複給同一筆）；各種變化的新檔都印 SELF-NEW → 0；漏掉第一、中間、最後一筆 → 只剩這三筆' 0 '' "$DIM"'P=basic; ln -s "$(pwd -P)" "${M:?}.ln"; mkdir -p s/t/u; q=$(printf "\47"); N=("p:q=r|s" "*" "[x]" -x "it${q}s" "中 文" "空 白" s/t/u/n s/n n n.sh); F=(); i=0; for f in "${N[@]}"; do i=$((i + 1)); echo 1 >"${f:?}"; F+=("finding=$i|RED|new|D1|$f:$i"); done; cap 1 A -- "${N[@]}" >/dev/null; rvw 1 A DONE "${F[@]}" >/dev/null || exit 8
    chmod +x b.txt; rm c.txt; ln -s a.txt l; sm sub; rm a.txt; mkdir a.txt; echo 1 >a.txt/x; cd s/t/u; C=("${N[@]/#/../../../}"); C[7]="$M.ln/s/t/u/n"; r=1; go() { local i f a=(); r=$((r + 1)); for f in "${N[@]}"; do echo $r >"../../../${f:?}"; done; cap $r A -- ../../.. >/dev/null 2>&1; for ((i = 0; i < 11; i++)); do [[ " $1 " == *" $i "* ]] || a+=(--accept "r1-A-$((i + 1))=${C[i]}"); done; o=$(slf $r A "${a[@]}" --accept "r1-A-4=${C[3]}" 2>&1) || { echo "$o"; exit 7; }; s=$(cd ../../..; snp "${N[@]}" a.txt a.txt/x b.txt c.txt l sub 2>/dev/null); rc=$?; }
    go "0 5 10"; same "$rc $(grep "^UN" <<<"$s" | xargs)" "4 UNRESOLVED r1-A-1 p:q=r|s:1 UNRESOLVED r1-A-6 中 文:6 UNRESOLVED r1-A-11 n.sh:11"; go 99; same "$rc" 0; same "$(grep SELF-NEW <<<"$o" | srt)" "$(printf "SELF-NEW %s\n" a.txt a.txt/x b.txt c.txt l sub | srt)"; same "$(grep -c "^主控自審認可 " <<<"$s")" 11'
  gate_case '--self：reviewer 只在 delta 看過的檔印 SELF-NEW' 0 'SELF-NEW b.txt' 'P=basic; echo x >a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; echo y >b.txt; cap 2 A --delta-from 1 -- a.txt b.txt >/dev/null; rvw 2 A DONE >/dev/null; cap 3 A -- a.txt b.txt >/dev/null; slf 3 A'
  gate_case '--self：兩組 reviewer 各看過一個檔，都不印 SELF-NEW' 0 '' 'P=basic; echo x >a.txt; echo x >b.txt; cap 1 A -- a.txt >/dev/null; cap 1 B -- b.txt >/dev/null; rvw 1 A DONE >/dev/null; rvw 1 B DONE >/dev/null; echo y >a.txt; echo y >b.txt; cap 2 A -- a.txt b.txt >/dev/null; o=$(slf 2 A) || exit; echo "$o"; [[ $o != *SELF-NEW* ]]'
  gate_case '--self：先有只審增量的報告、後有完整審完的報告，不印 SELF-NEW' 0 '' 'P=basic; echo x >a.txt; echo x >b.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; cap 2 A --delta-from 1 -- a.txt b.txt >/dev/null; rvw 2 A DONE >/dev/null; cap 3 A -- a.txt b.txt >/dev/null; rvw 3 A DONE >/dev/null; echo y >b.txt; cap 4 A -- a.txt b.txt >/dev/null; o=$(slf 4 A) || exit; echo "$o"; [[ $o != *SELF-NEW* ]]'
  gate_case '--self：名稱含空白、先前審過的檔，snap 不印 SELF-NEW → 0' 0 '主控自審 空 白（' 'P=basic; echo 1 >"空 白"; cap 1 A -- "空 白" >/dev/null; rvw 1 A DONE >/dev/null; echo 2 >"空 白"; cap 2 A -- "空 白" >/dev/null; slf 2 A >/dev/null || exit 8; o=$(snp "空 白") || exit; echo "$o"; [[ $o != *SELF-NEW* ]]'
  gate_case '沒有 sha256sum、改用 shasum：指紋與送審紀錄都相同；兩個都沒有 → 2' 2 '找不到 sha256sum 或 shasum' 'echo x >a.txt; ok1 a.txt; a=$(snp a.txt); mkdir "$M.bin" "$M.cp"; for t in env bash git mktemp cut cp rm ln mkdir cat tr wc sed readlink dirname sort sh; do ln -s "$(command -v $t)" "${M:?}.bin/${t:?}"; done; s=$(command -v sha256sum) || s="$(command -v shasum) -a 256"; printf "#!/bin/sh\n[ \"\$*\" = \"-a 256\" ] || exit 1\nexec %s\n" "$s" >"${M:?}.cp/shasum"; chmod +x "$M.cp/shasum"; PATH="$M.bin:$M.cp"; hash -r; b=$(snp a.txt) || { echo "$b"; exit 9; }; [ "$a" = "$b" ] && [ ${#b} -gt 60 ] || exit 8; PATH="$M.bin"; hash -r; "$CRGATE" snap --msg-file "$M" -- a.txt'
  gate_case '標為二進位、內容不是合法 UTF-8 的文字檔：以 C 語系計算 NUL，diff 看得到內容 → 0' 0 '' 'mkdir "$M.bin"; printf "#!/bin/sh\n[ \"\$1\" != -dc ] || [ \"\${LC_ALL-}\" = C ] || { echo Illegal byte sequence >&2; exit 1; }\nexec %q \"\$@\"\n" "$(command -v tr)" >"${M:?}.bin/tr"; chmod +x "$M.bin/tr"; PATH="$M.bin:$PATH"; hash -r; unset LC_ALL; echo "a.txt -diff" >.git/info/attributes; printf "\\377\\376SEE\n" >a.txt; o=$(cap 1 A -- a.txt) || exit; [[ $o != *BINARY* ]] && [ "$(LC_ALL=C grep -ac SEE "$M.d1A")" = 1 ]'
  gate_case '同一 run 有 reviewer 與自審：每個檔各依自己那次標示，不受最後一筆紀錄影響 → 0' 0 'CRGATE=' 'P=basic; for i in 1 2; do echo $i >a.txt; cap $i A -- a.txt >/dev/null; [ $i = 2 ] || rvw 1 A DONE >/dev/null; done; slf 2 A >/dev/null || exit 9; echo z >b.txt; cap 3 A -- b.txt >/dev/null; rvw 3 A DONE >/dev/null || exit 8; o=$(snp a.txt b.txt) || exit; [ "$(sed "1,2d; /^CRCHECK-OVERRIDE/d" <<<"$o")" = "主控自審 a.txt（第 2 輪 A 組）" ] || { echo "$o" | sed s/CRGATE=/X/; exit 7; }; echo y >c.txt; cap 4 A -- c.txt >/dev/null; slf 4 A >/dev/null || exit 6; o=$(snp a.txt b.txt c.txt) || exit; echo "$o"; [[ $o != *"主控自審 b.txt"* ]]'
  gate_case '--self：送審紀錄超過 10 份時只看這一次的檔，檔名含「0 head 」也不混淆 → 0 且沒有 SELF-NEW' 0 '主控自審 第 10 輪 A 組' 'P=basic; f="x0 head 1 head y"; echo 1 >"${f:?}"; git add .; gc -m z; echo x >a.txt; { cap 1 A -- a.txt; rvw 1 A DONE; for i in 2 3 4 5 6 7 8 9 11 12 13; do cap $i A -- b.txt c.txt; done; cap 10 A -- a.txt "$f"; } >/dev/null || exit 9; o=$(slf 10 A) || exit; echo "$o"; [[ $o != *SELF-NEW* ]]'
  gate_case '--self：reviewer 看過 x，名稱較長的 x.sh、s/x 仍印 SELF-NEW → 0' 0 '' 'P=basic; mkdir s; echo 1 >x; cap 1 A -- x >/dev/null; rvw 1 A DONE >/dev/null || exit 9; echo 2 >x; echo 1 >x.sh; echo 1 >s/x; cap 2 A -- x x.sh s/x >/dev/null; o=$(slf 2 A) || exit; echo "$o"; [ "$(grep SELF-NEW <<<"$o" | sort | xargs)" = "SELF-NEW s/x SELF-NEW x.sh" ]'
  gate_case '--self：第 9 輪 reviewer 審過的新檔、第 10 輪沒變更的第一個檔，都不印 SELF-NEW → 0' 0 '主控自審 第 10 輪 A 組' 'P=basic; echo 1 >n; cap 9 A -- n >/dev/null; rvw 9 A DONE >/dev/null || exit 9; echo 2 >n; cap 10 A -- a.txt n >/dev/null; o=$(slf 10 A) || exit 8; echo "$o"; [[ $o != *SELF-NEW* ]]'
  gate_case '--self：另一組的檔名含「1 head 」「1 tree 」，不會混進這一組的 SELF-NEW → 0' 0 '' 'P=basic; f="z 1 head y"; g="z 1 tree y"; echo 1 >"${f:?}"; echo 1 >"${g:?}"; git add .; gc -m z; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; echo x >b.txt; cap 2 B -- b.txt >/dev/null; echo 2 >"${f:?}"; echo 2 >"${g:?}"; cap 3 C -- "$f" "$g" >/dev/null; o=$(slf 2 B | grep SELF-NEW); echo "$o"; [ "$o" = "SELF-NEW b.txt" ]'
  gate_case '必修項由自審認可、檔名含空白：snap 整行印出檔名 → 0' 0 '主控自審認可 r1-A-1 空 白:1' 'P=basic; echo x >"空 白"; cap 1 A -- "空 白" >/dev/null; rvw 1 A DONE "finding=1|RED|new|D1|空 白:1" >/dev/null; echo y >"空 白"; cap 2 A -- "空 白" >/dev/null; slf 2 A --accept "r1-A-1=空 白" >/dev/null || exit 9; snp "空 白"'
  gate_case '--self：檔名是 a *，reviewer 只看過 a.txt → 登記與 snap 都印 SELF-NEW' 0 'SELF-NEW a *' 'P=basic; echo x >a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE >/dev/null; echo 1 >"a *"; cap 2 A -- "a *" >/dev/null; o=$(slf 2 A); [[ $o == *"SELF-NEW a *" ]] || { echo "$o"; exit 9; }; snp "a *"'
  gate_case '--self：reviewer 先看過沒變更的檔、後一輪看過它被刪除，不印 SELF-NEW → 0' 0 '主控自審 第 3 輪 A 組' 'P=basic; echo x >a.txt; cap 1 A -- a.txt b.txt >/dev/null; rvw 1 A DONE >/dev/null; rm b.txt; cap 2 A -- a.txt b.txt >/dev/null; rvw 2 A DONE >/dev/null || exit 9; echo y >a.txt; cap 3 A -- a.txt b.txt >/dev/null; o=$(slf 3 A) || exit 8; echo "$o"; [[ $o != *SELF-NEW* ]]'
}

# add、waive
add_waive() {
  gate_case 'add 登記後未認可 → 4' 4 'UNRESOLVED m-1 a.txt:7' 'echo x>a.txt; ok1 a.txt; mreg a.txt:7 >/dev/null; snp a.txt'
  gate_case 'add 編號遞增、路徑以 cwd 解讀' 0 'FINDING m-2 RED new D1 s/x:2' 'mkdir s; echo 1>s/x; cap 1 A -- s >/dev/null; mreg a.txt:1; cd s; mreg x:2'
  gate_case '登記兩筆只認可後一筆 → 4，前一筆仍要處理' 4 'UNRESOLVED m-1 a.txt:1' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; mreg a.txt:1 >/dev/null; mreg a.txt:2 >/dev/null; rvw 1 A DONE "review=m-2|accept|a.txt" >/dev/null || exit 8; o=$(snp a.txt); rc=$?; echo "$o"; [[ $o != *"m-2"* ]] || exit 9; exit $rc'
  gate_case 'add 後經 reviewer 認可 → 0' 0 'CRGATE=' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; mreg a.txt:7 >/dev/null; rvw 1 A DONE "review=m-1|accept|a.txt" >/dev/null; snp a.txt'
  gate_case 'add 等級不合法 → 2' 2 '--level 須為' 'cap 1 A -- a.txt >/dev/null; mreg a.txt:1 --level BLUE'
  gate_case 'add 判準不合法 → 2' 2 '--criterion 須為' 'cap 1 A -- a.txt >/dev/null; mreg a.txt:1 --criterion D8'
  gate_case 'add 來源不合法 → 2' 2 '--src 須為' 'cap 1 A -- a.txt >/dev/null; mreg a.txt:1 --src x'
  gate_case 'add --at 缺行號 → 2' 2 '--at 格式須為' 'cap 1 A -- a.txt >/dev/null; mreg a.txt'
  gate_case 'add origin 不合法 → 2' 2 '--origin 須為' 'cap 1 A -- a.txt >/dev/null; mreg a.txt:1 --origin old'
  gate_case '列舉值多一個字、--at 中間含換行、報告檔是目錄 → 都是 2；理由結尾是空白照收' 0 'WAIVED m-1' 'cap 1 A -- a.txt >/dev/null; mreg a.txt:1 >/dev/null; b=$(recs); t() { local m=$1; shift; o=$("$@" 2>&1); [ $? = 2 ] && [[ $o == *"$m"* ]] || { echo "$*: $o"; exit 9; }; }
    t "--level 須為" mreg a.txt:1 --level RED1; t "--level 須為" mreg a.txt:1 --level IMPORTANT1; t "--origin 須為" mreg a.txt:1 --origin new1; t "--origin 須為" mreg a.txt:1 --origin existing1; t "--src 須為" mreg a.txt:1 --src main1; t "--src 須為" mreg a.txt:1 --src codex1; t "--kind 須為" wv user1 m-1 r; t "--kind 須為" wv existing1 m-1 r
    P=strict1; t "--policy 須為" cap 2 A -- a.txt; P=basic1; t "--policy 須為" cap 2 A -- a.txt; P=strict; for x in "level RED" "level IMPORTANT" "origin new" "origin existing" "src main" "src codex" "criterion D1" "criterion rule"; do t "--${x% *} 須為" mreg a.txt:1 --${x% *} x${x#* }; done; t "--criterion 須為" mreg a.txt:1 --criterion D12; for x in xuser xexisting; do t "--kind 須為" wv $x m-1 r; done; for P in xstrict xbasic; do t "--policy 須為" cap 2 A -- a.txt; done; t "--at 格式須為" mreg "$(printf "a\nb.txt:1")"; t "--at 格式須為" mreg a.txt:1x; t "--at 路徑無效" mreg .:1; t "報告檔不存在或不可讀" sub 1 A .; t "--findings 需要報告檔" sub 1 A ""; [ "$b" = "$(recs)" ] || exit 8; wv user m-1 "r "'
  gate_case 'add --at 在 repo 外 → 2' 2 '--at 路徑無效' 'cap 1 A -- a.txt >/dev/null; mreg ../x:1'
  gate_case 'add 紀錄檔放不上去 → 2 且無紀錄' 2 '寫入紀錄失敗' 'cap 1 A -- a.txt >/dev/null; fake ln "*/manual/*"; mreg a.txt:1; rc=$?; [ ! -e "$G/manual/1" ] || exit 9; exit $rc'
  gate_case '同時登記、號碼被別的行程搶走兩次 → 換下一個號碼，兩邊的紀錄都在' 0 'FINDING m-3 RED new D1 a.txt:9' 'cap 1 A -- a.txt >/dev/null; mkdir "$M.bin"; printf "#!/usr/bin/env bash\n[ -e %q ] || { printf \"finding RED new D1 main\\\\ta.txt:1\\\\n\" >\"\${2:?}\"; case \$2 in */2) : >%q ;; esac; exit 1; }\nexec %q \"\$@\"\n" "$M.t" "$M.t" "$(command -v ln)" >"${M:?}.bin/ln"; chmod +x "$M.bin/ln"; PATH="$M.bin:$PATH" mreg a.txt:9 && [ "$(ls "$G/manual" | xargs)" = "1 2 3" ] && o=$(wv user m-3 "原 話") && [ "$o" = "WAIVED m-3（user：原 話）" ]'
  gate_case 'add 尚無送審紀錄 → 2' 2 '還沒有送審紀錄' 'mreg a.txt:1'
  gate_case '紀錄損毀時 add 拒絕追加 → 2' 2 '拒絕追加' 'cap 1 A -- a.txt >/dev/null; echo junk >>"${G:?}/reviews"; mreg a.txt:1'
  gate_case 'waive existing 收既有問題 → 0 且印 WAIVED' 0 'WAIVED r1-A-1 a.txt:1（existing：既有待裁決）' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|existing|D1|a.txt:1" >/dev/null; wv existing r1-A-1 既有待裁決 >/dev/null; o=$(snp a.txt) || exit; echo "$o"; [[ $o == *CRGATE=* ]]'
  gate_case 'waive existing 不收 new → 1 且不記錄' 1 '只收標 existing 的問題' 'cap 1 A -- a.txt >/dev/null; mreg a.txt:1 >/dev/null; norec wv existing m-1 r'
  gate_case 'waive user 收 new → 0 且印原話' 0 'WAIVED m-1 a.txt:1（user：忽略 $(x) %s 繼續）' 'echo x>a.txt; ok1 a.txt; mreg a.txt:1 >/dev/null; wv user m-1 "忽略 \$(x) %s 繼續" >/dev/null; snp a.txt'
  for c in D3 D7 secret go rule; do
    gate_case "waive 判準 ${c}（existing 與 user）→ 1 且不記錄" 1 "判準 $c 不可忽略" 'cap 1 A -- a.txt >/dev/null; mreg a.txt:1 --origin existing --criterion '"$c"' >/dev/null || exit 8; (norec wv existing m-1 r); [ $? = 1 ] || exit 7; norec wv user m-1 r'
  done
  for c in secret project other scope lang:go go unknown; do
    gate_case "waive crcheck:$c → 1 且不記錄" 1 "此 crcheck 區塊不可忽略: crcheck:$c" 'cap 1 A -- a.txt >/dev/null; norec wv user crcheck:'"$c"' r'
  done
  gate_case 'waive crcheck 不收 existing → 1 且不記錄' 1 '只收 --kind user' 'cap 1 A -- a.txt >/dev/null; norec wv existing crcheck:syntax r'
  gate_case 'waive crcheck：可忽略的 5 個區塊都收 → 0' 0 'WAIVED crcheck:semgrep（user：r）' 'cap 1 A -- a.txt >/dev/null; for x in syntax varguard conflict laravel semgrep; do wv user crcheck:$x r || exit 9; done'
  gate_case 'waive 理由含 TAB：之後仍讀得回來 → 0' 0 'WAIVED m-1 a.txt:1（user：先忽略	下次	再修）' 'echo x>a.txt; ok1 a.txt; mreg a.txt:1 >/dev/null; wv user m-1 "$(printf "先忽略\t下次\t再修")" >/dev/null || exit 9; o=$(snp a.txt) || exit; echo "$o"; [[ $o == *CRGATE=* ]]'
  gate_case 'waive 編號不存在 → 1 且不記錄' 1 '沒有這個編號: m-9' 'cap 1 A -- a.txt >/dev/null; norec wv user m-9 r'
  gate_case 'waive 缺 --id → 2' 2 '缺少 --id' 'cap 1 A -- a.txt >/dev/null; wv user "" r'
  gate_case 'waive 理由空白 → 2' 2 '--reason 不得為空' 'wv user m-1 "  "'
  gate_case 'waive 理由含換行 → 2' 2 '--reason 不得含換行' 'wv user m-1 "$(printf "x\ny")"'
  gate_case 'waive kind 不合法 → 2' 2 '--kind 須為' 'wv other m-1 r'
  gate_case '三個新子指令的未知參數 → 2' 2 'waive 未知參數: --bogus' 'for s in reviewed add waive; do "$CRGATE" $s --bogus; [ $? = 2 ] || exit 9; done; exit 2'
  gate_case 'help 列出全部子指令與旗標' 0 '' 'o=$("$CRGATE" --help); for w in check capture reviewed add waive snap verify --staged --run --round --group --policy --delta-from --out --findings --self --accept --level --origin --criterion --at --src --kind --id --reason --unreviewed --msg-file --help CRGATE_CRCHECK; do grep -qE -- "(^|[^a-z-])$w([^a-z-]|\$)" <<<"$o" || { echo "缺 $w"; exit 9; }; done'
  gate_case '同一筆忽略兩次：snap 印最後一次的種類與理由' 0 'WAIVED r1-A-1 a.txt:1（user：後  來）' 'echo x>a.txt; cap 1 A -- a.txt >/dev/null; rvw 1 A DONE "finding=1|RED|existing|D1|a.txt:1" >/dev/null; wv existing r1-A-1 前 >/dev/null; wv user r1-A-1 "後  來" >/dev/null; snp a.txt'
  gate_case '忽略紀錄寫不進去 → 2，不先印 WAIVED' 2 '無法建立紀錄目錄' 'cap 1 A -- a.txt >/dev/null; mreg a.txt:1 >/dev/null; fake mkdir "*/waives"; o=$(wv user m-1 r 2>&1); rc=$?; echo "$o"; [[ $o != *WAIVED* ]] || exit 9; exit $rc'
}

# 問題位置（add 與 reviewed 共用同一套檢查），以及 submodule / symlink 背後的認可
add_loc() {
  gate_case 'add --at 是目錄或哪裡都沒有 → 1 且不記錄' 1 '都沒有這個檔）: typo:1' 'mkdir s; echo 1>s/x; cap 1 A -- a.txt >/dev/null; o=$(norec mreg s:1 2>&1); [ $? = 1 ] && [[ $o == *"（是目錄，須指到檔案）: s:1" ]] || exit 9; norec mreg typo:1'
  gate_case 'add --at 只在工作樹、只在 index、只在 HEAD、submodule 都收（根目錄與子目錄）' 0 'FINDING m-9 RED new D1 sub:1' 'cap 1 A -- a.txt >/dev/null; echo 1>w; echo 1>i; git add i; rm i; git rm -q b.txt; echo 1 >./:c; git add ./:c; gc -m c -- ./:c; git rm -q ./:c; mreg :c:1 >/dev/null || exit 8; subrepo; mkdir e; for f in w i b.txt sub; do (cd e; mreg ../$f:1) && mreg $f:1 || exit 9; done'
  gate_case 'add --at 經過 symlink 目錄或在 submodule 內 → 1 不記錄且指出該寫的路徑；symlink 本身（含斷掉的）照收' 0 'FINDING m-4 RED new D1 k/sub:1' 'mkdir d k; echo 1 >d/x; subrepo; git rm -q --cached sub; mv sub k/sub; git add k 2>/dev/null; ln -s d l; ln -s ../d k/l; ln -s k m; ln -s /etc out; ln -s nowhere bad; cap 1 A -- a.txt >/dev/null
    mkdir "$M.ln"; echo 1 >"${M:?}.ln/f"; ln -s "$M.ln" near
    w() { local p; for p in "" ../; do o=$([ -z "$p" ] || cd d; norec mreg "$p$1:1" 2>&1); [ $? = 1 ] && [[ $o == *"$2）: $p$1:1" ]] || { echo "$p$1: $o"; exit 9; }; done; }
    w near/f "上層目錄 near 是 symlink，須寫 near"; w l/x "上層目錄 l 是 symlink，須寫 d/x"; w m/l/x "上層目錄 m 是 symlink，須寫 d/x"; w out/hosts "上層目錄 out 是 symlink，須寫 out"; w bad/x "上層目錄 bad 是 symlink，須寫 bad"; mkdir d/s; echo 1 >d/s/f; w l/s 是目錄，須指到檔案; w l/typo HEAD、index、工作樹與先前紀錄都沒有這個檔
    echo 1 >k/sub/f; w k/sub/f "在 submodule 內，須寫 k/sub"; w m/sub/f "在 submodule 內，須寫 k/sub"; gc -m s; git rm -q --cached k/sub; w k/sub/f "在 submodule 內，須寫 k/sub"
    for f in d/x bad out k/sub; do mreg $f:1 || exit 8; done'
  gate_case 'add --at 目錄改成 symlink：HEAD 或 index 還有的舊路徑照收' 0 'FINDING m-2 RED new D1 d/i:1' 'mkdir d; echo 1 >d/h; git add .; gc -m z; echo 1 >d/i; git add .; git rm -q --cached d/h; rm -r d; ln -s k d; cap 1 A --staged -- a.txt >/dev/null; mreg d/h:1 && mreg d/i:1'
  gate_case 'add --at：submodule 旁邊的同長或前綴相同目錄照收；沒有 HEAD 也查；submodule 不在磁碟上仍指出' 0 'FINDING m-3 RED new D1 k/n:1' 'git update-ref -d HEAD; subrepo; mkdir k k/abc k/sub2; git rm -q --cached -f sub; mv sub k/; git add k 2>/dev/null; for f in k/abc/f k/sub2/f k/n; do echo 1 >"${f:?}"; done; cap 1 A -- a.txt >/dev/null; mv k/sub "${M:?}.sub"; o=$(mreg k/sub/f:1 2>&1); [ $? = 1 ] && [[ $o == *"須寫 k/sub）"* ]] || exit 9; mv "${M:?}.sub" k/sub; for f in k/abc/f k/sub2/f k/n; do mreg $f:1 || exit 8; done'
  gate_case 'add --at 在巢狀 repo 內（還沒 stage、.git 是檔、層層相套、先前登記過、被 ignore、在 symlink 背後）→ 1 且指出最上層的 repo；照寫就收' 0 'FINDING m-4 RED new D1 中/w:2' 'mkdir -p o/i/s 中/w e; echo 1 >中/w/f; echo 1 >o/i/s/f; cap 1 A -- a.txt >/dev/null; mreg 中/w/f:1 || exit; git init -q o; git init -q O; git init -q o/i; git init -q --separate-git-dir "$M.ln" 中/w; [ -f 中/w/.git ] || exit 7
    mkdir k; git init -q k/i; echo 1 >k/i/f; ln -s k lk; git init -q g; echo 1 >g/f; echo g >.git/info/exclude
    ln -s o lo; for x in "o/i/s/f o" "o/n o" "中/w/f 中/w" "lo/n o" "lk/i/f k/i" "g/f g"; do for p in "" ../; do o=$([ -z "$p" ] || cd e; norec mreg "$p${x% *}:1" 2>&1); [ $? = 1 ] && [[ $o == *"在 submodule 內，須寫 ${x#* }）"* ]] || { echo "$x $p: $o"; exit 9; }; done; done
    mreg o:1 && mreg 中/w:1 && cd e && mreg ../中/w:2'
  gate_case 'add --at：上層含 .git 但 git 仍逐檔送審（已被追蹤、.git 無效）→ 1 且要求先移走 .git；目錄本身不收；移走後就收' 0 'FINDING m-2 RED new D1 v/x:1' 'mkdir d v e; echo 1 >d/x; echo 1 >v/x; git add d; git init -q d; ln -s nowhere v/.git; git init -q v/r; cap 1 A -- a.txt >/dev/null
    for x in d v; do for p in "" ../; do o=$([ -z "$p" ] || cd e; norec mreg "$p$x/x:1" 2>&1); [ $? = 1 ] && [[ $o == *"（$x 含 .git，git 卻仍逐檔送審，須先移走 $x/.git 再寫 $x/x）"* ]] || { echo "$x: $o"; exit 9; }; done; mkdir $x/s; echo 1 >"${x:?}/s/f"; o=$(norec mreg $x/s:1 2>&1); [ $? = 1 ] && [[ $o == *"是目錄，須指到檔案"* ]] || { echo "$x/s: $o"; exit 7; }; o=$(norec mreg $x:1 2>&1); [ $? = 1 ] && [[ $o == *"是目錄，須指到檔案"* ]] || exit 8; done; mv d/.git "${M:?}.ln"; rm v/.git; mreg d/x:1 && mreg v/x:1'
  gate_case 'add --at：submodule 未初始化，只在 index、只在 HEAD、只在先前紀錄 → 1；多層都有時指出最上層' 0 'FINDING m-1 RED new D1 r:1' 'c=$(git rev-parse HEAD); u() { git update-index --add --cacheinfo "160000,$c,$1"; }; mkdir -p 中/h i r/s e; u 中/h; u r; u t/s; u g; gc -m s; git rm -q --cached t/s g; u t; mkdir g.d; echo 1 >g.d/x; ln -s g.d g; cap 1 A --staged -- a.txt >/dev/null; git rm -q --cached 中/h r; echo 1 >a.txt; u i; u r/s; u rec; cap 1 0 --staged -- rec >/dev/null; o=$(mreg g/x:1 2>&1); [ $? = 1 ] && [[ $o == *"上層目錄 g 是 symlink，須寫 g.d/x"* ]] || exit 8; git rm -q --cached rec
    for x in 中/h i rec r r/s t/s; do for p in "" ../; do o=$([ -z "$p" ] || cd e; norec mreg "$p$x/f:1" 2>&1); [ $? = 1 ] && [[ $o == *"在 submodule 內，須寫 ${x%/s}）"* ]] || { echo "$x: $o"; exit 9; }; done; done; mreg r:1'
  gate_case '壞報告：在子目錄登記 submodule 內的檔 → 1 且不記錄' 1 '在 submodule 內，須寫 sub）' 'subrepo; echo 1 >sub/f; mkdir e; cap 1 A -- sub >/dev/null; cd e; norec rvw 1 A DONE "finding=1|RED|new|secret|sub/f:1"'
  gate_case 'add --at 不受呼叫端環境的同名變數影響：一般檔照收、submodule 內照擋' 1 '在 submodule 內，須寫 sub）' 'mkdir d; echo 1 >d/x; subrepo; mv sub/.git "${M:?}.ln"; cap 1 A -- a.txt >/dev/null; export SUBS=d SUBS_READY=1; mreg d/x:1 || exit 9; SUBS=""; norec mreg sub/f:1'
  gate_case '登記後目錄才變成巢狀 repo：認可後 repo 沒變 → 0，再改 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 k/s/i/f:1' "$INN"'mkdir -p k/s/i; echo bad >k/s/i/f; reg k/s/i/f; git init -q k/s; inn k/s; acc k/s/i/f a.txt k/s k/s/i/f; snp a.txt k/s >/dev/null 2>&1 || exit 9; echo worse >k/s/i/f; inn k/s; again a.txt k/s; only a.txt k/s'
  gate_case '認可時巢狀 repo 不在送審內容內，之後才納入 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 s/f:1' "$INN"'mkdir s; echo bad >s/f; reg s/f; git init -q s; inn s; acc s/f a.txt s/f; snp a.txt >/dev/null || exit 9; again a.txt s; only a.txt s'
  gate_case '認可時上層是 submodule，之後移除 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 s/f:1' "$INN"'mkdir s; echo bad >s/f; reg s/f; git init -q s; inn s; acc s/f a.txt s s/f; mv s "${M:?}.ln"; again a.txt s; only a.txt'
  gate_case '認可時上層是 symlink：沒變 → 0；改指向 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 d/n:1' "$INN"'mkdir d; echo bad >d/n; reg d/n; rm d/n; rmdir d; ln -s nowhere d; acc d/n a.txt d d/n; mkdir e; (cd e; snp ../a.txt ../d) >/dev/null || exit 9; rm d; ln -s b.txt d; again a.txt d; cd e; only ../a.txt ../d'
  gate_case '認可時上層不存在，之後出現 symlink → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 n/f:1' "$INN"'mkdir e n; echo bad >n/f; reg n/f; rm n/f; rmdir n; acc n/f a.txt n/f; snp a.txt >/dev/null || exit 9; echo bad >e/f; ln -s e n; again a.txt n e/f; only a.txt n e/f'
  gate_case '認可時上層是 symlink，之後移除 → 4 只剩 UNRESOLVED' 4 'UNRESOLVED r1-A-1 n/f:1' "$INN"'mkdir n; echo bad >n/f; reg n/f; rm n/f; rmdir n; ln -s nowhere n; acc n/f a.txt n n/f; snp a.txt n >/dev/null || exit 9; rm n; again a.txt; only a.txt'
  gate_case '認可時不存在的檔，上層是一般目錄：旁邊的檔變動不影響 → 0' 0 'CRGATE=' "$INN"'mkdir d; echo k >d/k; echo bad >d/n; reg d/n; rm d/n; acc d/n a.txt d; echo k2 >d/k; again a.txt d; only a.txt d'
  # 分大小寫的檔案系統上以 core.ignorecase 加另一個同名檔模擬；macOS 上 A.TXT 就是 a.txt，同樣成立
  gate_case 'add --at 大小寫與 git 內的不同 → 1 不記錄且指出正確寫法' 1 '（git 內的大小寫不同，須寫 a.txt）: A.TXT:1' 'git config core.ignorecase true; echo x >A.TXT; echo x >中a; git add 中a; echo x >中A; cap 1 A -- b.txt >/dev/null; mkdir e; o=$(norec mreg 中A:1 2>&1); [ $? = 1 ] && [[ $o == *"須寫 中a）"* ]] || exit 8; o=$(cd e; norec mreg ../A.TXT:1 2>&1); [ $? = 1 ] && [[ $o == *"須寫 a.txt）"* ]] || exit 9; echo x >"*[AA]*"; git --literal-pathspecs add "*[AA]*"; echo x >"*[Aa]*"; o=$(norec mreg "*[Aa]*:1" 2>&1); [ $? = 1 ] && [[ $o == *"須寫 *[AA]*）"* ]] || { echo "$o"; exit 7; }; norec mreg A.TXT:1'
  gate_case 'add --at 大小寫：只有 HEAD 還有的檔也查' 0 'FINDING m-1 RED new D1 a.txt:1' 'git rm -q --cached a.txt; cap 1 A -- b.txt >/dev/null; mreg a.txt:1 || exit; [ -e B.TXT ] || echo x >B.TXT; echo 1 >中b; git add 中b; gc -m z -- 中b; git rm -q --cached 中b b.txt; [ -e 中B ] || { rm 中b; echo x >中B; }; git config core.ignorecase true; export FAKE_RC=0; fake git "ls-files\ --cached\ --others*" ""; mkdir e
    o=$(mreg 中B:1 2>&1); [ $? = 1 ] && [[ $o == *"須寫 中b）"* ]] || { echo "$o"; exit 9; }; cd e; o=$(mreg ../B.TXT:1 2>&1); [ $? = 1 ] && [[ $o == *"須寫 b.txt）"* ]]'
  gate_case 'add --at 大小寫：寫法與磁碟上相同就照收；檔案系統分大小寫時，兩種寫法都是真的檔也照收' 0 '' 'cap 1 A -- b.txt >/dev/null; echo 1 >q; mreg q:1 || exit 6; [ ! -e A.TXT ] || exit 0; echo x >A.TXT; echo 1 >Q; mreg q:1 || exit 6; echo 1 >中c; git add 中c; echo x >中C; mkdir e; for f in A.TXT 中C; do (cd e; mreg ../$f:1) || exit 7; done'
  gate_case 'add --at 在名稱含空白的巢狀 repo 內 → 1 且指出該寫的路徑' 1 '在 submodule 內，須寫 s u）' 'mkdir "s u"; git init -q "s u"; echo 1 >"s u/f g"; (cd "s u" && git add . && gc -m i); cap 1 A -- a.txt >/dev/null; norec mreg "s u/f g:1"'
  gate_case 'add --at 經過第二層的 symlink 目錄 → 1 且指出該寫的路徑' 1 '上層目錄 d/l 是 symlink，須寫 e/x）' 'mkdir d e; echo 1 >e/x; ln -s ../e d/l; cap 1 A -- a.txt >/dev/null; norec mreg d/l/x:1'
  gate_case '從未送審、已消失的檔再報新問題：收下，認可後 → 0' 0 'CRGATE=' 'mkdir d; echo k >d/key; echo x >a.txt; { cap 1 A -- a.txt; rvw 1 A DONE "finding=1|RED|new|rule|d/key:1"; } >/dev/null || exit 8; rm d/key; cap 2 A -- a.txt d/key >/dev/null || exit 7; rvw 2 A DONE "finding=1|IMPORTANT|new|-|d/key:1" "review=r1-A-1|accept|d/key" || exit 6; cap 3 A -- a.txt d/key >/dev/null; rvw 3 A DONE "review=r2-A-1|accept|d/key" >/dev/null || exit 5; snp a.txt'
  gate_case 'add --at：只曾記為已消失的路徑，上層後來變成巢狀 repo → 1 且指出該寫的路徑' 1 '在 submodule 內，須寫 s）' 'mkdir s; echo 1 >s/f; cap 1 A -- a.txt >/dev/null; mreg s/f:1 >/dev/null; rm s/f; cap 2 A -- a.txt s/f >/dev/null || exit 8; git init -q s; (cd s && gc --allow-empty -m i); norec mreg s/f:2'
}

# 接上一組，分開只為了能同時跑
add_loc2() {
  gate_case '維度：add --at 11 種位置（特殊檔名、三層、../../、絕對、別名、別名繞出再回來、已刪除、symlink、submodule）都登記成同一種寫法；只認可最後一筆 → 只剩其餘各筆' 0 '' "$DIM"'t=$(pwd -P); ln -s "$t" "${M:?}.ln"; mkdir -p s/t/u; sm sub; ln -s a.txt l; rm b.txt; for f in "p:q=r|s" "*" -x "中 文" s/t/u/n; do echo 1 >"${f:?}"; done; cap 1 A -- . >/dev/null; cd s/t/u; g() { o=$(mreg "$1:7") || exit 8; same "$o" "FINDING m-$((n = n + 1)) RED new D1 $2:7"; }; n=0; up=../../..
    g "$up/p:q=r|s" "p:q=r|s"; g "$up/*" "*"; g ./"$up"/-x -x; g "$up/中 文" "中 文"; g n s/t/u/n; g "$t/c.txt" c.txt; g "$M.ln/c.txt" c.txt; g "$up/../${t##*/}/s/t/u/n" s/t/u/n; g "$M.ln/b.txt" b.txt; g "$M.ln/l" l; g "$up/sub" sub; rvw 1 A DONE "review=m-11|accept|sub" >/dev/null || exit 7; cd "$t"; o=$(snp "p:q=r|s" "*" -x "中 文" s l b.txt sub 2>/dev/null); same "$(grep -c "^UNRESOLVED" <<<"$o")" 10; [[ $o != *"m-11 "* ]] || exit 6; o=$(norec mreg "$M.ln/s:1" 2>&1); [[ $o == *是目錄，須指到檔案* ]]'
  gate_case 'add --at：絕對路徑經別名進 repo 又以 .. 繞出再回來 → 0' 0 'FINDING m-1 RED new D1 a.txt:1' 'echo x >a.txt; cap 1 A -- a.txt >/dev/null || exit 9; r=$(pwd -P); mkdir "$M.cp"; ln -s "$r" "${M:?}.cp/ln"; mreg "$M.cp/ln/../${r##*/}/a.txt:1"'
  gate_case 'add --at：別名指到 repo 的上層目錄（直接、兩層、相對連結）都認得 → 0' 0 'FINDING m-3 RED new D1 a.txt:1' 'cap 1 A -- a.txt >/dev/null; t=$(pwd -P); ln -s "${t%/*}" "${M:?}.ln"; ln -s "$M.ln" "${M:?}.u"; mkdir "$M.cp"; ln -s "../${M##*/}.ln" "${M:?}.cp/r"; for p in "$M.ln" "$M.u" "$M.cp/r"; do mreg "$p/${t##*/}/a.txt:1" || exit 9; done'
  gate_case 'add --at：一般目錄 app/web 與 submodule web 結尾相同，其下的檔照收 → 0' 0 'FINDING m-1 RED new D1 app/web/f:1' 'subrepo; git rm -q --cached -f sub; mv sub web; git add web 2>/dev/null; mkdir -p app/web; echo 1 >app/web/f; cap 1 A -- a.txt >/dev/null; o=$(norec mreg web/f:1 2>&1); [ $? = 1 ] && [[ $o == *"須寫 web）"* ]] || { echo "$o"; exit 9; }; mreg app/web/f:1'
  gate_case 'add --at 經過 symlink 目錄，檔名與目錄含空白 → 1 且指出該寫的路徑' 1 '須寫 實 際/檔 案）' 'mkdir "實 際"; echo 1 >"實 際/檔 案"; ln -s "實 際" "連 結"; cap 1 A -- a.txt >/dev/null; norec mreg "連 結/檔 案:1"'
  gate_case 'add --at 經 repo 外的別名、中間夾 /./.. 與 //..：照收' 0 'FINDING m-2 RED new D1 a.txt:1' 'ln -s "$(pwd -P)" "${M:?}.ln"; p=${M%/*}; cap 1 A --staged -- a.txt >/dev/null; mreg "$p/./../${p##*/}/${M##*/}.ln/a.txt:1" && mreg "$p//../${p##*/}/${M##*/}.ln/a.txt:1"'
  gate_case 'add --at：經過與 submodule 名稱等長的別名目錄 → 1 且指出該寫 submodule；絕對路徑夾不存在的一層再 .. 照收' 1 '在 submodule 內，須寫 sub）: lnk/f:1' 'subrepo; ln -s sub lnk; cap 1 A -- a.txt >/dev/null; o=$(mreg "/no-such/..$(pwd -P)/a.txt:1") && [ "$o" = "FINDING m-1 RED new D1 a.txt:1" ] || { echo "$o"; exit 9; }; norec mreg lnk/f:1'
  gate_case '已消失的檔寫成 n/.、n/x/.. 只可能指目錄 → 2' 2 '從未送審過: n/.' 'gone; o=$(cap 2 A --staged -- n/x/.. 2>&1); [ $? = 2 ] || { echo "$o"; exit 9; }; cap 2 A --staged -- n/.'
  gate_case 'add --at：送審過的檔名含 gone，上層另有 .git 也照收；.git 內的檔照收；別名的最後一層不展開 → 2' 2 '--at 路徑無效: ' 'mkdir d; echo 1 >"d/x gone y"; git add d; gc -m z; echo 2 >"d/x gone y"; cap 1 A -- d >/dev/null; mkdir d/.git; for f in "d/x gone y" .git/config; do o=$(mreg "$f:1") && [[ $o == *" $f:1" ]] || { echo "$o"; exit 9; }; done; ln -s "$(pwd -P)/a.txt" "${M:?}.ln"; norec mreg "$M.ln:1"'
  gate_case 'add --at：submodule 名稱首尾是空白、含反斜線；只剩送審紀錄記得它（當時是刪除）→ 1 且指出該寫的路徑' 1 '在 submodule 內，須寫  s\n	 ）' 's=" s\\n	 "; subrepo; git rm -q --cached -f sub; mv sub "${s:?}"; git add "$s" 2>/dev/null; gc -m z; mv "${s:?}" "${M:?}.cp"; cap 1 A -- "$s" >/dev/null || exit 9; git add -A; gc -m y; mkdir "$s"; echo 1 >"${s:?}/f"; norec mreg "$s/f:1"'
  gate_case 'add --at：repo 外的目錄名以 .. 開頭或結尾，經其下的別名照收；檔名結尾含 gone、上層另有 .git 也照收 → 0' 0 'FINDING m-3 RED new D1 a.txt:1' 'mkdir d "$M.cp" "$M.cp/a.." "$M.cp/..b"; echo 1 >"d/y gone"; git add d; gc -m z; cap 1 A -- d a.txt >/dev/null; mkdir d/.git; mreg "d/y gone:1" || exit; for x in a.. ..b; do ln -s "$(pwd -P)" "${M:?}.cp/${x:?}/ln"; mreg "$M.cp/$x/ln/a.txt:1" || exit; done; mkdir "$M.cp/B" "$M.cp/B/C"; ln -s "$(pwd -P)" "${M:?}.cp/B/r"; ln -s "$M.cp/B/C" "${M:?}.ln"; o=$(mreg "$M.ln/../r/a.txt:1") && [ "$o" = "FINDING m-4 RED new D1 a.txt:1" ]'
  gate_case 'add --at 大小寫：git 內只有同名目錄下的檔時，不拿它當正確寫法（分大小寫的檔案系統）→ 0' 0 '' 'mkdir d; echo 1 >d/x; git add d; gc -m z; cap 1 A -- a.txt >/dev/null; [ ! -e D ] || exit 0; git config core.ignorecase true; echo 1 >D; mreg D:1'
  gate_case 'add --at：還沒 stage 的巢狀 repo，名稱首尾是空白、含反斜線 → 1 且指出該寫的路徑；含 TAB 的檔上層另有 .git、只差大小寫的特殊檔名也都比對得到' 1 '在 submodule 內，須寫  q\n ）' "$DIM"'t=$(printf "\t"); mkdir d; echo 1 >"d/z${t:?}gone"; echo 1 >" zz\\ "; git add .; gc -m z; cap 1 A -- d >/dev/null; mkdir d/.git; mreg "d/z${t}gone:1" >/dev/null || exit 9; git config core.ignorecase true; [ -e " zZ\\ " ] || echo 1 >" zZ\\ "; o=$(norec mreg " zZ\\ :1" 2>&1); [ $? = 1 ] && [[ $o == *"須寫  zz\\ ）"* ]] || { echo "$o"; exit 8; }; echo 1 >"k 040000 k"; git --literal-pathspecs add "k 040000 k"; gc -m y; git rm -q "k 040000 k"; mreg "k 040000 k:1" >/dev/null || exit 7; sm " q\\n "; echo 1 >" q\\n /f"; norec mreg " q\\n /f:1"'
  gate_case 'add --at 大小寫（只有不分大小寫的檔案系統會走到）：submodule 與巢狀 repo 寫成另一種大小寫 → 指出 git 內的寫法' 0 '' '[ -e A.TXT ] || exit 0; subrepo; echo 1 >sub/f; sm() { git init -q "$1" && (cd "$1" && gc --allow-empty -m i); }; sm zz; cap 1 A -- a.txt >/dev/null; o=$(norec mreg SUB/f:1 2>&1); [ $? = 1 ] && [[ $o == *"在 submodule 內，須寫 sub）"* ]] || { echo "$o"; exit 9; }; o=$(norec mreg ZZ:1 2>&1); [ $? = 1 ] && [[ $o == *"須寫 zz）"* ]] || { echo "$o"; exit 8; }'
  gate_case 'add --at：名稱含空白的巢狀 repo 本身、只在 index 的檔都照收 → 0' 0 'FINDING m-2 RED new D1 空 白:1' 'git init -q "s u"; (cd "s u" && gc --allow-empty -m i); echo 1 >"空 白"; git add "空 白"; rm "空 白"; cap 1 A -- a.txt >/dev/null; mreg "s u:1" && mreg "空 白:1"'
  gate_case 'add --at 大小寫、名稱含空白：只有 HEAD 還有的檔也指出正確寫法 → 1' 1 '須寫 中 a）' 'echo 1 >"中 a"; git add "中 a"; gc -m z; git rm -q --cached "中 a"; [ -e "中 A" ] || { rm "中 a"; echo x >"中 A"; }; git config core.ignorecase true; export FAKE_RC=0; fake git "ls-files\ --cached\ --others*" ""; cap 1 A -- b.txt >/dev/null; norec mreg "中 A:1"'
  gate_case '檔名以冒號開頭：目錄改成 symlink、只剩 HEAD 還有的檔登記問題、刪除的二進位檔印 BINARY，都只當檔名 → 0' 0 'BINARY :c' 'mkdir ./:d; echo 1 >./:d/x; echo 1 >./:h; printf "x\0y" >./:c; git add .; gc -m z; rm ./:d/x; rmdir ./:d; ln -s a.txt ./:d; o=$("$CRGATE" snap --msg-file "$M" -- :d :d/x) && [[ $o == "skip-add=:d/x"* ]] || { echo "$o"; exit 9; }; git --literal-pathspecs rm -q :h; cap 1 A -- a.txt >/dev/null; mreg :h:1 >/dev/null || exit 8; rm ./:c; cap 2 A -- :c'
  gate_case 'add --at：送審過的檔改成目錄後，其下的檔照收，不當成 submodule → 0' 0 'FINDING m-1 RED new D1 n/x:1' 'echo 1 >n; cap 1 A -- n >/dev/null; rm n; mkdir n; echo 1 >n/x; mreg n/x:1'
  gate_case 'add --at 大小寫（只有不分大小寫的檔案系統會走到）：名稱含空白的未追蹤檔、已追蹤檔寫成另一種大小寫 → 指出 git 內的寫法' 0 '' '[ -e A.TXT ] || exit 0; echo 1 >"t b"; git add "t b"; gc -m t; echo 1 >"n b"; cap 1 A -- a.txt >/dev/null; for f in "t b" "n b"; do u=$(tr a-z A-Z <<<"$f"); o=$(norec mreg "$u:1" 2>&1); [ $? = 1 ] && [[ $o == *"須寫 ${f}）"* ]] || { echo "$o"; exit 9; }; done'
  gate_case 'add --at：目錄內有指回目錄本身的連結，仍是一般目錄 → 1 且不記錄' 1 '（是目錄，須指到檔案）: d:1' 'mkdir d; echo 1 >d/x; ln -s ../d d/latest; cap 1 A -- a.txt >/dev/null; norec mreg d:1'
  gate_case 'add --at：上層含 .git 但 git 仍逐檔送審，其下另有 submodule 或巢狀 repo → 1 且要求先移走 .git；巢狀 repo 內的目錄 → 指出 repo' 1 '在 submodule 內，須寫 o）: o/i:1' 'subrepo; git rm -q --cached -f sub; mkdir -p d v o/i; mv sub d/s; echo 1 >d/x; git add d 2>/dev/null; gc -m z; git init -q d; echo 1 >d/s/f; ln -s nowhere v/.git; git init -q v/r; echo 1 >o/i/f; git init -q o; cap 1 A -- a.txt >/dev/null; for x in "d d/s/f" "v v/r"; do o=$(norec mreg "${x#* }:1" 2>&1); [ $? = 1 ] && [[ $o == *"須先移走 ${x% *}/.git 再寫 ${x#* }）"* ]] || { echo "$x: $o"; exit 9; }; done; norec mreg o/i:1'
  gate_case '在 repo 內的連結目錄執行：路徑從實際所在目錄起算，指到 repo 根也認得 → 0' 0 'GONE n' 'gone; mkdir -p a/b; echo 1 >a/f; echo 2 >f; ln -s a/b link; cd link; o=$(mreg ../f:1) && [ "$o" = "FINDING m-1 RED new D1 a/f:1" ] || { echo "$o"; exit 9; }; cap 2 A -- ../..'
  gate_case '路徑中含有 repo 的絕對路徑：repo 內同名的檔與目錄不當成 repo 根；連結指到這種 repo 外的位置仍要求寫連結；綁定的 repo 也不混淆 → 2' 2 'RUN_ID 已屬於另一個 repo' 'gone; t=$(pwd -P); p=r$t; mkdir -p "$p" "$M.ln$t/d"; echo 1 >"${p:?}/f"; echo 1 >"${M:?}.ln${t:?}/d/f"; ln -s "$M.ln$t/d" link; o=$(cap 2 A -- "$p") && [[ $o != *GONE* ]] || { echo "$o"; exit 9; }; rm "${p:?}/f"; rmdir "$p"; echo 1 >"${p:?}"; mreg "$p:1" >/dev/null || exit 8; o=$(norec mreg link/f:1 2>&1); [ $? = 1 ] && [[ $o == *"上層目錄 link 是 symlink，須寫 link）"* ]] || { echo "$o"; exit 7; }; mkdir -p "$M.ln/repo=$(dirname "$t")"; git init -q "$M.ln/repo=$t"; R=20260101000009; (cd "$M.ln/repo=$t" && echo 1 >q && cap 1 Z -- q >/dev/null) || exit 6; cap 1 Y -- a.txt'
  gate_case 'add --at：先前紀錄有好幾筆、submodule 不是第一筆，也指得出來 → 1' 1 '在 submodule 內，須寫 sub）' 'subrepo; echo x >a.txt; cap 1 A -- a.txt sub >/dev/null; git rm -q --cached -f sub; mv sub/.git "${M:?}.cp"; echo 1 >sub/f; norec mreg sub/f:1'
  gate_case 'add --at：第一筆紀錄就是這個新檔，上層後來變成 repo 也照收 → 0' 0 'FINDING m-1 RED new D1 d/x:1' 'mkdir d; echo 1 >d/x; cap 1 A -- d/x >/dev/null; git init -q d; mreg d/x:1'
  gate_case 'add --at：第二層目錄內的連結指到 repo 外、第二層目錄含 .git 而 git 仍逐檔送審 → 都指出完整路徑' 1 '（上層目錄 d/l 是 symlink，須寫 d/l）: d/l/f:1' 'mkdir -p d/v "$M.ln"; echo 1 >d/v/x; echo 1 >"${M:?}.ln/f"; ln -s nowhere d/v/.git; ln -s "$M.ln" d/l; cap 1 A -- a.txt >/dev/null; o=$(norec mreg d/v/x:1 2>&1); [ $? = 1 ] && [[ $o == *"（d/v 含 .git，git 卻仍逐檔送審，須先移走 d/v/.git 再寫 d/v/x）"* ]] || { echo "$o"; exit 9; }; norec mreg d/l/f:1'
  gate_case 'add --at：submodule（第二層目錄、根目錄各一）改成連結 → 指出實際路徑而不是連結本身；在子目錄執行也相同 → 1' 1 '（上層目錄 k/s 是 symlink，須寫 e/f）: ../k/s/f:1' "$DIM"'mkdir k e; echo 1 >e/f; sm k/s; sm t; git add k t 2>/dev/null; gc -m z; mkdir "$M.cp"; mv k/s t "${M:?}.cp"; ln -s ../e k/s; ln -s e t; cap 1 A -- a.txt >/dev/null; for p in "" ../; do for x in k/s t; do o=$([ -z "$p" ] || cd e; norec mreg "$p$x/f:1" 2>&1); [ $? = 1 ] && [[ $o == *"（上層目錄 $x 是 symlink，須寫 e/f）: $p$x/f:1" ]] || { echo "$p$x: $o" | sed s/上層/X/; exit 9; }; done; done; cd e; norec mreg ../k/s/f:1'
  gate_case 'add --at：在子目錄執行，上層含無效的 .git、位置是目錄 → 1 且說是目錄' 1 '（是目錄，須指到檔案）: ../v/s:1' 'mkdir -p v/s e; echo 1 >v/s/f; ln -s nowhere v/.git; cap 1 A -- a.txt >/dev/null; cd e; norec mreg ../v/s:1'
  gate_case 'add --at 大小寫（只有不分大小寫的檔案系統會走到）：submodule（根目錄、第二層目錄各一）寫成另一種大小寫，.git 還在或已移走，在根目錄或子目錄執行 → 都指出 git 內的寫法' 0 '' "$DIM"'[ -e A.TXT ] || exit 0; mkdir k e "$M.cp"; sm sub; sm k/sub; git add sub k 2>/dev/null; echo 1 >sub/f; echo 1 >k/sub/f; cap 1 A -- a.txt >/dev/null; for i in 1 2; do for x in "SUB sub" "k/SUB k/sub"; do for p in "" ../; do o=$([ -z "$p" ] || cd e; norec mreg "$p${x% *}/f:1" 2>&1); [ $? = 1 ] && [[ $o == *"在 submodule 內，須寫 ${x#* }）"* ]] || { echo "$i $p$x: $o"; exit 9; }; done; done; [ $i = 2 ] || { mv sub/.git "${M:?}.cp/1"; mv k/sub/.git "${M:?}.cp/2"; }; done'
  gate_case 'add --at：目錄自己有 .git 但其下有 submodule、還沒 stage 的巢狀 repo 內的目錄，各指出該處理的對象 → 1' 1 '在 submodule 內，須寫 r）' "$DIM"'mkdir p; sm p/q; echo 1 >p/f; git add . 2>/dev/null; gc -m z; git init -q p; sm r; mkdir r/d; cap 1 A -- a.txt >/dev/null; o=$(norec mreg p/q/f:1 2>&1); [[ $o == *"須先移走 p/.git"* ]] || { echo "$o"; exit 9; }; sm "p/s u"; o=$(norec mreg "p/s u:1" 2>&1); [[ $o == *"須先移走 p/.git 再寫 p/s u）"* ]] || { echo "$o"; exit 8; }; mkdir "p/d d"; o=$(norec mreg "p/d d:1" 2>&1); [[ $o == *"是目錄，須指到檔案"* ]] || { echo "$o"; exit 7; }; norec mreg r/d:1'
  gate_case 'add --at：絕對路徑、連結指到 repo 內的目錄都認得；目錄的 .git 是懸空連結 → 1 且指名它' 1 'w 含 .git' 'mkdir d w; echo 1 >d/x; echo 1 >w/x; ln -s d l; ln -s nowhere w/.git; cap 1 A -- a.txt >/dev/null; mreg "$PWD/a.txt:1" >/dev/null || exit 9; o=$(norec mreg l/x:1 2>&1); [[ $o == *"須寫 d/x）"* ]] || { echo "$o"; exit 8; }; norec mreg w/x:1'
  gate_case 'add --at：index 內有多個 submodule、磁碟上都不在 → 仍指出是哪一個（bash 3.2 的 <<< 少了引號會併成一行）' 1 '在 submodule 內，須寫 s2）' 'h=$(git rev-parse HEAD); for n in s1 s2 s3; do git update-index --add --cacheinfo 160000,$h,$n; done; cap 1 A -- a.txt >/dev/null; norec mreg s2/f:1'
  gate_case 'add --at 大小寫：HEAD 有兩種寫法、給的是第三種 → 1 且指出其中一種' 1 '須寫 K b）' 'h=$(git rev-parse HEAD:a.txt); for n in "K b" "k b"; do git update-index --add --cacheinfo "100644,$h,$n"; done; gc -m z; git update-index --force-remove "K b" "k b"; echo x >"k B"; git config core.ignorecase true; export FAKE_RC=0; fake git "ls-files\ --cached\ --others*" ""; cap 1 A -- b.txt >/dev/null; norec mreg "k B:1"'
}

# 機械前檢
mechanical() {
  local two='[syntax]   zsh -n a.sh ....... ❌ FAIL — x|[varguard] rm  ❌ FAIL'
  gate_case 'crcheck 全過 → 0；收到逐檔指名的提交清單（含目錄下的新檔）' 0 'CRGATE=' 'mkdir s; echo 1>s/x; echo x>a.txt; ok1 a.txt s; crc 0; cd s; snp ../a.txt . || exit; [ "$(cat "$M.args")" = "@a.txt @s/x" ] && [ "$(cat "$M.cwd")" = "$(cd .. && pwd -P)" ]'
  gate_case 'crcheck 回 FAIL → 4 且逐區塊列出' 4 'MECHANICAL varguard' 'echo x>a.txt; ok1 a.txt; crc 1 "'"$two"'"; o=$(snp a.txt); rc=$?; echo "$o"; [[ $o == *"MECHANICAL syntax"* ]] || exit 9; exit $rc'
  gate_case '只 waive 其中一個區塊 → 4 且只列另一個' 4 'MECHANICAL varguard' 'echo x>a.txt; ok1 a.txt; wv user crcheck:syntax r >/dev/null; crc 1 "'"$two"'"; o=$(snp a.txt); rc=$?; echo "$o"; [[ $o == *"MECHANICAL syntax"* ]] && exit 9; exit $rc'
  gate_case '三個 FAIL 區塊只 waive 中間一個 → 4 且列出頭尾兩個；檔名逐檔檢查' 4 'MECHANICAL laravel' 'echo x>a.txt; echo x>b.txt; ok1 a.txt b.txt; wv user crcheck:varguard r >/dev/null; crc 1 "'"$two"'|[laravel] y  ❌ FAIL"; o=$(snp a.txt b.txt 2>/dev/null); rc=$?; echo "$o"; [ "$(grep MECH <<<"$o")" = "$(printf "MECHANICAL syntax\nMECHANICAL laravel")" ] || exit 9; exit $rc'
  gate_case 'FAIL 區塊都已 waive → 0 且印 WAIVED' 0 'WAIVED crcheck:syntax（user：忽略繼續）' 'echo x>a.txt; ok1 a.txt; wv user crcheck:syntax 忽略繼續 >/dev/null; wv user crcheck:varguard r >/dev/null; crc 1 "'"$two"'"; o=$(snp a.txt) || exit; echo "$o"; [[ $o == *CRGATE=* ]]'
  gate_case 'crcheck 替身跑不起來 → 4' 4 'MECHANICAL crcheck（跑不起來' 'echo x>a.txt; ok1 a.txt; CRGATE_CRCHECK=/nonexistent snp a.txt'
  gate_case 'crcheck 沒有輸出 → 4' 4 'MECHANICAL crcheck（' 'echo x>a.txt; ok1 a.txt; CRGATE_CRCHECK=true snp a.txt'
  gate_case 'crcheck 末行 0 FAIL 但 rc 2 → 4' 4 'MECHANICAL crcheck（跑不起來或輸出無法解析，rc=2）' 'echo x>a.txt; ok1 a.txt; crc 2; snp a.txt'
  gate_case 'crcheck 有 FAIL 且已 waive，但 rc 11、12 → 4' 4 'rc=12' 'echo x>a.txt; ok1 a.txt; wv user crcheck:syntax r >/dev/null; crc 11 "[syntax] x  ❌ FAIL"; o=$(snp a.txt 2>/dev/null); [ $? = 4 ] && [[ $o == *rc=11* ]] || exit 9; crc 12 "[syntax] x  ❌ FAIL"; snp a.txt'
  gate_case 'crcheck FAIL 數與認得的行數不符 → 4，已 waive 也擋' 4 'MECHANICAL crcheck（' 'echo x>a.txt; ok1 a.txt; wv user crcheck:syntax r >/dev/null; crc 1 "[syntax] x ❌ FAIL|???  ❌ FAIL"; snp a.txt'
  gate_case 'crcheck 末行之後還有輸出 → 4' 4 'MECHANICAL crcheck（' 'echo x>a.txt; ok1 a.txt; crc 0; echo "echo died" >>"${M:?}.crc"; snp a.txt'
  gate_case 'crcheck 說等於沒檢查（前面另有表頭）→ 4' 4 'MECHANICAL crcheck（' 'echo x>a.txt; ok1 a.txt; printf "#!/bin/sh\necho \"Detected: x\"\necho \"[scope]    指定範圍 ... ⚠ WARN — 沒有任何變更檔，等於沒檢查\"\necho \"═══ 0 FAIL / 1 WARN / fast-path: NO ═══\"\n" >"${M:?}.crc"; chmod +x "$M.crc"; o=$("$M.crc") && [[ $o == Detected*fast-path* ]] || exit 9; CRGATE_CRCHECK="$M.crc" snp a.txt'
  gate_case 'crcheck 的 scope FAIL → 4 且印區塊名' 4 'MECHANICAL scope' 'echo x>a.txt; ok1 a.txt; crc 1 "[scope]    取得變更內容 ... ❌ FAIL — 沒有成功，等於沒檢查；x"; snp a.txt'
  gate_case '冒號開頭的檔名 crcheck 查不到 → 4' 4 'MECHANICAL crcheck（無法檢查冒號開頭的檔名: :x  y）' 'echo 1 >"./:x  y"; echo x >a.txt; ok1 ":x  y" a.txt; snp ":x  y" a.txt'
  gate_case '檔名含雙引號或反斜線 crcheck 查不到 → 4' 4 '控制字元的檔名: a\b）' 'echo 1>"a\"b"; echo 1>"a\\b"; ok1 "a\"b" "a\\b"; o=$(snp "a\"b"); [ $? = 4 ] && [[ $o == *"MECHANICAL crcheck（"*"a\"b）"* ]] || exit 9; snp "a\\b"'
  gate_case '刪除或改名 crcheck 查不了的檔名 → 0，且不交給 crcheck；同時新增這種檔名照擋' 0 'CRGATE=' 't=$(printf "t\tb"); for f in "a\"b" "a\\b" "$t" ./:c; do echo 1 >"${f:?}"; done; git add .; gc -m q; rm "a\\b" "${t:?}" ./:c; git mv "a\"b" ab; ok1 "a\"b" "a\\b" "$t" :c ab; crc 0; snp "a\"b" "a\\b" "$t" :c ab || exit; [ "$(cat "$M.args")" = "@ab" ] || exit 9; echo 2 >./:d; ok2() { cap 2 A -- "$@" >/dev/null && rev 2 A; }; ok2 "a\"b" :d; o=$(snp "a\"b" "a\\b" "$t" :c ab :d); [ $? = 4 ] && [[ $o == *"無法檢查冒號開頭的檔名: :d"* ]]'
  gate_case '只刪除 crcheck 查不了的檔名：沒有檔可查也放行 → 0' 0 'CRGATE=' 'echo 1 >./:c; git add .; gc -m q; rm ./:c; ok1 :c; CRGATE_CRCHECK=/nonexistent snp :c'
  gate_case '帶 --unreviewed 仍跑 crcheck，放行不審的檔也要查 → 4' 4 'MECHANICAL syntax' 'echo x>a.txt; echo q>q.md; ok1 a.txt; crc 1 "'"$two"'"; "$CRGATE" snap --run $R --unreviewed q.md=r --msg-file "$M" -- a.txt q.md; rc=$?; [ "$(cat "$M.args")" = "@a.txt @q.md" ] || exit 9; exit $rc'
  gate_case '不帶 --run 不跑 crcheck' 0 'NO-RUN' 'echo x>a.txt; CRGATE_CRCHECK=/nonexistent; "$CRGATE" snap --msg-file "$M" -- a.txt'
  gate_case '維度：真正格式的輸出（表頭、↳ 說明、11 個 FAIL、同區塊重複）：第一、中間、最後沒 waive → 各自列出；說明行內的字樣不算 FAIL；都 waive → 0；三層與特殊檔名逐字交給 crcheck' 0 'CRGATE=' "$DIM"'mkdir -p s/t/u; f="s/t/u/中 *[x]|="; echo 1 >"${f:?}"; echo x >a.txt; ok1 a.txt "$f"; cd s/t/u; set -- ../../../a.txt "${f##*/}"; { echo "#!/bin/sh"; echo "echo \"\$*\" >\"${M:?}.args\""; echo "cat <<\"E\""; echo "═══ crcheck ═══"; echo "Detected: shell(bash)"; echo "Files: 1 (+1 / -1)   Untracked: 0"; for b in syntax varguard varguard conflict conflict conflict laravel laravel semgrep semgrep semgrep; do echo "[$b]    項目 (x) ... ❌ FAIL — 2 處: a:1"; echo "           ↳ [syntax] a ... ❌ FAIL — 引用"; echo "[risk]     x ... Skipped (無)"; done; echo "[time]     elapsed ... 0.1s"; echo "═══ 11 FAIL / 0 WARN / fast-path: NO ═══"; echo E; echo "exit 1"; } >"${M:?}.crc"; chmod +x "$M.crc"; export CRGATE_CRCHECK="$M.crc"
    same "$(snp "$@" 2>/dev/null | cut -d" " -f2 | xargs)" "syntax varguard varguard conflict conflict conflict laravel laravel semgrep semgrep semgrep"; w() { wv user crcheck:$1 r >/dev/null; }; w varguard; w laravel; w conflict; same "$(snp "$@" 2>/dev/null | cut -d" " -f2 | uniq | xargs)" "syntax semgrep"; w syntax; w semgrep; o=$(snp "$@") || exit 8; echo "$o"; same "$(grep -c "^WAIVED" <<<"$o")" 11; same "$(cat "$M.args")" "@a.txt @$f"'
  if command -v zsh >/dev/null 2>&1; then
    gate_case '真正的 crcheck：乾淨 → 0' 0 'CRGATE=' 'unset CRGATE_CRCHECK; echo x>a.txt; ok1 a.txt; snp a.txt'
    gate_case '真正的 crcheck：經 symlink 執行、目錄下新檔語法錯 → 4' 4 'MECHANICAL syntax' 'unset CRGATE_CRCHECK; mkdir s "$M.ln"; printf "#!/bin/zsh\nif then\n" >s/new.sh; ln -s "$CRGATE" "${M:?}.ln/a"; mkdir "$M.ln/k"; ln -s ../a "${M:?}.ln/k/b"; ln -s k/b "${M:?}.ln/crgate"; CRGATE="$M.ln/crgate"; ok1 s; snp s'
    gate_case '真正的 crcheck：敏感檔名 → 4' 4 'MECHANICAL secret' 'unset CRGATE_CRCHECK; echo A>.env; ok1 .env; snp .env'
    gate_case '真正的 crcheck：gitleaks 回報金鑰 → 4' 4 'MECHANICAL secret' 'unset CRGATE_CRCHECK; mkdir "$M.bin"; printf "#!/bin/sh\necho leaks found: 1\nexit 1\n" >"${M:?}.bin/gitleaks"; chmod +x "$M.bin/gitleaks"; PATH="$M.bin:$PATH"; echo x>a.txt; ok1 a.txt; snp a.txt'
    gate_case '真正的 crcheck：查不到任何變更時的實際輸出 → 4' 4 'rc=沒查到變更' 'echo x >a.txt; ok1 a.txt; { echo "#!/usr/bin/env zsh"; printf "source %q\ncrcheck @b.txt\n" "${CRGATE%/*}/../claude_start.d/06-crcheck.zsh"; } >"${M:?}.crc"; chmod +x "$M.crc"; o=$("$M.crc"); [[ $o == "═══ crcheck ═══"*"[scope]"*" 0 FAIL / "* ]] || { echo "$o"; exit 9; }; CRGATE_CRCHECK="$M.crc" snp a.txt'
    gate_case '真正的 crcheck：載入不到模組 → 4' 4 'MECHANICAL crcheck（跑不起來' 'unset CRGATE_CRCHECK; mkdir -p "$M.cp/bin"; cp "$CRGATE" "${M:?}.cp/bin/"; echo x>a.txt; ok1 a.txt; CRGATE="$M.cp/bin/crgate"; snp a.txt'
    gate_case '真正的 crcheck：提交多個檔、最後一個語法錯 → 4' 4 'MECHANICAL syntax' 'unset CRGATE_CRCHECK; echo x >a.txt; printf "#!/bin/zsh\nif then\n" >z.sh; ok1 a.txt z.sh; snp a.txt z.sh'
    gate_case '真正的 crcheck：檔名含空白的檔語法錯、另有一個正常的檔 → 4' 4 'MECHANICAL syntax' 'unset CRGATE_CRCHECK; echo x >a.txt; printf "#!/bin/zsh\nif then\n" >"空 白.sh"; ok1 a.txt "空 白.sh"; snp a.txt "空 白.sh"'
    gate_case '真正的 crcheck：在子目錄執行、有 CDPATH、使用者的 .zshenv 會中斷、標準輸入有內容 → 4 只列語法錯；另一份正常 → 0' 0 'CRGATE=' 'unset CRGATE_CRCHECK; r=${CRGATE%/*}; mkdir -p t/bin s "$M.cp"; cp "$CRGATE" t/bin/; ln -s "$r/../claude_start.d" t/; echo t/ >>.git/info/exclude; echo "echo junk; exit 7" >"${M:?}.cp/.zshenv"; export ZDOTDIR="$M.cp" CDPATH=".:$(pwd -P)"; printf "#!/bin/zsh\nif then\n" >s/new.sh; echo x >s/ok; ok1 s; o=$(echo in | t/bin/crgate snap --run $R --msg-file "$M" -- s 2>/dev/null); [ $? = 4 ] && [ "$o" = "MECHANICAL syntax" ] || { echo "$o"; exit 9; }; cd s; o=$(CRGATE="$r/crgate"; snp new.sh ok 2>/dev/null); [ $? = 4 ] && [ "$o" = "MECHANICAL syntax" ] || { echo "$o"; exit 8; }; rm new.sh; cd ..; t/bin/crgate snap --run $R --msg-file "$M" -- s'
    gate_case '真正的 crcheck：crgate 裝在名稱含空白的目錄、經另一個含空白的連結執行 → 0' 0 'CRGATE=' 'unset CRGATE_CRCHECK; mkdir -p "$M.cp/a b/bin" "$M.cp/c d"; cp "$CRGATE" "${M:?}.cp/a b/bin/"; ln -s "${CRGATE%/*}/../claude_start.d" "${M:?}.cp/a b/claude_start.d"; ln -s "../a b/bin/crgate" "${M:?}.cp/c d/cg"; echo x>a.txt; ok1 a.txt; CRGATE="$M.cp/c d/cg"; snp a.txt'
  else
    printf 'SKIP  沒有 zsh，真正的 crcheck 載入路徑未測\n'
  fi
  gate_case '一般的刪除檔也要交給 crcheck' 0 'CRGATE=' 'echo x >a.txt; rm b.txt; ok1 a.txt b.txt; crc 0; snp a.txt b.txt || exit; [ "$(cat "$M.args")" = "@a.txt @b.txt" ]'
  gate_case 'crcheck 有 10 筆以上 WARN、沒有 FAIL → 0' 0 'CRGATE=' 'echo x >a.txt; ok1 a.txt; printf "#!/bin/sh\necho \"═══ 0 FAIL / 12 WARN / fast-path: NO ═══\"\n" >"${M:?}.crc"; chmod +x "$M.crc"; CRGATE_CRCHECK="$M.crc" snp a.txt'
  gate_case 'crcheck 縮排的說明行像 FAIL 也不算；WAIVED 行逐字印出原行 → 0' 0 '' 'echo x >a.txt; ok1 a.txt; { echo "#!/bin/sh"; echo "cat <<\"E\""; echo "  [syntax] x ❌ FAIL"; echo "═══ 0 FAIL / 0 WARN / fast-path: YES ═══"; echo E; } >"${M:?}.crc"; chmod +x "$M.crc"; export CRGATE_CRCHECK="$M.crc"; snp a.txt >/dev/null || exit 9; l="[syntax]  a\\n b  ❌ FAIL — x\\y "; wv user crcheck:syntax "r	s" >/dev/null; wv user crcheck:laravel r >/dev/null; { echo "#!/bin/sh"; echo "cat <<\"E\""; echo "Files: 1"; echo "$l"; echo "[risk] x  ❌ FAILx"; echo "[laravel] 2  ❌ FAIL"; echo "═══ 2 FAIL / 0 WARN / fast-path: YES ═══"; echo E; echo "exit 1"; } >"${M:?}.crc"; o=$(snp a.txt) || exit 8; [ "$(sed "1,2d; /^CRCHECK-OVERRIDE/d" <<<"$o")" = "$(printf "%s\n" "WAIVED crcheck:syntax（user：r	s）$l" "WAIVED crcheck:laravel（user：r）[laravel] 2  ❌ FAIL")" ] || { echo "$o" | sed s/CRGATE=/X/; exit 7; }'
  gate_case '有內容的標準輸入不會傳給 crcheck；它的 FAIL 原行印在 stderr → 4' 4 'MECHANICAL syntax' 'echo x >a.txt; ok1 a.txt; crc 1 "[syntax] a  ❌ FAIL"; { sed 1q "$M.crc"; echo "cat >\"${M:?}.in\""; sed 1d "${M:?}.crc"; } >"${M:?}.c2"; cat "${M:?}.c2" >"${M:?}.crc"; o=$(echo junk | snp a.txt 2>"${M:?}.e"); rc=$?; echo "${o:?}"; [ -e "${M:?}.in" ] && [ ! -s "${M:?}.in" ] && grep -qxF "[syntax] a  ❌ FAIL" "$M.e" || exit 9; for l in "x═══ 0 FAIL / 0 WARN / fast-path: NO ═══" "═══ 0 FAIL / 0 WARN / fast-path: NO ═══ x"; do printf "#!/bin/sh\necho \"%s\"\n" "$l" >"${M:?}.crc"; (snp a.txt >/dev/null 2>&1); [ $? = 4 ] || exit 8; done; crc 1 "[lang:go] x  ❌ FAIL|[other] y  ❌ FAIL|[another] z  ❌ FAIL"; [ "$(snp a.txt 2>/dev/null)" = "$(printf "MECHANICAL %s\n" lang:go other another)" ] || exit 7; exit $rc'
  gate_case '刪除名稱中間含冒號的檔也交給 crcheck → 4' 4 'MECHANICAL syntax' 'echo 1 >q:r; git add .; gc -m z; rm q:r; ok1 q:r; crc 1 "[syntax] x  ❌ FAIL"; snp q:r; rc=$?; [ "$(cat "$M.args")" = "@q:r" ] || exit 9; exit $rc'
  gate_case 'crcheck 跑不起來：它的原始輸出印在 stderr → 4' 4 'MECHANICAL crcheck（跑不起來或輸出無法解析，rc=3）' 'echo x >a.txt; ok1 a.txt; printf "#!/bin/sh\necho \"boom  x\"; exit 3\n" >"${M:?}.crc"; chmod +x "$M.crc"; o=$(CRGATE_CRCHECK="$M.crc" snp a.txt 2>"${M:?}.e"); rc=$?; echo "$o"; grep -qxF "boom  x" "$M.e" || exit 9; exit $rc'
  gate_case 'crcheck 查不到的檔名（冒號開頭、含雙引號）排在正常的檔後面也擋 → 4' 4 '控制字元的檔名: z"b）' 'echo x >"!a"; echo 1 >./:x; ok1 "!a" :x; o=$(snp "!a" :x); [ $? = 4 ] && [[ $o == *"無法檢查冒號開頭的檔名: :x）"* ]] || exit 9; echo x >a.txt; echo 1 >"z\"b"; cap 2 A -- a.txt "z\"b" >/dev/null; rev 2 A; snp a.txt "z\"b"'
}

# 放行時的提醒、環境與版本檢查、大量檔案、檔案權限
guards() {
  local old
  # 每種行各一：只收 WARN 與任何區塊的「未檢查」；不收命中內容（↳）、不適用的 Skipped（含 [secret]）、OK
  gate_case '放行時印出 crcheck 的 WARN 與未檢查，不印不適用的項目、不帶出命中內容；擋下時不印 → 0' 0 '' "$DIM"'echo x >a.txt; ok1 a.txt; { echo "#!/bin/sh"; echo "cat <<\"E\""; echo "[syntax]   php ... Skipped — 未檢查：無 php"; echo "[syntax]   shell ... Skipped (無 shell 行)"; echo "[lang:go]  很長的項目名稱  Skipped — 未檢查：CRCHECK_NO_EXEC=1"; echo "[laravel]  x ... Skipped (非 Laravel)"; echo "[secret]   semgrep ... Skipped — 未檢查：y"; echo "[secret]   gitleaks ... Skipped — 未檢查：未安裝；安裝：y"; echo "[secret]   gitleaks ... Skipped (無檔案變更)"; echo "[secret]   secret 正則 ... ⚠ WARN — 1 hits（需人工判讀）"; echo "           ↳ conf.py  password = HIT ⚠ WARN"; echo "[lang:go]  無測試 ... ⚠ WARN"; echo "[debug]    x ... OK"; echo "═══ 0 FAIL / 2 WARN / fast-path: NO ═══"; echo E; } >"${M:?}.crc"; chmod +x "$M.crc"; export CRGATE_CRCHECK="$M.crc"
    o=$(snp a.txt) || exit 8; same "$(grep -v -e "^CRGATE=" -e "^tree=" <<<"$o")" "$(printf "MECHANICAL-WARN %s\n" "[syntax]   php ... Skipped — 未檢查：無 php" "[lang:go]  很長的項目名稱  Skipped — 未檢查：CRCHECK_NO_EXEC=1" "[secret]   semgrep ... Skipped — 未檢查：y" "[secret]   gitleaks ... Skipped — 未檢查：未安裝；安裝：y" "[secret]   secret 正則 ... ⚠ WARN — 1 hits（需人工判讀）" "[lang:go]  無測試 ... ⚠ WARN"; echo "CRCHECK-OVERRIDE $M.crc")"; echo y >b.txt; o=$(snp a.txt b.txt 2>/dev/null); [ $? = 4 ] && [[ $o != *MECHANICAL-WARN* && $o != *OVERRIDE* ]]'
  # 兩個語系名稱都試：各平台有的不同，至少一個會生效
  gate_case 'UTF-8 語系下，crcheck 的行含不合法的位元組（舊編碼檔名）：WARN、未檢查照印，FAIL 照樣認得、可 waive → 0' 0 '' 'echo x >a.txt; ok1 a.txt; b=$(printf "caf\351.js"); for l in C.UTF-8 en_US.UTF-8; do export LC_ALL=$l; { echo "#!/bin/sh"; echo "cat <<\"E\""; echo "[syntax]   node $b ... Skipped — 未檢查：x"; echo "[debug]    $b ... ⚠ WARN — 1"; echo "═══ 0 FAIL / 1 WARN / fast-path: NO ═══"; echo E; echo "echo \"\$LC_ALL\" >\"$M.lc\""; } >"${M:?}.crc"; chmod +x "$M.crc"; o=$(CRGATE_CRCHECK="$M.crc" snp a.txt) || exit 8; [ "$(LC_ALL=C grep -a -c "^MECHANICAL-WARN" <<<"$o")" = 2 ] || { echo "$l: $o"; exit 9; }; [ "$(cat "$M.lc")" = $l ] || exit 7; crc 1 "[syntax] $b  ❌ FAIL"; o=$(snp a.txt 2>/dev/null); [ $? = 4 ] && [ "$o" = "MECHANICAL syntax" ] || { echo "$l: $o"; exit 6; }; done; wv user crcheck:syntax r >/dev/null && snp a.txt >/dev/null'
  gate_case '不帶 --run 沒有跑 crcheck：不印 CRCHECK-OVERRIDE → 0' 0 'NO-RUN' 'echo x >a.txt; o=$("$CRGATE" snap --msg-file "$M" -- a.txt) || exit; echo "$o"; [[ $o != *OVERRIDE* ]]'
  if command -v zsh >/dev/null 2>&1; then
    gate_case '真正的 crcheck：行尾空白的 WARN 會印出，且不印 CRCHECK-OVERRIDE → 0' 0 'MECHANICAL-WARN [conflict]' 'unset CRGATE_CRCHECK; echo "x " >a.txt; ok1 a.txt; o=$(snp a.txt) || exit; echo "$o"; [[ $o == *CRGATE=* && $o != *OVERRIDE* ]]'
    gate_case '真正的 crcheck：該查卻沒查的字樣兩邊一致，會印出來 → 0' 0 '' 'unset CRGATE_CRCHECK; echo "{}" >tsconfig.json; echo "let a = 1;" >x.ts; ok1 tsconfig.json x.ts; o=$(CRCHECK_NO_EXEC=1 snp tsconfig.json x.ts) || exit 8; grep -q "^MECHANICAL-WARN \[syntax\].*未檢查" <<<"$o" || { echo "$o"; exit 9; }'
    # 自訂檢查：plug <內容> 建一份帶自訂檔的副本並改用它
    local plug='unset CRGATE_CRCHECK; echo x >a.txt; ok1 a.txt; I="$M.cp/claude_start.d"; mkdir -p "$M.cp/bin" "$I"; cp "$CRGATE" "${M:?}.cp/bin/"; cp "${CRGATE%/*}/../claude_start.d/06-crcheck.zsh" "${I:?}/"; CRGATE="$M.cp/bin/crgate"; plug() { printf "%s\n" "$1" >"${I:?}/06-crcheck-project.zsh"; }; '
    gate_case '自訂檢查印 FAIL → 4' 4 'MECHANICAL project' "$plug"'plug "_crcheck_project() { _crcheck_fail project 自訂 壞了; }"; snp a.txt'
    gate_case '自訂檢查印 OK → 0；檔內的 shift、set 不影響要查的檔 → 4' 4 'MECHANICAL syntax' "$plug"'plug "_crcheck_project() { print ran >\"$M.ran\"; _crcheck_ok project 自訂; }"; o=$(snp a.txt) && [[ $o == *CRGATE=* ]] && [ -e "$M.ran" ] || { echo "$o"; exit 9; }; printf "#!/bin/zsh\nif then\n" >z.sh; cap 2 A -- a.txt z.sh >/dev/null; rev 2 A; plug "shift; set -- @a.txt; _crcheck_project() { _crcheck_ok project 自訂; }"; snp a.txt z.sh'
    gate_case '自訂檢查載入失敗：函式之後語法錯、最後一個指令失敗、沒定義函式、是失效的連結、是目錄 → 都是 4 且說明原因' 0 '' "$plug"'t() { o=$(snp a.txt 2>&1); [ $? = 4 ] && [[ $o == *"MECHANICAL crcheck（跑不起來"* && $o == *"自訂檢查載入失敗"*06-crcheck-project.zsh* ]] || { echo "$1: $o"; exit 9; }; }; f="_crcheck_project() { _crcheck_ok project 自訂; }"; plug "$f
if then"; t 語法錯; plug "$f
false"; t 指令失敗; plug ":"; t 沒定義; rm "${I:?}/06-crcheck-project.zsh"; ln -s nowhere "${I:?}/06-crcheck-project.zsh"; t 連結; rm "${I:?}/06-crcheck-project.zsh"; mkdir "${I:?}/06-crcheck-project.zsh"; t 目錄'
    gate_case '用 CRGATE_CRCHECK 時不載入自訂檢查；usage 有說明 → 0' 0 'CRGATE=' "$plug"'plug "if then"; o=$("$CRGATE" --help); [[ $o == *06-crcheck-project.zsh*_crcheck_project* ]] || exit 9; crc 0; snp a.txt'
    gate_case 'CRCHECK_NO_EXEC 原樣傳給以 zsh 載入的 crcheck（1、空字串、沒設）→ 0' 0 '' "$DIM"'unset CRGATE_CRCHECK CRCHECK_NO_EXEC; mkdir -p "$M.cp/bin" "$M.cp/claude_start.d"; cp "$CRGATE" "${M:?}.cp/bin/"; printf "crcheck() { echo \"\${CRCHECK_NO_EXEC-沒設}\" >>%q; echo \"═══ 0 FAIL / 0 WARN / fast-path: NO ═══\"; }\n" "$M.env" >"${M:?}.cp/claude_start.d/06-crcheck.zsh"; CRGATE="$M.cp/bin/crgate"; echo x >a.txt; ok1 a.txt; { CRCHECK_NO_EXEC=1 snp a.txt && CRCHECK_NO_EXEC= snp a.txt && snp a.txt; } >/dev/null || exit 8; same "$(cat "$M.env")" "$(printf "1\n\n沒設")"'
  fi
  gate_case 'CRCHECK_NO_EXEC 原樣傳給 crcheck 替身；usage 有說明 → 0' 0 '' 'echo x >a.txt; ok1 a.txt; printf "#!/bin/sh\necho \"\$CRCHECK_NO_EXEC\" >\"%s\"\necho \"═══ 0 FAIL / 0 WARN / fast-path: NO ═══\"\n" "$M.env" >"${M:?}.crc"; chmod +x "$M.crc"; CRCHECK_NO_EXEC=1 CRGATE_CRCHECK="$M.crc" snp a.txt >/dev/null || exit 8; [ "$(cat "$M.env")" = 1 ] || exit 7; o=$("$CRGATE" --help); [[ $o == *"執行被審 repo 自己的測試"*"CRCHECK_NO_EXEC=1"* && $o == *MECHANICAL-WARN*"Skipped — 未檢查：<原因>"*"不適用的項目"* && $o == *CRCHECK-OVERRIDE* ]]'

  for old in 2.30.9 1.99.1 2.4.11; do
    gate_case "git $old 太舊：每個子指令都 → 2 並說明，--help 照常" 2 "需要 git 2.31 以上，目前是: git version $old" 'echo x >a.txt; fake git "--version" "git version '"$old"'\n"; export FAKE_RC=0; "$CRGATE" --help >/dev/null || exit 9; for c in check capture reviewed add waive snap verify; do o=$("$CRGATE" $c 2>&1); [ $? = 2 ] && [[ $o == *"需要 git 2.31 以上"* ]] || exit 8; done; "$CRGATE" check'
  done
  for old in 2.31.0 2.100.1 3.0.0 '2.39.5 (Apple Git-154)' 2.45.GIT; do
    gate_case "git $old 夠新 → 0" 0 'CRGATE CHECK OK' 'fake git "--version" "git version '"$old"'\n"; FAKE_RC=0 "$CRGATE" check'
  done
  gate_case 'git 版本看不懂 → 2' 2 '無法解析 git 版本: junk' 'fake git "--version" "junk\n"; FAKE_RC=0 "$CRGATE" check'

  gate_case 'check --staged：submodule 內有髒檔與未追蹤檔、指標已完整 stage → 0' 0 'CRGATE CHECK OK' "$DIM"'sm sub; (cd sub && echo 1 >f && git add f && gc -m f); git add sub 2>/dev/null; gc -m s; (cd sub && gc --allow-empty -m n && echo 2 >f && echo 1 >u); git add sub; "$CRGATE" check --staged'
  gate_case 'check --staged：submodule 設定 ignore=all，stage 後指標又前進 → 3' 3 '只 stage 一部分: sub' "$DIM"'sm sub; git add sub 2>/dev/null; gc -m s; printf "[submodule \"sub\"]\n\tpath = sub\n\turl = x\n" >.gitmodules; (cd sub && gc --allow-empty -m 1); git add .; (cd sub && gc --allow-empty -m 2); git config submodule.sub.ignore all; "$CRGATE" check --staged'

  # 限制的是 CPU 時間，不受機器忙碌影響；逐一比對的寫法在這個檔數要二十秒以上
  gate_case '一千個檔以目錄送審：第 2 輪、同輪另一組各在 10 秒 CPU 時間內完成 → 0' 0 '' "$DIM"'mkdir d e; for ((i = 0; i < 1000; i++)); do echo $i >d/f$i; echo $i >e/f$i; done; git add .; gc -m n; cap 1 A -- d >/dev/null || exit 8; echo x >d/f7; rm d/f8 d/f9; t() { (ulimit -t 10; cap "$@"); }; o=$(t 2 A -- .) || exit 7; [[ $o != *GONE* ]] || exit 6; gc -am m; o=$(t 3 A -- d) || exit 5; same "$(sed 1d <<<"$o")" "$(printf "GONE d/f8\nGONE d/f9")"; t 3 B -- e >/dev/null'
  gate_case '已消失的檔由兩個重疊的目錄與檔名各給一次：依先前送審的順序各印一次；同輪另一組以目錄帶到它 → 2' 2 '同一輪已有另一組送審此路徑: d/a\b' "$DIM"'mkdir -p d/s; for f in "d/a\\b" "d/ c " d/s/n d/k; do echo 1 >"${f:?}"; done; cap 1 A -- d >/dev/null; cap 2 A -- d >/dev/null; rm "d/a\\b" "d/ c " d/s/n; o=$(cap 3 A -- d/s/n d . 2>&1) || { echo "$o" | sed s/同一輪/X/; exit 8; }; same "$(sed 1d <<<"$o")" "$(printf "GONE %s\n" d/s/n "d/ c " "d/a\\b")"; cap 4 A -- "d/a\\b" >/dev/null || exit 7; cap 4 B -- d'

  gate_case '送審 diff 與紀錄只有擁有者可讀；git 物件維持原本的 umask → 0' 0 '' "$DIM"'umask 022; echo k >.env; chmod 600 .env; cap 1 A -- .env >/dev/null || exit 8; m() { ls -ld "$1" | cut -c5-10; }; same "$(m "$M.d1A") $(m "$CC_LOG_DIR") $(m "$G") $(m "$G/captures") $(m "$G/captures/r1-A")" "------ ------ ------ ------ ------"; o=$(git hash-object .env); same "$(m ".git/objects/${o:0:2}")" r-xr-x'

  gate_case '目錄改成 symlink，清單以 ./d、絕對路徑、多餘斜線、../ 指到同一個 → 0' 0 '' "$DIM"'mkdir d s; echo 1 >d/x; echo 1 >s/k; git add .; gc -m d; rm -r d; ln -s a.txt d; f() { "$CRGATE" snap --msg-file "$M" -- "$@" | grep skip-add; }; r=$(git rev-parse --show-toplevel); same "$(f ./d d/x; f "$r/d" d/x; f .//d d/x; f d ./d/x; cd s; f ../d ../s/../d/x)" "$(printf "skip-add=%s\n" d/x d/x d/x ./d/x ../s/../d/x)"'
  gate_case '目錄改成 symlink，清單只有不同寫法的別的檔 → 2' 2 'git add（暫存 index）失敗' 'mkdir d s; echo 1 >d/x; git add .; gc -m d; rm -r d; ln -s a.txt d; echo 1 >s/d; "$CRGATE" snap --msg-file "$M" -- ./s/d d/x'
  gate_case '找不到 repo：git 自己說的原因一併印出 → 2' 2 'crgate: 不在 git repo 內' 'o=$(GIT_DIR=/nonexistent/g "$CRGATE" check 2>&1); rc=$?; echo "$o"; [[ $o == *"/nonexistent/g"*crgate:* ]] || exit 9; exit $rc'

  # 以被汙染的環境再跑一次本檔的 isolation 組
  gate_case '呼叫端以環境變數傳入 git 設定、sha256 物件格式：測試不受影響 → 0' 0 'PASS=3 FAIL=0' 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=true GIT_CONFIG_PARAMETERS="'"'user.name=junk'"'" GIT_DEFAULT_HASH=sha256 bash "$CRGATE.test.sh" isolation'
}

# 測試自己的環境隔離
isolation() {
  gate_case '不吃呼叫端的 git 設定與物件格式 → 0' 0 '' '[ -z "${GIT_CONFIG_COUNT+x}${GIT_CONFIG_PARAMETERS+x}${GIT_DEFAULT_HASH+x}" ] || exit 9; git init -q n && cd n && h=$(gc --allow-empty -m i && git rev-parse HEAD) && [ "${#h}" = 40 ]'
}

# 排程：同時跑的組數 = 處理器數（2–8）；worker 各自以 mkdir 搶下一組來跑（bash 3.2 沒有 wait -n），輸出落檔後依序收齊。
# 每組結尾印 GROUP-END <pass> <fail>；沒有這行 = 中途死掉，總結必須失敗
ALL_GROUPS='report_more self_review gate_gone gate_rounds report_refs gate_broken report_flow gate_paths gate_content gate_content2 gate_content3 gate_content4 add_loc add_loc2 gate_args gate_args2 report_bad mechanical add_waive guards index_c token_env token_flow index_b index_a isolation' # 費時的排前面
GROUPS_RUN=''
for g in "$@"; do
  case " $ALL_GROUPS " in *" $g "*) ;; *) printf '沒有這個組: %s\n可用: %s\n' "$g" "$ALL_GROUPS" >&2; exit 2 ;; esac
  case " $GROUPS_RUN " in *" $g "*) ;; *) GROUPS_RUN="$GROUPS_RUN $g" ;; esac
done
(($#)) || GROUPS_RUN=$ALL_GROUPS
worker() {
  local g
  for g in $GROUPS_RUN; do
    mkdir "$TEST_TMP/claim.$g" 2>/dev/null || continue
    (trap - EXIT; PASS=0; FAIL=0; "$g"; printf 'GROUP-END %d %d\n' "$PASS" "$FAIL") >"${TEST_TMP:?}/${g:?}.log" 2>&1
  done
}
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null) && [[ "$JOBS" =~ ^[0-9]+$ ]] || JOBS=2
((JOBS >= 2)) || JOBS=2
((JOBS <= 8)) || JOBS=8
for ((i = 0; i < JOBS; i++)); do worker & done
wait
for g in $GROUPS_RUN; do
  grep -v '^GROUP-END ' "$TEST_TMP/$g.log"
  if [[ "$(tail -n 1 "$TEST_TMP/$g.log" 2>/dev/null)" =~ ^GROUP-END\ ([0-9]+)\ ([0-9]+)$ ]]; then
    PASS=$((PASS + BASH_REMATCH[1])); FAIL=$((FAIL + BASH_REMATCH[2]))
    ((BASH_REMATCH[1] + BASH_REMATCH[2] > 0)) || bad "$g 組沒有任何測試結果"
  else
    bad "$g 組中途死掉"
  fi
done
leaked=$(find "${TEST_TMP:?}" -maxdepth 1 -name 'crgate-tmp.*' | wc -l)
((leaked == 0)) && ok 'capture / snap --run 暫存檔無殘留' || bad 'capture / snap --run 暫存檔無殘留' "殘留 $leaked 份"

# crgate 暫存 index 必須已由 EXIT trap 清除
leaked=$(find "${TEST_TMP:?}" -maxdepth 1 -name 'crgate-index.*' | wc -l)
((leaked == 0)) && ok '暫存 index 無殘留' || bad '暫存 index 無殘留' "殘留 $leaked 份"

printf '\nPASS=%d FAIL=%d\n' "$PASS" "$FAIL"
((PASS + FAIL > 0)) || { echo 'FAIL  無任何測試結果' >&2; exit 1; }
((FAIL == 0)) || exit 1
