#!/usr/bin/env zsh
# 入口測試：全程只用暫存 HOME 與暫存 repo 副本，不碰真正的家目錄。用法：zsh tests/entry.test.sh
emulate zsh
setopt no_unset pipe_fail
zmodload zsh/datetime
# 從 git hook 執行時，環境的 GIT_DIR、GIT_INDEX_FILE 會讓下面的 git 寫進呼叫者的 repo
unset $(git rev-parse --local-env-vars)
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

SRC=${${(%):-%x}:A:h:h}
T=$(mktemp -d) && T=${T:A} || exit 1
trap 'rm -rf -- "${T:?}"' EXIT
integer pass=0 fail=0 N=0
ZSH_BIN=$(whence -p zsh)

# 每個情境一個全新的 HOME 與 repo 副本；路徑刻意含空白、括號與中文
fresh() {
  (( ++N ))
  C="$T/$N" H="$T/$N/home" R="$T/$N/我的 repo (x)"
  M="$R/claude_start.d" G="$R/cc-profiles/global/.claude" L="$H/.claude"
  mkdir -p "$H" "$M" "$G/commands" "$G/agents"
  cp "$SRC/claude_start.sh" "$R/"
  cp "$SRC/claude_start.d/00-harness.zsh" "$M/"
  print '# a' > "${G:?}/commands/a.md"
  print '# b' > "${G:?}/agents/b.md"
}

# run 旗標 程式碼 [環境變數…]：在乾淨環境執行，結果放 out、err、rc；程式碼內 $E 是入口路徑
run() {
  local flags=$1 code=$2; shift 2
  (cd "$H" && env -i HOME="$H" PATH="$PATH" TERM=dumb LC_ALL=C.UTF-8 E="$R/claude_start.sh" R="$R" "$@" \
    "$ZSH_BIN" $flags -c "$code") >"${C:?}/out" 2>"${C:?}/err" </dev/null
  rc=$?; out="$(<"$C/out")" err="$(<"$C/err")"
}
S='source "$E";'

one_line() { [[ -n $1 && $1 != *$'\n'* ]] }
check() { # 名稱 條件（字串，於此處求值）
  if eval "$2"; then (( ++pass ))
  else (( ++fail )); print -r -- "FAIL $1"; print -r -- "  rc=$rc out=[${out[1,300]}] err=[${err[1,300]}]"; fi
}

# ── 1 定位 ──
fresh
run -f "$S"' print -r -- "$AI_HARNESS_HOME"; harness status'
check '1 路徑含空白可載入' '[[ ${${(f)out}[1]} == "$R" && $out == *"已載入模組：00-harness"* && -z $err ]]'
ln -s "$R/claude_start.sh" "$H/link.sh"
run -f 'source ./link.sh; print -r -- "$AI_HARNESS_HOME"'
check '1 經 symlink 與相對路徑仍定位到 repo' '[[ $out == "$R" ]]'

# ── 2 其他 shell ──
for sh in bash sh; do
  (( ${+commands[$sh]} )) || continue
  (cd "$H" && env -i HOME="$H" PATH="$PATH" "$sh" -c 'set -e; . "$1"; echo alive' x "$R/claude_start.sh") >"${C:?}/out" 2>"${C:?}/err"
  rc=$? out="$(<"$C/out")" err="$(<"$C/err")"
  check "2 $sh 只印一行說明且不結束 shell" '[[ $rc == 0 && $out == alive && $err == *只支援\ zsh* ]] && one_line "$err"'
done

# ── 3 環境 ──
fresh; mkdir "$R/bin"
run -f "$S $S"' integer n; for p in $path; do [[ $p == "$R/bin" ]] && (( ++n )); done; print -r -- "$CC_LOG_DIR|$CC_OS|$n"; env'
[[ $OSTYPE == darwin* ]] && want="$H/Library/Logs/claude-start|macos|1" || want="$H/.local/state/claude-start|linux|1"
check '3 bin 接在 PATH 最後' '[[ $out == *"PATH=$PATH:$R/bin"* ]]'
check '3 預設記錄目錄、CC_OS、PATH 不重複' '[[ ${${(f)out}[1]} == "$want" && -d ${want%%\|*} ]]'
check '3 變數有 export' '[[ $out == *AI_HARNESS_HOME=* && $out == *CC_LOG_DIR=* && $out == *CC_OS=* ]]'
for os want in darwin23 "macos|$H/Library/Logs/claude-start" linux-gnu "linux|$H/xdg/claude-start" freebsd "unknown|$H/xdg/claude-start"; do
  run -f "OSTYPE=$os; $S"' print -r -- "$CC_OS|$CC_LOG_DIR"' XDG_STATE_HOME="$H/xdg"
  check "3 $os 的 CC_OS 與記錄目錄" '[[ $out == "$want" && -d ${want#*\|} ]]'
done
run -f "$S"' print -r -- "$AI_HARNESS_HOME|$CC_LOG_DIR"' AI_HARNESS_HOME=/other CC_LOG_DIR="$H/my log"
check '3 尊重既有的 AI_HARNESS_HOME 與 CC_LOG_DIR' '[[ $out == "/other|$H/my log" ]]'
fresh; run -f "$S"' print -r -- "$PATH"'
check '3 沒有 bin 就不加 PATH' '[[ $out != *"$R"* && -n $out ]]'

# ── 4 模組 ──
fresh
print 'order+=10; typeset -A TABLE=(k v)' > "${M:?}/10-one.zsh"
print 'order+=20; two() { print two }; [[ -n "" ]] && :' > "${M:?}/20-two.zsh"
print 'half() { : }\nif true; then\n' > "${M:?}/15-bad.zsh"
print 'readonly RO=1; RO=2; print 不該到這裡' > "${M:?}/16-fatal.zsh"
run -f "$S"' print -r -- "$order|${TABLE[k]}|$(two)|${+functions[half]}"; harness status'
check '4 新模組自動依序載入，頂層 typeset 仍是全域' '[[ ${${(f)out}[1]} == "1020|v|two|"* ]]'
check '4 語法錯誤的模組整個不載' '[[ ${${(f)out}[1]} == *"|0" ]]'
check '4 語法錯誤只警告一行' '[[ $(grep -cE "bad|parse error" "$C/err") == 1 && $err == *"15-bad 有誤"* ]]'
check '4 執行中斷的模組有警告' '[[ $err == *"16-fatal 載入失敗"* ]]'
check '4 檔尾條件不成立不算失敗' '[[ $err != *20-two* && $out == *"已載入模組：00-harness 10-one 20-two"* ]]'
run -f "$S"' print -r -- "$order"; harness status' AI_HARNESS_DISABLE='15-bad  10-one 16-fatal'
check '4 AI_HARNESS_DISABLE 略過列到的模組' '[[ ${${(f)out}[1]} == 20 && $out == *"已停用模組：10-one 15-bad 16-fatal"* && -z $err ]]'
run -f "$S"' print -r -- "$order"' AI_HARNESS_DISABLE=10-one-more
check '4 AI_HARNESS_DISABLE 比對完整名稱而非前綴' '[[ $out == 1020 ]]'
run -f "set -x; $S"' set +x; print -r -- "$order|${+functions[harness]}"'
check '4 開著 xtrace 照常載入' '[[ $out == "1020|1" && $err == *$'\''\nai-harness：模組 15-bad 有誤'\''* && $err != *"00-harness 有誤"* ]]'
fresh; mv "${M:?}/00-harness.zsh" "${C:?}/"
run -f "$S"' print ok; snapshot_restore_helpers; print $?'
check '4 沒有模組也不報錯，重建函式可呼叫' '[[ $out == $'\''ok\n0'\'' && -z $err ]]'

# ── 5 同名項目 ──
fresh
cat > "${M:?}/10-x.zsh" <<'X'
unalias gone 2>/dev/null
gone() { print 模組 }
fresh_fn() { ls /模組 }
alias al='print 模組'
alias fnal='print 模組'
alias -g GG=模組
alias -s zz=模組
alias newal='print 新'
X
# 各種寫法都要在載入前看得出來；other 用來確認整個模組沒載入
cat > "${M:?}/11-y.zsh" <<'X'
if true; then
  [[ -n x ]] && mine() { print 模組 }
fi
function _helper { print 模組 }
中文名() { print 模組 }
other() { print 模組 }
X
print 'true && last() { print 後面的 }' > "${M:?}/12-z.zsh"
own='mine() { print "成員許功蓋" }; _helper() { print 成員 }; fnal() { print 成員 }; 中文名() { print 成員 }; true() { : }
alias al="print 成員" gone="print 成員" ls=壞掉; alias -g GG=成員; alias -s zz=成員;'
show=' functions mine _helper fnal gone; alias al gone GG newal; alias -s; print -r -- "$functions[fresh_fn]"; 中文名; print -r -- "${+functions[other]}$(last)"; mine'
run -f "$own $S $show"
first=$out firsterr=$err
check '5 成員的函式與中文內容不變' '[[ $out == *"mine () {"*成員許功蓋*"_helper () {"*成員* && ${${(f)out}[-1]} == 成員許功蓋 ]]'
check '5 撞名的模組整個不載入，其他模組照常' '[[ $out == *$'\''\n成員\n0後面的\n'\''* ]]'
check '5 成員的 alias 不變（含 -g、-s、被模組 unalias 的）' '[[ $out == *"al='\''print 成員'\''"* && $out == *"gone='\''print 成員'\''"* && $out == *GG=成員* && $out == *zz=成員* ]]'
check '5 模組的 alias 不遮住成員的函式' '[[ $out == *"fnal () {"* && $(run -f "$own $S alias fnal"; print -r -- "$out") != *fnal=* ]]'
check '5 提示列出未載入的模組與保留的 alias，各一行' '[[ $err == "ai-harness：模組 11-y 未載入，與你的函式同名：_helper mine 中文名（"*改名*$'\''\n'\''*"：GG al fnal gone zz" && ${#${(f)err}} == 2 ]]'
check '5 成員的 alias 不影響模組解析' '[[ $out == *"ls /模組"* ]]'
check '5 模組自己的 alias 照常生效' '[[ $out == *"newal='\''print 新'\''"* ]]'
run -f "$own $S $S $show"
check '5 連續 source 兩次結果相同' '[[ $out == "$first" && $err == "$firsterr"$'\''\n'\''"$firsterr" ]]'
run -f "$S"' print "fresh_fn() { print 更新 }; alias newal=更新; alias al=更新" > "${R:?}/claude_start.d/10-x.zsh"; '"$S"' fresh_fn; alias newal al'
check '5 重複 source 能更新自己的函式與 alias' '[[ $out == 更新*al=更新* && $out == *newal=更新* && -z $err ]]'
run -f "$own $S harness status"
check '5 status 列出未載入的模組與撞名的函式' '[[ $out == *"已載入模組：00-harness 10-x 12-z"*"未載入的模組：11-y（_helper mine 中文名）"* ]]'
run -f "$S"' fresh_fn() { print 後來改的 }; '"$S"' fresh_fn'
check '5 載入後成員改寫的函式視為成員的' '[[ $out == 後來改的 && $err == *fresh_fn* ]]'
run -f "$S"' unfunction _harness_help; _harness_help() { print 我改的 }; '"$S"' _harness_help'
check '5 載入後成員改寫的 helper 也視為成員的' '[[ $out == 我改的 && $err == *_harness_help* ]]'
fresh; print 'page() { cat <<E
window.addEventListener("load", function () {
});
E
}
mine() { print 模組 }' > "${M:?}/10-x.zsh"
run -f 'mine() { print 我的 }; '"$S"' mine'
check '5 模組內嵌 JS 時仍偵測得到後面的同名函式' '[[ $out == 我的 && $err == *"10-x 未載入"*mine* ]]'
run -f 'zmodload zsh/zle; setopt vi; bindkey -e; '"$S"' bindkey -lL main'
check '9 沒變動的選項不重設，按鍵模式不變' '[[ $out == *emacs* ]]'
fresh; print 'eval "mine() { print 模組 }"; unfunction mine2' > "${M:?}/10-x.zsh"
run -f 'mine() { : }; mine2() { : }; '"$S"
check '5 模組動態改掉成員的函式時有警告' 'one_line "$err" && [[ $err == *"改掉了：mine mine2" ]]'

# ── 6 連結 ──
fresh
print x > "${G:?}/commands/own.md"; print x > "${G:?}/commands/else.md"; print x > "${G:?}/commands/dead.md"
mkdir -p "$L/commands"; print 我的 > "${L:?}/commands/own.md"; print 自訂 > "${L:?}/commands/custom.md"
ln -s "$L/commands/custom.md" "$L/commands/else.md"; ln -s /nowhere/x "$L/commands/dead.md"
ln -s "$G/commands/removed.md" "$L/commands/removed.md"
ln -s "$G/agents/removed.md" "$L/commands/removed2.md"
ln -s "$G/other/x.md" "$L/commands/other.md"
run -f "$S"
check '6 建立 commands 與 agents 連結' '[[ $(readlink "$L/commands/a.md") == "$G/commands/a.md" && $(readlink "$L/agents/b.md") == "$G/agents/b.md" ]]'
check '6 成員的同名檔與自訂檔原封不動' '[[ ! -L "$L/commands/own.md" && "$(<"$L/commands/own.md")" == 我的 && "$(<"$L/commands/custom.md")" == 自訂 ]]'
check '6 指向別處的連結（含死連結）不動' '[[ $(readlink "$L/commands/else.md") == "$L/commands/custom.md" && $(readlink "$L/commands/dead.md") == /nowhere/x ]]'
check '6 未連結的提示一行' 'one_line "$err" && [[ $err == *commands/dead.md*commands/else.md*commands/own.md* && $err != *a.md* ]]'
check '6 清掉來源已不存在的自家連結' '[[ ! -L "$L/commands/removed.md" && ! -L "$L/commands/removed2.md" ]]'
check '6 不清 commands、agents 以外的死連結' '[[ -L "$L/commands/other.md" ]]'
touch -h -t 200001010000 "$L/commands/a.md" "$L/agents/b.md" # inode 會被重用，改看時間
before=$(ls -li "$L/commands" "$L/agents"); run -f "$S"
check '6 已連好的不重建' '[[ $(ls -li "$L/commands" "$L/agents") == "$before" && $err != *a.md* ]]'
fresh; run -f "$S" AI_HARNESS_LINK=0
check '6 AI_HARNESS_LINK=0 完全不連結' '[[ ! -e "$L" && -z $err ]]'
run -f "$S" CLAUDE_CONFIG_DIR="$H/設定 檔"
check '6 尊重 CLAUDE_CONFIG_DIR' '[[ -L "$H/設定 檔/commands/a.md" && ! -e "$L" ]]'
fresh; mkdir -p "$L" "$H/real"; ln -s "$H/real" "$L/commands"; ln -s "$G/commands/removed.md" "$H/real/removed.md"; run -f "$S"
check '6 目標目錄是 symlink 就不寫入並提示一行' '[[ $(ls "$H/real") == removed.md && -L "$L/agents/b.md" && $err == *commands/ ]] && one_line "$err"'

# 多個終端機同時第一次載入：檢查時還沒有、ln 時已被別人連好
fresh; mkdir "$C/stub"; print '#!/bin/sh\n"$LN" "$@"; "$LN" "$@"' > "${C:?}/stub/ln"; chmod +x "$C/stub/ln"
run -f "$S" PATH="$C/stub:$PATH" LN="$(whence -p ln)"
check '6 被另一個終端機搶先連好不算未連結' '[[ -L "$L/commands/a.md" && -z $err ]]'

# ── 7 個人設定 ──
fresh
print 'foo() { _h }; _h() { print 模組 }' > "${M:?}/10-x.zsh"
print 'foo() { print 覆寫; _h }; _h() { print 覆寫h }; alias foo2=1; setopt auto_cd; order=${+functions[harness]}' > "${R:?}/claude_start.local.sh"
run -f "$S $S"' foo; print $order; [[ -o auto_cd ]] && print 選項; unfunction _h; snapshot_restore_helpers; _h'
check '7 local 最後載入、可覆寫函式與選項，重建時用覆寫版' '[[ $out == $'\''覆寫\n覆寫h\n1\n選項\n覆寫h'\'' && -z $err ]]'

fresh; print 'snapshot_restore_helpers() { print 我的 }' > "${R:?}/claude_start.local.sh"
run -f "$S $S"' snapshot_restore_helpers'
check '7 local 定義的 snapshot_restore_helpers 不動也不提示' '[[ $out == 我的 && -z $err ]]'
print "_harness_help() { print 'it''s 我的' }" > "${R:?}/claude_start.local.sh"
run -f "setopt rc_quotes; $S"' unfunction _harness_help _harness_status; snapshot_restore_helpers; print ${+functions[_harness_help]}${+functions[_harness_status]}'
check '7 無法重建的 helper 只略過那一個' '[[ $out == 01 && $err == *"：_harness_help" ]] && one_line "$err"'

# ── 8 輸出 ──
fresh; print 'c1() { : }; c2() { : }; _p() { : }' > "${M:?}/10-x.zsh"
run -f "$S"
check '8 非互動完全安靜' '[[ $rc == 0 && -z $out && -z $err ]]'
run -fi "$S"
check '8 互動只印一行狀態' '[[ $err == "ai-harness：已載入 2 個模組、3 個指令" && -z $out ]]'
run -fi "alias c1=x; $S"
check '8 指令數不含被略過的' '[[ $err == *"、2 個指令" ]]'
print 'if' > "${M:?}/11-bad.zsh"; run -f "$S"
check '8 警告走 stderr' '[[ -z $out && $err == *11-bad* ]]'

# ── 9 副作用 ──
fresh; mkdir -p "$C/stub" "$L"; print '{}' > "${L:?}/settings.json"; print '# rc' > "${H:?}/.zshrc"
for c in curl wget sudo git ssh brew apt-get npm pip; do
  print '#!/bin/sh\necho "$0 $*" >> "${CALLS:?}"' > "${C:?}/stub/${c:?}"; chmod +x "$C/stub/$c"
done
run -f 'curl 替身自檢' PATH="$C/stub:$PATH" CALLS="$C/selftest"
run -fi "$S" PATH="$C/stub:$PATH" CALLS="$C/calls"
check '9 載入時沒有呼叫 curl、wget、sudo、git 等' '[[ -s "$C/selftest" && ! -e "$C/calls" && $err == *已載入* ]]'
check '9 不改 settings.json 與 .zshrc' '[[ "$(<"$L/settings.json")" == "{}" && "$(<"$H/.zshrc")" == "# rc" ]]'
fresh
print 'setopt extended_glob ksh_arrays no_unset; emulate sh' > "${M:?}/10-opt.zsh"; print 'arr=(甲 乙); second=${arr[2]}' > "${M:?}/11-opt.zsh"
for o in '' 'setopt ksh_arrays sh_word_split no_unset auto_cd;' 'setopt ignore_braces no_clobber err_exit extended_glob;'; do
  run -f "$o"' a="$(set +o)"; '"$S"' b="$(set +o)"; [[ "$a" == "$b" ]] && print -r -- "same ${second}"'
  check "9 選項還原，且模組不受成員選項影響（${o:-預設}）" '[[ $out == "same 乙" && -z $err ]]'
done
fresh
run -f 'zmodload zsh/parameter; v1=(${(k)parameters}); '"$S"' print -r -- ${${(k)parameters}:|v1}; print -r -- ${(k)functions}'
extra=(${${=${(f)out}[1]}:#(_AI_HARNESS|AI_HARNESS_HOME|AI_HARNESS_ROOT|CC_LOG_DIR|CC_OS|v1)})
check '9 沒有多餘的全域變數與暫用函式' '[[ $out == *CC_OS* && -z "$extra" && $out != *_aih_* ]]'

# ── snapshot_restore_helpers ──
fresh
cat > "${M:?}/10-x.zsh" <<'X'
pub() { _zh "$1"; __dbl }
_zh() { print -r -- "許功蓋「$1」→ é"; cat <<EOF
  內文 $1
EOF
}
__dbl() { : }
X
run -f "$S"' typeset -f snapshot_restore_helpers > "${HOME:?}/snap"'
(cd "$H" && "$ZSH_BIN" -f -c 'source ./snap; snapshot_restore_helpers; _zh 甲; print ${+functions[__dbl]}') >"${C:?}/out" 2>"${C:?}/err"
rc=$? out="$(<"$C/out")" err="$(<"$C/err")"
check 'S 在乾淨 zsh 重建含中文的單底線 helper' '[[ $out == $'\''許功蓋「甲」→ é\n  內文 甲\n0'\'' && -z $err ]]'
run -f "$S"' unfunction -m "_harness*"; harness status'
check 'S harness 缺 helper 時自行重建' '[[ $out == *"repo：$R"* && -z $err ]]'
run -f 'snapshot_restore_helpers() { print 我的 }; '"$S"' snapshot_restore_helpers'
check 'S 成員既有的 snapshot_restore_helpers 不覆蓋，提示一行' '[[ $out == 我的 && $err == *snapshot_restore_helpers*無法重建* ]] && one_line "$err"'
# 在 Claude Code 的 shell 內重新 source：函式來源全是 snapshot 檔，成員自己的函式也在裡面
print 'theirs() { print 模組 }' > "${M:?}/11-y.zsh"
run -f 'theirs() { print 成員 }; '"$S"' typeset -f harness pub __dbl theirs snapshot_restore_helpers > "$HOME/snap"'
print 'pub() { _zh 新 }; _zh() { print "新版$1" }; __dbl() { : }' > "${M:?}/10-x.zsh"
for pre in '' 'snapshot_restore_helpers;'; do
  run -f "source ./snap; $pre $S pub; theirs"
  check "S snapshot 內重新 source 能更新自己的函式，不動成員的（${pre:-未重建}）" '[[ $out == $'\''新版新\n成員'\'' && $err == *"11-y 未載入"*theirs* ]] && one_line "$err"'
done
run -f "source ./snap; pub() { print 成員 }; $S pub"
check 'S snapshot 還原後才改寫的函式視為成員的' '[[ $out == 成員 && $err == *"10-x 未載入"* ]]'
run -f "$S"' zsh -fc '\''pub() { print 成員 }; source "$E"; pub'\'
check 'S 子 shell 不會把成員的函式當成自己的' '[[ $out == 成員 && $err == *"10-x 未載入"* ]]'
# Claude Code 的 snapshot 沒有 _AI_HARNESS，只有函式與有 export 的變數
run -f "$S"' unfunction -m "_harness*"; unset _AI_HARNESS; harness status' AI_HARNESS_HOME="$C/elsewhere"
check 'S 沒有載入記錄、報告另放別處時 status 仍正確' '[[ $rc == 0 && $out == *"repo：$R"*沒有載入記錄*缺少的工具* && -z $err ]]'
run -f "$S"' unset AI_HARNESS_ROOT; harness status; print rc=$?; harness update; print rc=$?'
check 'S 找不到 repo 位置時停下，不碰目前目錄' '[[ $out == $'\''rc=1\nrc=1'\'' && $err == *找不到* ]]'

# ── 撞名時成員的函式完全不變 ──
fresh; print 'w1() { print mod }; w2() { print mod }; w3() { print mod }' > "${M:?}/10-w.zsh"; mkdir "$H/.zfunc"; print 'print auto' > "${H:?}/.zfunc/w1"
for o in '-Uz ~/.zfunc/w1' '-Uz w1' '-Uk w1' '-Utz w1'; do for k in '' 'setopt ksh_autoload;'; do
  run -f "$k fpath=(~/.zfunc \$fpath); autoload $o"'; a=$(typeset -f w1); '"$S"' [[ $a == "$(typeset -f w1)" ]] && print same; w1 2>/dev/null'; got=$out
  run -f "$k fpath=(~/.zfunc \$fpath); autoload $o; print same; w1 2>/dev/null"
  check "R autoload $o 的旗標與行為不變（${k:-預設}）" '[[ $out == same* && $got == "$out" ]]'
done; done
run -f 'autoload -Uz ~/.zfunc/w1; '"$S"' w1'
check 'R 尚未載入的 autoload 函式' '[[ $out == auto && $err == *"同名：w1（"* ]]'
# 寫成檔案逐行讀，選項才會在解析函式之前生效
print "setopt rc_quotes\nw2() { print 'it''s 我的' }\nsource \"\$E\"; w2" > "${H:?}/rc"; run -f 'source ./rc'
check 'R rc_quotes 下定義的函式' '[[ $out == "it'\''s 我的" && $err == *"同名：w2（"* ]]'
print "w2() { print 'a''b' }\nsetopt rc_quotes\nsource \"\$E\"; w2" > "${H:?}/rc"; run -f 'source ./rc'
check 'R 定義之後才改語法選項' '[[ $out == ab && $err == *"同名：w2（"* ]]'
run -f "emulate sh -c 'w3() { v=\"甲 乙\"; print -rl -- \$v; }'"$'\n'"$S w3"
check 'R 以 emulate 定義的函式保留其選項，shell 不會當掉' '[[ $rc == 0 && $out == $'\''甲\n乙'\'' ]]'

# ── harness 指令 ──
fresh
run -f "$S"' harness; print rc=$?'
check 'H 無參數列用法' '[[ $out == *status*update*unlink*rc=0 ]]'
usage=${out%$'\n'rc=0}; run -f "$S"' harness help'
check 'H help 與無參數相同' '[[ $out == "$usage" ]]'
run -f "$S"' harness nope'
check 'H 未知子指令回 2' '[[ $rc == 2 && $err == *nope* ]]'
fresh; print 'al() { : }' > "${M:?}/10-x.zsh"; mkdir -p "$L/commands"; print 我 > "${L:?}/commands/a.md"
mkdir "$C/few"; for c in mkdir readlink ln git; do ln -s "$(whence -p $c)" "$C/few/$c"; done
g=(git -C "$R" -c user.name=t -c user.email=t@example.com)
git init -q "$R"; $g add -A; $g commit -qm 首個提交
run -f 'alias al=我; '"$S"' harness status' PATH="$C/few"
check 'H status 列出 commit、模組、連結數與略過項目' '[[ $out == *"commit：$(git -C "$R" rev-parse --short HEAD) 首個提交"*"已載入模組：00-harness 10-x"*"已連結指令：1"*"alias：al"*"指令檔：commands/a.md"* ]]'
check 'H status 只印缺少工具的安裝指令' '[[ $out == *"缺少的工具：python3 jq curl whois gitleaks shellcheck（安裝："*"install python3 jq curl whois gitleaks shellcheck）" ]]'
ln -s /nowhere/y "$L/agents/mine.md"
run -f "$S"' harness unlink'
check 'H unlink 只移除自家連結並列出' '[[ $out == "已移除 $L/agents/b.md"$'\''\n'\''*AI_HARNESS_LINK=0 && ! -L "$L/agents/b.md" && -L "$L/agents/mine.md" && "$(<"$L/commands/a.md")" == 我 ]]'

mkdir "$H/real"; ln -s "$R/z" "$H/real/z.md"; rm -r "${L:?}/commands"; ln -s "$H/real" "$L/commands"
run -f "$S"' harness unlink'
check 'H unlink 不進入本身是 symlink 的目錄' '[[ -L "$H/real/z.md" ]]'

# update：以本機 bare repo 當遠端
fresh; B="$C/origin.git" W="$C/work"
git init -q "$R"; g=(git -C "$R" -c user.name=t -c user.email=t@example.com)
$g add -A; $g commit -qm 起點
git clone -q --bare "$R" "$B"; $g remote add origin "$B"; $g fetch -q
$g branch -q --set-upstream-to="origin/$($g symbolic-ref --short HEAD)"
git clone -q "$B" "$W"
publish() {
  print x > "${W:?}/${1:?}"; git -C "$W" add -A
  git -C "$W" -c user.name=t -c user.email=t@example.com commit -qm "$1"; git -C "$W" push -q
}
head_of() { git -C "$1" rev-parse HEAD }
run -f "$S"' harness update'
check 'H update 沒有新 commit' '[[ $rc == 0 && $out == *已是最新* ]]'
publish 新功能; old=$(head_of "$R")
run -f "$S"' harness update'
check 'H update 列出摘要，EOF 視為否' '[[ $rc == 0 && $out == *新功能*未更新 && $(head_of "$R") == $old ]]'
run -f "$S"' harness update <<< n'
check 'H update 回答 n 不更新' '[[ $out == *未更新 && $(head_of "$R") == $old ]]'
print '# 改' >> "${R:?}/claude_start.sh"; run -f "$S"' harness update <<< y'
check 'H update 有未提交改動就停下，改動還在' '[[ $rc == 1 && $err == *未提交* && $(head_of "$R") == $old && "$(<"$R/claude_start.sh")" == *"# 改" && -z $(git -C "$R" stash list) ]]'
cp "$SRC/claude_start.sh" "$R/"; run -f "$S"' harness update <<< y'
check 'H update 回答 y 快轉並提示重開' '[[ $rc == 0 && $out == *重開終端機* && $(head_of "$R") == $(head_of "$B") ]]'
# 使用者看過清單後遠端又有新 commit：只能合併列出過的那些
publish 列出的; seen=$(head_of "$B"); publish 沒列出的; later=$(head_of "$B"); git -C "$B" update-ref HEAD $seen
run -f "$S"' read() { git -C "$B" update-ref HEAD $LATER; git -C "$R" fetch -q; builtin read "$@" }; harness update <<< y' B="$B" LATER=$later
check 'H update 只合併列出過的 commit' '[[ $rc == 0 && $out == *列出的* && $out != *沒列出的* && $(head_of "$R") == $seen && $(head_of "$B") == $later ]]'
git -C "$B" update-ref HEAD $later; git -C "$W" pull -q; publish 又一個; later=$(head_of "$B"); run -f "$S"' harness update <<< y' GIT_NAMESPACE=x
check 'H update 不受 GIT_NAMESPACE 影響' '[[ $rc == 0 && $out == *又一個* && $(head_of "$R") == $later ]]'
# 沒有自己的 .git、放在別人的 repo 內；以及環境帶著別的 GIT_DIR
O="$C/outer"; git clone -q "$B" "$O"; mkdir "$O/in"; cp -R "$R/claude_start.sh" "$R/claude_start.d" "$O/in/"; old=$(head_of "$O"); publish 外層的新內容
run -f 'source "$O/in/claude_start.sh"; harness status' O="$O"
check 'H status 不把外層 repo 的 commit 當成自己的' '[[ $out == *"commit：無法取得"* ]]'
run -f 'source "$O/in/claude_start.sh"; harness update <<< y' O="$O"
check 'H update 不碰外層的 repo' '[[ $rc == 1 && $err == *無法更新* && $(head_of "$O") == $old ]]'
run -f "$S"' harness update <<< y; harness status' GIT_DIR="$O/.git" GIT_WORK_TREE="$O"
check 'H 不受 GIT_DIR 影響' '[[ $rc == 0 && $(head_of "$R") == $(head_of "$B") && $out == *"commit：$(git -C "$R" rev-parse --short HEAD)"* && $(head_of "$O") == $old ]]'
publish 遠端又一個; print z > "${R:?}/z"; $g add z; $g commit -qm 本機自己的; old=$(head_of "$R")
run -f "$S"' harness update <<< y'
check 'H update 無法快轉就停下' '[[ $rc == 1 && $err == *無法快轉* && $(head_of "$R") == $old ]]'

# HEAD 還沒有 commit（git init 加 fetch 安裝）：比對失敗不可說成已是最新
$g update-ref -d HEAD
run -f "$S"' harness update'
check 'H update 無法比對版本時報錯' '[[ $rc == 1 && $out != *已是最新* && $err == *無法比對* ]]'

# ── 語法與載入時間 ──
for f in "$SRC"/claude_start.sh "$SRC"/claude_start.local.example.sh "$SRC"/claude_start.d/*.zsh "$SRC"/tests/*.sh; do
  out= err=$("$ZSH_BIN" -n "$f" 2>&1); rc=$?
  check "zsh -n ${f#$SRC/}" '[[ $rc == 0 && -z $err ]]'
done
fresh; run -f "$S"
run -f 'zmodload zsh/datetime; t=$EPOCHREALTIME; '"$S"' printf "%.3f" $(( EPOCHREALTIME - t ))'
print -r -- "非互動載入時間：${out} 秒（目標 0.2 秒內）"
(( out > 0.2 )) && print -r -- '警告：載入時間超過目標'

print -r -- "pass=$pass fail=$fail"
(( fail == 0 ))
