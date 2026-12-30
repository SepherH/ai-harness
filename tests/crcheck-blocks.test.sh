#!/usr/bin/env bash
# crcheck 各區塊測試：每個區塊至少一個該擋與一個該過的案例；外部工具用替身，涵蓋「工具自己失敗」。
# 用法：bash tests/crcheck-blocks.test.sh（不需要 docker / semgrep / shellcheck / gitleaks；沒有 go / node / php / jq / python3 時該幾項印 SKIP）
# 案例互不相依，預設分 4 片並行；SHARDS=1 可循序執行；ONLY=<正則> 只跑名稱符合的案例
set -u
unset $(git rev-parse --local-env-vars)   # 從 git hook 執行時會繼承 GIT_DIR，測試 commit 會寫進使用者的 repo
unset CRCHECK_NO_EXEC CRCHECK_SEMGREP NODE_OPTIONS PYTHONPATH
if [[ -z ${SHARD-} ]]; then
    SHARDS=${SHARDS:-4}; OUTD=$(mktemp -d); trap 'rm -rf -- "${OUTD:?}"' EXIT
    for ((i = 0; i < SHARDS; i++)); do SHARD=$i SHARDS=$SHARDS bash "$0" >"${OUTD:?}/${i:?}" 2>&1 & done; wait
    for ((i = 0; i < SHARDS; i++)); do grep -v '^PASS=' "$OUTD/$i"; done
    # 每片都要有結尾行，中途中止的不能算通過
    cat "$OUTD"/* | awk -F'[= ]' -v want="$SHARDS" '/^PASS=/ { p += $2; f += $4; k += $6; n++ } END { if (n != want) { print "FAIL: 有分片中途中止"; f++ } print "PASS=" p " FAIL=" f " SKIP=" k; exit f > 0 }'
    exit
fi
HERE=$(cd "$(dirname "$0")/.." && pwd)
MOD="$HERE/claude_start.d/06-crcheck.zsh"; export MOD
TMPD=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf -- "${TMPD:?}"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_CONFIG_HOME="$TMPD/xdg"
# 假金鑰執行時才組出，避免本檔被機敏掃描命中
FAKE="ghp_""$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 34)a1"; export FAKE
PW='hunter2''hunter2'; export PW
pass=0; fail=0; skip=0; n=0
ok() { pass=$((pass + 1)); echo "PASS: $1"; }
ng() { fail=$((fail + 1)); echo "FAIL: $1"; }
sk() { [[ $1 =~ ${ONLY:-.} && $SHARD == 0 ]] && { skip=$((skip + 1)); echo "SKIP: $1"; }; return 0; }
turn() { n=$((n + 1)); [[ $((n % SHARDS)) == "$SHARD" && $1 =~ ${ONLY:-.} ]]; }
mkrepo() {
    mkdir -p "$1/r" "$1/bin" "$1/tmp" && cd "$1/r" && git init -q && git config user.name t && git config user.email t@t \
        && echo 1 >base.txt && git add . && git commit -qm i
}
stub() { printf '#!/bin/sh\n%s\n' "$2" >"${B:?}/${1:?}"; chmod +x "$B/$1"; }
# 只留必要指令的 PATH：NT；其餘案例把真的 shellcheck / gitleaks / semgrep / docker 擋在 _crcheck_have 與替身之外
NT="$TMPD/nt"; mkdir "$NT"
for f in zsh bash sh git awk grep sed sort uniq head tail tr cut cp mv ln ls mkdir rm rmdir cat env chmod mktemp dirname touch jq; do
    p=$(command -v "$f") && ln -s "$p" "${NT:?}/${f:?}"
done
# $1=說明 $2=期望 rc $3=輸出須含（多項以 ;; 分隔）$4=不得含（同左）$5=repo 內準備指令（$W=本案例目錄、$B=替身目錄）$6..=crcheck 參數
# 環境：PRE=source 後執行的 zsh 片段；TOOLS=額外放進 PATH 的真實指令；POST=跑完後須成立的 bash 條件
t() {
    local name=$1 want=$2 has=$3 hasnt=$4 prep=$5 out rc bad="" x p; shift 5
    turn "$name" || return 0
    W="$TMPD/c$n"; B="$W/bin"; export W B
    ( mkrepo "$W" && eval "$prep" ) >"${TMPD:?}/prep" 2>&1 || { ng "$name（準備失敗）"; cat "$TMPD/prep"; return 0; }
    for x in ${TOOLS-}; do p=$(command -v "$x") && [[ ! -e $B/$x ]] && ln -s "$p" "${B:?}/${x:?}"; done
    out=$(cd "$W/r" && TMPDIR="$W/tmp" PATH="$B:$NT" zsh -f -c 'source "$MOD" || exit 99; eval "${PRE-}"; crcheck "$@"' _ "$@" 2>&1); rc=$?
    [[ $rc == "$want" ]] || bad="rc=$rc 期望 $want"
    while [[ -n $has ]]; do x=${has%%;;*}; [[ $out == *"$x"* ]] || bad="$bad 缺「$x」"; [[ $has == *";;"* ]] && has=${has#*;;} || has=""; done
    while [[ -n $hasnt ]]; do x=${hasnt%%;;*}; [[ $out != *"$x"* ]] || bad="$bad 不該有「$x」"; [[ $hasnt == *";;"* ]] && hasnt=${hasnt#*;;} || hasnt=""; done
    [[ $out != *"command not found"* && $out != *"06-crcheck.zsh:"* && $out != *"crcheck:"*[0-9]": "* ]] || bad="$bad 有 zsh 錯誤訊息"
    [[ -z ${POST-} ]] || ( cd "$W/r" && eval "$POST" ) || bad="$bad 事後條件不成立"
    [[ -z $(ls "$W/tmp") ]] || bad="$bad 暫存殘留"
    if [[ -z $bad ]]; then ok "$name"; else ng "$name：$bad"; printf '%s\n' "$out" | sed 's/^/  | /'; fi
}
A='git add -A;'
C='git add -A; git commit -qm z;'

# ── 暫存目錄 ──
export VICTIM="$TMPD/victim$SHARD"; echo precious >"${VICTIM:?}"
POST='[ "$(cut -c1-10 "$W/seen")" = drwx------ ]' t '暫存目錄：權限只給本人' 0 '0 leaks' ''  'echo 2 >>base.txt; stub gitleaks "ls -ld \"\$TMPDIR\"/crcheck.* >\"$W/seen\""'
PRE='mkdir $TMPDIR/crcheck.$$; ln -s $VICTIM $TMPDIR/crcheck.$$/files.txt; crcheck; r=$?; rm -r $TMPDIR/crcheck.$$; exit $r' POST='[ "$(cat "$VICTIM")" = precious ]' \
    t '暫存目錄：不用可預測的名稱，不跟隨預放的 symlink' 0 'Files: 1' ''  'echo 2 >>base.txt'
t '暫存目錄：建不出來就 return 2' 2 '無法在' '═══ 0 FAIL'  'stub mktemp "exit 1"'
# INT 後面是互動 shell 裡輸入的指令：接管線或放在 $( ) 裡時 crcheck 在子 shell 執行，清理的路徑不同
for sig in TERM 'TERM（子 shell）' 'INT crcheck' 'INT crcheck 2>&1 | tee log' 'INT crcheck >log 2>&1 | cat' 'INT x=$(crcheck)'; do
    turn "暫存目錄：執行中收到 $sig 也要清掉" || continue
    W="$TMPD/c$n"; B="$W/bin"; ( mkrepo "$W" && echo 2 >>base.txt; stub gitleaks "touch '$W/started'; exec sleep 20" )
    # INT 走 pty 的互動 shell（Ctrl-C 的真實路徑），TERM 送給非互動 shell
    ln -s "$(command -v sleep)" "${B:?}/sleep"
    if [[ $sig == TERM ]]; then
        ( cd "$W/r" && TMPDIR="$W/tmp" PATH="$B:$NT" exec zsh -f -c 'source "$MOD"; crcheck; :' ) >/dev/null 2>&1 & pid=$!
        for ((i = 0; i < 100; i++)); do [[ -e $W/started ]] && break; sleep 0.1; done
        kill -TERM "$pid"; wait "$pid" 2>/dev/null
    elif [[ $sig == TERM* ]]; then
        # 只有子 shell 該結束；清理後把訊號送到 $$ 會連外層一起殺掉
        ( cd "$W/r" && TMPDIR="$W/tmp" PATH="$B:$NT" exec zsh -f -c 'source "$MOD"; zmodload zsh/system; ( print $sysparams[pid] >../pid; crcheck; : >../finished ); : >../alive' ) >/dev/null 2>&1 & pid=$!
        for ((i = 0; i < 100; i++)); do [[ -e $W/started ]] && break; sleep 0.1; done
        kill -TERM "$(cat "$W/pid")"; wait "$pid" 2>/dev/null
        [[ -e $W/alive && ! -e $W/finished ]] || { ng "暫存目錄：收到 $sig 時結束的不是子 shell 自己"; continue; }
    elif command -v python3 >/dev/null 2>&1; then
        ( cd "$W/r" && TMPDIR="$W/tmp" PATH="$B:$NT:$PATH" python3 -I - "$W/started" "$MOD" "${sig#INT }" <<'PY'
import os, pty, sys, time, select
pid, fd = pty.fork()
if pid == 0: os.execvp("zsh", ["zsh", "-f", "-i"])
def drain(sec):
    end = time.time() + sec
    while time.time() < end:
        if select.select([fd], [], [], 0.05)[0]:
            try: os.read(fd, 4096)
            except OSError: return
drain(0.5); os.write(fd, b"source '" + sys.argv[2].encode() + b"'\n"); drain(0.3); os.write(fd, sys.argv[3].encode() + b"\n")
for _ in range(100):
    if os.path.exists(sys.argv[1]): break
    drain(0.1)
drain(0.2); os.write(fd, b"\x03"); drain(1)
os.write(fd, b": >'" + sys.argv[1].encode() + b".alive'\n"); drain(0.5); os.write(fd, b"exit\n"); drain(0.5)
os.close(fd)
PY
        )
        [[ -e $W/started.alive ]] || { ng "暫存目錄：收到 $sig 後連外層 shell 都結束了"; continue; }
    else sk "Ctrl-C（沒有 python3）"; continue; fi
    if [[ -e $W/started && -z $(ls "$W/tmp") ]]; then ok "暫存目錄：執行中收到 $sig 也要清掉"; else ng "暫存目錄：收到 $sig 後殘留 $(ls "$W/tmp")"; fi
done

# ── 輔助函式不全 ──
GONE='unfunction ${(k)functions[(I)_*]}'
BADRM="printf '#!/bin/bash\nif then\nrm -rf \"\$x/y\"\n' >a.sh; $A"
PRE="$GONE" t '輔助函式：沒有重建函式就 return 2' 2 '缺少輔助函式' '0 FAIL'  "$BADRM"
PRE="$GONE; snapshot_restore_helpers() { :; }" t '輔助函式：重建失敗就 return 2' 2 '缺少輔助函式' '0 FAIL'  "$BADRM"
PRE='unfunction _crcheck_secret' t '輔助函式：只少一個也要 return 2' 2 '_crcheck_secret' '0 FAIL'  "$BADRM"

# ── 使用者的 zsh 選項 ──
for o in noclobber nounset ksh_arrays sh_word_split err_return pipe_fail; do
    PRE="setopt $o" t "zsh 選項 $o：結果不受影響" 0 'Files: 2;;═══ 0 FAIL / 0 WARN' ''  "echo 2 >>base.txt; echo 1 >'k 1.txt'; $A"
done

# ── git 版本 ──
OLDGIT='G=$(command -v git); stub git "[ \"\$1\" = version ] && { echo \"git version $V\"; exit; }; exec $G \"\$@\""'
V=2.25.1 t 'git 2.25：印錯誤、return 2' 2 '需要 git 2.31' '0 FAIL'  "export V; $OLDGIT"
V='2.31.0 (Apple Git-130)' t 'git 2.31：可用' 0 '═══ 0 FAIL' '需要 git'  "export V; $OLDGIT"

# ── 語法 ──
t '語法：沒有可檢查的檔印「無需檢查」' 0 '無需檢查' '語法檢查 ............................... Skipped'  'echo 2 >>base.txt'
if command -v jq >/dev/null 2>&1; then
t '--staged：index 是壞的、工作樹已修好 → FAIL' 1 'bash -n a.sh;;JSON 解析失敗;;═══ 2 FAIL' '/idx/'  "printf '#!/bin/bash\nif then\n' >a.sh; echo '{bad' >a.json; $A printf '#!/bin/bash\necho 1\n' >a.sh; echo '{}' >a.json" --staged
t 'JSON：null 與 false 合法' 0 'jq 解析 ×2' '❌'  "echo null >n.json; echo false >f.json; $A"
t 'JSON：有註解或結尾逗號，去掉後可解析 → Skipped，不停用 fast-path' 0 'jq .eslintrc.json;;Skipped (有註解或結尾逗號' '❌;;jq .eslintrc.json 未檢查'  "printf '{\n  // c\n  \"a\": [1, 2, ], /* x\n , } */\n  \"b\": \"http://x,]\",\n}\n' >.eslintrc.json; $A"
JT="printf '{\n  \"a\": {\"b\": 1,}\n}\n'"
t 'JSON：其他已知允許註解的檔 → Skipped' 0 'jq tsconfig.base.json;;jq jsconfig.json;;jq settings.json;;jq x.json;;jq .devcontainer.json;;═══ 0 FAIL / 0 WARN' '語法待確認'  "mkdir -p .vscode s/.devcontainer; for f in tsconfig.base.json jsconfig.json .vscode/settings.json s/.devcontainer/x.json .devcontainer.json; do $JT >\$f; done; $A"
t 'JSON：套件管理檔不接受結尾逗號，放在哪個目錄都 FAIL' 1 'jq package.json;;jq package-lock.json;;jq composer.json;;═══ 3 FAIL / 0 WARN' 'Skipped (有註解'  "mkdir -p s .devcontainer; for f in s/package.json package-lock.json .devcontainer/composer.json; do $JT >\$f; done; $A"
t 'JSON：其他檔名不確定能不能用 → WARN，停用 fast-path' 0 'jq a.json;;jq my-package.json;;jq b.json;;═══ 0 FAIL / 3 WARN / fast-path: NO;;a.json 語法待確認' 'Skipped (有註解'  "mkdir my.vscode; for f in a.json my-package.json my.vscode/b.json; do $JT >\$f; done; $A"
t 'JSON：註解以外真的壞掉仍要 FAIL' 1 'jq tsconfig.json;;JSON 解析失敗' ''  "printf '{\n  // c\n  \"a\": \"//\" 1\n}\n' >tsconfig.json; $A"
t 'JSON：真的壞掉要 FAIL' 1 'jq b.json' ''  "echo '{bad' >b.json; $A"
t 'JSON：連續逗號不是結尾逗號，要 FAIL' 1 'jq b.json' ''  "echo '[1,,2]' >b.json; $A"
t 'JSON：空檔要 FAIL' 1 'jq b.json' ''  ": >b.json; $A"
else sk 'JSON（沒有 jq）'; fi
t '--staged：index 是好的、工作樹是壞的 → 通過' 0 'bash -n a.sh;;OK' '❌'  "printf '#!/bin/bash\necho 1\n' >a.sh; $A printf '#!/bin/bash\nif then\n' >a.sh" --staged
t '--staged：刪檔、改名、symlink、子目錄混在一起不報錯' 0 'Files: 4' '❌'  "mkdir d; echo 1 >d/x; echo 5 >old; echo 9 >y; $C git rm -q y; git mv old 'n w'; ln -s base.txt l; echo 2 >>d/x; $A" --staged
t '--staged：有未解決的衝突 → FAIL' 1 '未解決的合併衝突' ''  'git checkout -qb x; echo 2 >base.txt; git commit -qam x; git checkout -q -; echo 3 >base.txt; git commit -qam y; git merge -q x >/dev/null 2>&1; :' --staged
UP='echo "${a[@]^^}"\n'
t 'shell：沒有 shebang 的合法 bash 函式庫' 0 'bash -n lib.sh;;shell(bash)' '❌'  "printf 'a=(x y)\n$UP' >lib.sh; $A"
t 'shell：註解提到 setopt、用了 typeset -A 的合法 bash' 0 'bash -n c.sh' '❌'  "printf '#!/bin/bash\n# zsh: setopt foo\ntypeset -A m\na=(x y)\n$UP' >c.sh; $A"
t 'shell：兩邊都能 source 的檔，bash 通過就算過' 0 'bash -n p.sh' '❌'  "printf '#!/bin/bash\nif [ -n \"\$ZSH_VERSION\" ]; then\n  setopt sh_word_split\nfi\na=(x y)\n$UP' >p.sh; $A"
t 'shell：字串裡提到 setopt 不影響判定' 0 'bash -n s.sh;;shell(bash)' 'zsh'  "printf '#!/bin/bash\necho \"run: setopt foo\"\n' >s.sh; $A"
t 'shell：宣告 bash 實為 zsh 語法仍認得' 0 'zsh -n z.sh;;實為 zsh 語法;;shell(zsh)' '❌'  "printf '#!/bin/bash\nfor a b in 1 2; do echo; done\nsetopt null_glob\n' >z.sh; $A"
t 'shell：沒有 shebang 又語法錯要 FAIL' 1 'bash -n l.sh' ''  "printf 'if then\n' >l.sh; $A"
t 'shell：沒有副檔名的執行檔也要檢查' 1 'bash -n tool;;fast-path: NO' '無需檢查'  "mkdir bin; printf '#!/usr/bin/env bash\nif then\n' >bin/tool; $A"
t 'shell：沒有副檔名的執行檔列出被改函式' 0 'bin/tool: f1 (L2' ''  "mkdir bin; printf '#!/bin/sh\nf1() {\n  echo 1\n}\n' >bin/tool; $A"
SHF="printf '#!/bin/bash\necho 1\n' >a.sh; $A"
t 'shellcheck：自己執行失敗 → 未檢查' 0 'Skipped — 未檢查：沒跑完 rc=3;;fast-path 停用原因;;fast-path: NO' 'shellcheck -S warning (1 檔) .............. OK'  "$SHF stub shellcheck 'echo \"unrecognized option -S\" >&2; exit 3'"
t 'shellcheck：有警告 → WARN' 0 '1 warnings: SC2086' ''  "$SHF stub shellcheck 'echo \"a.sh:2:1: warning: x [SC2086]\"; exit 1'"
t 'shellcheck：沒有警告 → OK' 0 'shellcheck -S warning (1 檔);;0 WARN' ''  "$SHF stub shellcheck 'exit 0'"
if command -v python3 >/dev/null 2>&1; then
    export TOOLS=python3
    POST='[ ! -e __pycache__ ] && [ ! -e "$W/ran" ]' t 'python：合法檔通過，不執行、不寫 __pycache__' 0 'python3 語法 ×1' '❌'  "echo 'import os; open(os.environ[\"W\"] + \"/ran\", \"w\")' >a.py; $A"
    t 'python：語法錯只 WARN 並附版本（專案的 Python 可能較新），不印原始碼' 0 'python3 語法 b.py;;⚠ WARN — 第 1 行;;本機 python3 3.;;b.py 語法待確認;;fast-path: NO' "$PW;;❌"  "echo 'x = \"$PW\" \"\"\"' >b.py; echo 'x = 1' >a.py; $A"
    t 'python：指定 python2 的檔印 Skipped' 0 'shebang 指定 python2' '❌'  "printf '#!/usr/bin/python2\nprint 1\n' >a.py; $A"
    # YAML 用替身模組：safe_load 一律失敗（等同遇到多文件或自訂標籤），parse 只擋內容為 bad 的檔
    YM='mkdir "$W/py"; printf "def safe_load(f): raise ValueError(1)\ndef parse(f):\n    if b\"bad\" in f.read(): raise ValueError(\"in line 1\")\n    return []\n" >"$W/py/yaml.py";'
    PRE='export PYTHONPATH=$W/py' t 'YAML：多文件與自訂標籤不建構物件，不得 FAIL' 0 'yaml.parse ×1' '❌'  "$YM printf 'a: 1\n---\nb: !Ref x\n' >k.yml; $A"
    PRE='export PYTHONPATH=$W/py' t 'YAML：語法錯要 FAIL' 1 'yaml.parse k.yml' ''  "$YM echo bad >k.yml; $A"
    PRE='export PYTHONPATH=$W/py' t 'YAML：含 {{ 的範本解析失敗 → 未檢查' 0 'yaml.parse t.yaml;;Skipped — 未檢查：含 {{;;fast-path: NO' '❌;;yaml.parse ×'  "$YM printf '{{- if .bad }}\na: 1\n{{- end }}\n' >t.yaml; $A"
    POST='[ ! -e "$W/ran" ]' t 'YAML：不得載入 repo 裡的 yaml.py' 0 '' '❌'  "echo 'import os; open(os.environ[\"W\"] + \"/ran\", \"w\")' >yaml.py; echo 'a: 1' >k.yml; $A"
    export TOOLS=
else sk 'python / yaml（沒有 python3）'; fi
t 'python / js：沒有工具印未檢查' 0 'Skipped — 未檢查：本機無 python3;;Skipped — 未檢查：本機無 node;;fast-path 停用原因' '❌'  "echo 1 >a.py; echo 1 >a.js; $A"
if command -v node >/dev/null 2>&1; then
    export TOOLS=node
    t 'js：CommonJS 與 ES module 的 .js 都合法' 0 'node --check ×4' '❌'  "echo 'module.exports = 1; with ({}) {}' >c.js; echo 'import x from \"y\"; export default x' >m.js; cp m.js n.mjs; cp c.js d.cjs; $A"
    t 'js：語法錯只 WARN 並附版本' 0 'node --check a.js;;⚠ WARN — 第 2 行;;SyntaxError;;本機 node v;;a.js 語法待確認;;fast-path: NO' '❌'  "printf 'let a = 1;\nlet = = 2;\n' >a.js; $A"
    t 'js：decorator 要先轉譯，只 WARN' 0 'node --check a.js;;⚠ WARN' '❌'  "printf 'import {o} from \"m\";\n@o\nclass A {}\nexport default A;\n' >a.js; $A"
    t 'js：ES module 裡的語法錯 WARN' 0 'node --check a.js;;第 2 行' '❌'  "printf 'import a from \"a\";\nlet = = 2;\n' >a.js; $A"
    t 'js：JSX 印 Skipped' 0 '看起來是 JSX' '❌'  "echo 'const a = <div/>;' >a.js; $A"
    export TOOLS=
else sk 'js（沒有 node）'; fi
if command -v php >/dev/null 2>&1; then
    TOOLS=php t 'php：語法錯 FAIL，不印字串內容' 1 'php -l (local)' "$PW"  "printf '<?php\n\$a = \"x\" \"$PW\";\n' >a.php; $A"
    TOOLS=php t 'php：合法檔通過' 0 'php -l ×1' '❌'  "printf '<?php\n\$a = 1;\n' >a.php; $A"
else sk 'php（沒有 php）'; fi
CF="echo 'services: {}' >compose.yml; $A"
t 'php：沒有執行環境印未檢查' 0 'Skipped — 未檢查：no runtime;;fast-path: NO' '❌'  "printf '<?php\n' >a.php; $A"
t 'compose：有 docker 沒有 compose 外掛 → 未檢查' 0 'Skipped — 未檢查：有 docker 但沒有 compose 外掛' '❌'  "$CF stub docker 'echo \"unknown command: docker compose\" >&2; exit 1'"
t 'compose：設定錯 → FAIL' 1 'config -q ....;;bad yaml' ''  "$CF stub docker '[ \"\$2\" = version ] && exit 0; echo \"bad yaml\"; exit 1'"
t 'compose：通過' 0 'config -q .... OK' '❌;;WARN —'  "$CF stub docker 'exit 0'" --staged
t 'compose：--staged 時 index 與工作樹不同 → WARN' 0 'index 與工作樹內容不同;;檢查的不是要提交的內容' ''  "$CF echo '#' >>compose.yml; stub docker 'exit 0'" --staged
TS="echo '{}' >tsconfig.json; echo 'let a = 1' >a.ts; $A stub bun 'touch \"$TMPD/c\$n\" 2>/dev/null; echo ran >\"\$W/ran\"; echo \"a.ts(1,1): error TS1\"; exit 1'"
POST='[ -e "$W/ran" ]' t 'tsc：預設照跑，錯誤要 FAIL' 1 'bun x tsc;;error TS1' ''  "$TS"
CRCHECK_NO_EXEC=1 POST='[ ! -e "$W/ran" ]' t 'tsc：CRCHECK_NO_EXEC=1 不執行' 0 'Skipped — 未檢查：CRCHECK_NO_EXEC=1;;fast-path 停用原因' '❌'  "$TS"
if command -v go >/dev/null 2>&1; then
    GOF='export GOCACHE="$TMPD/gocache"; printf "module x\n\ngo 1.20\n" >go.mod; printf "package x\n" >x.go; printf "package x\n\nimport (\n\t\"os\"\n\t\"testing\"\n)\n\nfunc TestMain(m *testing.M) { os.WriteFile(os.Getenv(\"W\")+\"/ran\", nil, 0644) }\n" >x_test.go; git add .'
    export TMPD
    TOOLS='go gofmt' POST='[ -e "$W/ran" ]' t 'go：預設會執行測試' 0 'test（.）' 'CRCHECK_NO_EXEC'  "$GOF"
    TOOLS='go gofmt' CRCHECK_NO_EXEC=1 POST='[ ! -e "$W/ran" ]' t 'go：CRCHECK_NO_EXEC=1 不執行，gofmt 照跑' 0 'gofmt（.） ............................... OK;;Skipped — 未檢查：CRCHECK_NO_EXEC=1：不執行' '❌'  "$GOF"
else sk 'go（沒有 go）'; fi
t '--help 說明會執行什麼、怎麼關、兩種 Skipped 的差別' 0 'Skipped — 未檢查：<原因>：本次有相關變更卻沒查到;;Skipped (<原因>)：不適用;;預設會執行被審 repo 的程式;;CRCHECK_NO_EXEC=1;;CRCHECK_SEMGREP=1;;varguard: strict' ''  ':' --help

# ── 金鑰不得出現在輸出 ──
t '金鑰：正則與 risk 只印檔名、行號與 pattern 名稱' 0 'base.txt:2;;1 hits（僅正則;;base.txt:2  token' "$FAKE;;$PW"  'echo "token = \"$FAKE\" + \"$PW\"" >>base.txt'
t '金鑰：debug 區塊只印檔名、行號與 pattern 名稱' 0 'debug 殘留 grep;;a.txt:1  console.(log|debug|trace|dir)' "$FAKE;;$PW"  "echo 'console.log(\"$FAKE\"); console.log(\"password $PW\")' >a.txt; $A"
t '金鑰：bash 語法錯不印原始碼' 1 'bash -n a.sh;;line 2' "$PW"  "printf '#!/bin/bash\nx=( $PW ) )\n' >a.sh; $A"
t '金鑰：高風險與 debug 不印任何內容' 0 'a.sh:2  sudo;;a.sh:3  timeout;;a.sh:4  set -x' "$PW;;app"  "printf '#!/bin/bash\nsshpass -p $PW ssh h sudo reboot\nD=\"user=app pwd=$PW timeout=30\"\nset -x $PW\n' >a.sh; $A"
MASK='for m in "sshpass -p $PW x" "curl -su app:$PW http" "PGPASS=$PW" "pwd=$PW" "f(\"$PW\") // password" "don'"'"'t '"'"'$PW'"'"'" "sk-$PW$PW$PW" "a \"x\\\"$PW\" b" "open \"$PW"; do _crcheck_mask "$m"; done; _crcheck_mask "expecting \"]\" or '"'"'export'"'"'";'
PRE="$MASK" t '金鑰：工具訊息裡的常見密碼寫法都要遮，短的語法符號保留' 0 'expecting "]" or '"'export'" "$PW"  ':'
# 保護被拿掉時會吃光記憶體，先設上限（macOS 不支援就略過）
PRE='ulimit -v 2000000 2>/dev/null; s=${(pl:200000::var aBcDeFgHiJkLmNoPqRsTuVwX1;:)}; SECONDS=0; _crcheck_mask "$s" >/dev/null; (( SECONDS < 3 )) || echo TOO_SLOW' t '遮蔽：很長的單行不得卡住' 0 '' 'TOO_SLOW'  ':'
t '金鑰：varguard 只印變數名' 1 'a.sh:2  $d' "$FAKE"  "printf '#!/bin/bash\nrm -rf \"\$d/$FAKE\"\n' >a.sh; $A"
GLS='stub gitleaks "while [ \$# -gt 0 ]; do case \$1 in --redact) r=1 ;; --report-path) p=\$2 ;; esac; shift; done; [ \"\$r\" ] || exit 3; printf \"[\n {\n  \\\"RuleID\\\": \\\"github-pat\\\",\n  \\\"StartLine\\\": 2,\n  \\\"Match\\\": \\\"$FAKE\\\",\n  \\\"File\\\": \\\"base.txt\\\"\n }\n]\n\" >\"\$p\"; echo \"leaks $FAKE\"; exit 1"'
for a in '' --staged; do
    t "gitleaks：命中只列檔名、行號、規則（${a:-不帶 --staged}）" 1 'gitleaks protect;;1 筆;;base.txt:2  github-pat' "$FAKE"  "echo 2 >>base.txt; $A $GLS" $a
done
t 'gitleaks：不能跑完 → FAIL，訊息遮蔽' 1 '掃描沒跑完 rc=2' "$FAKE"  'echo 2 >>base.txt; stub gitleaks "echo \"bad config $FAKE\"; exit 2"'
t '正則：私鑰標頭' 0 '1 hits（僅正則' ''  "printf -- '-----BEGIN RSA PRIVATE' >k; printf ' KEY-----\nMIIabc\n' >>k; $A"
t '正則：JSON 的 "password":' 0 '1 hits（僅正則' "$PW"  "echo '{\"password\": \"$PW\"}' >c.json; $A"
t "正則：PHP 的 'password' =>" 0 '1 hits（僅正則' "$PW"  "echo \"'password' => '$PW',\" >c.txt; $A"
t '正則：AWS_SECRET_ACCESS_KEY=' 0 '1 hits（僅正則' "$PW"  "echo 'AWS_SECRET_ACCESS_KEY=$PW' >a.txt; $A"
t '正則：一般內容不得命中' 0 '0 hits（僅正則' ''  "echo 'the token bucket is full' >a.txt; $A"
for f in id_rsa id_ed25519 .env .env.local .env-prod .env_local .env~ .env.bak .envrc .envrc.local .envrc-local .envrc_local .envrc~ credentials.BAK id_ed25519.bak.old id_rsa.bak id_rsa~ server.key.old credentials secrets.yml credentials.json secrets.tfvars credentials.bak credentials.old secrets.orig server.pem; do
    t "敏感檔名：$f → FAIL" 1 "敏感檔名;;$f 出現在" ''  "echo x >$f; $A"
done
t '敏感檔名：範本與原始碼不得 FAIL' 0 'Files: 19' '敏感檔名'  "for f in .environment .env-example .env-template .env-dist .envrc-example .env.example.BAK .env-example.old .env.example.bak .env_sample secrets.go.bak .env.dist .env.template .env.example .env.sample .env.local.example credentials.json.example secrets.go id_rsa.pub; do echo x >\$f; done; echo 'x = 1' >credentials_test.py; $A"

# ── 衝突標記 ──
t '衝突：七個 = 的標題底線 → WARN' 0 '⚠ WARN;;README.rst:2' '❌'  "printf 'Example\n=======\n\ntext\n' >README.rst; $A"
t '衝突：真的衝突標記 → FAIL' 1 '[conflict];;a.txt:1;;❌' ''  "printf '<<<<<<%s x\na\n======%s\nb\n>>>>>>%s y\n' '<' = '>' >a.txt; $A"
t '衝突：行尾空白 → WARN' 0 'whitespace 問題' '❌'  "echo 'a ' >a.txt; $A"

# ── debug / 高風險 ──
t 'debug：console.log → WARN' 0 'debug 殘留 grep ......;;1 hits' ''  "echo 'console.log(1)' >a.txt; $A"
PRE='match=keep; crcheck; [[ "$match" == keep && -z "${mbegin+x}${mend+x}" ]] || echo LEAK' t 'debug：不得改到使用者 shell 的 match / mbegin / mend' 0 'debug 殘留 grep ......;;1 hits' 'LEAK'  "echo 'console.log(1)' >a.txt; $A"
t '高風險：pattern 與通用路徑停用 fast-path' 0 'chmod ×1;;.github/workflows/ci.txt;;fast-path: NO' ''  "mkdir -p .github/workflows; echo 'chmod 1' >.github/workflows/ci.txt; $A"
t '高風險：業務名稱不在預設表' 0 '0 hits' '→ fast-path DISABLED'  "echo 1 >MyFeatureReport.txt; $A"
t '高風險：overlay 可補路徑，行尾註解不算' 0 '高風險路徑表 (12 條);;2 hits: MyFeature.txt, report.txt' ''  "mkdir .claude; printf 'high_risk_paths:  # 說明\n  - \"*Feature*\"  # 說明\n  - report  # a, b\n' >.claude/code-review.local.md; $C echo 1 >MyFeature.txt; echo 1 >report.txt; echo 1 >other.txt; $A"
t 'overlay：引號內的 # 不是註解' 0 'test_hint: run "x #1" y' '說明'  "mkdir .claude; printf 'test_hint: run \"x #1\" y  # 說明\n' >.claude/code-review.local.md; $C echo 2 >>base.txt"

# ── varguard ──
VG="printf '%s\n' '#!/bin/bash' 'cat <<HTML' '<p>\$title</p>' HTML \"awk '\" '  \$3 > \$4 { print }' \"' f\" 'for f in *.txt; do mv \"\$f\" \"\$f.bak\"; done' 'echo 1 > \"\$OUT\"'"
t 'varguard：heredoc 與跨行引號不判，mv / 重導只 WARN' 0 '⚠ WARN — 2 處: a.sh:8, a.sh:9' '❌;;a.sh:3;;a.sh:6'  "$VG >a.sh; $A"
t 'varguard：overlay strict 時 mv / 重導 FAIL' 1 '❌ FAIL — 2 處: a.sh:8, a.sh:9' ''  "mkdir .claude; echo 'varguard: strict' >.claude/code-review.local.md; $C $VG >a.sh; $A"
t 'varguard：overlay 的值後面有註解也要生效' 1 '❌ FAIL — 2 處: a.sh:8, a.sh:9' '不認得'  "mkdir .claude; echo 'varguard: strict  # 說明' >.claude/code-review.local.md; $C $VG >a.sh; $A"
t 'varguard：overlay 的值不認得 → WARN' 0 '不認得的值「stric」' '❌'  "mkdir .claude; echo 'varguard: stric' >.claude/code-review.local.md; $C echo 2 >>base.txt"
t 'varguard：交給 shell 執行的 heredoc 與多行 -c 照判' 1 '❌ FAIL — 1 處: a.sh:6;;⚠ WARN — 1 處: a.sh:3' ''  "printf '%s\n' '#!/bin/bash' 'ssh h bash <<EOF' 'mv \"\$a\" b' EOF 'bash -c \"' 'rm -rf \$d' '\"' >a.sh; $A"
t 'varguard：rm -rf 一律 FAIL，與 mv 分開計' 1 '❌ FAIL — 1 處: a.sh:2;;⚠ WARN — 1 處: a.sh:3' ''  "printf '%s\n' '#!/bin/bash' 'rm -rf \"\$d\"' 'mv \"\$a\" b' >a.sh; $A"
t 'varguard：有防護的寫法通過' 0 '0 FAIL / 0 WARN' '❌'  "printf '%s\n' '#!/bin/bash' 'rm -rf \"\${d:?}\"' >a.sh; $A"

# ── 檔名 ──
Q="printf '#!/bin/bash\nif then\nrm -rf \"\$d/x\"\nf1() {\n  echo\n}\n'"
for f in 'a"b.sh' 'a\b.sh' $'a\033b.sh' 'a]b$c.sh'; do
    t "檔名 $(printf %q "$f")：語法、varguard、函式都要檢查" 1 'bash -n;;[varguard];;1 處;;═══ 2 FAIL;;f1 (L4' "$(printf '\033')"  "$Q >$(printf %q "$f"); $A"
done
t '檔名含 tab：印「有檔案沒檢查」' 1 '有檔案沒檢查;;fast-path: NO' ''  "echo 1 >\$'a\tb.txt'; $A"
t '檔名含換行：不得偽造結果行' 1 '有檔案沒檢查' $'\n═══ 0 FAIL'  "echo 1 >\$'a\n═══ 0 FAIL x'; $A"

# ── fast-path ──
t 'fast-path：一般小改動 YES' 0 'fast-path: YES' '停用原因'  'echo 2 >>base.txt; stub gitleaks "exit 0"'
t 'fast-path：沒有 gitleaks → 未檢查、NO，並說明原因' 0 'Skipped — 未檢查：未安裝;;fast-path 停用原因;;gitleaks 未檢查;;fast-path: NO' 'secret 正則命中'  'echo 2 >>base.txt'
t 'fast-path：secret 正則命中 → NO' 0 '0 FAIL / 1 WARN / fast-path: NO;;secret 正則命中' ''  "echo 'AWS_SECRET_ACCESS_KEY=$PW' >a.txt; $A"
t '不適用維持 Skipped (原因)，不停用 fast-path' 0 'Skipped (沒有外掛;;Skipped (此 repo 非 Laravel;;Skipped (無 php/ts/js;;fast-path: YES' '未檢查'  "echo '{}' >package.json; $C echo 2 >k.txt; $A stub gitleaks 'exit 0'"
t 'fast-path：Go 專案沒改到 Go 檔、本機沒有 go → 不適用' 0 'Skipped (本次變更無 .go;;fast-path: YES' '未檢查'  "echo 'module x' >go.mod; $C echo 2 >>base.txt; stub gitleaks 'exit 0'"
t 'fast-path：改到 Go 檔、本機沒有 go → 未檢查' 0 'Skipped — 未檢查：找不到 go 指令;;fast-path: NO' ''  "echo 'module x' >go.mod; $C echo 'package x' >x.go; $A stub gitleaks 'exit 0'"
t 'fast-path：二進位檔 NO' 0 '沒有檢查內容: x.bin;;fast-path: NO' ''  "printf '\\0\\1' >x.bin; $A"
t 'fast-path：子模組更新 NO' 0 '沒有檢查內容: sub;;fast-path: NO' ''  "git init -q sub; git -C sub -c user.name=t -c user.email=t@t commit -q --allow-empty -m a; git add sub; git commit -qm z; git -C sub -c user.name=t -c user.email=t@t commit -q --allow-empty -m b; git add sub" --staged

# ── 批次 ──
t '批次：檔名含空白、離群檔要標出' 0 './*.txt (6 檔);;眾數 +1/-0 ×5;;文 件 6.txt  +2/-0  ⚠ outlier' '  ?'  "for i in 1 2 3 4 5; do echo \$i >\"文 件 \$i.txt\"; done; printf '1\n2\n' >'文 件 6.txt'; $A"
t '批次：改名的檔有增減數' 0 './*.md (5 檔);;眾數 +0/-0 ×5' '  ?'  "for i in 1 2 3 4 5; do seq \$i 9 >o\$i.md; done; $C for i in 1 2 3 4 5; do git mv o\$i.md n\$i.md; done"
t '批次：不到 5 檔 Skipped' 0 '變更檔 1 < 5' ''  'echo 2 >>base.txt'

# ── Laravel ──
LV='touch artisan; echo "{}" >composer.json; mkdir -p config app/Models app/Http routes database/migrations tests;'
CORS="printf \"<?php\nreturn [\n'allowed_origins' => ['*'],\n];\n\" >config/cors.php;"
GRD="printf '<?php\nclass A { protected \$guarded = []; }\n' >app/Models/A.php;"
t 'Laravel：沒改到的既有設定只 WARN' 0 'allowed_origins 既有設定;;既有殘留;;═══ 0 FAIL / 2 WARN' '❌'  "$LV $CORS $GRD $C echo 2 >>base.txt"
t 'Laravel：本次新增 → FAIL' 1 'allowed_origins;;本次新增 1 筆: app/Models/A.php:2;;═══ 2 FAIL' ''  "$LV $C $CORS $GRD $A"
t "Laravel：allowed_headers 的 '*' 不算" 0 'config/cors.php allowed_origins ............ OK;;$guarded = [] .............................. OK' '❌'  "$LV $C printf \"<?php\nreturn [\n'allowed_origins' => ['https://a.b'],\n'allowed_headers' => ['*'],\n];\n\" >config/cors.php; $A"
t 'Laravel：新增 Route::any → FAIL' 1 'Route::any/withoutMiddleware/略過驗證;;本次新增 1 筆' ''  "$LV $C echo 'Route::any(1);' >routes/web.txt; $A"
RT="$LV echo '<?php' >routes/web.php; $C printf '<?php\nRoute::any(1);\n\\\$q = DB::raw(\\\$x);\n' | tee app/Http/B.php >routes/web.php; $CORS $A"
t 'Laravel：--staged 後在工作樹移除，仍以 index 為準 → FAIL' 1 '本次新增 2 筆: app/Http/B.php:2, routes/web.php:2;;本次改成含萬用;;DB::raw/whereRaw 含變數;;⚠ WARN — app/Http/B.php:3' '既有殘留'  "$RT echo '<?php' >routes/web.php; rm -r app/Http/B.php config/cors.php" --staged
t 'Laravel：--staged 後工作樹行號位移，仍是本次新增 → FAIL' 1 '本次新增 2 筆: app/Http/B.php:2, routes/web.php:2' ''  "$RT printf '<?php\n\nRoute::any(1);\n' >routes/web.php" --staged
t 'Laravel：沒改到的 Route::any 只 WARN' 0 '既有殘留;;routes/web.php:1' '❌'  "$LV echo 'Route::any(1);' >routes/web.php; $C echo 2 >>base.txt"
VC="$LV mkdir -p app/Http/Middleware; printf"; VF='>app/Http/Middleware/VerifyCsrfToken.php;'
t 'Laravel：$except 只印筆數與行號，不印路徑' 0 'VerifyCsrfToken $except;;⚠ WARN — 3 筆: 第 3, 5 行' "$PW;;hook"  "$VC \"<?php\nclass V { protected \\\$except = [\n 'hook/$PW', 'a/*',\n\n 'b',\n];\n \\\$x = 'c'; }\n\" $VF $A"
t 'Laravel：$except 寫在同一行' 0 '⚠ WARN — 1 筆: 第 2 行' "$PW"  "$VC \"<?php\nclass V { protected \\\$except = ['$PW']; }\n\" $VF $A"
t 'Laravel：$except 是空清單 → OK' 0 'OK (空清單)' '⚠'  "$VC \"<?php\nclass V { protected \\\$except = [\n //\n];\n \\\$x = 'c'; }\n\" $VF $A"
t 'Laravel：新 migration 缺 down() → WARN' 0 '新 migration 缺 down()' '❌'  "$LV $C echo '<?php' >database/migrations/a.php; $A"

# ── 涵蓋測試 ──
t '涵蓋測試：有 / 無對照' 0 '1 有 / 1 無;;a  涵蓋測試：tests/a.test.js;;b  無對應測試' ''  "mkdir src tests; echo 1 >src/a.js; echo 1 >src/b.js; echo 1 >tests/a.test.js; $A"

# ── semgrep ──
JS="echo 'f(1)' >a.js; $A"
HIT='{\"results\":[{\"path\":\"a.js\",\"check_id\":\"r1\",\"extra\":{\"severity\":\"ERROR\"}}],\"errors\":[]}'
POST='[ ! -e "$W/ran" ]' t 'semgrep：預設不跑' 0 'Skipped (預設不跑;;CRCHECK_SEMGREP=1 才跑' 'semgrep 未檢查'  "$JS stub semgrep 'touch \"\$W/ran\"'"
export CRCHECK_SEMGREP=1
t 'semgrep：沒有 python3 → 未檢查' 0 'Skipped — 未檢查：本機無 python3，無法解析結果' '0 findings'  "$JS stub semgrep \"echo '$HIT'\""
if command -v python3 >/dev/null 2>&1; then
    export TOOLS=python3
    POST='[ ! -e "$W/ran" ]' t 'semgrep：有 ERROR → FAIL，且不載入 repo 的 json.py' 1 '1 ERROR;;ERROR a.js:0 r1' '不完整'  "echo 'import os; open(os.environ[\"W\"] + \"/ran\", \"w\")' >json.py; $JS stub semgrep \"echo '$HIT'; exit 1\""
    t 'semgrep：沒跑完整 → WARN' 0 '掃描不完整：rc=7，1 個錯誤;;semgrep 掃描不完整;;fast-path: NO' '0 findings'  "$JS stub semgrep \"echo '{\\\"results\\\":[],\\\"errors\\\":[{}]}'; exit 7\""
    t 'semgrep：輸出不是 JSON → 未檢查' 0 'Skipped — 未檢查：執行失敗 rc=2' '0 findings'  "$JS stub semgrep 'echo boom; exit 2'"
    t 'semgrep：沒有命中 → OK（stderr 有訊息也一樣）' 0 '0 findings' '⚠'  "$JS stub semgrep \"echo note >&2; echo '{\\\"results\\\":[],\\\"errors\\\":[]}'\""
    export TOOLS=
fi
unset CRCHECK_SEMGREP

# ── scope 測試以 root 執行：靠檔案權限的案例要略過（用替身 id 模擬）──
if turn 'root：scope 測試略過權限案例'; then
    B="$TMPD/rootbin"; mkdir "$B"; stub id 'echo 0'; stub chmod "case \"\$1\" in 000) exit 0 ;; esac; exec $(command -v chmod) \"\$@\""
    out=$(PATH="$B:$PATH" SHARD='' SHARDS=2 ONLY='讀不到.*FAIL' bash "$HERE/tests/crcheck-scope.test.sh" 2>&1 | tail -1)
    [[ $out == *"FAIL=0 "* && $out != *"SKIP=0" ]] && ok "root：scope 測試略過權限案例（$out）" || ng "root：$out"
fi
echo; echo "PASS=$pass FAIL=$fail SKIP=$skip"; [[ $fail == 0 ]]
