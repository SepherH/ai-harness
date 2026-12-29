# harness：查看狀態、更新、移除連結

harness() {
  emulate -L zsh
  # Claude Code 的 shell snapshot 會濾掉單底線函式，缺了就重建
  (( ${+functions[_harness_links]} )) || snapshot_restore_helpers
  # snapshot 內沒有 _AI_HARNESS：補一個空的關聯陣列，否則下標會被當成算式（modules 是 zsh 內建參數）
  (( ${+_AI_HARNESS} )) || local -A _AI_HARNESS=(modules '此 shell 沒有載入記錄 ')
  local root=$AI_HARNESS_ROOT
  # 空值會讓 git -C 作用在目前所在的專案，update 可能合併到別人的 repo
  [[ -f $root/claude_start.sh ]] || { print -ru2 -- 'harness：找不到 ai-harness 的位置，請重新載入 claude_start.sh'; return 1 }
  case ${1:-help} in
    help) _harness_help ;;
    status) _harness_status ;;
    update) _harness_update ;;
    unlink) _harness_unlink ;;
    *)
      print -ru2 -- "harness：未知子指令 $1"
      _harness_help >&2
      return 2 ;;
  esac
}

_harness_help() {
  print -rl -- '用法：harness <子指令>' \
    '  help     列出用法' \
    '  status   repo、模組、連結、同名項目與缺少的工具' \
    '  update   抓取新 commit，確認後快轉更新' \
    '  unlink   移除指向本 repo 的 slash command 連結'
}

# 把 commands、agents 內指向本 repo 的連結放進呼叫端的 reply。
# 只看連結的直接目標：成員經由自己的連結間接指過來的，不算我們的。
_harness_links() {
  local kind dir link to
  reply=()
  for kind in commands agents; do
    dir=${CLAUDE_CONFIG_DIR:-$HOME/.claude}/$kind
    [[ -L $dir ]] && continue
    for link in $dir/*(ND@); do
      to=$(command readlink "$link")
      [[ $to == /* ]] || to=$dir/$to
      [[ ${to:h:A}/ == ${root:A}/* ]] && reply+=("$link")
    done
  done
}

# 成員環境若有 GIT_DIR 之類的變數，會蓋過 -C 而操作到別的 repo
_harness_git() {
  ( unset GIT_{DIR,WORK_TREE,INDEX_FILE,COMMON_DIR,NAMESPACE,OBJECT_DIRECTORY,ALTERNATE_OBJECT_DIRECTORIES,SHALLOW_FILE,GRAFT_FILE,REPLACE_REF_BASE}
    command git -C "$root" "$@" )
}

# 沒有自己的 .git 時（例如複製進 dotfiles repo），git 會往上找到外層的 repo
_harness_own_repo() {
  local top=$(_harness_git rev-parse --show-toplevel 2>/dev/null)
  [[ -n $top && $top -ef $root ]]
}

_harness_status() {
  local t
  local -a reply missing
  _harness_links
  for t in git python3 jq curl whois gitleaks shellcheck; do
    (( ${+commands[$t]} )) || missing+=($t)
  done
  print -r -- "repo：$root"
  print -r -- "commit：$(_harness_own_repo && _harness_git log -1 --format='%h %s' 2>/dev/null || print 無法取得)"
  print -r -- "已載入模組：${${_AI_HARNESS[modules]% }:-無}"
  print -r -- "已停用模組：${${_AI_HARNESS[disabled]% }:-無}"
  print -r -- "已連結指令：$#reply"
  print -r -- "因函式同名未載入的模組：${${_AI_HARNESS[conflict]% }:-無}"
  print -r -- "略過的同名 alias：${_AI_HARNESS[skipped]:-無}"
  print -r -- "略過的指令檔：${_AI_HARNESS[linkskip]:-無}"
  if (( ! $#missing )); then
    print -r -- '缺少的工具：無'
  elif [[ $CC_OS == macos ]]; then
    print -r -- "缺少的工具：$missing（安裝：brew install $missing）"
  else
    print -r -- "缺少的工具：$missing（安裝：sudo apt install $missing）"
  fi
}

_harness_update() {
  local new ans list
  _harness_own_repo || { print -ru2 -- "harness：$root 不是用 git clone 取得的，無法更新"; return 1 }
  _harness_git fetch --quiet || { print -ru2 -- 'harness：git fetch 失敗'; return 1 }
  # 固定住這次看到的 commit，確認後合併的就是列出的那些
  new=$(_harness_git rev-parse --verify --quiet '@{upstream}') ||
    { print -ru2 -- 'harness：目前分支沒有對應的遠端分支'; return 1 }
  list=$(_harness_git rev-list -n 1 HEAD..$new 2>/dev/null) || { print -ru2 -- 'harness：無法比對目前版本與遠端版本'; return 1 }
  if [[ -z $list ]]; then
    print -r -- '已是最新，沒有新的 commit'
    return 0
  fi
  print -r -- '新的 commit：'
  _harness_git --no-pager log --oneline HEAD..$new
  if [[ -n $(_harness_git status --porcelain --untracked-files=no) ]]; then
    print -ru2 -- 'harness：工作樹有未提交的改動，請先自行處理再更新'
    return 1
  fi
  if ! _harness_git merge-base --is-ancestor HEAD $new; then
    print -ru2 -- 'harness：本機有遠端沒有的 commit，無法快轉，請自行處理'
    return 1
  fi
  print -n -- '要更新嗎？[y/N] '
  read -r ans || ans=
  [[ -t 0 ]] || print
  [[ ${ans:l} == (y|yes) ]] || { print -r -- '未更新'; return 0 }
  _harness_git merge --ff-only --quiet $new ||
    { print -ru2 -- 'harness：快轉失敗，未更新'; return 1 }
  print -r -- '更新完成，請重開終端機'
}

_harness_unlink() {
  local link
  local -a reply
  _harness_links
  (( $#reply )) || { print -r -- '沒有指向本 repo 的連結'; return 0 }
  for link in $reply; do
    command rm -f -- "$link" && print -r -- "已移除 $link"
  done
  print -r -- '下次開終端機會再連回；不要的話，在 ~/.zshrc 的 source 那行之前加 export AI_HARNESS_LINK=0'
}
