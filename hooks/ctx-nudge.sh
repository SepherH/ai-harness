#!/bin/zsh -f
# ctx-nudge —— Stop hook：主對話的 context 用量超過門檻時，提醒使用者整理或換新 session
# 契約：
#   - 一律 exit 0（載入不了 zsh/system 時可能卡住的例外見 ctx-nudge.md），只印 systemMessage，不擋、不讓對話繼續
#   - 自身故障印一行 {"systemMessage":"ctx-nudge：WARN …"}（固定字串，不靠 jq 產生）
#   - 只寫 CC_LOG_DIR 之下；它未設、不是絕對路徑，或載入不了 zsh/system 時完全不寫檔，提醒照常但每次都會重複
#   - stdin 與 transcript 的內容都不可信：驗證過的 session_id 與整數才會進檔名、log 與訊息
# 用法與限制見 ctx-nudge.md

# 失敗訊息全部丟掉：寫檔失敗不影響判定與輸出
# 寫檔用 sysopen 的 nofollow，由開檔本身拒絕 symlink：先檢查再開，中間仍可能被換成 symlink
# 只載入 sysopen：整個模組還會建立參數，環境裡有同名變數時會載入失敗
# sysopen 的路徑只能給純 ASCII：zsh 5.9 遇到部分非 ASCII 位元組會開錯，所以先進入目錄再給相對路徑
# 這兩個寫檔函式用子 shell：換目錄不影響後面的步驟，描述子也隨它結束而關閉
_ctx_nudge_log() (
  local fd now='%D{%Y-%m-%d %H:%M:%S}'
  [[ -n $dir ]] && zmodload -F zsh/system b:sysopen && mkdir -p -- "$dir" && cd -qP -- "$dir" || return
  # 不是一般檔（例如 FIFO）就不寫。查完到開檔之間仍可能被換成 FIFO，所以開檔要加 nonblock，才不會等讀者而卡住
  [[ ! -e ./ctx-nudge.log || -f ./ctx-nudge.log ]] || return
  sysopen -a -o creat,nofollow,nonblock -u fd -- ./ctx-nudge.log || return
  print -r -u $fd -- "${(%)now} $1"
) 2>/dev/null

_ctx_nudge_warn() {
  print -r -- '{"systemMessage":"ctx-nudge：WARN '"$1"'"}'
  _ctx_nudge_log "WARN $1"
}

_ctx_nudge_mark() (
  local fd
  zmodload -F zsh/system b:sysopen && mkdir -p -- "${state:h}" && cd -qP -- "${state:h}" || return
  # nofollow 只管最後一層，所以目錄要再查一次。進去之後才查：查完再被換掉也不影響相對路徑
  [[ ! -h ${state:h} ]] || return
  # excl：已經有任何東西在那裡就不寫
  sysopen -w -o creat,excl,nofollow -u fd -- "./${sid:?}" || return
  print -r -u $fd -- "$ctx"
) 2>/dev/null

# transcript 是非同步寫入，也可以設定成不寫，所以不存在屬正常。但沒有權限進入上層目錄時，-e 也是假：
# 往上找最近一個存在的項目，它是進不去的目錄，或是連不到目標的 symlink，就不算「不存在」
# 只取前 4096 字元：更長的路徑不可能存在，逐層找又會很慢
_ctx_nudge_missing() {
  local p=${1[1,4096]}
  [[ ! -e $1 ]] || return
  while [[ ! -e $p && ! -h $p ]]; do p=${p:h}; done
  [[ -e $p && ( ! -d $p || -x $p ) ]]
}

_ctx_nudge() {
  emulate -L zsh
  setopt pipe_fail
  umask 077
  local dir= state= fields sid tp rel rfd= rc ctx limit=400000

  [[ ${CC_LOG_DIR:-} == /* ]] && dir=$CC_LOG_DIR
  [[ ${CTX_NUDGE_LIMIT:-} =~ '^[1-9][0-9]{0,14}$' ]] && limit=$CTX_NUDGE_LIMIT

  if ! whence -p jq >/dev/null || ! whence -p tail >/dev/null; then
    _ctx_nudge_warn '缺少 jq 或 tail 指令，未檢查 context 用量'
    return
  fi

  # HOME=/dev/null：jq 會自動載入 ~/.jq，裡面的定義可能蓋掉內建函式
  # 型別不對時 jq 自己會報錯。結尾補一個「.」：$( ) 會吃掉結尾換行，否則 "abc\n" 會被當成 "abc"
  fields=$(HOME=/dev/null jq -sj '
    if length == 1 then .[0] else error("input") end
    | if (.session_id | test("\\A[A-Za-z0-9_-]{1,128}\\z"))
        and (.transcript_path | test("\\A~?/"))
      then "\(.session_id) \(.transcript_path)."
      else error("fields") end' 2>/dev/null)
  if (( $? )); then
    _ctx_nudge_warn '輸入不是合法 JSON、session_id 或 transcript_path 不正確，或 jq 執行失敗，未檢查 context 用量'
    return
  fi
  sid=${fields%% *}
  tp=${${fields#* }%.}
  [[ $tp == '~'* ]] && tp=$HOME${tp#'~'}

  # 狀態目錄或狀態檔是 symlink 時當成沒有狀態可用：不讀也不寫
  if [[ -n $dir && ! -h $dir/ctx-nudge && ! -h $dir/ctx-nudge/$sid ]]; then
    state=$dir/ctx-nudge/$sid
    [[ -f $state ]] && return
  fi

  _ctx_nudge_missing "$tp" && return
  if [[ ! -f $tp || ! -r $tp ]]; then
    _ctx_nudge_warn 'transcript 不是可讀的一般檔，未檢查 context 用量'
    return
  fi

  # 查完到開檔之間仍可能被換成 FIFO：開檔加 nonblock 才不會等寫入者而卡住，開到的是不是一般檔再由描述子確認
  # /dev/fd/N 由 zsh 自己解析成描述子，不靠系統有沒有這個目錄
  # 目錄含非 ASCII 字元時，先進入目錄再給相對路徑（原因見 _ctx_nudge_log）；檔名本身含這種字元就沒有別的開法，只能略過
  # 載入不了 zsh/system 時只能讓 tail 直接開檔
  if zmodload -F zsh/system b:sysopen 2>/dev/null; then
    rel=$tp
    if [[ ${tp:t} == *[^[:ascii:]]* ]]; then
      _ctx_nudge_warn 'transcript 的檔名含非 ASCII 字元，未檢查 context 用量'
      return
    elif [[ $tp == *[^[:ascii:]]* ]]; then
      # 進不去時 rel 是空字串，開檔會失敗，由下面判斷原因
      cd -qP -- "${tp:h}" 2>/dev/null && rel=./${tp:t} || rel=
    fi
    sysopen -r -o nonblock -u rfd -- "$rel" 2>/dev/null
    rc=$?
    # 回到原目錄：PATH 可能含相對路徑
    [[ $rel == ./* ]] && cd -q -- "$OLDPWD" 2>/dev/null
    if (( rc )); then
      _ctx_nudge_missing "$tp" && return
    elif [[ ! -f /dev/fd/$rfd ]]; then
      exec {rfd}<&-
      rfd=
    fi
    if [[ -z $rfd ]]; then
      _ctx_nudge_warn 'transcript 不是可讀的一般檔，未檢查 context 用量'
      return
    fi
  fi

  # transcript 可能很大，只讀尾端 400 行；壞行略過。未超過門檻印 0
  ctx=$(if [[ -n $rfd ]]; then tail -n 400 <&$rfd; else tail -n 400 -- "$tp"; fi 2>/dev/null | HOME=/dev/null jq -Rrn --arg limit "$limit" '
    [inputs | fromjson? | objects
     | select(.type == "assistant" and .isSidechain != true) | .message | objects] | last
    | (.usage | objects) // {}
    | [.input_tokens, .cache_read_input_tokens, .cache_creation_input_tokens]
    | map(numbers) | (add // 0) | floor
    | if . > ($limit | tonumber) then . else 0 end' 2>/dev/null)
  rc=$?
  [[ -n $rfd ]] && exec {rfd}<&-
  if [[ $rc != 0 || ! $ctx =~ '^[0-9]{1,15}$' ]]; then
    _ctx_nudge_warn 'transcript 解析失敗，未檢查 context 用量'
    return
  fi
  [[ $ctx == 0 ]] && return

  [[ -n $state ]] && _ctx_nudge_mark
  print -r -- '{"systemMessage":"ctx-nudge：目前 context 約 '$ctx' token，已超過 '$limit'。建議用 /compact 壓縮，或把進度寫成筆記後開新 session"}'
  _ctx_nudge_log "sid=$sid ctx=$ctx limit=$limit nudged"
}

_ctx_nudge
exit 0
