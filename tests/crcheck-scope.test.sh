#!/usr/bin/env bash
# crcheck 範圍解讀回歸測試：指名的未追蹤檔要檢查內容、已 stage 的機敏要掃到、
# 子目錄 @path 以 cwd 解讀、範圍沒有變更要警告、真實 index 不得被改。
# 另含：專案硬規則外掛、缺工具時不自動安裝、shell snapshot 濾掉底線函式後的重建。
# 用法：bash tests/crcheck-scope.test.sh；gitleaks 未安裝時機敏案例印 SKIP；以 root 執行時略過靠檔案權限的案例
# 案例互不相依，預設分 4 片並行；SHARDS=1 可循序執行；ONLY=<正則> 只跑名稱符合的案例
set -u
unset $(git rev-parse --local-env-vars)   # 從 git hook 執行時會繼承 GIT_DIR，測試 commit 會寫進使用者的 repo
unset CRCHECK_NO_EXEC CRCHECK_SEMGREP    # 個人環境設了就不會真的執行，go 等案例等於沒驗
if [[ -z ${SHARD-} ]]; then
    SHARDS=${SHARDS:-4}; OUTD=$(mktemp -d); trap 'rm -rf -- "${OUTD:?}"' EXIT
    for ((i = 0; i < SHARDS; i++)); do SHARD=$i SHARDS=$SHARDS bash "$0" >"${OUTD:?}/${i:?}" 2>&1 & done; wait
    for ((i = 0; i < SHARDS; i++)); do grep -v '^PASS=' "$OUTD/$i"; done
    # 每片都要有結尾行，中途中止的不能算通過
    cat "$OUTD"/* | awk -F'[= ]' -v want="$SHARDS" '/^PASS=/ { p += $2; f += $4; k += $6; n++ } END { if (n != want) { print "FAIL: 有分片中途中止"; f++ } print "PASS=" p " FAIL=" f " SKIP=" k; exit f > 0 }'
    exit
fi
HERE=$(cd "$(dirname "$0")/.." && pwd)
MOD="$HERE/claude_start.d/06-crcheck.zsh"
TMPD=$(mktemp -d); trap 'chmod 755 "${TMPD:?}"/r*/src 2>/dev/null; rm -rf -- "${TMPD:?}"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_CONFIG_HOME="$TMPD/xdg"   # 個人的全域 gitignore（例如忽略 CLAUDE.md）會改變測試結果
export TMPDIR="$TMPD"
# 假金鑰執行時才組出，避免本檔被機敏掃描命中
FAKE="ghp_""$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 36)"; export FAKE
pass=0; fail=0; skip=0; n=0
mine() { [[ $((n % SHARDS)) == "$SHARD" ]]; }
# $1=說明 $2=期望 rc $3=輸出須含（空=不查） $4=輸出不得含（空=不查） $5=repo 內準備指令 $6=執行目錄 $7..=crcheck 參數
t() {
    local name=$1 want=$2 has=$3 hasnt=$4 prep=$5 dir=$6 r out rc before after; shift 6
    n=$((n + 1)); mine && [[ $name =~ ${ONLY:-.} ]] || return 0
    if [[ $prep == *'chmod 000'* && $(id -u) == 0 ]]; then skip=$((skip + 1)); echo "SKIP: ${name}（root 不受檔案權限限制）"; return 0; fi
    r="$TMPD/r$n"; mkdir -p "$r/src"
    ( cd "$r" && git init -q && git config user.name t && git config user.email t@t \
        && printf '#!/bin/zsh\necho 1\n' >src/a.sh && echo 1 >n.txt && git add . && git commit -qm i && eval "$prep" ) || { echo "ABORT $name"; exit 2; }
    before=$(git --no-optional-locks -C "$r" status --porcelain; git -C "$r" ls-files -s)
    out=$(cd "$r/$dir" && zsh -f -c '
        snapshot_restore_helpers() { :; }
        source "$1" || exit 99; shift
        [[ -z ${NOGL-} ]] || _crcheck_have() { [[ "$1" != gitleaks ]] && command -v "$1" >/dev/null 2>&1 }   # NOGL=1：當作沒裝 gitleaks
        eval "${PRE-}"   # 個別案例的前置：替身函式、模擬 snapshot
        crcheck "$@"' _ "$MOD" "$@" 2>&1); rc=$?
    after=$(git -C "$r" status --porcelain; git -C "$r" ls-files -s)
    if [[ $rc == "$want" && ( -z $has || $out == *"$has"* ) && ( -z $hasnt || $out != *"$hasnt"* ) && $before == "$after" ]]; then
        pass=$((pass + 1)); echo "PASS: $name"
    else
        fail=$((fail + 1)); echo "FAIL: ${name}（rc=${rc} 期望 ${want}）"; [[ $before == "$after" ]] || echo "  index / 工作樹被改動"; printf '%s\n' "$out" | tail -25 | sed 's/^/  | /'
    fi
}
BAD='printf "#!/bin/zsh\nif then\n" >src/new.sh'
t '指名未追蹤新檔：語法錯要 FAIL'            1 'zsh -n new.sh' ''  "$BAD" . @src/new.sh
t '未指名的未追蹤檔：不在範圍內、不檢查'     0 'Untracked: 0' 'zsh -n new.sh'  "$BAD; echo 'echo 2' >>src/a.sh" . @src/a.sh
t '目錄範圍：其下未追蹤檔只列名'             0 'Untracked: 1' 'zsh -n new.sh'  "$BAD; echo 'echo 2' >>src/a.sh" . @src
t '指名含空白與中文的新檔'                   1 'zsh -n' ''  'printf "#!/bin/zsh\nif then\n" >"src/新 檔.sh"' . '@src/新 檔.sh'
t '指名方括號新檔'                           1 'zsh -n' ''  'printf "#!/bin/zsh\nif then\n" >"src/[id].sh"' . '@src/[id].sh'
t '子目錄 @path 以 cwd 解讀'                 1 'zsh -n a.sh' ''  'printf "#!/bin/zsh\nif then\n" >src/a.sh' src @a.sh
t '子目錄 @../path'                          0 'Files: 1' ''  'echo 2 >n.txt' src @../n.txt
t '子目錄沿用 repo 根相對寫法（相容）'       1 'zsh -n a.sh' ''  'printf "#!/bin/zsh\nif then\n" >src/a.sh' src @src/a.sh
t '子目錄指名已刪除的檔'                     0 'Files: 1' '沒有任何變更檔'  'rm src/a.sh' src @a.sh
t '絕對路徑'                                 1 'zsh -n a.sh' ''  'printf "#!/bin/zsh\nif then\n" >src/a.sh' . "@$TMPD/r$((n + 1))/src/a.sh"
t '範圍沒有變更要警告'                       0 '等於沒檢查' ''  'echo 2 >n.txt' . @src/typo.sh
t '取不到變更檔清單（clean filter 執行失敗）要 FAIL' 1 '═══ 2 FAIL' '無檔案變更'  'echo "n.txt filter=x" >.gitattributes; git add .; git commit -qm z; git config filter.x.clean false; git config filter.x.required true; echo 22 >>n.txt; echo "echo 2" >>src/a.sh' .
t '取不到變更內容（有檔案讀不到）要 FAIL'      1 '═══ 2 FAIL' '掃描沒跑完 rc='  'echo 22 >>n.txt; chmod 000 n.txt; echo "echo 2" >>src/a.sh' .
for NOGL in '' 1; do export NOGL
    t "目錄讀不到（git diff 仍回 0）要 FAIL（NOGL=$NOGL）" 1 '═══ 2 FAIL' '0 leaks'  'echo "echo 2" >>src/a.sh; git add .; chmod 000 src' .
    t "上層路徑讀不到、不是權限問題（errno ELOOP）也要 FAIL（NOGL=$NOGL）" 1 '讀不到 src/a.sh' '0 hits（僅正則'  'echo "echo 2" >>src/a.sh; git add .; mv src x; ln -s src src' .
    t "只在 index、還沒進 HEAD 的檔讀不到也要 FAIL（NOGL=$NOGL）" 1 '讀不到 src/b.sh' '0 hits（僅正則'  'git rm -q --cached src/a.sh; git commit -qm z; mv src/a.sh src/b.sh; git add src/b.sh; chmod 000 src' .
    t "目錄換成同名檔案是真的刪除，不得 FAIL（NOGL=$NOGL）" 0 'Files: 1' '取得變更內容'  'mv src .git/old; echo 1 >src' .
    t "fsmonitor 失效時 git 只印訊息、內容完整，不得 FAIL（NOGL=$NOGL）" 0 'Files: 1' '取得變更內容'  'git config core.fsmonitor /nonexist/hook; echo 2 >>n.txt' .
    t "--staged 不讀工作樹，目錄讀不到不得 FAIL（NOGL=$NOGL）" 0 'Files: 1' '取得變更內容'  'echo 2 >>n.txt; git add .; chmod 000 src' . --staged
done
NOGL=1 t '取不到變更內容時，正則命中仍要列出'  1 '1 hits（僅正則' ''  'echo a >a.md; git add .; git commit -qm z; echo "token = \"$FAKE\"" >>a.md; echo 2 >>n.txt; chmod 000 n.txt' .
unset NOGL
mkdir "$TMPD/fake"; printf '#!/bin/bash\nfor a; do [ "$a" = --others ] && { c=$(cat "$FAKE_N" 2>/dev/null); echo $((c + 1)) >"${FAKE_N:?}"; [ $((c + 1)) = "$FAKE_AT" ] && exit 128; }; done\nexec %s "$@"\n' "$(command -v git)" >"${TMPD:?}/fake/git"; chmod +x "$TMPD/fake/git"
FAKE_N="$TMPD/n1" FAKE_AT=1 PATH="$TMPD/fake:$PATH" t '取不到未追蹤檔清單要 FAIL' 1 '═══ 2 FAIL' '0 leaks'  'echo A >.env' .
NOGL=1 FAKE_N="$TMPD/n4" FAKE_AT=1 PATH="$TMPD/fake:$PATH" t '取不到未追蹤檔清單要 FAIL（沒裝 gitleaks）' 1 '═══ 2 FAIL' '0 hits（僅正則'  'echo A >.env' .
FAKE_N="$TMPD/n2" FAKE_AT=1 PATH="$TMPD/fake:$PATH" t '指名新檔時取不到未追蹤檔清單要 FAIL' 1 '取得變更內容' ''  'echo A >k.txt' . @k.txt
t '不帶範圍的乾淨 repo 不警告'               0 '' '等於沒檢查'  ':' .
t '已追蹤的中文檔名也要檢查'                 1 'zsh -n' ''  'echo ok >src/中文.sh; git add .; git commit -qm z; printf "#!/bin/zsh\nif then\n" >src/中文.sh' .
t '絕對路徑經 symlink 指名新檔'               1 'zsh -n new.sh' ''  "$BAD; ln -s \"\$PWD\" ../lnk$((n + 1))" . "@$TMPD/lnk$((n + 1))/src/new.sh"
t '已追蹤檔與新檔一起指名，兩個都要檢查'     1 'zsh -n a.sh' ''  'printf "#!/bin/zsh\nif then\n" >src/a.sh; echo 1 >k.txt' . @src/a.sh @k.txt
t '同一秒內同大小的改動，指名新檔時仍要看到' 0 'Files: 2' ''  'git add .; echo 2 >n.txt; echo 1 >k.txt; sleep 1.2' . @n.txt @k.txt
t '--staged 指名未追蹤檔：維持只列名'       0 'Untracked: 1' ''  "$BAD" . --staged @src/new.sh
t '還沒有 commit 的 repo：已 stage 的檔要檢查' 1 'zsh -n new.sh' ''  "git update-ref -d HEAD; $BAD; git add ." .
t '含空白的檔名：varguard 要擋'                1 '[varguard]' '0 hits)
[secret]'  'printf "#!/bin/zsh\nrm -rf \"\$d\"\n" >"src/b c.sh"' . '@src/b c.sh'
t '含空白的檔名：只列被改到的函式'            0 'f2 (L4' 'f1 (L1'  'printf "f1() {\n  echo 1\n}\nf2() {\n  echo 1\n}\n" >"src/b c.sh"; git add .; git commit -qm z; sed "5s/1/2/" "src/b c.sh" >k; cat k >"src/b c.sh"; rm k' .
for f in diff.mnemonicPrefix=true diff.noprefix=true diff.dstPrefix=x/ color.diff=always diff.external=true; do
    t "git 設定 $f 下 varguard 仍要擋"      1 'src/a.sh:2' ''  "git config ${f%%=*} ${f#*=}; printf '#!/bin/zsh\nrm -rf \"\$d\"\n' >src/a.sh" .
done
t 'git 設定 diff.interHunkContext 下行號仍要正確' 1 'src/a.sh:6' ''  "printf '#!/bin/zsh\necho 1\n\n\n\nx\n' >src/a.sh; git commit -qam z; git config diff.interHunkContext 9; printf '#!/bin/zsh\necho 2\n\n\n\nrm -rf \"\$d\"\n' >src/a.sh" .
GIT_DIFF_OPTS=-u9 t '環境變數 GIT_DIFF_OPTS 下行號仍要正確' 1 'src/a.sh:3' ''  "printf 'echo 1\necho 1\n' >src/a.sh; git commit -qam z; printf 'echo 1\necho 1\nrm -rf \"\$d\"\n' >src/a.sh" .
t 'git 設定 diff.renames=copies 下，複製出的新檔仍要整檔檢查' 1 'src/b.sh:2' ''  "printf '#!/bin/zsh\nrm -rf \"\$d\"\necho 1\necho 2\necho 3\n' >src/a.sh; git commit -qam z; git config diff.renames copies; cp src/a.sh src/b.sh; echo 'echo 4' >>src/a.sh; git add src" .
t 'git 設定 diff.submodule=diff 下，不得把子模組內文算進來' 0 '' 'sub/x.sh'  "git init -q sub; cd sub; git config user.name t; git config user.email t@t; echo 1 >k; git add k; git commit -qm s; cd ..; git add sub 2>/dev/null; git commit -qm z; git config diff.submodule diff; cd sub; printf 'rm -rf \"\$d\"\n' >x.sh; git add x.sh; git commit -qm s2; cd .." .
t 'git 設定 textconv 下 varguard 仍要擋'      1 'src/a.sh:2' ''  "echo '*.sh diff=x' >.gitattributes; git config diff.x.textconv 'tr a-z A-Z <'; printf '#!/bin/zsh\nrm -rf \"\$d\"\n' >src/a.sh" .
for f in '+++ b/x' '++ b/x' '++ x'; do
    t "內文有「${f}」開頭的行：其後仍要檢查"    1 'src/a.sh:5' ''  "printf '#!/bin/zsh\ncat <<P\n$f\nP\nrm -rf \"\$d\"\n' >src/a.sh" .
    t "內文有「${f}」開頭的行：函式仍要列出"    0 'f2 (L6' ''  "printf 'cat <<P\nx\nP\n\n\nf2() {\n  echo 1\n}\n' >src/a.sh; git commit -qam z; printf 'cat <<P\n$f\nP\n\n\nf2() {\n  echo 2\n}\n' >src/a.sh" .
done
t '一次改兩個檔：第二個檔也要檢查'            1 'src/a.sh:2' ''  "echo 2 >n.txt; printf '#!/bin/zsh\nrm -rf \"\$d\"\n' >src/a.sh" .
t '一次改兩個檔：第二個檔的函式也要列出'      0 'f2 (L1' ''  "echo 2 >n.txt; printf 'f2() {\n  echo 1\n}\n' >src/a.sh" .
t '刪除已進版控的 .env：不得 FAIL'            0 '' '敏感檔名'  'echo A >.env; git add .env; git commit -qm e; git rm -q .env' .
t '刪除 .env（--staged）：不得 FAIL'          0 '' '敏感檔名'  'echo A >.env; git add .env; git commit -qm e; git rm -q .env' . --staged
t '只在工作樹刪除 .env：不得 FAIL'            0 '' '敏感檔名'  'echo A >.env; git add .env; git commit -qm e; rm .env' .
t '.env 移出版控但留在磁碟：不得 FAIL'        0 '' '敏感檔名'  'echo A >.env; git add .env; git commit -qm e; git rm -q --cached .env; echo .env >.gitignore' .
t '.env 移出版控但沒 ignore：仍要 FAIL'       1 '敏感檔名' ''  'echo A >.env; git add .env; git commit -qm e; git rm -q --cached .env' .
t '改到 .env：仍要 FAIL'                      1 '敏感檔名' ''  'echo A >.env; git add .env; git commit -qm e; echo B >.env' .
t '.env 移出版控後又指名納入：仍要 FAIL'      1 '敏感檔名' ''  'echo A >.env; git add .env; git commit -qm e; git rm -q --cached .env; echo B >.env' . @.env
# 專案硬規則外掛：有定義 _crcheck_project 才呼叫
PLUG='_crcheck_project() { _crcheck_warn project "外掛" "files=${#files} staged=$staged ${root:t} $([[ -s $tmp/added.txt ]] && echo added)"; [[ -z ${PLUGFAIL-} ]] || _crcheck_fail project "外掛擋下" }'
PRE="$PLUG" t '外掛：有被呼叫，拿得到區域變數'       0 "files=1 staged=0 r$((n + 1)) added" 'Skipped (沒有外掛'  'echo 2 >>n.txt' .
PRE="$PLUG; PLUGFAIL=1" t '外掛：回報的 FAIL 要計入' 1 '═══ 1 FAIL / 1 WARN' ''  'echo 2 >>n.txt' .
t '沒有外掛：印一行 Skipped，不報錯'                 0 'Skipped (沒有外掛函式 _crcheck_project)' 'command not found'  'echo a >CLAUDE.md; git add .; git commit -qm z; echo b >>CLAUDE.md' .
# 缺工具：PATH 只留必要指令（沒有 shellcheck / gitleaks / php），套件管理員換成會留下紀錄的替身
NT="$TMPD/nt"; mkdir "$NT"
for f in zsh bash sh git awk grep sed sort uniq head tail tr cut cp mv ln mkdir rm rmdir cat env chmod jq python3 mktemp; do
    p=$(command -v "$f") && ln -s "$p" "${NT:?}/${f:?}"
done
for f in brew apt apt-get sudo; do printf '#!/bin/sh\necho "$0 $*" >>"%s"\n' "$TMPD/installed" >"${NT:?}/${f:?}"; chmod +x "$NT/$f"; done
SH='printf "#!/bin/bash\necho 1\n" >src/b.sh; git add src'
for f in darwin23.0:'brew install' linux-gnu:'sudo apt install'; do
    PRE="OSTYPE=${f%%:*}" PATH="$NT" t "沒有 _ensure_brew_pkg、缺 shellcheck：附安裝指令（${f%%:*}）" 0 "未安裝；安裝：${f#*:} shellcheck" 'command not found'  "$SH" .
    PRE="OSTYPE=${f%%:*}" PATH="$NT" t "沒有 _ensure_brew_pkg、缺 gitleaks：標明降級並附安裝指令（${f%%:*}）" 0 "降級為正則，只比對關鍵字、可能漏掉；安裝：${f#*:} gitleaks" 'command not found'  "$SH" .
done
PATH="$NT" t '缺 gitleaks：降級的正則仍會列出命中' 0 '1 hits（僅正則' 'command not found'  'echo "token = \"$FAKE\"" >>n.txt' .
[[ ! -e "$TMPD/installed" ]] && { pass=$((pass + 1)); echo 'PASS: 缺工具時沒有呼叫套件管理員'; } || { fail=$((fail + 1)); echo "FAIL: 缺工具時呼叫了 $(cat "$TMPD/installed")"; }
PRE='_ensure_brew_pkg() { [[ "$*" == "shellcheck shellcheck shellcheck" ]] || return 1; mkdir "${TMPDIR:?}/inst"; printf "#!/bin/sh\n" >"${TMPDIR:?}/inst/shellcheck"; chmod +x "$TMPDIR/inst/shellcheck"; path+=("$TMPDIR/inst") }' \
    PATH="$NT" t '有 _ensure_brew_pkg：交給它安裝，裝好就用' 0 'shellcheck -S warning (1 檔)' '未安裝；安裝：brew install shellcheck'  "$SH" .
# Claude Code 的 shell snapshot 會濾掉單底線函式：由 snapshot_restore_helpers（這裡用替身）重建後要能用
SNAP='SNAP=$(typeset -f ${(k)functions[(I)_*]}); snapshot_restore_helpers() { eval "$SNAP" }; unfunction ${(k)functions[(I)_*]}'
PRE="$SNAP" t '底線函式被濾掉：重建後照常檢查' 1 'zsh -n new.sh' 'command not found'  "$BAD" . @src/new.sh
PRE="$SNAP"'; _ensure_brew_pkg() { return 1 }' t '只剩 _ensure_brew_pkg 時也要重建' 1 'zsh -n new.sh' 'command not found'  "$BAD" . @src/new.sh
# php 容器只認 overlay 指定的，不猜容器名
printf '#!/bin/sh\ncase "$1 $2" in "ps "*) echo web ;; "exec web") case "$*" in *"for d in"*) echo /app ;; *"cd ${WD:-/app} "*) ;; *) echo "$*"; exit 1 ;; esac ;; "inspect "*) echo "${WD-}" ;; *) exit 1 ;; esac\n' >"${NT:?}/docker"; chmod +x "$NT/docker"
PHP='echo "<?php" >k.php; git add k.php'
PATH="$NT" t 'php 容器：overlay 有指定就用' 0 'docker:web' 'command not found'  "mkdir .claude; echo 'php_container: web' >.claude/code-review.local.md; $PHP" .
WD=/srv/x PATH="$NT" t 'php 容器：工作目錄取自 docker inspect' 0 'docker:web' ''  "mkdir .claude; echo 'php_container: web' >.claude/code-review.local.md; $PHP" .
PATH="$NT" t 'php 容器：沒指定就 Skipped' 0 'no runtime' 'docker:'  "$PHP" .
if command -v go >/dev/null 2>&1; then
    GT='printf "module x\ngo 1.20\n" >go.mod; printf "package x\n" >g.go; git add .; git commit -qm z; cat >g_test.go <<"G"
package x

import (
	"os/exec"
	"testing"
)

func TestGit(t *testing.T) {
	c := exec.Command("sh", "-c", "test -z \"$GIT_CONFIG_COUNT\" && git init -q . && echo 1 >f && git add f && git write-tree")
	c.Dir = t.TempDir()
	if o, e := c.CombinedOutput(); e != nil {
		t.Fatal(string(o))
	}
}
G'
    t '指名新的 Go 測試檔：測試內的 git 不受暫存 index 影響' 0 'test（.）' 'test（.） ................................ Skipped'  "$GT" . @g_test.go
fi
if command -v gitleaks >/dev/null 2>&1; then
    t '機敏：已 stage、不帶 --staged 要 FAIL'  1 '[secret]' '沒跑完'  'echo "token = \"$FAKE\"" >>n.txt; git add n.txt' . @n.txt
    t '機敏：未 stage 要 FAIL'                 1 '[secret]' '沒跑完'  'echo "token = \"$FAKE\"" >>n.txt' . @n.txt
    if ! mine; then :; elif git -C "$TMPD/r$n" cat-file --batch-all-objects --batch | grep -aq ghp_; then fail=$((fail + 1)); echo 'FAIL: 未 stage 的機敏內容被寫進物件庫'; else pass=$((pass + 1)); echo 'PASS: 未 stage 的機敏內容不寫進物件庫'; fi
    t '機敏：指名未追蹤新檔要 FAIL'            1 '[secret]' '沒跑完'  'echo "token = \"$FAKE\"" >k.txt' . @k.txt
    t '機敏：已 stage 後在工作樹改掉 → 不得再 FAIL' 0 '0 leaks' ''  'echo "token = \"$FAKE\"" >>n.txt; git add n.txt; echo ok >n.txt' . @n.txt
    t '機敏：範圍外的檔不得算進來'            0 '0 leaks' ''  'echo "token = \"$FAKE\"" >>n.txt; echo "echo 2" >>src/a.sh' . @src/a.sh
    t '機敏：被 ignore 但已強制 stage 的新檔要 FAIL' 1 '[secret]' '沒跑完'  'echo "*.log" >.gitignore; git add .gitignore; git commit -qm g; echo "token = \"$FAKE\"" >k.log; git add -f k.log' .
    t '機敏：移出版控但留在磁碟的檔不得 FAIL' 0 '0 leaks' ''  'echo n.txt >.gitignore; git add .gitignore; git rm -q --cached n.txt; echo "token = \"$FAKE\"" >>n.txt' .
    t '機敏：移出版控後又指名納入要 FAIL'     1 '[secret]' '沒跑完'  'git rm -q --cached n.txt; echo "token = \"$FAKE\"" >>n.txt' . @n.txt
    t '機敏：檔案換成目錄，其他檔的金鑰要 FAIL' 1 '[secret]' '沒跑完'  'git rm -q src/a.sh; mkdir -p src/a.sh; echo 1 >src/a.sh/x; git add src; echo "token = \"$FAKE\"" >>n.txt' .
    t '機敏：目錄換成 symlink，其他檔的金鑰要 FAIL' 1 '[secret]' '沒跑完'  'git mv src lib; ln -s lib src; git add src; echo "token = \"$FAKE\"" >>n.txt' . @n.txt @src @lib
    # 只改大小寫的改名：分大小寫的檔案系統以 core.ignorecase + 硬連結模擬
    for f in '' @N.txt; do
        t "機敏：只改大小寫的改名（範圍 ${f:-無}）要 FAIL" 1 '[secret]' '沒跑完'  'git config core.ignorecase true; git mv n.txt N.txt; [ -e n.txt ] || ln N.txt n.txt; echo "token = \"$FAKE\"" >>N.txt' . $f
    done
    for f in color.diff=always diff.noprefix=true diff.mnemonicPrefix=true diff.srcPrefix=x/ diff.dstPrefix=y/; do
        t "機敏：git 設定 $f 下仍要 FAIL"     1 '[secret]' '沒跑完'  "git config ${f%%=*} ${f#*=}; echo \"token = \\\"\$FAKE\\\"\" >>n.txt" .
    done
    t '機敏：不帶範圍、已 stage 的新檔要 FAIL' 1 '[secret]' '沒跑完'  'echo "token = \"$FAKE\"" >k.txt; git add k.txt' .
    # HEAD 已有的內容只是改名，不得當成新增
    OLD='printf "1\n2\n3\ntoken = \"$FAKE\"\n" >src/o.txt; git add .; git commit -qm o; '
    NEW='sed "s/ghp_./ghp_Z/" src/o.txt | tail -1'
    t '機敏：git mv 改名，檔內舊內容不得 FAIL' 0 '0 leaks' ''  "$OLD git mv src/o.txt p.txt" .
    t '機敏：git mv 改名，只指名新檔不得 FAIL' 0 '0 leaks' ''  "$OLD git mv src/o.txt p.txt" . @p.txt
    t '機敏：mv 改名，只指名新檔不得 FAIL'    0 '0 leaks' ''  "$OLD mv src/o.txt p.txt" . @p.txt
    t '機敏：git mv 改名後新增金鑰要 FAIL'    1 '[secret]' '沒跑完'  "$OLD $NEW >k; git mv src/o.txt p.txt; cat k >>p.txt; rm k" .
    t '機敏：目錄搬走並換成 symlink，舊內容不得 FAIL' 0 '0 leaks' ''  "$OLD git mv src lib; ln -s lib src; git add src" .
    t '機敏：只改大小寫的改名，舊內容不得 FAIL' 0 '0 leaks' ''  "$OLD git config core.ignorecase true; git mv src/o.txt src/O.txt; [ -e src/o.txt ] || ln src/O.txt src/o.txt" .
    t '機敏：範圍外已 stage 的新檔與修改不得算進來' 0 '0 leaks' ''  'echo "token = \"$FAKE\"" >k.txt; echo "token = \"$FAKE\"" >>n.txt; git add .; echo "echo 2" >>src/a.sh' . @src/a.sh
    t '機敏：還沒有 commit 的 repo 要 FAIL'   1 '[secret]' '沒跑完'  'git update-ref -d HEAD; echo "token = \"$FAKE\"" >>n.txt' .
    t '機敏：合併衝突中要 FAIL'               1 '[secret]' '沒跑完'  'git checkout -qb x; echo 2 >n.txt; git commit -qam x; git checkout -q -; echo 3 >n.txt; git commit -qam y; git merge -q x >/dev/null 2>&1; echo "token = \"$FAKE\"" >>n.txt' .
    t '機敏：合併衝突、舊路徑兩邊都已刪除，要 FAIL' 1 '[secret]' '沒跑完'  'git checkout -qb x; git mv n.txt p.txt; git commit -qm x; git checkout -q -; git mv n.txt q.txt; git commit -qm y; git merge -q x >/dev/null 2>&1; echo "token = \"$FAKE\"" >>src/a.sh' .
    t '機敏：合併衝突、衝突檔已從磁碟刪除，要 FAIL' 1 '[secret]' '沒跑完'  'git checkout -qb x; echo 2 >n.txt; git commit -qam x; git checkout -q -; git rm -q n.txt; git commit -qm y; git merge -q x >/dev/null 2>&1; rm n.txt; echo "token = \"$FAKE\"" >>src/a.sh' .
    t '機敏：repo 路徑含冒號要 FAIL'          1 '[secret]' '沒跑完'  'git init -q x:y; cd x:y; git config user.name t; git config user.email t@t; echo 1 >k.txt; git add .; git commit -qm i; echo "token = \"$FAKE\"" >>k.txt' x:y
    # 範圍外的檔 clean filter 失敗：變更清單拿得到，只有 gitleaks 前置步驟會失敗
    t '機敏：gitleaks 前置步驟失敗，要 FAIL' 1 '掃描沒跑完 rc=' '0 leaks'  'echo "n.txt filter=x" >.gitattributes; git add .; git commit -qm z; git config filter.x.clean false; git config filter.x.required true; echo 22 >>n.txt; echo "echo 2" >>src/a.sh' . @src/a.sh
    FAKE_N="$TMPD/n3" FAKE_AT=1 PATH="$TMPD/fake:$PATH" t '機敏：取不到變更內容時，gitleaks 命中仍要列出' 1 'gitleaks protect ' '0 leaks'  'echo "token = \"$FAKE\"" >>n.txt' .
    # git 一有警告 gitleaks 就停掃，停在哪裡不固定：有金鑰時只驗 rc 與不得印 0 leaks
    for f in '' --staged; do
        t "機敏：git 有警告導致停掃（${f:-不帶 --staged}）要 FAIL" 1 'gitleaks 中途停掃：warning: Negative patterns' '0 leaks'  'printf "!x text\n" >.gitattributes; git add . 2>/dev/null; git commit -qm z 2>/dev/null; echo 2 >>n.txt; git add n.txt 2>/dev/null' . $f
        t "機敏：git 有警告且有金鑰（${f:-不帶 --staged}）要 FAIL" 1 '' '0 leaks'  'printf "!x text\n" >.gitattributes; git add . 2>/dev/null; git commit -qm z 2>/dev/null; echo "token = \"$FAKE\"" >>n.txt; git add n.txt 2>/dev/null' . $f
    done
    t '機敏：core.safecrlf=true 下仍要 FAIL'   1 '[secret]' '沒跑完'  'git config core.autocrlf input; git config core.safecrlf true; printf "token = \"$FAKE\"\r\n" >>n.txt' .
    # textconv 會讓 git diff 顯示轉換後的內容；要掃的是實際提交的內容（加密用 rot13 代替：gitleaks 會自己解 base64）
    for f in '' --staged; do
        t "機敏：textconv 解密的檔（${f:-不帶 --staged}）不得 FAIL" 0 '0 leaks' ''  'echo "*.enc diff=x" >.gitattributes; R="tr A-Za-z N-ZA-Mn-za-m"; git config diff.x.textconv "$R <"; echo a >s.enc; git add .; git commit -qm e; echo "token = \"$FAKE\"" | $R >s.enc; git add .' . $f
        t "機敏：textconv 遮掉金鑰的檔（${f:-不帶 --staged}）要 FAIL" 1 '[secret]' '沒跑完'  'echo "*.txt diff=x" >.gitattributes; git config diff.x.textconv "sed s/ghp_.*//"; git add .; git commit -qm e; echo "token = \"$FAKE\"" >>n.txt; git add .' . $f
    done
    t '機敏：textconv 的二進位檔照舊不掃'     0 '0 leaks' ''  'echo "*.bin diff=x" >.gitattributes; git config diff.x.textconv "cat -v"; printf "\0token = \"$FAKE\"\n" >z.bin; git add .' .
else
    echo 'SKIP: gitleaks 未安裝，機敏案例略過'
fi
[[ -z $(find "$TMPD" -maxdepth 1 -name 'crcheck.*') ]] && { pass=$((pass + 1)); echo 'PASS: 無暫存殘留'; } || { fail=$((fail + 1)); echo 'FAIL: 暫存殘留'; }
echo; echo "PASS=$pass FAIL=$fail SKIP=$skip"; [[ $fail == 0 ]]
