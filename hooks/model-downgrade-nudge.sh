#!/bin/zsh -f
# model-downgrade-nudge —— Stop hook：Claude Code 曾因安全機制把 Opus 換成別的模型、
#   而目前回覆的模型仍不是原本那個時，提醒使用者可以換回
# 契約：
#   - 一律 exit 0，只印 systemMessage，不擋、不讓對話繼續，也不會自己切換模型
#   - 自身故障印一行 {"systemMessage":"model-downgrade-nudge：WARN …"}（固定字串）
#   - 只寫 CC_LOG_DIR 之下；它未設或不是絕對路徑時完全不寫檔，提醒照常但每次都會重複
#   - stdin 與 transcript 的內容都不可信：驗證過的 session_id 與模型名才會進檔名、log 與訊息
# 用法與限制見 model-downgrade-nudge.md

# 失敗訊息全部丟掉：寫檔失敗不影響判定與輸出
_mdn_log() {
  local now='%D{%Y-%m-%d %H:%M:%S}'
  [[ -n $dir ]] && mkdir -p -- "$dir" || return
  # symlink 不寫，以免寫到別處
  [[ ! -h $dir/model-downgrade-nudge.log ]] || return
  # 不是一般檔（例如 FIFO）就不寫，以免卡住
  [[ ! -e $dir/model-downgrade-nudge.log || -f $dir/model-downgrade-nudge.log ]] || return
  print -r -- "${(%)now} $1" >> "${dir:?}/model-downgrade-nudge.log"
} 2>/dev/null

_mdn_warn() {
  print -r -- '{"systemMessage":"model-downgrade-nudge：WARN '"$1"'"}'
  _mdn_log "WARN $1"
}

# 狀態檔每行一個已提醒過的模型；讀不到就當成沒有提醒過
# 沒找到時，line 留下檔尾沒有換行的那一行（有換行則為空）
_mdn_seen() {
  [[ -f $state ]] || return
  while IFS= read -r line; do
    [[ $line == "$cur" ]] && return
  done < "$state"
  [[ $line == "$cur" ]]
} 2>/dev/null

_mdn_mark() {
  mkdir -p -- "${state:h}" || return
  # 讀不到的檔不寫，以免每次都多一行
  [[ ! -e $state || -f $state && -r $state ]] || return
  # 檔尾沒有換行時先補上，以免兩個模型名黏成一行
  print -r -- ${line:+$'\n'}"$cur" >> "${state:?}"
} 2>/dev/null

_mdn() {
  emulate -L zsh
  umask 077
  local dir= state= line= found sid orig cur code

  [[ ${CC_LOG_DIR:-} == /* ]] && dir=$CC_LOG_DIR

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
    except FileNotFoundError:
        sys.exit(0)  # 非同步寫入，也可以設定成不寫，所以不存在屬正常
    if not stat.S_ISREG(mode):
        sys.exit(3)
    with open(path, errors="replace") as lines:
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
  if [[ -n $dir && $sid != - && ! -h $dir/model-downgrade-nudge && ! -h $dir/model-downgrade-nudge/$sid ]]; then
    state=$dir/model-downgrade-nudge/$sid
    _mdn_seen && return
    _mdn_mark
  fi
  print -r -- '{"systemMessage":"model-downgrade-nudge：本 session 曾因安全機制從 '$orig' 換走，目前回覆的模型是 '$cur'。要換回可輸入 /model '$orig'"}'
  _mdn_log "sid=$sid from=$orig to=$cur nudged"
}

_mdn
exit 0
