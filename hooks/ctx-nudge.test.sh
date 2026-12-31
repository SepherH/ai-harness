#!/bin/zsh -f
# ctx-nudge.sh 的測試：./ctx-nudge.test.sh；結尾印通過 / 失敗數，有失敗 rc=1
# 需要 jq。只寫自建的暫存目錄，HOME 與 CC_LOG_DIR 都指到裡面
emulate -L zsh
zmodload zsh/zselect zsh/system || exit 1
umask 022

H=${0:A:h}/ctx-nudge.sh
SELF=${0:A}
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/ctx-nudge-test.XXXXXX") || exit 1
ROOT=${ROOT:A}
trap 'rm -rf -- "${ROOT:?}"' EXIT
trap 'exit 1' INT TERM HUP
mkdir -- "$ROOT/home" "$ROOT/tmp" "$ROOT/cwd" "$ROOT/bin"
export HOME=$ROOT/home ZDOTDIR=$ROOT/home CC_LOG_DIR=$ROOT/logs TMPDIR=$ROOT/tmp
# 呼叫者可能照說明檔設過門檻；不清掉會傳進受測檔，蓋掉各案例假設的預設值
unset CTX_NUDGE_LIMIT
cd -- "$ROOT/cwd" || exit 1
LOG=$CC_LOG_DIR/ctx-nudge.log
STATE=$CC_LOG_DIR/ctx-nudge
PASS=0 FAIL=0

ok()  { (( ++PASS )); print -r -- "  ok   $1" }
bad() { (( ++FAIL )); print -r -- "  FAIL $1"; print -r -- "       期望：${(V)2}"; print -r -- "       實際：${(V)3}" }
is()  { if [[ "$3" == "$2" ]]; then ok "$1"; else bad "$1" "$2" "$3"; fi }

# 執行受測檔：stdin 取自 $IN（CLOSED = 關閉），$@ 是要加的環境變數；結果放 OUT、RC
# 10 秒沒結束就強制終止，RC 會是 137。FIFO 要另外打開一次，卡在上面的子行程才會結束
hook() {
  local pid i=0 f
  print -rn -- "$IN" > "${ROOT:?}/in"
  if [[ $IN == CLOSED ]]; then
    /usr/bin/env "$@" "$H" <&- > "${ROOT:?}/out" 2> "${ROOT:?}/err" &
  else
    /usr/bin/env "$@" "$H" < "$ROOT/in" > "${ROOT:?}/out" 2> "${ROOT:?}/err" &
  fi
  pid=$!
  while kill -0 $pid 2>/dev/null; do
    if (( ++i > 1000 )); then
      kill -KILL $pid
      for f in "$ROOT"/**/*(ND.p) "$ROOT"/**/*(NDp); do : <> "${f:?}"; done
    fi
    zselect -t 1
  done
  wait $pid; RC=$?
  OUT=$(cat "$ROOT/out"; print -rn .); OUT=${OUT%.}
}
msg() { print -r -- '{"systemMessage":"ctx-nudge：'"$1"'"}' }
# $1=說明 $2=期望的 systemMessage（空 = 無輸出）；同時檢查 exit 0、只有一行、stderr 沒有東西
expect() {
  local want=
  [[ -n $2 ]] && want=$(msg "$2")$'\n'
  if [[ $RC == 0 && "$OUT" == "$want" && ! -s $ROOT/err ]]; then ok "$1"
  else bad "$1" "rc=0 $want" "rc=$RC $OUT stderr=$(cat "$ROOT/err")"; fi
}
# 測試自己開 FIFO 用：$1=存描述子的變數名 $2=絕對路徑，其餘=sysopen 的選項
# sysopen 開不了含非 ASCII 字元的路徑（TMPDIR 可能含這種字元），所以先進入目錄再給相對路徑，開完回到工作目錄
openfd() {
  local rc
  cd -qP -- "${2:h}" || return
  sysopen "${@:3}" -u $1 -- "./${2:t}"; rc=$?
  cd -q -- "$ROOT/cwd" || return
  return $rc
}
# 只含指定工具的 PATH 目錄；用包裝檔而非 symlink，工具才找得到自己的資源
tools() {
  local d=$ROOT/bin/$1 t; shift
  mkdir -- "$d"
  for t; do
    print -r -- "#!/bin/sh"$'\n'"exec ${(qq)$(whence -p $t)} \"\$@\"" > "${d:?}/${t:?}"
    chmod +x "$d/$t"
  done
  print -r -- "$d"
}
HINT='建議用 /compact 壓縮，或把進度寫成筆記後開新 session'
BADIN='WARN 輸入不是合法 JSON、session_id 或 transcript_path 不正確，或 jq 執行失敗，未檢查 context 用量'
BADTR='WARN transcript 不是可讀的一般檔，未檢查 context 用量'
BADPARSE='WARN transcript 解析失敗，未檢查 context 用量'
BADNAME='WARN transcript 的檔名含非 ASCII 字元，未檢查 context 用量'
NOTOOL='WARN 缺少 jq 或 tail 指令，未檢查 context 用量'
nudge() { print -r -- "目前 context 約 $1 token，已超過 ${2:-400000}。$HINT" }

T=$ROOT/transcript.jsonl
input() { IN=$(jq -nc --arg s "$1" --arg t "${2-$T}" --argjson a "${3:-false}" '{session_id:$s, transcript_path:$t, stop_hook_active:$a}') }
asst()  { print -r -- '{"type":"assistant","message":{"usage":{"input_tokens":'$1',"cache_read_input_tokens":'${2:-0}',"cache_creation_input_tokens":'${3:-0}'}}}' }
side()  { print -r -- '{"type":"assistant","isSidechain":true,"message":{"usage":{"input_tokens":'$1'}}}' }
USER='{"type":"user","message":{"content":"q"}}'
# $1=說明 $2=session_id $3=期望，其餘=環境變數
check() { local d=$1 s=$2 w=$3; shift 3; input "$s"; hook "$@"; expect "$d" "$w" }

# 內部用：「呼叫者設過門檻」那一項會帶這個參數重跑本檔，只驗預設門檻的兩側
# 其他參數一律 exit 2：參數若對不上，整套重跑會一直遞迴下去
if (( $# )); then
  [[ $1 == default-limit ]] || { print -u2 -r -- "不認得的參數：$1"; exit 2 }
  asst 400000 > "${T:?}"; check '剛好等於預設門檻 → 無輸出' s-eq ''
  asst 400001 > "${T:?}"; check '預設門檻加 1 → 提醒' s-over "$(nudge 400001)"
  print -- "通過 $PASS，失敗 $FAIL"
  exit $(( FAIL > 0 ))
fi

print -- '--- 觸發與去重 ---'
{ print -r -- "$USER"; asst 1000 2000 3000; asst 5000 440000 7000 } > "${T:?}"
check '三個欄位相加超過門檻 → 提醒' s-high "$(nudge 452000)"
is '輸出是合法 JSON，只有 systemMessage' '["systemMessage"]' "$(jq -c keys "$ROOT/out" 2>&1)"
is '狀態檔已寫入' 452000 "$(cat "$STATE/s-high")"
[[ "$(cat "$LOG")" =~ '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} sid=s-high ctx=452000 limit=400000 nudged$' ]]
is 'log 一行，格式正確' 0 $?
is '新建目錄與檔案只有擁有者可讀' '' "$(find "$CC_LOG_DIR" ! -perm 700 ! -perm 600)"
check '同 session 第二次 → 無輸出' s-high ''
is '第二次不再記 log' 1 "$(grep -c . "$LOG")"
check '另一個 session → 照樣提醒' s-other "$(nudge 452000)"
asst 1000 > "${T:?}"
input s-active; hook; expect '續跑前未超標 → 無輸出' ''
asst 452000 > "${T:?}"
input s-active "$T" true; hook; expect '續跑中（stop_hook_active 為 true）才超標 → 提醒' "$(nudge 452000)"
is '續跑中提醒也寫狀態檔' 452000 "$(cat "$STATE/s-active")"
hook; expect '續跑中第二次 → 無輸出' ''
input s-active; hook; expect '續跑中提醒過，之後的一般停止 → 無輸出' ''
input s-high "$T" true; hook; expect '一般停止時提醒過，之後續跑 → 無輸出' ''
IN='{"session_id":"s-noactive","transcript_path":"'$T'"}'; hook
expect '沒有 stop_hook_active 欄位 → 提醒' "$(nudge 452000)"

print -- '--- 門檻 ---'
asst 400000 > "${T:?}";         check '剛好等於門檻 → 無輸出' s-eq ''
is '未觸發不寫狀態檔' 1 "$([[ -e $STATE/s-eq ]]; print $?)"
asst 400001 > "${T:?}";         check '門檻加 1 → 提醒' s-over "$(nudge 400001)"
{ asst 500000; asst 1000 } > "${T:?}"; check '以最後一筆為準' s-last ''
print -r -- '{"type":"assistant","message":{"usage":{"cache_read_input_tokens":410000}}}' > "${T:?}"
check '缺欄位視為 0' s-miss "$(nudge 410000)"
print -r -- '{"type":"assistant","message":{"usage":{"input_tokens":"x","cache_read_input_tokens":410000.7}}}' > "${T:?}"
check '欄位不是數字視為 0、小數捨去' s-type "$(nudge 410000)"
for u in '{}' '{"usage":null}' '{"usage":"x"}' '{"usage":[1]}'; do
  { asst 500000; print -r -- '{"type":"assistant","message":'$u'}' } > "${T:?}"
  check "最後一筆的 message 是 $u → 視為 0，無輸出" s-nousage ''
done
asst 701 > "${T:?}"
check 'CTX_NUDGE_LIMIT 覆寫門檻，訊息跟著變' s-lim "$(nudge 701 700)" CTX_NUDGE_LIMIT=700
asst 450000 > "${T:?}"
n=0
for v in '' abc 0 -5 0500 '5 5' '500x' 1000000000000000 'a[$(touch '$ROOT'/cwd/pwned)]'; do
  check "CTX_NUDGE_LIMIT 不合法（$v）→ 用 400000" s-limbad$((++n)) "$(nudge 450000)" "CTX_NUDGE_LIMIT=$v"
done
check 'CTX_NUDGE_LIMIT 可到 15 位數' s-limmax '' CTX_NUDGE_LIMIT=999999999999999
# 一個比預設低、一個比預設高：沒清掉時分別會多提醒、少提醒
for v in 200000 900000; do
  out=$(CTX_NUDGE_LIMIT=$v "$SELF" default-limit 2>&1); rc=$?
  is "呼叫者設過 CTX_NUDGE_LIMIT=$v → 測試仍用預設門檻" '0 通過 2，失敗 0' "$rc ${out##*$'\n'}"
done
out=$("$SELF" nosuch 2>&1); rc=$?
is '測試檔收到不認得的參數 → exit 2，不跑測試' '2 不認得的參數：nosuch' "$rc $out"

print -- '--- transcript 內容 ---'
{ asst 1000; side 900000 } > "${T:?}"; check '子代理訊息不算' s-side ''
print -r -- '{"type":"assistant","isSidechain":false,"message":{"usage":{"input_tokens":410000}}}' > "${T:?}"
check 'isSidechain 為 false 是主對話 → 提醒' s-main "$(nudge 410000)"
{ asst 420000; side 10 } > "${T:?}";   check '主對話超標、其後有子代理訊息 → 提醒' s-side2 "$(nudge 420000)"
{ asst 430000; print -r -- '{"type":"user","message":{"usage":{"input_tokens":1}}}' } > "${T:?}"
check '不是 assistant 的行不算' s-user "$(nudge 430000)"
{ asst 430000; print -rl -- '{"type":"assistant","message":{"usage":' 'not json' '' 5 '"x"' '[1]' null '{"type":"assistant","message":"x"}' } > "${T:?}"
check '壞行、不是物件的行都略過' s-bad "$(nudge 430000)"
{ asst 440000; repeat 399 print -r -- "$USER" } > "${T:?}"; check '在倒數第 400 行 → 提醒' s-400 "$(nudge 440000)"
{ asst 440000; repeat 400 print -r -- "$USER" } > "${T:?}"; check '在倒數第 401 行 → 無輸出（已知漏判）' s-401 ''
: > "${T:?}"; check '空的 transcript → 無輸出' s-empty ''
asst 9e15 > "${T:?}"; check '數字大到不合理（16 位）→ WARN' s-huge "$BADPARSE"
asst 999999999999999 > "${T:?}"; check '15 位數仍正常處理' s-15 "$(nudge 999999999999999)"

print -- '--- 輸入異常 ---'
asst 450000 > "${T:?}"
before=$(print -rl -- "$ROOT"/**/*(ND))
rm -f -- "${LOG:?}"
IN=CLOSED; hook; expect 'stdin 已關閉 → WARN' "$BADIN"
is 'WARN 也記一行 log' 1 "$(grep -c " $BADIN\$" "$LOG")"
is 'WARN 是合法 JSON' "ctx-nudge：$BADIN" "$(jq -r .systemMessage "$ROOT/out")"
G='"session_id":"s-in"' P='"transcript_path":"'$T'"'
for IN in '' ' ' garbage '{' '[]' null '"x"' "{$G,$P} x" "{$G,$P}{$G,$P}" \
  "{$P}" "{$G}" "{\"session_id\":5,$P}" "{\"session_id\":\"\",$P}" "{\"session_id\":[\"a\"],$P}" \
  "{$G,\"transcript_path\":\"\"}" "{$G,\"transcript_path\":[\"/x\"]}" "{$G,\"transcript_path\":\"rel/x\"}"; do
  hook; expect "輸入 ${IN//$ROOT/…} → WARN" "$BADIN"
done
for s in a/b ../x 'a b' a.b $'a\nb' $'a\n' '$(touch pwned)' ${(l:129::a:)}; do
  check "session_id 不合白名單（${(V)s[1,20]}）→ WARN" "$s" "$BADIN"
done
is '不合法的輸入沒有多寫任何檔' "$before" "$(print -rl -- "$ROOT"/**/*(ND))"
is '（上一項的清單確實含狀態檔與 log）' '0 0' "$(grep -qxF "$STATE/s-high" <<< "$before"; print $?) $(grep -qxF "$LOG" <<< "$before"; print $?)"
check 'session_id 可含大小寫、數字、底線、連字號' s_Zz-09 "$(nudge 450000)"
check 'session_id 128 字元可用' ${(l:128::a:)} "$(nudge 450000)"
is 'log 沒有多出來的行' '' "$(grep -vE '^[0-9-]{10} [0-9:]{8} (WARN |sid=)' "$LOG")"

print -- '--- transcript 檔案 ---'
input s-none "$ROOT/none.jsonl"; hook; expect 'transcript 不存在屬正常 → 無輸出' ''
input s-dir "$ROOT/cwd"; hook; expect 'transcript 是目錄 → WARN' "$BADTR"
mkfifo "$ROOT/fifo"; input s-fifo "$ROOT/fifo"; hook; expect 'transcript 是 FIFO → WARN，不卡住' "$BADTR"
if (( EUID )); then
  asst 450000 > "${ROOT:?}/noread"; chmod 000 "$ROOT/noread"
  input s-noread "$ROOT/noread"; hook; expect 'transcript 沒有讀取權限 → WARN' "$BADTR"
  mkdir -p -- "$ROOT/shut/a/b"; asst 450000 > "${ROOT:?}/shut/t"; asst 450000 > "${ROOT:?}/shut/a/b/t"
  ln -s "$ROOT/shut/t" "$ROOT/ln-shut"; ln -s "$ROOT/shut/a" "$ROOT/ln-shutdir"; ln -s "$ROOT/shut" "$ROOT/ln-shuttop"
  chmod 000 "$ROOT/shut"
  for f in shut/t shut/a/b/t ln-shut ln-shutdir/b/t ln-shuttop/t; do
    input s-shut "$ROOT/$f"; hook; expect "上層目錄沒有進入權限（$f）→ WARN" "$BADTR"
  done
  chmod 100 "$ROOT/shut"
  input s-shut "$ROOT/shut/none"; hook; expect '上層目錄可進入但不可列出，檔案不存在 → 無輸出' ''
  input s-shut "$ROOT/shut/t"; hook; expect '上層目錄可進入但不可列出，檔案可讀 → 提醒' "$(nudge 450000)"
  chmod 700 "$ROOT/shut"
else
  print -- '  略過：以 root 執行，無法造出沒有讀取權限的檔'
fi
for f in none/a/b.jsonl in/x; do
  input s-none "$ROOT/$f"; hook; expect "上層目錄不存在或是一般檔（$f）→ 無輸出" ''
done
ln -s "$ROOT/none" "$ROOT/ln-none"
input s-none "$ROOT/ln-none"; hook; expect 'transcript 是懸空 symlink → WARN' "$BADTR"
ln -s "$T" "$ROOT/ln-t"; asst 450000 > "${T:?}"
input s-lnt "$ROOT/ln-t"; hook; expect 'transcript 是正常的 symlink → 提醒' "$(nudge 450000)"
IN='{"session_id":"s-none","transcript_path":"'${(l:400000::/a:)}'"}'; hook; expect '路徑長得離譜 → 無輸出，不卡住' ''
asst 450000 > "$HOME/t.jsonl"
input s-tilde '~/t.jsonl'; hook; expect '~/ 開頭的路徑會展開' "$(nudge 450000)"
# sysopen 開不了這種路徑，要先進入目錄再用相對路徑開檔；兩種語系都要認得出來
mkdir -- "$ROOT/專案"; asst 450000 > "${ROOT:?}/專案/t.jsonl"
for v in C C.UTF-8; do
  s=s-utf${v//[^A-Z0-9]/}; input $s "$ROOT/專案/t.jsonl"
  hook LC_ALL=$v; expect "路徑含中文（LC_ALL=$v）→ 提醒" "$(nudge 450000)"
  asst 450000 > "${ROOT:?}/專案/檔案.jsonl"
  input $s-name "$ROOT/專案/檔案.jsonl"; hook LC_ALL=$v; expect "檔名含中文（LC_ALL=$v）→ WARN（已知限制）" "$BADNAME"
done
input s-utfnone "$ROOT/專案/沒有.jsonl"; hook; expect '檔名含中文、檔案不存在 → 無輸出' ''
mkfifo "$ROOT/專案/管線"; input s-utffifo "$ROOT/專案/管線"; hook; expect '檔名含中文的 FIFO → WARN，不卡住' "$BADTR"
odd=$ROOT/專案/$'-a b\n*'; asst 450000 > "${odd:?}"
input s-utfodd "$odd"; hook; expect '目錄含中文，檔名以連字號開頭、含換行與空白 → 提醒' "$(nudge 450000)"
ln -s "$ROOT/專案/t.jsonl" "$ROOT/ln-utf"; input s-utfln "$ROOT/ln-utf"; hook; expect 'transcript 是指到中文路徑的 symlink → 提醒' "$(nudge 450000)"
mkdir -- "$ROOT/家目錄"; asst 450000 > "${ROOT:?}/家目錄/t.jsonl"
input s-utfhome '~/t.jsonl'; hook HOME="$ROOT/家目錄"; expect '~/ 開頭、家目錄含中文 → 提醒' "$(nudge 450000)"
mkdir -- "$ROOT/只進"; asst 450000 > "${ROOT:?}/只進/t.jsonl"; chmod 100 "$ROOT/只進"
input s-utfx "$ROOT/只進/t.jsonl"; hook; expect '目錄含中文，可進入但不可列出 → 提醒' "$(nudge 450000)"
chmod 700 "$ROOT/只進"
# 為了開檔而換過目錄，之後要回到原目錄，否則相對路徑的 PATH 會找不到指令。放深一層，兩個目錄的 ../bin 才不同
tools relpath jq tail mkdir > /dev/null
mkdir -- "$ROOT/專案/內層"; asst 450000 > "${ROOT:?}/專案/內層/t.jsonl"
input s-utfpath "$ROOT/專案/內層/t.jsonl"; hook PATH=../bin/relpath; expect '目錄含中文，PATH 是相對路徑 → 照樣提醒' "$(nudge 450000)"
print -rn -- "$(asst 450000)" > "${ROOT:?}/t-nonl"
input s-nonl "$ROOT/t-nonl"; hook; expect '只有一行、結尾沒有換行 → 提醒' "$(nudge 450000)"
{ asst 1000; repeat 40 print -r -- '{"type":"user","message":{"content":"'${(l:100000::x:)}'"}}'; asst 450000 } > "${ROOT:?}/t-big"
input s-big "$ROOT/t-big"; hook; expect '約 4 MB 的 transcript → 提醒' "$(nudge 450000)"
odd=$ROOT/$'-a b\n$(touch pwned)*'; asst 450000 > "${odd:?}"
input s-odd "$odd"; hook; expect '路徑含換行、空白、$( ) 仍正確讀取' "$(nudge 450000)"
input s-nl "$T"$'\n'; hook; expect '路徑結尾的換行不會被吃掉（檔案不存在）' ''

print -- '--- CC_LOG_DIR ---'
input s-nolog
for v in '' rel/logs; do
  hook "CC_LOG_DIR=$v"; hook "CC_LOG_DIR=$v"
  expect "CC_LOG_DIR=「$v」→ 每次都提醒" "$(nudge 450000)"
done
hook -u CC_LOG_DIR; expect 'CC_LOG_DIR 未設 → 照樣提醒' "$(nudge 450000)"
IN=x; hook -u CC_LOG_DIR; expect 'CC_LOG_DIR 未設時 WARN 照印' "$BADIN"
input s-nolog; : > "${ROOT:?}/file"
hook CC_LOG_DIR="$ROOT/file/logs"; expect 'log 目錄建不出來 → 照樣提醒，錯誤不外漏' "$(nudge 450000)"
IN=x; hook CC_LOG_DIR="$ROOT/file/logs"; expect 'log 目錄建不出來時 WARN 照印' "$BADIN"
input s-ro; mkdir -p -- "$ROOT/l2/ctx-nudge/s-ro" "$ROOT/l2/ctx-nudge.log"
hook CC_LOG_DIR="$ROOT/l2"; expect '狀態檔與 log 的位置被目錄占用 → 照樣提醒' "$(nudge 450000)"
mkdir -p -- "$ROOT/l3/ctx-nudge"; mkfifo "$ROOT/l3/ctx-nudge/s-ro" "$ROOT/l3/ctx-nudge.log"
hook CC_LOG_DIR="$ROOT/l3"; expect '狀態檔與 log 是 FIFO → 照樣提醒，不卡住' "$(nudge 450000)"
# 有讀者時開檔會成功，擋得住的只有開檔前的檢查
d=$ROOT/l3r; mkdir -- "$d"; mkfifo "$d/ctx-nudge.log"; openfd rfd "$d/ctx-nudge.log" -r -o nonblock
input s-ro; hook CC_LOG_DIR="$d"; expect 'log 原本就是有讀者的 FIFO → 照樣提醒' "$(nudge 450000)"
got=; sysread -i $rfd got 2>/dev/null; exec {rfd}<&-
is 'log 原本就是有讀者的 FIFO → 讀者沒有收到東西' '' "$got"

# sysopen 開不了含非 ASCII 字元的路徑：狀態檔與 log 都要寫得進去
for v in C C.UTF-8; do
  d=$ROOT/日誌-$v/記錄; input s-utflog
  hook CC_LOG_DIR="$d" LC_ALL=$v; expect "CC_LOG_DIR 含中文（LC_ALL=$v）→ 提醒" "$(nudge 450000)"
  hook CC_LOG_DIR="$d" LC_ALL=$v; expect "CC_LOG_DIR 含中文（LC_ALL=$v）第二次 → 無輸出" ''
  IN=x; hook CC_LOG_DIR="$d" LC_ALL=$v; expect "CC_LOG_DIR 含中文（LC_ALL=$v）→ WARN 照印" "$BADIN"
  is "CC_LOG_DIR 含中文（LC_ALL=$v）→ 狀態檔與兩行 log 都寫入" '450000 1 1' \
    "$(cat "$d/ctx-nudge/s-utflog") $(grep -c ' sid=s-utflog ' "$d/ctx-nudge.log") $(grep -c ' WARN ' "$d/ctx-nudge.log")"
done
d=$ROOT/日誌-fifo; mkdir -- "$d"; mkfifo "$d/ctx-nudge.log"; exec {rfd}<>"${d:?}/ctx-nudge.log"
input s-utflog; hook CC_LOG_DIR="$d"; expect 'CC_LOG_DIR 含中文，log 是有讀者的 FIFO → 照樣提醒' "$(nudge 450000)"
got=; sysread -t 0 -i $rfd got 2>/dev/null; exec {rfd}<&-
is 'CC_LOG_DIR 含中文，log 是有讀者的 FIFO → 讀者沒有收到東西' '' "$got"

# symlink：不透過它寫到別處，提醒照常
for k in old dangling; do
  d=$ROOT/lnlog-$k; mkdir -- "$d"; [[ $k == old ]] && print keep > "${d:?}.target"
  ln -s "$d.target" "$d/ctx-nudge.log"
  input s-lnlog; hook CC_LOG_DIR="$d"; expect "log 是 symlink（$k）→ 照樣提醒" "$(nudge 450000)"
  if [[ $k == old ]]; then is 'log 的連結目標內容不變' keep "$(cat "$d.target")"
  else is 'log 的懸空目標沒有被建立' 1 "$([[ -e $d.target ]]; print $?)"; fi
done
for k in old same dangling; do
  d=$ROOT/lnstate-$k; mkdir -p -- "$d/ctx-nudge"
  [[ $k == old ]] && print keep > "${d:?}.target"; [[ $k == same ]] && print -r -- 450000 > "${d:?}.target"
  ln -s "$d.target" "$d/ctx-nudge/s-lnstate"
  input s-lnstate; hook CC_LOG_DIR="$d"; expect "狀態檔是 symlink（$k）→ 照樣提醒" "$(nudge 450000)"
  hook CC_LOG_DIR="$d"; expect "狀態檔是 symlink（$k）→ 不去重" "$(nudge 450000)"
  case $k in
    old) is '狀態檔的連結目標內容不變' keep "$(cat "$d.target")" ;;
    same) is '狀態檔的連結目標（內容像已提醒過）不變' 450000 "$(cat "$d.target")" ;;
    dangling) is '狀態檔的懸空目標沒有被建立' 1 "$([[ -e $d.target ]]; print $?)" ;;
  esac
done
for k in empty marked dangling; do
  d=$ROOT/lndir-$k; mkdir -- "$d"; [[ $k != dangling ]] && mkdir -- "$d.target"
  [[ $k == marked ]] && print -r -- 450000 > "${d:?}.target/s-lndir"
  ln -s "$d.target" "$d/ctx-nudge"
  input s-lndir; hook CC_LOG_DIR="$d"; expect "狀態目錄是 symlink（$k）→ 照樣提醒" "$(nudge 450000)"
  hook CC_LOG_DIR="$d"; expect "狀態目錄是 symlink（$k）→ 不去重" "$(nudge 450000)"
  case $k in
    empty) is '狀態目錄的連結目標沒有新檔' '' "$(print -rl -- "$d.target"/*(ND))" ;;
    marked) is '狀態目錄的連結目標內容不變' 450000 "$(cat "$d.target/s-lndir")" ;;
    dangling) is '狀態目錄的懸空目標沒有被建立' 1 "$([[ -e $d.target ]]; print $?)" ;;
  esac
done
# 檢查之後、寫入之前才出現的東西：jq 前面插一支包裝，讀 transcript 時才動手腳
race() {
  local d
  d=$(tools race-$1 tail mkdir jq)
  print -r -- "#!/bin/sh"$'\n'"[ \"\$1\" = -Rrn ] && { $2; }"$'\n'"exec ${(qq)$(whence -p jq)} \"\$@\"" > "${d:?}/jq"
  input s-race; hook CC_LOG_DIR="$ROOT/race-$1" PATH="$d:$PATH"
}
for k in link same file; do
  d=$ROOT/race-$k; mkdir -p -- "$d/ctx-nudge"; [[ $k == same ]] && print keep > "${d:?}.target"
  if [[ $k == file ]]; then race $k "echo keep > '$d/ctx-nudge/s-race'"
  else race $k "ln -s '$d.target' '$d/ctx-nudge/s-race'"; fi
  expect "途中出現狀態檔（$k）→ 照樣提醒" "$(nudge 450000)"
  case $k in
    link) is '途中出現懸空 symlink → 目標沒有被建立' '1 0' "$([[ -e $d.target ]]; print $?) $([[ -h $d/ctx-nudge/s-race ]]; print $?)" ;;
    same) is '途中出現 symlink → 目標內容不變' keep "$(cat "$d.target")" ;;
    file) is '途中出現一般檔 → 內容不變' keep "$(cat "$d/ctx-nudge/s-race")" ;;
  esac
done
d=$ROOT/race-dir; mkdir -p -- "$d/ctx-nudge" "$d.target"
race dir "mv '$d/ctx-nudge' '$d/moved'; ln -s '$d.target' '$d/ctx-nudge'"
expect '途中狀態目錄被換成 symlink → 照樣提醒' "$(nudge 450000)"
is '途中狀態目錄被換成 symlink → 目標沒有新檔' '0 ' "$([[ -h $d/ctx-nudge ]]; print $?) $(print -rl -- "$d.target"/*(ND))"
d=$ROOT/race-log; mkdir -- "$d"; race log "ln -s '$d.target' '$d/ctx-nudge.log'"
expect '途中 log 被換成懸空 symlink → 照樣提醒' "$(nudge 450000)"
is '途中 log 被換成懸空 symlink → 目標沒有被建立' '1 0' "$([[ -e $d.target ]]; print $?) $([[ -h $d/ctx-nudge.log ]]; print $?)"
# FIFO：nofollow 不擋它，沒有 nonblock 時唯寫開檔會一直等讀者
# log 的檢查與開檔之間沒有外部指令，race() 插不進去；改用副本，在開檔前執行 $SWAP
sed 's/^  sysopen -a /  eval "$SWAP"; &/' "$H" > "${ROOT:?}/swap.sh"; chmod +x "$ROOT/swap.sh"
is '（副本的 log 開檔前有插入替換動作）' 1 "$(grep -c '^  eval "$SWAP";   sysopen -a ' "$ROOT/swap.sh")"
realH=$H H=$ROOT/swap.sh; input s-race
d=$ROOT/race-fifo; mkdir -- "$d"; print old > "${d:?}/ctx-nudge.log"
hook CC_LOG_DIR="$d" SWAP="mv '$d/ctx-nudge.log' '$d/old'; mkfifo '$d/ctx-nudge.log'"
expect '途中 log 被換成 FIFO（沒有讀者）→ 照樣提醒，不卡住' "$(nudge 450000)"
is '途中 log 被換成 FIFO（沒有讀者）→ 確實換過，原檔不變' '0 old' "$([[ -p $d/ctx-nudge.log ]]; print $?) $(cat "$d/old")"
# 已知限制：有讀者時開檔會成功，那一行會送給讀者；FIFO 已滿時丟掉
for k in reader full; do
  d=$ROOT/race-fifo$k; mkdir -- "$d"; print old > "${d:?}/ctx-nudge.log"; mkfifo "$d/pipe"
  openfd rfd "$d/pipe" -r -o nonblock; openfd wfd "$d/pipe" -w -o nonblock
  if [[ $k == full ]]; then
    while syswrite -o $wfd -- "${(l:4096::x:)}" 2>/dev/null; do :; done
    while syswrite -o $wfd x 2>/dev/null; do :; done
  fi
  hook CC_LOG_DIR="$d" SWAP="mv '$d/pipe' '$d/ctx-nudge.log'"
  expect "途中 log 被換成 FIFO（$k）→ 照樣提醒，不卡住" "$(nudge 450000)"
  exec {wfd}>&-
  got=; while sysread -i $rfd chunk 2>/dev/null; do got+=$chunk; done
  exec {rfd}<&-
  if [[ $k == reader ]]; then is '途中 log 被換成 FIFO（reader）→ 讀者收到那一行（已知限制）' 1 "$(grep -c ' sid=s-race ctx=450000 ' <<< "$got")"
  else is '途中 log 被換成 FIFO（full）→ 那一行丟掉（已知限制）' '0 ' "$([[ -p $d/ctx-nudge.log ]]; print $?) ${got//x/}"; fi
done
# 讀者在開檔後、寫入前離開：SIGPIPE 只結束寫 log 的子 shell
sed 's/^  sysopen -a .*/  eval "$SWAP"; exec {r}<>"$dir\/ctx-nudge.log"; &; exec {r}>\&-/' "$realH" > "${ROOT:?}/pipe.sh"; chmod +x "$ROOT/pipe.sh"
d=$ROOT/race-fifogone; mkdir -- "$d"; print old > "${d:?}/ctx-nudge.log"; H=$ROOT/pipe.sh
hook CC_LOG_DIR="$d" SWAP="mv '$d/ctx-nudge.log' '$d/old'; mkfifo '$d/ctx-nudge.log'"
expect '途中 log 被換成 FIFO，讀者又離開 → 照樣提醒，仍 exit 0' "$(nudge 450000)"
is '途中 log 被換成 FIFO，讀者又離開：確實換過' 0 "$([[ -p $d/ctx-nudge.log ]]; print $?)"
# 狀態目錄查完才被換成 symlink：已經在原目錄裡，不受影響
sed 's/^  sysopen -w /  eval "$SWAP"; &/' "$realH" > "${ROOT:?}/stswap.sh"; chmod +x "$ROOT/stswap.sh"; H=$ROOT/stswap.sh
d=$ROOT/race-stdir; mkdir -p -- "$d/ctx-nudge" "$d.target"
input s-race; hook CC_LOG_DIR="$d" SWAP="mv '$d/ctx-nudge' '$d/moved'; ln -s '$d.target' '$d/ctx-nudge'"
expect '狀態目錄查完才被換成 symlink → 照樣提醒' "$(nudge 450000)"
is '狀態目錄查完才被換成 symlink → 寫在原目錄，目標沒有新檔' '0 450000 ' "$([[ -h $d/ctx-nudge ]]; print $?) $(cat "$d/moved/s-race") $(print -rl -- "$d.target"/*(ND))"
H=$realH
# transcript 的檢查與開檔之間也沒有外部指令，同樣用副本在開檔前執行 $SWAP
sed 's/^    rel=\$tp$/    eval "$SWAP"; &/' "$H" > "${ROOT:?}/trswap.sh"; chmod +x "$ROOT/trswap.sh"
is '（副本的 transcript 開檔前有插入替換動作）' 1 "$(grep -c '^    eval "$SWAP";     rel=\$tp$' "$ROOT/trswap.sh")"
H=$ROOT/trswap.sh
# $1=名稱 $2=替換動作（檔案已先移到 t-swap.old）$3=說明 $4=期望
trswap() {
  local t=$ROOT/swap-$1/t-swap
  mkdir -- "${t:h}"; asst 450000 > "${t:?}"
  input s-swap-${1//[^a-z]/_} "$t"; hook SWAP="mv '$t' '$t.old'; $2"
  expect "途中 transcript $3" "$4"
  is "途中 transcript $3：確實換過" 0 "$([[ -f $t.old || ! -x ${t:h} ]]; print $?)"
}
t=$ROOT/swap-fifo/t-swap; trswap fifo "mkfifo '$t'" '被換成 FIFO（沒有寫入者）→ WARN，不卡住' "$BADTR"
mkfifo "$ROOT/wpipe"; openfd rfd "$ROOT/wpipe" -r -o nonblock; openfd wfd "$ROOT/wpipe" -w -o nonblock
asst 450000 >&${wfd:?}
t=$ROOT/swap-fifow/t-swap; trswap fifow "mv '$ROOT/wpipe' '$t'" '被換成 FIFO（有寫入者）→ WARN，不卡住' "$BADTR"
exec {wfd}>&- {rfd}<&-
t=$ROOT/swap-dir/t-swap; trswap dir "mkdir '$t'" '被換成目錄 → WARN' "$BADTR"
trswap gone ':' '被刪除 → 視為不存在，無輸出' ''
t=$ROOT/swap-dangling/t-swap; trswap dangling "ln -s '$t.none' '$t'" '被換成懸空 symlink → WARN' "$BADTR"
if (( EUID )); then
  t=$ROOT/swap-noread/t-swap; trswap noread "cp '$t.old' '$t'; chmod 000 '$t'" '變成沒有讀取權限 → WARN' "$BADTR"
  t=$ROOT/swap-shut/t-swap; trswap shut "chmod 000 '${t:h}'" '的上層目錄變成不能進入 → WARN' "$BADTR"
  chmod 700 "$ROOT/swap-shut"
  # 工作目錄放一個同名檔：進不去時不可以誤開它
  asst 450000 > "${ROOT:?}/cwd/t-swap"
  t=$ROOT/swap-中文shut/t-swap; trswap 中文shut "chmod 000 '${t:h}'" '（目錄含中文）的上層目錄變成不能進入 → WARN' "$BADTR"
  chmod 700 "$ROOT/swap-中文shut"; rm -- "${ROOT:?}/cwd/t-swap"
fi
t=$ROOT/swap-中文fifo/t-swap; trswap 中文fifo "mkfifo '$t'" '（目錄含中文）被換成 FIFO → WARN，不卡住' "$BADTR"
trswap 中文gone ':' '（目錄含中文）被刪除 → 視為不存在，無輸出' ''
mkdir -- "$ROOT/中文整個"; asst 450000 > "${ROOT:?}/中文整個/t"
input s-swap-all "$ROOT/中文整個/t"; hook SWAP="mv '$ROOT/中文整個' '$ROOT/moved-all'"
expect '途中整個中文目錄被移走 → 視為不存在，無輸出' ''
H=$realH
# tail 前面插一支包裝，在開檔之後才把 transcript 換成 FIFO：讀的是已開好的描述子，不受影響
d=$(tools trfifo tail mkdir jq)
print -r -- "#!/bin/sh"$'\n'"mv \"\$TR\" \"\$TR.old\"; mkfifo \"\$TR\"; exec ${(qq)$(whence -p tail)} \"\$@\"" > "${d:?}/tail"
TR=$ROOT/t-race; asst 450000 > "${TR:?}"
input s-trfifo "$TR"; hook TR="$TR" PATH="$d:$PATH"; expect '開檔後 transcript 才被換成 FIFO → 照樣提醒，不卡住' "$(nudge 450000)"
is '開檔後 transcript 才被換成 FIFO：確實換過' 0 "$([[ -p $TR ]]; print $?)"
TR=$ROOT/專案/t-race; asst 450000 > "${TR:?}"
input s-trfifo2 "$TR"; hook TR="$TR" PATH="$d:$PATH"
expect '目錄含中文，開檔後 transcript 才被換成 FIFO → 照樣提醒，不卡住' "$(nudge 450000)"
is '目錄含中文，開檔後 transcript 才被換成 FIFO：確實換過' 0 "$([[ -p $TR ]]; print $?)"
TRTOOLS=$d

mkdir -- "$ROOT/real-logs"; ln -s "$ROOT/real-logs" "$ROOT/ln-logs"
input s-lnroot; hook CC_LOG_DIR="$ROOT/ln-logs"; expect 'CC_LOG_DIR 本身是 symlink → 提醒' "$(nudge 450000)"
is 'CC_LOG_DIR 本身是 symlink → 狀態檔與 log 照常寫' '1 1' "$(grep -c . "$ROOT/real-logs/ctx-nudge/s-lnroot") $(grep -c ' sid=s-lnroot ' "$ROOT/real-logs/ctx-nudge.log")"

# mkdir 前面插一支會留下紀錄的包裝：不該寫檔時連建目錄都不可以嘗試
d=$(tools spymkdir jq tail mkdir); real=$(whence -p mkdir)
print -r -- "#!/bin/sh"$'\n'"echo x >> '$ROOT/mkdir.log'; exec '$real' \"\$@\"" > "${d:?}/mkdir"
for v in '' rel/logs; do
  input s-nolog; hook "CC_LOG_DIR=$v" PATH="$d"; IN=x; hook "CC_LOG_DIR=$v" PATH="$d"
done
is 'CC_LOG_DIR 不能用時沒有嘗試建目錄' 1 "$([[ -e $ROOT/mkdir.log ]]; print $?)"
IN=x; hook CC_LOG_DIR="$ROOT/l4/new" PATH="$d"
is 'log 目錄還不存在時會建立，WARN 也記得到' '1 0' "$(grep -c WARN "$ROOT/l4/new/ctx-nudge.log") $([[ -e $ROOT/mkdir.log ]]; print $?)"

print -- '--- 執行環境 ---'
for t in jq tail; do
  others=(jq tail mkdir); others=(${others:#$t})
  d=$(tools no-$t $others)
  check "缺 $t → WARN" s-no$t "$NOTOOL" PATH="$d"
done
is '缺指令也記 log' 2 "$(grep -c " $NOTOOL\$" "$LOG")"
d=$(tools all jq tail mkdir); check '只有 jq、tail、mkdir 也能運作' s-min "$(nudge 450000)" PATH="$d"
is '只有 jq、tail、mkdir 也能寫狀態檔' 450000 "$(cat "$STATE/s-min")"
d=$(tools failtail jq mkdir); print -r -- $'#!/bin/sh\necho '"'$(asst 450000)'"$'\necho err >&2\nexit 1' > "${d:?}/tail"; chmod +x "$d/tail"
check 'tail 中途失敗 → WARN' s-failtail "$BADPARSE" PATH="$d"
d=$(tools failjq1 tail mkdir); print -r -- "#!/bin/sh"$'\n'"echo err >&2; echo 's-failjq1 $T.'; exit 5" > "${d:?}/jq"; chmod +x "$d/jq"
check 'jq 讀輸入時失敗 → WARN' s-failjq1 "$BADIN" PATH="$d"
d=$(tools failjq2 tail mkdir jq); real=$(whence -p jq)
print -r -- "#!/bin/sh"$'\n'"[ \"\$1\" = -Rrn ] && { echo err >&2; echo 450000; exit 5; }; exec '$real' \"\$@\"" > "${d:?}/jq"
check 'jq 讀 transcript 時失敗 → WARN' s-failjq2 "$BADPARSE" PATH="$d"
print -r -- 'print NOISE; PATH=/nonexistent; exit 7' > "$HOME/.zshenv"
check '.zshenv 會搗亂 → 不受影響' s-zshenv "$(nudge 450000)"
rm -- "${HOME:?}/.zshenv"
print -r -- 'def last: 1; def objects: empty; def error(x): "active";' > "$HOME/.jq"
check '~/.jq 改掉內建函式 → 不受影響' s-jqrc "$(nudge 450000)"
IN='{"session_id":"a b","transcript_path":"/x"}'; hook; expect '~/.jq 改掉內建函式時 WARN 照印' "$BADIN"
rm -- "${HOME:?}/.jq"
# jq 前面插一支記下環境的包裝，確認同名變數沒有被改寫後傳給子程式
d=$(tools spy tail mkdir jq); real=$(whence -p jq)
print -r -- "#!/bin/sh"$'\n'"/usr/bin/env >> '$ROOT/env'; exec '$real' \"\$@\"" > "${d:?}/jq"
names=(dir state fields sid tp rel p rfd rc fd ctx limit now)
check '呼叫者匯出同名變數（含很大的值）→ 不受影響' s-env "$(nudge 450000)" \
  PATH="$d" ${^names}=ORIG "input=${(l:100000::x:)}" IFS=0 LANG=xx LC_ALL=C GREP_OPTIONS=-v
is '子程式的環境裡沒有被改寫的同名變數' '' "$(grep -E "^(${(j:|:)names})=" "$ROOT/env" | grep -v '=ORIG$')"
is '（上一項確實有記到環境）' 0 "$(grep -q '^LANG=xx$' "$ROOT/env"; print $?)"

check '呼叫者匯出與 zsh/system 參數同名的變數 → 照樣提醒' s-sysenv "$(nudge 450000)" errnos=x sysparams=x
is '呼叫者匯出與 zsh/system 參數同名的變數 → 狀態檔照寫' 450000 "$(cat "$STATE/s-sysenv")"
# 建 log 目錄的 mkdir 在寫完狀態檔之後才執行：多出來的描述子就是狀態檔沒關
d=$(tools spyfd jq tail mkdir); real=$(whence -p mkdir)
print -r -- "#!/bin/sh"$'\n'"echo \$('$(whence -p ls)' /dev/fd) >> '$ROOT/fds'; exec '$real' \"\$@\"" > "${d:?}/mkdir"
check '記下描述子的 mkdir → 照樣提醒' s-fd "$(nudge 450000)" PATH="$d"
fds=("${(@f)$(cat "$ROOT/fds")}")
is '寫完狀態檔有關閉描述子' "2 $fds[1]" "$#fds $fds[2]"
# 輸入不合法時還沒開過 transcript，拿它的描述子當基準
IN=x; hook PATH="$d"; fds=("${(@f)$(cat "$ROOT/fds")}")
is '讀完 transcript 有關閉描述子' "3 $fds[3]" "$#fds $fds[1]"
mkdir -- "$ROOT/fdfifo"; asst 450000 > "${ROOT:?}/fdfifo/t"; input s-fdfifo "$ROOT/fdfifo/t"
realH=$H H=$ROOT/trswap.sh; hook PATH="$d:$PATH" SWAP="mv '$ROOT/fdfifo/t' '$ROOT/fdfifo/old'; mkfifo '$ROOT/fdfifo/t'"; H=$realH
expect '記下描述子的 mkdir，途中 transcript 被換成 FIFO → WARN' "$BADTR"
fds=("${(@f)$(cat "$ROOT/fds")}")
is '開到 FIFO 時有關閉描述子' "4 $fds[3]" "$#fds $fds[4]"
# 副本改成載入不存在的模組，模擬 zsh/system 載入失敗
sed 's,zsh/system b:,zsh/nosuch b:,' "$H" > "${ROOT:?}/nomod.sh"; chmod +x "$ROOT/nomod.sh"
is '（副本的三處載入都改到了）' 3 "$(grep -c 'zmodload -F zsh/nosuch b:sysopen' "$ROOT/nomod.sh")"
realH=$H H=$ROOT/nomod.sh
input s-nomod
for i in 1 2; do hook CC_LOG_DIR="$ROOT/nomod"; expect "zsh/system 載入失敗（第 $i 次）→ 每次都提醒" "$(nudge 450000)"; done
IN=x; hook CC_LOG_DIR="$ROOT/nomod"; expect 'zsh/system 載入失敗時 WARN 照印' "$BADIN"
is 'zsh/system 載入失敗 → 完全不寫檔' 1 "$([[ -e $ROOT/nomod ]]; print $?)"
input s-nomod; mkdir -- "$ROOT/nomod"; hook CC_LOG_DIR="$ROOT/nomod"
is 'zsh/system 載入失敗、log 目錄已存在 → 裡面沒有新檔' '' "$(print -rl -- "$ROOT/nomod"/*(ND))"
input s-nomod "$ROOT/專案/檔案.jsonl"; hook; expect 'zsh/system 載入失敗，檔名含中文 → 由 tail 直接開檔，照樣提醒' "$(nudge 450000)"
# 已知限制：這時由 tail 直接開檔，被換成 FIFO 會卡住，被刪除則是解析失敗。測試等 10 秒後強制終止
TR=$ROOT/t-nomod; asst 450000 > "${TR:?}"
input s-nomod "$TR"; hook TR="$TR" PATH="$TRTOOLS:$PATH"
is 'zsh/system 載入失敗，途中 transcript 被換成 FIFO → 卡住，沒有輸出（已知限制）' '137 0 ' "$RC $([[ -p $TR ]]; print $?) $OUT"
d=$(tools trgone tail mkdir jq); TR=$ROOT/t-nomod2; asst 450000 > "${TR:?}"
print -r -- "#!/bin/sh"$'\n'"mv '$TR' '$TR.old'; exec ${(qq)$(whence -p tail)} \"\$@\"" > "${d:?}/tail"
input s-nomod "$TR"; hook PATH="$d:$PATH"; expect 'zsh/system 載入失敗，途中 transcript 被刪除 → 解析失敗的 WARN（已知限制）' "$BADPARSE"
H=$realH

print -- '--- 沒有多寫檔案 ---'
is 'HOME、暫存目錄、工作目錄都沒有多出檔案' 't.jsonl' "$(print -r -- "$HOME"/*(ND:t) "$TMPDIR"/*(ND) "$ROOT"/cwd/*(ND))"

print -- "通過 $PASS，失敗 $FAIL"
(( FAIL == 0 ))
