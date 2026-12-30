#!/bin/zsh -f
# model-downgrade-nudge.sh 的測試：./model-downgrade-nudge.test.sh；結尾印通過 / 失敗數，有失敗 rc=1
# 需要 python3。只寫自建的暫存目錄，HOME 與 CC_LOG_DIR 都指到裡面
emulate -L zsh
zmodload zsh/zselect || exit 1
umask 022

H=${0:A:h}/model-downgrade-nudge.sh
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/model-downgrade-nudge-test.XXXXXX") || exit 1
ROOT=${ROOT:A}
trap 'rm -rf -- "${ROOT:?}"' EXIT
trap 'exit 1' INT TERM HUP
mkdir -- "$ROOT/home" "$ROOT/tmp" "$ROOT/cwd" "$ROOT/bin"
export HOME=$ROOT/home ZDOTDIR=$ROOT/home CC_LOG_DIR=$ROOT/logs TMPDIR=$ROOT/tmp
cd -- "$ROOT/cwd" || exit 1
LOG=$CC_LOG_DIR/model-downgrade-nudge.log
STATE=$CC_LOG_DIR/model-downgrade-nudge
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
msg() { print -r -- '{"systemMessage":"model-downgrade-nudge：'"$1"'"}' }
# $1=說明 $2=期望的 systemMessage（空 = 無輸出）；同時檢查 exit 0、只有一行、stderr 沒有東西
expect() {
  local want=
  [[ -n $2 ]] && want=$(msg "$2")$'\n'
  if [[ $RC == 0 && "$OUT" == "$want" && ! -s $ROOT/err ]]; then ok "$1"
  else bad "$1" "rc=0 $want" "rc=$RC $OUT stderr=$(cat "$ROOT/err")"; fi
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
BADIN='WARN 輸入不是合法 JSON、session_id 或 transcript_path 不正確，或 python3 執行失敗，未檢查模型'
BADTR='WARN transcript 讀取失敗，未檢查模型'
NOTOOL='WARN 缺少 python3 指令，未檢查模型'
nudge() { print -r -- "本 session 曾因安全機制從 $1 換走，目前回覆的模型是 $2。要換回可輸入 /model $1" }
N58=$(nudge claude-opus-5 claude-opus-4-8)

T=$ROOT/transcript.jsonl
input() { IN='{"session_id":"'$1'","transcript_path":"'${2-$T}'"}' }
fb()  { print -r -- '{"type":"system","subtype":"model_refusal_fallback","originalModel":"'$1'"}' }
asst() { print -r -- '{"type":"assistant","message":{"model":"'$1'"}}' }
# $1=說明 $2=session_id $3=期望，其餘=環境變數
check() { local d=$1 s=$2 w=$3; shift 3; input "$s"; hook "$@"; expect "$d" "$w" }
json() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(*d, d["systemMessage"].split("：")[0])' "$ROOT/out" 2>&1 }

print -- '--- 應該提醒 ---'
{ fb claude-opus-5; asst claude-opus-4-8 } > "${T:?}"
check '曾被換走、目前是別的模型 → 提醒' s-basic "$N58"
is '輸出是合法 JSON，只有 systemMessage' 'systemMessage model-downgrade-nudge' "$(json)"
is '狀態檔內容是提醒過的模型' claude-opus-4-8 "$(cat "$STATE/s-basic")"
[[ "$(cat "$LOG")" =~ '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} sid=s-basic from=claude-opus-5 to=claude-opus-4-8 nudged$' ]]
is 'log 一行，格式正確' 0 $?
is '新建目錄與檔案只有擁有者可讀' '' "$(find "$CC_LOG_DIR" ! -perm 700 ! -perm 600)"
{ fb 'claude-opus-5[1m]'; asst 'claude-opus-4-8[1m]' } > "${T:?}"; check '模型名帶 [1m] 後綴 → 提醒，後綴去掉' s-1m "$N58"
{ fb claude-opus-6; asst claude-opus-5 } > "${T:?}"; check '不寫死版號' s-o6 "$(nudge claude-opus-6 claude-opus-5)"
{ fb claude-opus-5; asst claude-sonnet-5 } > "${T:?}"
check '後來自己換成別家族的模型 → 仍提醒，只陳述事實' s-son "$(nudge claude-opus-5 claude-sonnet-5)"
{ fb claude-opus-5; asst claude-opus-4-8; asst claude-opus-5; fb claude-opus-5; asst claude-opus-4-8 } > "${T:?}"
check '換回後又被換走 → 以最後一筆為準' s-again "$N58"
{ fb claude-opus-6; fb claude-opus-5; asst claude-opus-4-8 } > "${T:?}"; check '多次事件 → 用最後一次的原模型' s-multi "$N58"
for o in '' ',"originalModel":null' ',"originalModel":5' ',"originalModel":["claude-sonnet-5"]' ',"originalModel":""' \
  ',"originalModel":"claude-"' ',"originalModel":"claude-sonnet-5 x"' ',"originalModel":"us.anthropic.claude-sonnet-5"'; do
  { fb claude-opus-5; print -r -- '{"type":"system","subtype":"model_refusal_fallback"'$o'}'; asst claude-opus-4-8 } > "${T:?}"
  check "其後的事件缺原模型或認不得（${o:-缺欄位}）→ 不影響前面的" s-missfield$(( ++n )) "$N58"
done
{ fb claude-opus-5; print -r -- '{"type":"system","subtype":"model_refusal_fallback","isSidechain":true,"originalModel":"claude-sonnet-5"}'; asst claude-opus-4-8 } > "${T:?}"
check '其後有子代理從非 Opus 換走 → 不影響前面的' s-sideclear "$N58"
{ fb claude-opus-6; fb claude-sonnet-5; fb claude-opus-5; asst claude-opus-4-8 } > "${T:?}"
check '從非 Opus 換走之後又從 Opus 換走 → 提醒最後的 Opus' s-reopus "$N58"
for o in claude-opus-5-5 claude-opus-4-5-20251101 claude-opus-4-5@20251101; do
  { fb $o; asst claude-haiku-4-5 } > "${T:?}"; check "指令用原模型的全名（$o）" s-full$(( ++n )) "$(nudge $o claude-haiku-4-5)"
done
# 只去掉結尾的 8 位數日期，其餘不同都算不同模型：$1 原模型，$2 目前模型
for o in 'claude-opus-5 claude-opus-5-1' 'claude-opus-5-1 claude-opus-5' 'claude-opus-4-5-20251101 claude-opus-4-6-20251101' \
  'claude-opus-5-1 claude-opus-5-20260101-1' 'claude-opus-5 claude-opus-5-2026010' 'claude-opus-5 claude-opus-5-202601011' 'claude-opus-5 claude-opus-5.20260101'; do
  { fb ${o% *}; asst ${o#* } } > "${T:?}"; check "名稱相近但不是同一個模型（$o）→ 提醒" s-near$(( ++n )) "$(nudge ${=o})"
done
for o in 'claude-opus-4-5-20251101 claude-opus-4-5-20251101-v1:0' 'claude-opus-4-5@20251101 claude-opus-4-5@latest' \
  'claude-opus-4-20250514 claude-opus-4-0'; do
  { fb ${o% *}; asst ${o#* } } > "${T:?}"; check "同一個模型的其他寫法認不得（$o）→ 多餘的提醒（已知限制）" s-alias$(( ++n )) "$(nudge ${=o})"
done

long=claude-opus-${(l:80::9:)}
{ fb $long; asst claude-${(l:80::8:)} } > "${T:?}"; check '模型名在長度上限 → 仍提醒' s-longname "$(nudge $long claude-${(l:80::8:)})"
{ fb claude-opus-5; asst claude-opus-4-8; print -r -- '{"type":"assistant","message":{}}'
  print -r -- '{"type":"user","message":{"model":"claude-opus-5"}}' } > "${T:?}"
check '其後有缺模型名或不是 assistant 的行 → 不影響前面的' s-latermiss "$N58"
{ print -r -- '{"type":"system","subtype":"model_refusal_fallback","isSidechain":false,"originalModel":"claude-opus-5"}'
  print -r -- '{"type":"assistant","isSidechain":false,"message":{"model":"claude-opus-4-8"}}' } > "${T:?}"
check 'isSidechain 為 false 是主對話 → 提醒' s-main "$N58"

print -- '--- 不該提醒 ---'
{ fb claude-opus-5; asst claude-opus-4-8; asst claude-opus-5 } > "${T:?}"; check '已換回原模型 → 無輸出' s-back ''
{ fb 'claude-opus-5[1m]'; asst 'claude-opus-5[1m]' } > "${T:?}"; check '已換回，帶 [1m] → 無輸出' s-back1m ''
for o in 'claude-opus-5 claude-opus-5-20260101' 'claude-opus-5 claude-opus-5@20260101' 'claude-opus-4-5-20251101 claude-opus-4-5' \
  'claude-opus-4-5@20251101 claude-opus-4-5' 'claude-opus-4-5@20251101 claude-opus-4-5-20251101' \
  'claude-opus-4-5-20251101 claude-opus-4-5@20251101' 'claude-opus-4-5-20251101[1m] claude-opus-4-5[1m]'; do
  { fb "${o% *}"; asst "${o#* }" } > "${T:?}"; check "只差結尾日期（$o）→ 視為已換回" s-date ''
done
{ fb claude-opus-4-5-20251101; asst claude-opus-4-5-20260101 } > "${T:?}"; check '兩邊日期不同 → 仍視為已換回（已知限制）' s-date ''
asst claude-opus-4-8 > "${T:?}"; check '沒有事件 → 無輸出' s-noev ''
{ print -r -- '{"type":"system","subtype":"other","originalModel":"claude-opus-5"}'
  print -r -- '{"type":"user","subtype":"model_refusal_fallback","originalModel":"claude-opus-5"}'; asst claude-opus-4-8 } > "${T:?}"
check '別種 type 或 subtype → 無輸出' s-other ''
for o in claude-sonnet-5 '' 'claude-opus-' 'claude-opus-5 x' 'claude-opus-5\nx' 'xclaude-opus-5' "claude-opus-${(l:81::9:)}"; do
  { fb "$o"; asst claude-haiku-4-5 } > "${T:?}"; check "原模型是「${o[1,20]}」→ 無輸出" s-orig ''
done
for o in claude-sonnet-5 'claude-fable-5-2[1m]' claude-opusx-5; do
  { fb claude-opus-5; asst claude-opus-4-8; asst claude-opus-5; asst "$o"; fb "$o"; asst claude-opus-4-8 } > "${T:?}"
  check "最後一次是從非 Opus（$o）換走 → 不拿更早的 Opus 事件來提醒" s-cleared ''
done
{ fb claude-opus-5; asst claude-sonnet-5; fb claude-sonnet-5; asst claude-haiku-4-5 } > "${T:?}"
check '從 Opus 換到 Sonnet、再從 Sonnet 換走 → 不提醒（已知限制）' s-cleared ''
for o in 5 null '["claude-opus-5"]'; do
  { print -r -- '{"type":"system","subtype":"model_refusal_fallback","originalModel":'$o'}'; asst claude-opus-4-8 } > "${T:?}"
  check "原模型型別錯（$o）→ 無輸出" s-orig ''
done
for m in '<synthetic>' gpt-x 'claude-$(touch pwned)' 'claude-x\ny' 'claude-x\"y' "claude-${(l:81::9:)}"; do
  { fb claude-opus-5; asst "$m" } > "${T:?}"; check "目前模型是「${m[1,24]}」→ 無輸出" s-cur ''
done
for m in '"message":{}' '"message":{"model":["claude-opus-4-8"]}' '"message":"x"' '"x":1'; do
  { fb claude-opus-5; print -r -- '{"type":"assistant",'$m'}' } > "${T:?}"; check "assistant 沒有可用的模型名（$m）→ 無輸出" s-nomodel ''
done
{ fb claude-opus-5; asst claude-opus-5; print -r -- '{"type":"assistant","isSidechain":true,"message":{"model":"claude-haiku-4-5"}}' } > "${T:?}"
check '子代理的模型不當成目前模型 → 無輸出' s-side ''
{ print -r -- '{"type":"system","subtype":"model_refusal_fallback","isSidechain":true,"originalModel":"claude-opus-5"}'; asst claude-opus-4-8 } > "${T:?}"
check '子代理的換模型事件不算 → 無輸出' s-sidefb ''
is '以上都沒有寫狀態檔' '' "$(print -rl -- "$STATE"/s-(back|back1m|date|noev|other|orig|cleared|cur|nomodel|side|sidefb)(N))"

print -- '--- 壞行 ---'
{ print -rl -- '{"type":"system"' '' 5 null '[1]' '"x"' "${(l:200000::[:)}" "${(l:5000::9:)}"; print -r -- $'\xff\xfe'
  fb claude-opus-5; asst claude-opus-4-8; print -r -- 5 } > "${T:?}"
check '壞行、不是物件的行、極深巢狀、非 UTF-8 都略過' s-badline "$N58"
: > "${T:?}"; check '空的 transcript → 無輸出' s-empty ''

print -- '--- 去重 ---'
{ fb claude-opus-5; asst claude-opus-4-8 } > "${T:?}"
check '第一次 → 提醒' s-dup "$N58"
n=$(grep -c . "$LOG")
check '同 session 同模型第二次 → 無輸出' s-dup ''
is '第二次不再記 log' "$n" "$(grep -c . "$LOG")"
check '另一個 session → 照樣提醒' s-dup2 "$N58"
{ fb claude-opus-5; asst claude-opus-4-6 } > "${T:?}"
check '同 session 換成另一個模型 → 再提醒' s-dup "$(nudge claude-opus-5 claude-opus-4-6)"
is '狀態檔每行一個已提醒的模型' $'claude-opus-4-8\nclaude-opus-4-6' "$(cat "$STATE/s-dup")"
check '同 session 第二個模型再來一次 → 無輸出' s-dup ''
{ fb claude-opus-5; asst claude-opus-4-8 } > "${T:?}"
check '兩個模型間來回切換 → 不重複提醒' s-dup ''
{ fb claude-opus-5; asst claude-opus-4-8; asst claude-opus-5 } > "${T:?}"; check '換回原模型 → 無輸出' s-dup ''
{ fb claude-opus-5; asst claude-opus-4-8; asst claude-opus-5; fb claude-opus-5; asst claude-opus-4-8 } > "${T:?}"
check '換回後又被換到已提醒過的模型 → 無輸出（已知限制）' s-dup ''
{ fb claude-opus-6; asst claude-opus-4-8 } > "${T:?}"
check '原模型是另一個 Opus、目前模型已提醒過 → 無輸出（已知限制）' s-dup ''
is '沒有提醒就不加寫狀態檔' $'claude-opus-4-8\nclaude-opus-4-6' "$(cat "$STATE/s-dup")"
{ fb claude-opus-5; asst claude-haiku-4-5 } > "${T:?}"; check '去重：不帶日期的名稱 → 提醒' s-dupdate "$(nudge claude-opus-5 claude-haiku-4-5)"
{ fb claude-opus-5; asst claude-haiku-4-5-20251001 } > "${T:?}"
check '去重：同一模型改帶日期 → 當成另一個名稱再提醒' s-dupdate "$(nudge claude-opus-5 claude-haiku-4-5-20251001)"
# 名稱互為開頭、結尾或只差一個符號，都算不同模型
print -rl -- claude-opus-4-8 xclaude-opus-4 claude-opus-4x 'claude-opus-4 ' > "${STATE:?}/s-whole"
{ fb claude-opus-5; asst claude-opus-4 } > "${T:?}"
check '已提醒過的名稱只是包含目前模型 → 照樣提醒' s-whole "$(nudge claude-opus-5 claude-opus-4)"
check '同名的整行已在狀態檔 → 無輸出' s-whole ''
print -r -- claude-haiku-4x5 > "${STATE:?}/s-dot"
{ fb claude-opus-5; asst claude-haiku-4.5 } > "${T:?}"
check '模型名裡的 . 不當成樣式 → 照樣提醒' s-dot "$(nudge claude-opus-5 claude-haiku-4.5)"
{ fb claude-opus-5; asst claude-opus-4-6 } > "${T:?}"
print -rl -- claude-opus-4-8 claude-opus-4-6 claude-sonnet-5 > "${STATE:?}/s-mid"
check '目前模型在狀態檔的中間一行 → 無輸出' s-mid ''
print -r -- 'claude-opus-4\-6' > "${STATE:?}/s-bslash"
check '狀態檔裡的反斜線不當成跳脫 → 照樣提醒' s-bslash "$(nudge claude-opus-5 claude-opus-4-6)"
print -rn -- claude-opus-4-6 > "${STATE:?}/s-noeol"
check '狀態檔的檔尾沒有換行 → 照常讀' s-noeol ''
print -rn -- claude-opus-4-8 > "${STATE:?}/s-noeol"
check '檔尾沒有換行、另一個模型 → 提醒' s-noeol "$(nudge claude-opus-5 claude-opus-4-6)"
is '加寫時不會黏成一行' $'claude-opus-4-8\nclaude-opus-4-6' "$(cat "$STATE/s-noeol")"
print -rn -- $'\0\0' > "${STATE:?}/s-nul"
check '狀態檔損壞（含 NUL）→ 提醒' s-nul "$(nudge claude-opus-5 claude-opus-4-6)"
check '狀態檔損壞後仍可去重 → 無輸出' s-nul ''
print -r -- '*' > "${STATE:?}/s-dup"
check '狀態檔內容不當成樣式比對' s-dup "$(nudge claude-opus-5 claude-opus-4-6)"

if (( EUID )); then
  chmod 000 "$STATE/s-dup"
  check '狀態檔沒有讀寫權限 → 照樣提醒，錯誤不外漏' s-dup "$(nudge claude-opus-5 claude-opus-4-6)"
  chmod 200 "$STATE/s-dup"
  check '狀態檔可寫但不可讀 → 照樣提醒' s-dup "$(nudge claude-opus-5 claude-opus-4-6)"
  chmod 600 "$STATE/s-dup"
  is '讀不到的狀態檔不加寫' $'*\nclaude-opus-4-6' "$(cat "$STATE/s-dup")"
else
  print -- '  略過：以 root 執行，無法造出沒有讀取權限的檔'
fi

print -- '--- 輸入異常 ---'
{ fb claude-opus-5; asst claude-opus-4-8 } > "${T:?}"
rm -f -- "${LOG:?}"
IN=CLOSED; hook; expect 'stdin 已關閉 → WARN' "$BADIN"
is 'WARN 也記一行 log' 1 "$(grep -c " $BADIN\$" "$LOG")"
is 'WARN 是合法 JSON' 'systemMessage model-downgrade-nudge' "$(json)"
G='"session_id":"s-in"' P='"transcript_path":"'$T'"'
for IN in '' ' ' garbage '{' '[]' null '"x"' "{$G,$P} x" "{$G,$P}{$G,$P}" \
  "{$P}" "{$G}" "{\"session_id\":5,$P}" "{\"session_id\":\"\",$P}" "{\"session_id\":[\"a\"],$P}" \
  "{$G,\"transcript_path\":\"\"}" "{$G,\"transcript_path\":[\"/x\"]}" "{$G,\"transcript_path\":\"rel/x\"}"; do
  hook; expect "輸入 ${IN//$ROOT/…} → WARN" "$BADIN"
done
before=$(print -rl -- "$STATE"/*(ND))
for s in a/b ../x 'a b' a.b 'a\nb' 'a\n' '$(touch pwned)' - ${(l:129::a:)}; do
  input "$s"; hook; hook; expect "session_id 不合白名單（${s[1,20]}）→ 每次都提醒" "$N58"
done
is '不合白名單的 session_id 沒有寫狀態檔' "$before" "$(print -rl -- "$STATE"/*(ND))"
is 'log 裡不出現不合白名單的 session_id' 18 "$(grep -c ' sid=- from=claude-opus-5 to=claude-opus-4-8 nudged$' "$LOG")"
is 'log 沒有多出來的行' '' "$(grep -vE '^[0-9-]{10} [0-9:]{8} (WARN |sid=- )' "$LOG")"
long=${(l:128::a:)}
check 'session_id 128 字元 → 提醒' $long "$N58"; check 'session_id 128 字元 → 可去重' $long ''

print -- '--- transcript 檔案 ---'
input s-none "$ROOT/none.jsonl"; hook; expect 'transcript 不存在屬正常 → 無輸出' ''
input s-dir "$ROOT/cwd"; hook; expect 'transcript 是目錄 → WARN' "$BADTR"
input s-under "$T/x"; hook; expect 'transcript 的上層是一般檔 → WARN' "$BADTR"
mkfifo "$ROOT/fifo"; input s-fifo "$ROOT/fifo"; hook; expect 'transcript 是 FIFO → WARN，不卡住' "$BADTR"
if (( EUID )); then
  cat "$T" > "${ROOT:?}/noread"; chmod 000 "$ROOT/noread"
  input s-noread "$ROOT/noread"; hook; expect 'transcript 沒有讀取權限 → WARN' "$BADTR"
else
  print -- '  略過：以 root 執行，無法造出沒有讀取權限的檔'
fi
cat "$T" > "$HOME/t.jsonl"
input s-tilde '~/t.jsonl'; hook; expect '~/ 開頭的路徑會展開' "$N58"
cat "$T" > "${ROOT:?}/"$'-a b\n$(touch pwned)*'
input s-odd "$ROOT/"'-a b\n$(touch pwned)*'; hook; expect '路徑含換行、空白、$( ) 仍正確讀取' "$N58"

# 以 \u 跳脫寫的路徑才測得出編碼錯誤：直接寫中文的，用 Latin-1 解碼再編碼會還原成原本的位元組
# 不靠系統裝了哪些語系：python3 前面插一支包裝，在 hook 給的選項之後補上 -X utf8=0。重複時第一個有效，
#   所以 hook 有給 -X utf8 就照它的，沒給就關掉 UTF-8 模式，加上 LC_ALL=C，檔名編碼會是 ASCII
# macOS 的檔名編碼固定是 UTF-8，讀中文路徑一定成功，所以包裝另外記下 UTF-8 模式有沒有開（1 / 0）
cat "$T" > "${ROOT:?}/中文"
d=$(tools noutf8 python3 mkdir); real=$(whence -p python3)
print -r -- '#!/bin/sh
o=
while [ $# -gt 0 ] && [ "$1" != -c ]; do o="$o $1"; shift; done
'${(qq)real}' $o -X utf8=0 -c "import sys; print(sys.flags.utf8_mode)" < /dev/null >> '${(qq)ROOT}'/utf8mode
exec '${(qq)real}' $o -X utf8=0 "$@"' > "${d:?}/python3"
LC_ALL=C "$d/python3" -I -c ''
is '（對照）沒有給 -X utf8 時，包裝確實關掉 UTF-8 模式' 0 "$(cat "$ROOT/utf8mode")"
: > "${ROOT:?}/utf8mode"
input s-utf8 "$ROOT/中文"; hook LC_ALL=C PATH="$d"; expect '語系不是 UTF-8 時，中文路徑仍正確讀取' "$N58"
input s-utf8u "$ROOT/"'\u4e2d\u6587'; hook LC_ALL=C PATH="$d"; expect '語系不是 UTF-8 時，以 \u 跳脫的中文路徑仍正確讀取' "$N58"
is 'hook 兩次都開了 UTF-8 模式' $'1\n1' "$(cat "$ROOT/utf8mode")"

print -- '--- CC_LOG_DIR ---'
input s-nolog
for v in '' rel/logs; do
  hook "CC_LOG_DIR=$v"; hook "CC_LOG_DIR=$v"
  expect "CC_LOG_DIR=「$v」→ 每次都提醒" "$N58"
done
hook -u CC_LOG_DIR; expect 'CC_LOG_DIR 未設 → 照樣提醒' "$N58"
IN=x; hook -u CC_LOG_DIR; expect 'CC_LOG_DIR 未設時 WARN 照印' "$BADIN"
input s-nolog; : > "${ROOT:?}/file"
hook CC_LOG_DIR="$ROOT/file/logs"; expect 'log 目錄建不出來 → 照樣提醒，錯誤不外漏' "$N58"
IN=x; hook CC_LOG_DIR="$ROOT/file/logs"; expect 'log 目錄建不出來時 WARN 照印' "$BADIN"
input s-ro; mkdir -p -- "$ROOT/l2/model-downgrade-nudge/s-ro" "$ROOT/l2/model-downgrade-nudge.log"
hook CC_LOG_DIR="$ROOT/l2"; expect '狀態檔與 log 的位置被目錄占用 → 照樣提醒' "$N58"
mkdir -p -- "$ROOT/l3/model-downgrade-nudge"; mkfifo "$ROOT/l3/model-downgrade-nudge/s-ro" "$ROOT/l3/model-downgrade-nudge.log"
hook CC_LOG_DIR="$ROOT/l3"; expect '狀態檔與 log 是 FIFO → 照樣提醒，不卡住' "$N58"

# symlink：不透過它寫到別處，提醒照常
for k in old dangling; do
  d=$ROOT/lnlog-$k; mkdir -- "$d"; [[ $k == old ]] && print keep > "${d:?}.target"
  ln -s "$d.target" "$d/model-downgrade-nudge.log"
  input s-lnlog; hook CC_LOG_DIR="$d"; expect "log 是 symlink（$k）→ 照樣提醒" "$N58"
  if [[ $k == old ]]; then is 'log 的連結目標內容不變' keep "$(cat "$d.target")"
  else is 'log 的懸空目標沒有被建立' 1 "$([[ -e $d.target ]]; print $?)"; fi
done
for k in old same dangling; do
  d=$ROOT/lnstate-$k; mkdir -p -- "$d/model-downgrade-nudge"
  [[ $k == old ]] && print keep > "${d:?}.target"; [[ $k == same ]] && print -r -- claude-opus-4-8 > "${d:?}.target"
  ln -s "$d.target" "$d/model-downgrade-nudge/s-lnstate"
  input s-lnstate; hook CC_LOG_DIR="$d"; expect "狀態檔是 symlink（$k）→ 照樣提醒" "$N58"
  hook CC_LOG_DIR="$d"; expect "狀態檔是 symlink（$k）→ 不去重" "$N58"
  case $k in
    old) is '狀態檔的連結目標內容不變' keep "$(cat "$d.target")" ;;
    same) is '狀態檔的連結目標（內容像已提醒過）不變' claude-opus-4-8 "$(cat "$d.target")" ;;
    dangling) is '狀態檔的懸空目標沒有被建立' 1 "$([[ -e $d.target ]]; print $?)" ;;
  esac
done
for k in empty marked dangling; do
  d=$ROOT/lndir-$k; mkdir -- "$d"; [[ $k != dangling ]] && mkdir -- "$d.target"
  [[ $k == marked ]] && print -r -- claude-opus-4-8 > "${d:?}.target/s-lndir"
  ln -s "$d.target" "$d/model-downgrade-nudge"
  input s-lndir; hook CC_LOG_DIR="$d"; expect "狀態目錄是 symlink（$k）→ 照樣提醒" "$N58"
  hook CC_LOG_DIR="$d"; expect "狀態目錄是 symlink（$k）→ 不去重" "$N58"
  case $k in
    empty) is '狀態目錄的連結目標沒有新檔' '' "$(print -rl -- "$d.target"/*(ND))" ;;
    marked) is '狀態目錄的連結目標內容不變' claude-opus-4-8 "$(cat "$d.target/s-lndir")" ;;
    dangling) is '狀態目錄的懸空目標沒有被建立' 1 "$([[ -e $d.target ]]; print $?)" ;;
  esac
done
mkdir -- "$ROOT/real-logs"; ln -s "$ROOT/real-logs" "$ROOT/ln-logs"
input s-lnroot; hook CC_LOG_DIR="$ROOT/ln-logs"; expect 'CC_LOG_DIR 本身是 symlink → 提醒' "$N58"
is 'CC_LOG_DIR 本身是 symlink → 狀態檔與 log 照常寫' '1 1' "$(grep -c . "$ROOT/real-logs/model-downgrade-nudge/s-lnroot") $(grep -c ' sid=s-lnroot ' "$ROOT/real-logs/model-downgrade-nudge.log")"

# mkdir 前面插一支會留下紀錄的包裝：不該寫檔時連建目錄都不可以嘗試
d=$(tools spymkdir python3 mkdir); real=$(whence -p mkdir)
print -r -- "#!/bin/sh"$'\n'"echo x >> '$ROOT/mkdir.log'; exec '$real' \"\$@\"" > "${d:?}/mkdir"
for v in '' rel/logs; do
  input s-nolog; hook "CC_LOG_DIR=$v" PATH="$d"; IN=x; hook "CC_LOG_DIR=$v" PATH="$d"
done
is 'CC_LOG_DIR 不能用時沒有嘗試建目錄' 1 "$([[ -e $ROOT/mkdir.log ]]; print $?)"
IN=x; hook CC_LOG_DIR="$ROOT/l4/new" PATH="$d"
is 'log 目錄還不存在時會建立，WARN 也記得到' '1 0' "$(grep -c WARN "$ROOT/l4/new/model-downgrade-nudge.log") $([[ -e $ROOT/mkdir.log ]]; print $?)"

print -- '--- 執行環境 ---'
d=$(tools nopy mkdir); check '缺 python3 → WARN' s-nopy "$NOTOOL" PATH="$d"
is '缺指令也記 log' 1 "$(grep -c " $NOTOOL\$" "$LOG")"
d=$(tools min python3 mkdir); check '只有 python3、mkdir（沒有 jq）也能運作' s-min "$N58" PATH="$d"
is '只有 python3、mkdir 也能寫狀態檔' claude-opus-4-8 "$(cat "$STATE/s-min")"
print -r -- $'#!/bin/sh\necho s-badpy claude-opus-5 claude-opus-4-8\nexit 1' > "${d:?}/python3"
check 'python3 中途失敗 → WARN' s-badpy "$BADIN" PATH="$d"
sed 's/exit 1/exit 3/' "$d/python3" > "${d:?}/py3"; cat "$d/py3" > "${d:?}/python3"
check 'python3 以結束碼 3 結束 → transcript 的 WARN' s-badpy "$BADTR" PATH="$d"
print -r -- 'print NOISE; PATH=/nonexistent; exit 7' > "$HOME/.zshenv"
check '.zshenv 會搗亂 → 不受影響' s-zshenv "$N58"
rm -- "${HOME:?}/.zshenv"
check 'here-document 的暫存位置不可寫 → 不受影響' s-tmp "$N58" TMPPREFIX=/nonexistent/x
print -r -- 'raise SystemExit(0)' > "${ROOT:?}/cwd/json.py"
check '目前目錄與 PYTHONPATH 有假的 json.py → 不受影響' s-pypath "$N58" PYTHONPATH="$ROOT/cwd"
rm -- "${ROOT:?}/cwd/json.py"
# python3 前面插一支記下環境的包裝，確認同名變數沒有被改寫後傳給子程式
d=$(tools spy python3 mkdir); real=$(whence -p python3)
print -r -- "#!/bin/sh"$'\n'"/usr/bin/env >> '$ROOT/env'; exec '$real' \"\$@\"" > "${d:?}/python3"
names=(dir state line value opus found sid orig cur code now)
check '呼叫者匯出同名變數（含很大的值）→ 不受影響' s-env "$N58" \
  PATH="$d" ${^names}=ORIG "input=${(l:100000::x:)}" IFS=- LANG=xx LC_ALL=C GREP_OPTIONS=-v
is '子程式的環境裡沒有被改寫的同名變數' '' "$(grep -E "^(${(j:|:)names})=" "$ROOT/env" | grep -v '=ORIG$')"
is '（上一項確實有記到環境）' 0 "$(grep -q '^LANG=xx$' "$ROOT/env"; print $?)"

print -- '--- 沒有多寫檔案 ---'
is 'HOME、暫存目錄、工作目錄都沒有多出檔案' 't.jsonl' "$(print -r -- "$HOME"/*(ND:t) "$TMPDIR"/*(ND) "$ROOT"/cwd/*(ND))"

print -- "通過 $PASS，失敗 $FAIL"
(( FAIL == 0 ))
