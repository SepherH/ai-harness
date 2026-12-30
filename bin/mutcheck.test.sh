#!/bin/zsh
# mutcheck 回歸測試：基本情境 1–8、--expect-pass 情境 9–16、保護使用者內容的情境 17 起；除了刻意改動目標檔的情境，都驗內容與跑之前完全相同
zmodload zsh/datetime
zmodload -F zsh/stat b:zstat
# 從 git hook 內執行時會帶著 GIT_DIR 等變數，清掉以免影響到使用者的 repo
unset $(git rev-parse --local-env-vars 2>/dev/null) 2>/dev/null
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
pass=0 fail=0 skip=0
# 秒數帶本程序 PID：pgrep -f 比對全機進程，兩份測試同時跑時才不會認錯
S1=7.1$$ S2=7.2$$ S3=7.3$$
# 沒有 pgrep / pkill 就無法判斷子進程是否殘留，只能標 SKIP，不可算通過
have_ps=0; (( $+commands[pgrep] && $+commands[pkill] )) && have_ps=1
ok()  { (( ++pass )); }
skipped() { (( ++skip )); print -r -- "SKIP $*"; }
bad() { (( ++fail )); print -r -- "FAIL $*"; }

MC=${0:A:h}/mutcheck
TMPD=$(mktemp -d) || exit 1
trap 'rm -rf -- "${TMPD:?}"' EXIT
export TMPDIR=$TMPD   # mutcheck 的備份 / log 也落在暫存目錄
# 組進指令字串時用跳脫過的 QT：使用者的暫存目錄路徑可能含空白
QT=${(q)TMPD}
# 子程序的 zsh 會讀使用者的 .zshenv，他若在裡面重設 TMPDIR 或 PATH，結果就不是在測本工具
mkdir -- "${TMPD:?}/zdot" && export ZDOTDIR=$TMPD/zdot

# mk <內容…>：建 fixture 並留一份原樣副本供比對
mk() {
  print -r -- "${(F)@}" >| "${TMPD:?}/target"
  cp -p -- $TMPD/target ${TMPD:?}/expected
}
# check <情境編號> <期望 rc> <實得 rc>
check() {
  if (( $3 == $2 )); then ok; else bad "情境$1 rc 期望 $2 實得 $3"; fi
  if cmp -s -- $TMPD/expected $TMPD/target; then ok; else bad "情境$1 目標檔內容與跑之前不同"; fi
}
run() { $MC "$@" >| "${TMPD:?}/out" 2>| "${TMPD:?}/err"; }

# 1. KILLED rc=0
mk orig
run $TMPD/target 's/orig/MUT/' -- grep -q orig $TMPD/target; check 1 0 $?
grep -q 'KILLED' $TMPD/out && ok || bad "情境1 輸出無 KILLED"

# 2. SURVIVED rc=1
mk orig other
run $TMPD/target 's/other/x/' -- grep -q orig $TMPD/target; check 2 1 $?
grep -q 'SURVIVED' $TMPD/out && ok || bad "情境2 輸出無 SURVIVED"

# 3. 參數錯 rc=2（缺 --）
mk orig
run $TMPD/target 's/a/b/' x true; check 3 2 $?

# 4. 目標檔不存在 rc=2
mk orig
run $TMPD/no-such-file 's/a/b/' -- true; check 4 2 $?

# 5. BASELINE-FAIL rc=3
mk orig
run $TMPD/target 's/orig/MUT/' -- false; check 5 3 $?
grep -q 'BASELINE-FAIL' $TMPD/out && ok || bad "情境5 輸出無 BASELINE-FAIL"

# 6. NO-OP rc=4
mk orig
run $TMPD/target 's/zzz_nomatch/y/' -- true; check 6 4 $?
grep -q 'NO-OP' $TMPD/out && ok || bad "情境6 輸出無 NO-OP"

# 等被中斷的 mutcheck 結束，最多 5 秒：它若卡住要算失敗，不可讓整套測試跟著卡住
reap() {
  local i
  for i in {1..100}; do kill -0 $1 2>/dev/null || break; sleep 0.05; done
  kill -KILL $1 2>/dev/null && bad "收到訊號後沒有結束（PID $1）"
  wait $1
}

# 7. TERM 中斷 rc=6：變異後測試執行中送 TERM
mk orig
$MC $TMPD/target 's/orig/MUT/' -- zsh -c "grep -q MUT $QT/target && sleep $S1; true" >| "${TMPD:?}/out" 2>| "${TMPD:?}/err" &
pid=$!
for i in {1..30}; do
  grep -q MUT $TMPD/target 2>/dev/null && break
  sleep 0.1
done
grep -q MUT $TMPD/target 2>/dev/null || bad "情境7 3 秒內未見變異內容"
t0=$EPOCHREALTIME
kill -TERM $pid 2>/dev/null
reap $pid; rc7=$?
t1=$EPOCHREALTIME
check 7 6 $rc7
(( t1 - t0 < 3 )) && ok || bad "情境7 中斷後未即時還原"
sleep 0.3
if (( ! have_ps )); then skipped "情境7 孫進程殘留（缺 pgrep 或 pkill）"
elif pgrep -f "sleep $S1" >/dev/null; then bad "情境7 孫進程殘留"; else ok; fi
[[ -z $(print -l $TMPD/mutcheck-bak.*(N)) ]] && ok || bad "情境7 中斷後備份殘留"

# 7b. TERM 中斷 rc=6：exec 讓 sleep 成為 mutcheck 的直接子進程（pkill -P 找不到，只有 kill $child 殺得到）
mk orig
$MC $TMPD/target 's/orig/MUT/' -- zsh -c "grep -q MUT $QT/target && exec sleep $S2; true" >| "${TMPD:?}/out" 2>| "${TMPD:?}/err" &
pid=$!
for i in {1..30}; do
  grep -q MUT $TMPD/target 2>/dev/null && break
  sleep 0.1
done
grep -q MUT $TMPD/target 2>/dev/null || bad "情境7b 3 秒內未見變異內容"
t0=$EPOCHREALTIME
kill -TERM $pid 2>/dev/null
reap $pid; rc7b=$?
t1=$EPOCHREALTIME
check 7b 6 $rc7b
(( t1 - t0 < 3 )) && ok || bad "情境7b 中斷後未即時還原"
sleep 0.3
if (( ! have_ps )); then skipped "情境7b 子進程殘留（缺 pgrep 或 pkill）"
elif pgrep -f "sleep $S2" >/dev/null; then bad "情境7b 子進程殘留"; else ok; fi

# 8. 目標檔不可寫 rc=2：內容不變、無備份殘留
if (( $(id -u) == 0 )); then
  skipped "情境8（root 下 -w 恆真）"
else
  mk orig
  chmod 444 $TMPD/target
  run $TMPD/target 's/orig/MUT/' -- true; check 8 2 $?
  chmod 644 $TMPD/target
  [[ -z $(print -l $TMPD/mutcheck-bak.*(N)) ]] && ok || bad "情境8 殘留 mutcheck-bak"
fi

# ---- --expect-pass 模式 ----
# 被測實作：通用版 add.ok（正確相加）、寫死版 add.hc（只認原測試值 2 3）
print -r -- 'print $(( $1 + $2 ))' >| "${TMPD:?}/add.ok"
print -r -- '[[ $1 == 2 && $2 == 3 ]] && print 5 || print 0' >| "${TMPD:?}/add.hc"
# 測試檔：第 1 行輸入、第 2 行預期；測試指令讀它並比對實作輸出
mkt() {
  print -rl -- "2 3" "5" >| "${TMPD:?}/target"
  cp -p -- $TMPD/target ${TMPD:?}/expected
}
tcmd() { print -r -- "set -- \$(sed -n 1p $QT/target); [[ \$(zsh $1 \$1 \$2) == \$(sed -n 2p $QT/target) ]]"; }
EP_SED='1s/^2 3$/40 2/; 2s/^5$/42/'

# 9. 通用實作 → HELD rc=0，且輸出含 changed_lines= 與 unified diff
mkt
run --expect-pass $TMPD/target "$EP_SED" -- zsh -c "$(tcmd $QT/add.ok)"; check 9 0 $?
grep -q 'HELD' $TMPD/out && ok || bad "情境9 輸出無 HELD"
grep -qx 'changed_lines=2' $TMPD/out && ok || bad "情境9 輸出無 changed_lines=2"
grep -q '^+40 2$' $TMPD/out && ok || bad "情境9 輸出無 unified diff"

# 10. 寫死實作 → HARDCODE-SUSPECT rc=1
mkt
run --expect-pass $TMPD/target "$EP_SED" -- zsh -c "$(tcmd $QT/add.hc)"; check 10 1 $?
grep -q 'HARDCODE-SUSPECT' $TMPD/out && ok || bad "情境10 輸出無 HARDCODE-SUSPECT"
grep -q '^changed_lines=' $TMPD/out && ok || bad "情境10 輸出無 changed_lines="

# 11. sed 沒改到 → NO-OP rc=4
mkt
run --expect-pass $TMPD/target 's/zzz_nomatch/y/' -- zsh -c "$(tcmd $QT/add.ok)"; check 11 4 $?
grep -q 'NO-OP' $TMPD/out && ok || bad "情境11 輸出無 NO-OP"

# 12. 基準即失敗 → BASELINE-FAIL rc=3
mkt
run --expect-pass $TMPD/target "$EP_SED" -- false; check 12 3 $?
grep -q 'BASELINE-FAIL' $TMPD/out && ok || bad "情境12 輸出無 BASELINE-FAIL"

# 13. diff 超過 20 行 → 截斷並印 …
print -rl -- {1..30} >| "${TMPD:?}/target"
cp -p -- $TMPD/target ${TMPD:?}/expected
run --expect-pass $TMPD/target 's/^([0-9]+)$/n\1/' -- true; check 13 0 $?
grep -qx 'changed_lines=30' $TMPD/out && ok || bad "情境13 changed_lines 非 30"
grep -q '^…' $TMPD/out && ok || bad "情境13 diff 未截斷"
(( $(sed -n '/^changed_lines=/,/^…/p' $TMPD/out | wc -l) == 22 )) && ok || bad "情境13 diff 截斷後非 20 行"

# 14. --expect-pass 參數錯 rc=2（缺 --）
mkt
run --expect-pass $TMPD/target 's/a/b/' x true; check 14 2 $?

# 15. 刪除數 ≠ 新增數：changed_lines 取大者（刪多：3 刪 1 增；增多：1 刪 3 增）
print -rl -- {1..5} >| "${TMPD:?}/target"
cp -p -- "${TMPD:?}/target" "${TMPD:?}/expected"
run --expect-pass "${TMPD:?}/target" '1d;2d;3s/^3$/x/' -- true; check 15 0 $?
grep -qx 'changed_lines=3' "${TMPD:?}/out" && ok || bad "情境15 刪多時 changed_lines 非 3"
run --expect-pass "${TMPD:?}/target" $'2s/^2$/X\\\nA\\\nB/' -- true; check 15b 0 $?
grep -qx 'changed_lines=3' "${TMPD:?}/out" && ok || bad "情境15b 增多時 changed_lines 非 3"

# 16. diff 截斷門檻邊界：剛好 21 行須截斷、剛好 20 行不得截斷
print -rl -- {1..40} >| "${TMPD:?}/target"
cp -p -- "${TMPD:?}/target" "${TMPD:?}/expected"
run --expect-pass "${TMPD:?}/target" '15,26d' -- true; check 16 0 $?
grep -q '^…（diff 共 21 行' "${TMPD:?}/out" && ok || bad "情境16 21 行 diff 未截斷"
run --expect-pass "${TMPD:?}/target" '15,25d' -- true; check 16b 0 $?
grep -q '^…' "${TMPD:?}/out" && bad "情境16b 20 行 diff 不應截斷" || ok

# ---- 保護使用者內容 ----
LOCK=$TMPD/.target.mutcheck-lock
# 清掉刻意留下的鎖與備份，讓下一個情境從乾淨狀態開始
reset() { rm -rf -- "${LOCK:?}" "${TMPD:?}"/mutcheck-bak.*(N); }
clean() { [[ ! -e $LOCK && -z $(print -l $TMPD/mutcheck-bak.*(N)) ]] && ok || bad "情境$1 鎖或備份殘留"; }
# 等條件成立，最多 5 秒
waitfor() { local i; for i in {1..100}; do eval "$1" && return 0; sleep 0.05; done; bad "等不到：$1"; return 1; }
# 變異版期間停住：基準時立刻結束，看到 MUT 才睡。先留下 held 記號：
# 只看目標檔內容的話，訊號可能在測試指令啟動之前就送到
HOLD="grep -q MUT $QT/target && : >| $QT/held && exec sleep $S2; true"

# 17. 其餘會結束程式的訊號：都要還原並回 rc=6
for sig in INT HUP PIPE QUIT; do
  mk orig
  rm -f -- "${TMPD:?}/held"
  $MC $TMPD/target 's/orig/MUT/' -- zsh -c "$HOLD" >| "${TMPD:?}/out" 2>| "${TMPD:?}/err" &
  pid=$!
  waitfor "[[ -e $QT/held ]]"
  kill -$sig $pid 2>/dev/null
  reap $pid; check 17-$sig 6 $?
  clean 17-$sig
done

# 18. 輸出端提早關閉：目標檔不得停在變異版
for i in 1 2 3; do
  mk orig b
  $MC --expect-pass $TMPD/target 's/b/MUT/' -- true 2>/dev/null | true
  waitfor "[[ ! -e ${(q)LOCK} ]]"
  cmp -s -- $TMPD/expected $TMPD/target && ok || bad "情境18 管線關閉後目標檔停在變異版"
done

# 19. 變異期間使用者存檔：不覆寫、rc=5、備份保留原始內容且路徑印在訊息裡
mk orig other
run $TMPD/target 's/orig/MUT/' -- zsh -c "grep -q MUT $QT/target && print new-work >> $QT/target; true"; rc=$?
(( rc == 5 )) && ok || bad "情境19 rc 期望 5 實得 $rc"
grep -q new-work $TMPD/target && ok || bad "情境19 使用者新加的內容消失"
baks=($TMPD/mutcheck-bak.*/orig(N))
(( $#baks == 1 )) && cmp -s -- $TMPD/expected $baks[1] && ok || bad "情境19 備份未保留原始內容"
grep -qF "${baks[1]#$TMPD}" $TMPD/err && ok || bad "情境19 未印備份路徑"

# 20. 承上，鎖與備份殘留時再次啟動：rc=2 並印復原方式，照著做可救回
before=$(cksum < $TMPD/target)
run $TMPD/target 's/orig/MUT/' -- true; rc=$?
(( rc == 2 )) && ok || bad "情境20 rc 期望 2 實得 $rc"
[[ $(cksum < $TMPD/target) == $before ]] && ok || bad "情境20 殘留鎖時仍動了目標檔"
grep -qF ".target.mutcheck-lock" $TMPD/err && grep -q '已不在' $TMPD/err && ok || bad "情境20 未說明殘留的鎖"
eval "$(sed -n 's/^  2\. 還原：//p; s/^  3\. 清除鎖：//p' $TMPD/err)"
run $TMPD/target 's/orig/MUT/' -- grep -q orig $TMPD/target; check 20 0 $?
reset

# 21. 基準期間使用者存檔：不套變異、不覆寫
mk orig
run $TMPD/target 's/orig/MUT/' -- zsh -c "print new-work >> $QT/target"; rc=$?
(( rc == 5 )) && [[ "$(<$TMPD/target)" == $'orig\nnew-work' ]] && ok || bad "情境21 基準期間的修改被蓋掉（rc=$rc）"
reset

# mkbin <目錄> <指令…>：建只含這些指令的 PATH 目錄，模擬缺少某些工具的環境
mkbin() {
  local d=$1 c; shift
  mkdir -- "${d:?}"
  for c in "$@"; do ln -s ${commands[$c]} ${d:?}/$c; done
}
tools=(zsh mktemp mkdir cat cp cmp diff grep head tail tr sed rm touch sleep)
mkbin $TMPD/nops $tools

# 22. 同一目標檔同時跑兩個（第二個經由 symlink）：第二個 rc=2 且印鎖路徑，第一個照常完成
#     第一個從很長的路徑執行：ps 的輸出若被截斷，就看不到 mutcheck 這個名稱
mk orig other
ln -s target ${TMPD:?}/alias
long=$TMPD/${(l:120::d:)}
mkdir -- "${long:?}" && cp -p -- $MC "${long:?}/mutcheck"
$long/mutcheck $TMPD/target 's/orig/MUT/' -- zsh -c "grep -q MUT $QT/target && while [[ ! -e $QT/go ]]; do sleep 0.05; done; true" >| "${TMPD:?}/out1" 2>&1 &
pid=$!
waitfor "grep -q MUT $QT/target"
run $TMPD/alias 's/other/BBB/' -- true; rc=$?
grep -q '正在處理' $TMPD/err && ! grep -q -e '自行確認' -e '變異版' $TMPD/err && ok || bad "情境22 未說明另一個正在處理"
COLUMNS=80 run $TMPD/alias 's/other/BBB/' -- true
grep -q '正在處理' $TMPD/err && ok || bad "情境22 終端機寬度讓使用中的鎖被當成殘留"
# 沒有 ps：不可教人清掉使用中的鎖，但要說明怎麼自行確認
PATH=$TMPD/nops zsh -f $MC $TMPD/alias 's/other/BBB/' -- true >| "${TMPD:?}/out" 2>| "${TMPD:?}/err"; rcnops=$?
(( rcnops == 2 )) && grep -q '正在處理' $TMPD/err && grep -q '自行確認' $TMPD/err && ! grep -q '清除鎖' $TMPD/err && ok || bad "情境22 沒有 ps 時誤判（rc=$rcnops）"
run $TMPD/alias 's/other/BBB/' -- true
: >| ${TMPD:?}/go
wait $pid; check 22 1 $?
(( rc == 2 )) && ok || bad "情境22 第二個 rc 期望 2 實得 $rc"
grep -qF ".target.mutcheck-lock" $TMPD/err && grep -q "PID $pid" $TMPD/err && ok || bad "情境22 訊息缺鎖路徑或 PID"
clean 22

# 22b. 鎖內的 PID 是別人的程序：名稱不符（PID 被重用）才算殘留；沒有權限送訊號仍算存活
mk orig
sleep $S2 & pid=$!
have_cmdline=0; (( $+commands[ps] )) && have_cmdline=1
mkdir -- "${LOCK:?}" && print -r -- $pid >| "${LOCK:?}/pid"
run $TMPD/target 's/orig/MUT/' -- true; check 22b 2 $?
if (( ! have_cmdline )); then skipped "情境22b PID 重用（缺 ps，無從比對名稱）"
else grep -q '已不在' $TMPD/err && ok || bad "情境22b PID 被重用時未判為殘留"; fi
# 不一定有別的使用者的程序可用，所以用 .zshenv 換掉 kill，模擬權限不足時的回應
mkdir -- "${TMPD:?}/eperm"
print -r -- 'kill() { print -ru2 -- "kill: kill $2 failed: operation not permitted"; return 1 }' >| "${TMPD:?}/eperm/.zshenv"
ZDOTDIR=$TMPD/eperm PATH=$TMPD/nops $MC $TMPD/target 's/orig/MUT/' -- true >| "${TMPD:?}/out" 2>| "${TMPD:?}/err"; check 22b 2 $?
grep -q '正在處理' $TMPD/err && ok || bad "情境22b 別的使用者的程序被當成已結束"
# 沒有 ps 就分不出 PID 是否被重用：有備份時要說明內容可能不對與備份位置，沒有備份時不提
grep -q '變異版' $TMPD/err && bad "情境22b 沒有備份卻提到備份" || ok
cp -- $TMPD/target "${TMPD:?}/oldbak" && print -r -- $TMPD/oldbak >| "${LOCK:?}/backup"
PATH=$TMPD/nops zsh -f $MC $TMPD/target 's/orig/MUT/' -- true >| "${TMPD:?}/out" 2>| "${TMPD:?}/err"; check 22b 2 $?
kill $pid
grep '可能仍是變異版' $TMPD/err | grep -qF "$TMPD/oldbak" && ok || bad "情境22b 沒有 ps 時未說明備份位置"
reset

# 23. 還原失敗 rc=5：保留備份並印警告
if (( $(id -u) == 0 )); then
  skipped "情境23（root 可寫唯讀檔，做不出還原失敗）"
else
  mk orig
  run $TMPD/target 's/orig/MUT/' -- zsh -c "grep -q MUT $QT/target && chmod 444 $QT/target; true"; rc=$?
  (( rc == 5 )) && grep -q '還原失敗' $TMPD/err && ok || bad "情境23 還原失敗未回報（rc=$rc）"
  baks=($TMPD/mutcheck-bak.*/orig(N))
  (( $#baks == 1 )) && cmp -s -- $TMPD/expected $baks[1] && ok || bad "情境23 備份未保留"
  chmod 644 $TMPD/target
  reset
fi

# 24. 無效 sed rc=2
mk orig
run $TMPD/target 's/orig' -- true; check 24 2 $?
grep -q 'sed 改法無法套用' $TMPD/err && ok || bad "情境24 未說明 sed 失敗"
clean 24

# 25. 權限還原：測試途中改掉權限也要回到原樣
mk orig
chmod 750 $TMPD/target
run $TMPD/target 's/orig/MUT/' -- zsh -c "grep -q MUT $QT/target && chmod 600 $QT/target; true"; check 25 1 $?
[[ $(zstat -o +mode $TMPD/target) == *750 ]] && ok || bad "情境25 權限未還原"

# 26. 還原後修改時間要比變異期間的產物新，make 才會重建
mk orig
touch -t 202001010000 $TMPD/target
run $TMPD/target 's/orig/MUT/' -- cp $TMPD/target $TMPD/product; check 26 1 $?
[[ $TMPD/target -nt $TMPD/product ]] && ok || bad "情境26 還原後比變異期間的產物舊"

# 27. 備份放在只有自己能進的目錄
mk orig
run $TMPD/target 's/orig/MUT/' -- zsh -c "zmodload zsh/stat; zstat -o +mode $QT/mutcheck-bak.* >| $QT/modes"; check 27 1 $?
[[ $(<$TMPD/modes) == *40700 ]] && ok || bad "情境27 備份目錄權限不是 700：$(<$TMPD/modes)"

# 28. 沒有 pkill：仍要還原，並提示子進程可能殘留
mkbin $TMPD/nopkill $tools ps
mk orig
rm -f -- "${TMPD:?}/held"
# -f：不讀使用者的 .zshenv，以免他在裡面重設 PATH 又找得到 pkill
PATH=$TMPD/nopkill zsh -f $MC $TMPD/target 's/orig/MUT/' -- zsh -c "$HOLD" >| "${TMPD:?}/out" 2>| "${TMPD:?}/err" &
pid=$!
waitfor "[[ -e $QT/held ]]"
kill -TERM $pid
reap $pid; check 28 6 $?
grep -q '找不到 pkill' $TMPD/err && ok || bad "情境28 缺 pkill 未提示"

# 29. 測試指令會不斷重開子進程：中斷後父子都不可殘留（也不可停在凍結狀態）
if (( ! have_ps )); then skipped "情境29（缺 pgrep 或 pkill）"
else
  mk orig
  $MC $TMPD/target 's/orig/MUT/' -- sh -c "if grep -q MUT $QT/target; then while :; do sleep $S3; done; fi" >| "${TMPD:?}/out" 2>| "${TMPD:?}/err" &
  pid=$!
  waitfor "pgrep -f '^sleep $S3' >/dev/null"
  kill -TERM $pid
  reap $pid; check 29 6 $?
  sleep 0.3
  pgrep -f "sleep $S3" >/dev/null && bad "情境29 子進程殘留" || ok
fi

# 29b. 殺孫進程之前，子進程必須已凍結。漏掉凍結只會留下極短的空檔，靠執行時機碰不到，
#      所以用假的 pkill 在動手前查子進程狀態（訊號送達可能稍慢，最多等 1 秒），再交給真的 pkill
if (( ! have_ps || ! have_cmdline )); then skipped "情境29b（缺 pgrep、pkill 或 ps）"
else
  mkdir -- "${TMPD:?}/pkbin"
  print -rl -- '#!/bin/sh' 'for p in "$@"; do :; done' 'i=0' 'while [ $i -lt 10 ]; do' \
    '  case $(ps -o stat= -p "$p") in T*) : >'"${(qq)TMPD}/frozen"'; break ;; esac' \
    '  sleep 0.1; i=$((i + 1))' 'done' "exec ${(qq)commands[pkill]} \"\$@\"" >| "${TMPD:?}/pkbin/pkill"
  chmod +x "${TMPD:?}/pkbin/pkill"
  mk orig
  rm -f -- "${TMPD:?}/held"
  PATH=$TMPD/pkbin:$PATH zsh -f $MC $TMPD/target 's/orig/MUT/' -- zsh -c "$HOLD" >| "${TMPD:?}/out" 2>| "${TMPD:?}/err" &
  pid=$!
  waitfor "[[ -e $QT/held ]]"
  kill -TERM $pid
  reap $pid; check 29b 6 $?
  [[ -e $TMPD/frozen ]] && ok || bad "情境29b 殺孫進程前沒有先凍結子進程"
fi

# 30. 建鎖與寫入變異版的瞬間收到訊號：該步驟仍要做完（以會對自己送訊號的 mkdir / cp 模擬）
mkbin $TMPD/sigbin
for c in mkdir cp; do
  print -rl -- '#!/bin/sh' '[ "$1" = -- ] && kill -INT $$' "exec ${(qq)commands[$c]} \"\$@\"" >| "${TMPD:?}/sigbin/$c"
  chmod +x "${TMPD:?}/sigbin/$c"
done
mk orig
PATH=$TMPD/sigbin:$PATH zsh -f $MC $TMPD/target 's/orig/MUT/' -- grep -q orig $TMPD/target >| "${TMPD:?}/out" 2>| "${TMPD:?}/err"; check 30 0 $?
clean 30

# 31. 說明要提到把鎖加入忽略清單
grep -q '^#.*\.\*\.mutcheck-lock.*忽略清單' $MC && ok || bad "情境31 說明未提忽略清單"

# 32. 暫存目錄含空白、使用者的 .zshenv 又重設 TMPDIR 時，本測試不可假失敗：在這種環境重跑本檔
if [[ -z $MUTCHECK_TEST_NESTED ]]; then
  mkdir -- "${TMPD:?}/a b" "${TMPD:?}/userz"
  print -r -- "export TMPDIR=${(qq)TMPD}/'a b'" >| "${TMPD:?}/userz/.zshenv"
  nested=$(MUTCHECK_TEST_NESTED=1 ZDOTDIR=$TMPD/userz zsh ${0:A} 2>&1) && ok || bad "情境32 特殊環境下重跑失敗：$nested"
fi

(( have_ps )) && pkill -KILL -f "sleep 7.[123]$$" 2>/dev/null   # 保險：測試失敗時不留孤兒
rm -rf -- "${TMPD:?}"
print pass=$pass fail=$fail$( (( skip )) && print -r -- " skip=$skip" )
(( fail == 0 && pass + fail > 0 ))
