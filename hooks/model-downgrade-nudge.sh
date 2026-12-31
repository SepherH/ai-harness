#!/bin/zsh -f
# model-downgrade-nudge —— Stop hook：Claude Code 曾因安全機制把 Opus 換成別的模型、
#   而目前回覆的模型仍不是原本那個時，提醒使用者可以換回
# 契約：
#   - 一律 exit 0，只印 systemMessage，不擋、不讓對話繼續，也不會自己切換模型
#   - 自身故障印一行 {"systemMessage":"model-downgrade-nudge：WARN …"}（固定字串）
#   - 只寫 CC_LOG_DIR 之下；它未設、不是絕對路徑，或載入不了 zsh/system、zsh/stat 時完全不寫檔，
#     提醒照常但每次都會重複
#   - stdin 與 transcript 的內容都不可信：驗證過的 session_id 與模型名才會進檔名、log 與訊息
# 用法與限制見 model-downgrade-nudge.md

# 開檔並把描述子放進呼叫者的 fd；$@ 是 sysopen 的選項與路徑。不是一般檔就回傳失敗
# 先檢查再開檔，中間仍可能被換掉，所以由開檔本身拒絕 symlink（呼叫者要給 nofollow），類型則查開好的描述子
# nonblock 也要給：開到 FIFO 時才不會等另一端而卡住
# 路徑只能給純 ASCII（呼叫者先進入目錄再給相對路徑）：zsh 5.9 的 sysopen 遇到含某些非 ASCII 位元組的路徑會開錯
# 開好的都不必關：呼叫者都是子 shell，用完隨即結束
_mdn_open() {
  local -a mode
  sysopen -u fd "$@" || return
  zstat -s -A mode -f $fd +mode && [[ $mode == -* ]]
}

# 失敗訊息全部丟掉：寫檔失敗不影響判定與輸出。用子 shell，換目錄才不影響後面的步驟
_mdn_log() (
  local fd now='%D{%Y-%m-%d %H:%M:%S}'
  [[ -n $dir ]] && mkdir -p -- "$dir" || return
  cd -qP -- "$dir" || return
  _mdn_open -a -o creat,nofollow,nonblock -- ./model-downgrade-nudge.log || return
  print -r -u $fd -- "${(%)now} $1"
) 2>/dev/null

_mdn_warn() {
  print -r -- '{"systemMessage":"model-downgrade-nudge：WARN '"$1"'"}'
  _mdn_log "WARN $1"
}

# 進入狀態目錄，之後用相對路徑開檔：nofollow 只管路徑的最後一層，進去之後目錄再被換掉也不受影響
# 進到的目錄要與那個位置上的項目本身（-L：不跟隨 symlink）是同一個；是 symlink 就不會相同
_mdn_enter() {
  local -a here item
  mkdir -p -- "$dir/model-downgrade-nudge"
  cd -qP -- "$dir/model-downgrade-nudge" || return
  zstat -A here . && zstat -L -A item -- "$dir/model-downgrade-nudge" || return
  # 前兩項是裝置與 inode 編號
  [[ "$here[1,2]" == "$item[1,2]" ]]
}

# 狀態檔每行一個已提醒過的模型；讀不到就當成沒有提醒過
# 沒找到時，line 留下檔尾沒有換行的那一行（有換行則為空）
_mdn_seen() {
  local fd
  _mdn_open -r -o nofollow,nonblock -- "./${sid:?}" || return
  while IFS= read -r -u $fd line; do
    [[ $line == "$cur" ]] && break
  done
  [[ $line == "$cur" ]]
}

_mdn_mark() {
  local fd
  # -r：讀不到的檔不寫，以免每次都多一行
  _mdn_open -r -a -o creat,nofollow,nonblock -- "./${sid:?}" || return
  # 檔尾沒有換行時先補上，以免兩個模型名黏成一行
  print -r -u $fd -- ${line:+$'\n'}"$cur"
}

# 已提醒過就回傳 0，否則記下這次並回傳 1。用子 shell，換目錄才不影響後面的步驟
_mdn_dedup() (
  _mdn_enter || exit 1
  _mdn_seen && exit 0
  _mdn_mark
  exit 1
) 2>/dev/null

_mdn() {
  emulate -L zsh
  umask 077
  local dir= line= found sid orig cur code

  # 只載入用到的指令：整個 zsh/system 還會建立參數，環境裡有同名變數時會載入失敗
  if [[ ${CC_LOG_DIR:-} == /* ]] && zmodload -F zsh/system b:sysopen && zmodload -F zsh/stat b:zstat; then
    dir=$CC_LOG_DIR
  fi 2>/dev/null

  if ! whence -p python3 >/dev/null; then
    _mdn_warn '缺少 python3 指令，未檢查模型'
    return
  fi

  # 要提醒時印「session_id 原模型 目前模型」，不需提醒時不印；結束碼 3 = transcript 讀取失敗
  # -X utf8：語系不是 UTF-8 時也能處理中文路徑。用 -c 而不用 here-document：後者會在 CC_LOG_DIR 以外寫暫存檔
  code='
import json, os, re, stat, sys

def name(value, prefix):
    # 去掉 [1m] 之類的後綴；不是預期的模型名就回空字串
    value = value.split("[", 1)[0] if isinstance(value, str) else ""
    return value if re.fullmatch(prefix + "[A-Za-z0-9._@:-]{1,80}", value) else ""

def bare(value):
    # 同一個模型的名稱可帶或不帶結尾日期（-YYYYMMDD 或 @YYYYMMDD），比對前去掉
    return re.sub("[-@][0-9]{8}$", "", value)

data = json.load(sys.stdin)
sid, path = data["session_id"], os.path.expanduser(data["transcript_path"])
if not sid or not path.startswith("/"):
    sys.exit(1)
if not re.fullmatch("[A-Za-z0-9_-]{1,128}", sid):
    sid = "-"
orig = cur = ""
try:
    try:
        mode = os.stat(path).st_mode
        if not stat.S_ISREG(mode):
            sys.exit(3)
        # 查完到開檔之間仍可能被換掉：O_NONBLOCK 才不會等 FIFO 的寫入者而卡住，類型再由開好的描述子確認
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    except FileNotFoundError:
        # 非同步寫入，也可以設定成不寫，所以不存在屬正常；但懸空的 symlink 不算不存在
        sys.exit(3 if os.path.islink(path) else 0)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        sys.exit(3)
    with open(fd, errors="replace") as lines:
        for line in lines:
            try:
                entry = json.loads(line)
            except (ValueError, RecursionError):
                continue
            if not isinstance(entry, dict) or entry.get("isSidechain") is True:
                continue
            if entry.get("type") == "system" and entry.get("subtype") == "model_refusal_fallback":
                value = entry.get("originalModel")
                opus = name(value, "claude-opus-")
                if opus or name(value, "claude-"):  # 缺欄位或不是模型名的事件略過
                    orig = opus  # 從其他模型換走時清空：更早的 Opus 事件已不適用
            elif entry.get("type") == "assistant" and isinstance(entry.get("message"), dict):
                cur = entry["message"].get("model") or cur
except Exception:
    sys.exit(3)
cur = name(cur, "claude-")
if orig and cur and bare(cur) != bare(orig):  # orig 是空字串 = 沒有要提醒的事件
    print(sid, orig, cur)
'
  found=$(python3 -I -X utf8 -c "$code" 2>/dev/null)
  case $? in
    0) ;;
    3) _mdn_warn 'transcript 讀取失敗，未檢查模型'; return ;;
    *) _mdn_warn '輸入不是合法 JSON、session_id 或 transcript_path 不正確，或 python3 執行失敗，未檢查模型'; return ;;
  esac
  [[ -n $found ]] || return
  sid=${found%% *} cur=${found##* }
  orig=${${found#* }% *}

  # 狀態目錄或狀態檔是 symlink 時當成沒有狀態可用：不讀也不寫
  [[ -n $dir && $sid != - ]] && _mdn_dedup && return
  print -r -- '{"systemMessage":"model-downgrade-nudge：本 session 曾因安全機制從 '$orig' 換走，目前回覆的模型是 '$cur'。要換回可輸入 /model '$orig'"}'
  _mdn_log "sid=$sid from=$orig to=$cur nudged"
}

_mdn
exit 0
