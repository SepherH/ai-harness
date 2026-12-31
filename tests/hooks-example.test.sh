#!/usr/bin/env bash
# 檢查 hooks/settings.example.json 的格式，並以空的 stdin 實跑裡面列出的每一支 hook。
# 再核對 hooks/*.sh（不含 *.test.sh）、範例與 README「選用 hooks」的表格三者一致，以及 README 寫的範例 timeout。
# README 表格的每一支 hook 只能列一次（事件不同也算重複），且要有同名的 .md：只看是不是一般檔，不看內容。
# README 舉例「缺少它需要的 `<工具>`」時，至少要有一支 hook 的程式（不含整行註解）用到該工具；只比對名稱，不驗證缺少時真的會印 WARN。
# 檢查對象全由這些檔推導：移除某支 hook（刪檔、刪區塊並刪 README 那一列）後，本測試不用改。需要 jq。
# matcher 的比對依據是各 hook 檔頭前三行的「<事件> hook（matcher <完整 matcher>）」；檔頭與範例寫成同一個錯值時抓不到。
root=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) || exit 1
json=$root/hooks/settings.example.json
pass=0 fail=0

ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }
check() { local msg=$1; shift; if "$@"; then ok; else bad "$msg"; fi; }
# shellcheck disable=SC2317  # 經由 check 間接呼叫
is_msg() { jq -es 'length == 1 and (.[0].systemMessage | type == "string")' <<<"$1" >/dev/null 2>&1; }
# shellcheck disable=SC2317  # 經由 check 間接呼叫
is_file() { [ -f "$1" ] && [ ! -L "$1" ]; }
finish() { printf 'PASS=%s FAIL=%s\n' "$pass" "$fail"; [ "$fail" -eq 0 ]; exit; }

command -v jq >/dev/null || { bad '找不到 jq，無法檢查'; finish; }
tmp=$(mktemp -d) || { bad '無法建立暫存目錄'; finish; }
trap 'rm -rf "${tmp:?}"' EXIT
export HOME="$tmp/home dir" CC_LOG_DIR="$tmp/log dir"
if ! { mkdir "$HOME" "$CC_LOG_DIR" && ln -s "$root" "$HOME/ai-harness" && cd "$tmp"; }; then
  bad '無法準備暫存 HOME'; finish
fi

[ -f "$json" ] || { bad "$json 不存在"; finish; }
jq -es 'length == 1' "$json" >/dev/null 2>&1 || { bad 'settings.example.json 不是合法 JSON'; finish; }
ok

# 每行：ok|bad <tab> 訊息；或 run <tab> 事件 <tab> matcher 的 JSON <tab> command（command 格式正確的才有）
# timeout 單位是秒。下限 10：約 1 MB 的輸入要跑好幾秒，太短會在檢查完之前被中止，而且沒有任何警告；
# 上限 60：hook 卡住時 Claude 會停下來等，最多等一分鐘，也擋得住誤用毫秒。
# jq 比大小時 null、布林 < 數字 < 字串、陣列、物件，所以限定上下限就會排除所有非數字。
# 欄位只准這三個：async 會讓 hook 在背景跑而擋不下操作，if 之類的欄位會讓它少觸發。
# shellcheck disable=SC2016
prog='
def t(cond; msg): (if cond then "ok" else "bad" end) + "\t" + msg;
def file: tostring | (capture("\\A\"\\$HOME/ai-harness/hooks/(?<f>[A-Za-z0-9._-]+)\"\\z") | .f) // null;
t(keys == ["hooks"]; "頂層應只有 hooks 鍵，實際為 \(keys | tojson)"),
( [.hooks | to_entries[] | .key as $ev | .value | to_entries[]
   | {ev: $ev, block: .value, cmds: [.value.hooks[]?.command], at: "\($ev)[\(.key)]"}] as $all
| t($all | length > 0; "應至少列出一支 hook"),
  ( [$all[].cmds[]] | group_by(.)[] | t(length == 1; "\(.[0] | file // tojson)：同一支 hook 重複列出 \(length) 次") ),
  ( $all[] | .ev as $ev | .block as $b
  | "\(.at) \([.cmds[] | file // tojson] | join("、"))：" as $who
  | t($b.hooks | length == 1; $who + "每個區塊應恰好一個 hook，實際 \($b.hooks | length) 個"),
    ( if $ev == "Stop" then t($b | has("matcher") | not; $who + "Stop 不支援 matcher，不應寫")
      elif $ev == "PreToolUse" or $ev == "PostToolUse" then
        t($b.matcher | type == "string" and test("\\S"); $who + "\($ev) 應有非空的 matcher")
      else empty end ),
    ( $b.hooks[]? | (.command | file) as $f
    | t(.type == "command"; $who + "type 應為 command，實際為 \(.type | tojson)"),
      t($f != null; $who + "command 應為 \"$HOME/ai-harness/hooks/<檔>\"（含雙引號），實際為 \(.command | tojson)"),
      t(.timeout >= 10 and .timeout <= 60; $who + "timeout 應為 10 到 60 的數字（秒），實際為 \(.timeout | tojson)"),
      t(keys - ["command", "timeout", "type"] == []; $who + "只應有 type、command、timeout，實際為 \(keys | tojson)"),
      (if $f then "run\t\($ev)\t\($b.matcher | tojson)\t\(.command)" else empty end) ) ) )'
lines=$(jq -r "$prog" "$json" 2>"$tmp/err") || bad "settings.example.json 結構不符：$(cat "$tmp/err")"

listed=$'\n'   # 範例列出的 hook，每行「檔名 事件」
while IFS=$'\t' read -r kind a matcher cmd; do
  case $kind in
    ok) ok ;;
    bad) bad "$a" ;;
    run)
      name=${cmd##*/}; name=${name%\"}
      f=$root/hooks/$name
      listed+="$name $a"$'\n'
      if [ ! -f "$f" ] || [ -L "$f" ]; then bad "$name：hooks/ 下沒有這個檔，或不是一般檔"; continue; fi
      ok
      head3=$(head -n 3 "$f")
      check "$name：檔頭前三行沒有「$a hook」，可能掛錯事件" grep -qwF "$a hook" <<<"$head3"
      case $a in PreToolUse | PostToolUse)
        if [[ $head3 == *"$a hook（matcher "*"）"* ]]; then
          want=${head3#*"$a hook（matcher "}
          want=$(jq -n --arg m "${want%%）*}" '$m')
          check "${name}：matcher 應與檔頭寫的 ${want} 完全相同，實際為 ${matcher}" [ "$matcher" = "$want" ]
        else
          bad "${name}：檔頭前三行沒有「${a} hook（matcher <完整 matcher>）」，無法比對 matcher"
        fi ;;
      esac
      if [ ! -x "$f" ]; then bad "$name：不可執行"; continue; fi
      ok
      out=$(sh -c "$cmd" </dev/null 2>"$tmp/err"); rc=$?
      check "$name：stdin 為空時 rc 應為 0，實際 $rc：$(head -n 3 "$tmp/err")" [ "$rc" -eq 0 ]
      check "$name：stdin 為空時 stdout 應是含字串 systemMessage 的 JSON，實際為「${out:0:200}」" is_msg "$out" ;;
  esac
done <<<"$lines"

# README 表格：前兩行是標題與分隔線，其餘每列都要讀得懂，讀不懂就算失敗，不略過
# 從 | 開頭（可縮排）的行起、到空白行為止都算表格：接在表格後、省略開頭 | 的行也會顯示成一列
# 限制：整張表都省略開頭 | 時認不得，裡面的列不會檢查
section=$(awk '/^## /{on = ($0 == "## 選用 hooks")} on' "$root/README.md")
# shellcheck disable=SC2016  # 反引號是表格的字面字元
row_re='^\| `([A-Za-z0-9._-]+)` \| ([A-Za-z]+) \| .*[^ ].* \|$'
rows=$'\n'
while IFS= read -r line; do
  if [[ ! $line =~ $row_re ]]; then bad "README 表格有讀不懂的列：「${line}」"; continue; fi
  name=${BASH_REMATCH[1]} ev=${BASH_REMATCH[2]}
  check "README 表格重複列出 ${name}，每支只能有一列" [ "${rows#*$'\n'"$name"$'\n'}" = "$rows" ]
  rows+="$name"$'\n'
  check "README 表格列了 ${name}，但 hooks/ 下沒有這個檔" [ -f "$root/hooks/$name" ]
  doc=${name%.*}.md
  check "${name}：hooks/ 下沒有同名說明檔 ${doc}，或不是一般檔" is_file "$root/hooks/$doc"
  check "README 表格寫 ${name} 的事件是 ${ev}，範例沒有這個組合" [ "${listed#*$'\n'"$name $ev"$'\n'}" != "$listed" ]
done < <(awk '/^[ \t]*$/{on = 0} /^[ \t]*\|/{on = 1} on' <<<"$section" | tail -n +3)

code=   # 各支 hook 去掉整行註解後的程式
for f in "$root"/hooks/*.sh; do
  name=${f##*/}
  case $name in *.test.sh) continue ;; esac
  check "${name}：settings.example.json 沒有列出" [ "${listed#*$'\n'"$name "}" != "$listed" ]
  check "${name}：README 表格沒有列出" [ "${rows#*$'\n'"$name"$'\n'}" != "$rows" ]
  code+=$(grep -v '^[[:space:]]*#' "$f")$'\n'
done

# README 舉例的工具要真的有 hook 用到；找不到這句也算失敗
# shellcheck disable=SC2016  # 反引號是字面字元
tools=$(grep -oE '缺少它需要的 `[^`]+`' <<<"$section") || bad 'README 應舉例 hook 出錯的情況：「缺少它需要的 `<工具>`」'
while IFS='`' read -r _ tool _; do
  [ -n "$tool" ] || continue
  check "README 舉例缺少 ${tool}，但沒有任何 hook 用到它" grep -qwF -- "$tool" <<<"$code"
done <<<"$tools"

# README 要說明逾時不會有 WARN，寫的秒數要等於範例每一支的 timeout
want=$(jq -r '[.hooks[][].hooks[].timeout] | unique | map(tostring) | join("、")' "$json" 2>/dev/null)
check "README 應說明逾時（範例為 ${want} 秒）會被中止且不會有 WARN" \
  grep -qF "執行超過設定的 \`timeout\`（範例為 ${want} 秒）會被 Claude Code 中止，這時不會有 WARN，操作照常放行" <<<"$section"
finish
