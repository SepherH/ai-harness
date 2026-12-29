# ai-harness 入口：在 ~/.zshrc 加一行 source <repo>/claude_start.sh（需 zsh 5.8 以上）
# 其他 shell 逐段解析，先 return 就讀不到後面的 zsh 語法；回 0 以免開著 set -e 的 shell 被關掉。
if [ -n "${BASH_VERSION-}" ] || [ -z "${ZSH_VERSION-}" ]; then
  \echo 'ai-harness：只支援 zsh，未載入' >&2
  return 0 2>/dev/null || exit 0
fi
# 模組必須在頂層 source（包進函式會讓它的 typeset 變成區域變數），所以不能靠 local_options，
# 改成手動存還原選項。這裡成員的 alias 仍有效，指令一律加反斜線。
_aih_opts="$(\builtin set +o)"
_aih_set='emulate zsh; setopt no_aliases unset no_err_exit no_err_return clobber interactive_comments'
\builtin eval "$_aih_set"
{
  typeset -gA _AI_HARNESS _aih_alias _aih_now; typeset -ga _aih_fn _aih_skip
  _aih_root=${${(%):-%x}:A:h}
  # 以「定義來源檔」分辨函式是誰的，重複 source 時不必另外記帳
  _aih_mods="${(b)_aih_root}/claude_start.d/*" _aih_mark=': ai-harness-functions'
  _aih_ours="($_aih_mods|${(b)_aih_root}/claude_start.local.sh)"
  _aih_warn() { print -ru2 -- "ai-harness：$1" }
  _aih_aliases() { # 目前全部 alias 收進 _aih_now，鍵為「種類:名稱」
    local t n; _aih_now=()
    for t in aliases galiases saliases; do for n in "${(@Pk)t}"; do _aih_now[$t:$n]=${${(P)t}[$n]}; done; done
  }
  () { # 環境變數
    local log=${XDG_STATE_HOME:-$HOME/.local/state}/claude-start
    # ROOT 是 repo 位置，HOME 是報告落點（成員可改到別處），兩者不可混用
    export AI_HARNESS_ROOT=$_aih_root AI_HARNESS_HOME=${AI_HARNESS_HOME:-$_aih_root} CC_OS=unknown
    [[ $OSTYPE == linux* ]] && CC_OS=linux; [[ $OSTYPE == darwin* ]] && CC_OS=macos log=$HOME/Library/Logs/claude-start
    export CC_LOG_DIR=${CC_LOG_DIR:-$log}
    [[ -d $CC_LOG_DIR ]] || command mkdir -p -- $CC_LOG_DIR 2>/dev/null || _aih_warn "無法建立記錄目錄 $CC_LOG_DIR"
    # 接在最後：同名執行檔以成員原有的為準
    [[ -d $_aih_root/bin ]] && (( ! ${path[(Ie)$_aih_root/bin]} )) && path+=("$_aih_root/bin")
  }
  () { # 記下成員既有的函式與 alias，扣掉前一次由本入口定義的
    local k text=${functions[snapshot_restore_helpers]-}; local -a own=(${(k)functions_source[(R)$_aih_ours]})
    # Claude Code 的 snapshot 還原的函式，來源都變成 snapshot 檔，改用內附的名單認出自己的。
    # 沒有 _AI_HARNESS 才是這種 shell；單底線的不會存進 snapshot，存在就是重建出來的
    [[ -z ${_AI_HARNESS[root]-} && $text == *$_aih_mark* ]] && for k in ${(Q)${(z)${${text#*$_aih_mark}%%$'\n'*}}}; do
      [[ $k == _[^_]* || ${functions_source[$k]-} == "${functions_source[snapshot_restore_helpers]}" ]] && own+=("$k")
    done
    _aih_fn=(${(k)functions}) _aih_fn=(${_aih_fn:|own}) _aih_alias=() _aih_skip=(); _aih_aliases
    for k in "${(@k)_aih_now}"; do [[ ${_AI_HARNESS[$k]-_} == "${_aih_now[$k]}" ]] || _aih_alias[$k]=${_aih_now[$k]}; done
    _AI_HARNESS=(root "$_aih_root")
  }
  for _aih_f in "$_aih_root"/claude_start.d/*.zsh(N); do
    _aih_m=${_aih_f:t:r}
    if [[ " ${(j: :)${=AI_HARNESS_DISABLE}} " == *" $_aih_m "* ]]; then _AI_HARNESS[disabled]+="$_aih_m "; continue; fi
    # 先整檔試解析：語法壞掉的模組完全不載，避免只載入一半；順便列出它會定義的函式。
    # functions[名]=… 只解析不執行，但會弄壞 UTF-8，所以名稱取自解析通過後 eval 的版本
    _aih_out="$( { setopt no_xtrace } 2>/dev/null; {
      [[ -f $_aih_f ]] && functions[_aih_x]="$(<$_aih_f)" || print 無法讀取
      (( ${+functions[_aih_x]} )) && { eval "_aih_x() {"$'\n'"$(<$_aih_f)"$'\n}' 2>/dev/null
        print -rl -- '()' ${(M)${(f)functions[_aih_x]}:#*' () {'} } } 2>&1 )"
    [[ $_aih_out == '()'* ]] || { _aih_warn "模組 $_aih_m 有誤，已略過：${${${(f)_aih_out}[1]}##*/claude_start.sh:}"; continue }
    # 會蓋到成員的函式就整個不載：蓋掉再還原會遺失 autoload 旗標與定義當時的選項
    () {
      local -a names=(${${${(f)_aih_out}%' () {'}##*(&&|\|\||\)) }); names=(${(Q)${(z)names}}) # 逐行切：某行括號沒收完（內嵌的 JS）只影響那行
      names=(${(o)_aih_fn:*names}); (( $#names )) || return 0; _AI_HARNESS[conflict]+="$_aih_m（$names） "
      _aih_warn "模組 $_aih_m 未載入，與你的函式同名：$names（移除或改名你的函式後重開終端機）"; return 1
    } || continue
    builtin source "$_aih_f"; _aih_rc=$?
    eval "$_aih_set" # 前一個模組改的選項不可影響下一個
    # 回 1 不算失敗：檔尾寫 [[ 條件 ]] && … 而條件不成立很常見；執行中斷是 126
    if (( _aih_rc > 1 )); then _aih_warn "模組 $_aih_m 載入失敗（代碼 $_aih_rc）"
    else _AI_HARNESS[modules]+="$_aih_m "; fi
  done
  () { # 還原成員的 alias。模組可能先 unalias 再定義，所以「不見了」也要還原
    local k n; local -A flag=(aliases '' galiases -g saliases -s)
    local -a now=(${(k)functions}) cmds=(${(k)functions_source[(R)$_aih_mods]})
    # 模組用 eval 之類動態定義的函式事前看不出來，只能事後告知
    now=(${_aih_fn:|now} ${_aih_fn:*cmds}); (( $#now )) && _aih_warn "你的函式被模組改掉了：${(j: :)${(@o)now}}"
    for n in ${${(k)aliases}:*_aih_fn}; do # 模組的 alias 會遮住成員的函式
      (( ${+_aih_alias[aliases:$n]} )) || { unalias -- "$n"; _aih_skip+=("$n") }; done; _aih_aliases
    for k in "${(@k)_aih_alias}"; do n=${k#*:}
      if (( ! ${+_aih_now[$k]} )) || [[ ${_aih_now[$k]} != "${_aih_alias[$k]}" ]]; then
        alias ${flag[${k%%:*}]} -- "$n=${_aih_alias[$k]}"; _aih_skip+=("$n")
      fi # 與模組函式同名的 alias 本來就優先，只需提示
      [[ $k != saliases:* && ${functions_source[$n]-} == ${~_aih_mods} ]] && _aih_skip+=("$n")
    done
    _aih_skip=("${(@ou)_aih_skip}"); _AI_HARNESS[skipped]="${(j: :)_aih_skip}"
    (( $#_aih_skip )) && _aih_warn "保留你原有的同名項目，未覆蓋：${_AI_HARNESS[skipped]}"
    cmds=(${cmds:#_*}); _AI_HARNESS[commands]=${#cmds:|_aih_skip}
  }
  [[ ${AI_HARNESS_LINK-} == 0 ]] || () { # 逐檔連結，只新增與清除自己的死連結
    local kind src dst to dir base=$_aih_root/cc-profiles/global/.claude; local -a srcs skip
    for kind in commands agents; do
      dir=${CLAUDE_CONFIG_DIR:-$HOME/.claude}/$kind srcs=($base/$kind/*.md(N)); [[ -L $dir ]] && { skip+=("$kind/"); continue }
      for dst in $dir/*(ND@); do
        [[ -e $dst ]] && continue; to=$(command readlink "$dst"); [[ $to == /* ]] || to=$dir/$to
        [[ ${to:h:A} == ${base:A}/(commands|agents) ]] && command rm -f -- "$dst"
      done
      (( $#srcs )) && [[ ! -d $dir ]] && command mkdir -p -- "$dir" 2>/dev/null
      for src in $srcs; do dst=$dir/${src:t}
        [[ -e $dst || -L $dst ]] || command ln -s -- "$src" "$dst" 2>/dev/null
        [[ -L $dst && $dst -ef $src ]] || skip+=("$kind/${src:t}") # 只看結果：同時開的另一個終端機可能搶先連好
      done
    done
    _AI_HARNESS[linkskip]="${(j: :)skip}"
    (( $#skip )) && _aih_warn "未連結（目標已存在、目錄本身是連結或無法寫入）：${_AI_HARNESS[linkskip]}"
  }
  _aih_finish() {
    emulate -L zsh -o no_aliases
    local k text; local -a names bad; _aih_aliases # 記下這次加的 alias，供下次 source 分辨
    for k in "${(@k)_aih_now}"; do [[ ${_aih_alias[$k]-_} == "${_aih_now[$k]}" ]] || _AI_HARNESS[$k]=${_aih_now[$k]}; done
    # Claude Code 的 shell snapshot 會濾掉單底線函式，包進一個不會被濾掉的函式就能重建。
    # 在 local 之後產生才收得到成員覆寫的版本；成員自己有同名函式就不動它，寫在 local 的不必提示。
    names=(${(ko)functions_source[(R)$_aih_ours]}) text=${functions[snapshot_restore_helpers]-$_aih_mark}
    if [[ $text == *$_aih_mark* ]]; then
      text="$_aih_mark ${(j: :)${(@q)names}}"
      for k in ${(M)names:#_[^_]*}; do # local 的 helper 可能用了成員的語法選項，壞的只略過那一個
        unset 'functions[_aih_x]'; { functions[_aih_x]=${functions[$k]} } 2>/dev/null
        (( ${+functions[_aih_x]} )) && text+=$'\n'"${(q)k} () {"$'\n'"${functions[$k]}"$'\n}' || bad+=("$k")
      done
      unset 'functions[_aih_x]'; eval "snapshot_restore_helpers() {"$'\n'"$text"$'\n}'
      (( $#bad )) && _aih_warn "在 Claude Code 內無法重建這些 helper（用了非預設的語法選項）：$bad"
    elif [[ ${functions_source[snapshot_restore_helpers]} != "$_aih_root/claude_start.local.sh" ]]; then
      _aih_warn '保留你的 snapshot_restore_helpers；在 Claude Code 內，本 repo 的底線 helper 可能無法重建'
    fi
    [[ -o interactive ]] && print -ru2 -- "ai-harness：已載入 ${#${=_AI_HARNESS[modules]}} 個模組、${_AI_HARNESS[commands]} 個指令"
    unset _aih_{opts,set,fn,alias,now,skip,root,mods,ours,mark,f,m,out,rc}
    unfunction _aih_warn _aih_aliases _aih_finish
  }
} always {
  eval "$_aih_set" # 只還原有變動的選項：重設 vi / emacs 會連帶重置成員的按鍵綁定
  () { local -a old=("${(@f)_aih_opts}") now=("${(@f)$(set +o)}"); old=("${(@)old:|now}"); _aih_opts="${(F)old}" }
  eval "$_aih_opts"
}
# 成員的設定在他自己的選項與 alias 之下載入，setopt 才會留下來
if [[ -f "$_aih_root/claude_start.local.sh" ]]; then \builtin source "$_aih_root/claude_start.local.sh"; fi
\_aih_finish
