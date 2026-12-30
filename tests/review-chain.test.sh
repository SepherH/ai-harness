#!/bin/zsh
# /code-review、/review-fix 的整合檢查：文件提到的檔案、agent、工具都存在；全新家目錄載入入口後，送審到 commit 前核對走得通
root=${0:A:h:h}
T=$(mktemp -d) || exit 1
T=${T:A}
trap 'rm -rf "${T:?}"' EXIT
integer pass=0 fail=0
ok() { if [[ $2 == $3 ]]; then (( ++pass )); else (( ++fail )); print -r -- "FAIL $1：預期 $3，實際 $2"; fi }
cmds=$root/cc-profiles/global/.claude/commands agents=$root/cc-profiles/global/.claude/agents

# 文件引用
for f in ${(uf)"$(grep -rhoE '(code-review[a-z-]*|review-fix|commit-examples)\.md' $cmds)"}; do ok "引用的檔存在 $f" "$([[ -f $cmds/$f ]] && print y)" y; done
for a in ${(uf)"$(grep -rhoE 'subagent_type:"[a-z-]+"' $cmds | cut -d'"' -f2)"}; do
  ok "agent 存在 $a" "$([[ $a == general-purpose || -f $agents/$a.md ]] && print y)" y
done

# 全新家目錄：git 與使用者的真實設定隔離，PATH 拿掉呼叫端可能已有的同名工具
unset $(git rev-parse --local-env-vars) XDG_CONFIG_HOME AI_HARNESS_HOME AI_HARNESS_DISABLE AI_HARNESS_LINK CC_LOG_DIR CLAUDE_CONFIG_DIR
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 HOME=${T:?}/home
for d in $path; do [[ -e $d/crgate || -e $d/crcheck ]] && path=(${path:#$d}); done
mkdir -p "${T:?}/home" "${T:?}/shop/src"
cd "${T:?}/shop" && git init -q . && git config user.name t && git config user.email t@example.invalid || exit 1
print 'def total(xs):\n    return sum(xs)' >"${T:?}/shop/src/cart.py"; git add . && git commit -qm init || exit 1
print 'def total(xs):\n    return sum(xs) / 0' >"${T:?}/shop/src/cart.py"

run() { zsh -fc 'source "$1/claude_start.sh" 2>/dev/null; shift; eval "$1"' _ "$root" "$1" 2>&1 }
ok '工具都找得到' "$(run 'for t in whereami crcheck crgate mutcheck fixturecheck; do command -v $t >/dev/null || print "缺 $t"; done')" ''
ok '指令已連結' "$(run '[[ -L ~/.claude/commands/code-review.md && -L ~/.claude/commands/review-fix.md && -L ~/.claude/agents/opus-reviewer.md ]] && print y')" y
out=$(run 'crcheck'); ok 'crcheck 跑得完' "${${(M)${(f)out}:#═══ * FAIL*}:+y}" y
[[ -f $root/claude_start.d/06-crcheck-project.zsh ]] || ok '沒有外掛時略過專案規則' "${${(M)out:#*Skipped*沒有外掛函式 _crcheck_project*}:+y}" y

D=$(run 'print -r -- $CC_LOG_DIR/code-review'); mkdir -p "${D:?}"
P=$D/cr-shop-20260101000000-r1-all
out=$(run "crgate capture --run 20260101000000 --round 1 --group all --policy basic --out '$P-dump.md' -- src/cart.py"); ok 'capture' $? 0
sum=$( (sha256sum "$P-dump.md" 2>/dev/null || shasum -a 256 "$P-dump.md") | cut -d' ' -f1)
report() { print -rl -- 'CRGATE-REPORT v1' "run=20260101000000 round=$1 group=all diff=$2" status=DONE $3 'CRGATE-END' }
report 1 $sum $'finding=1|RED|new|D5|src/cart.py:2\ntotal=RED:1,IMPORTANT:0,GENERAL:0,BLUE:0' >"${P:?}-findings.md"
run "crgate reviewed --run 20260101000000 --round 1 --group all --findings '$P-findings.md'" >/dev/null; ok 'reviewed' $? 0
print 'fix: 測試' >"${T:?}/msg"
snap() { run "crgate snap --run 20260101000000 --msg-file '$T/msg' -- src/cart.py" }
snap >/dev/null; ok '有未解決的必修項時擋下' $? 4

print 'def total(xs):\n    return sum(xs) + 0' >"${T:?}/shop/src/cart.py"
snap >/dev/null; ok '改過但沒重審時擋下' $? 4
P=$D/cr-shop-20260101000000-r2-all
run "crgate capture --run 20260101000000 --round 2 --group all --policy basic --out '$P-dump.md' -- src/cart.py" >/dev/null
sum=$( (sha256sum "$P-dump.md" 2>/dev/null || shasum -a 256 "$P-dump.md") | cut -d' ' -f1)
report 2 $sum $'review=r1-all-1|accept|src/cart.py\ntotal=RED:0,IMPORTANT:0,GENERAL:0,BLUE:0' >"${P:?}-findings.md"
run "crgate reviewed --run 20260101000000 --round 2 --group all --findings '$P-findings.md'" >/dev/null; ok '再審登記' $? 0
out=$(snap); ok '審過後放行' $? 0
ok '有核對碼' "${${(M)${(f)out}:#CRGATE=*}:+y}" y
tok=${${(M)${(f)out}:#CRGATE=*}#CRGATE=} tree=${${(M)${(f)out}:#tree=*}#tree=}
verify() { run "crgate verify $tok --msg-file '$T/msg'" }
ok '過程檔不寫進被審專案' "$(git status --porcelain)" ' M src/cart.py'

git add src/cart.py
verify >/dev/null; ok 'stage 的內容與審過的相同時放行' $? 0
print '# 偷改' >>"${T:?}/shop/src/cart.py"; git add src/cart.py
verify >/dev/null; ok '審過後又改內容時擋下' $? 1
print 'def total(xs):\n    return sum(xs) + 0' >"${T:?}/shop/src/cart.py"; git add src/cart.py
git commit -qF "${T:?}/msg"; ok 'commit 的內容就是審過的內容' "$(git rev-parse 'HEAD^{tree}')" "$tree"

# 安全條文：公開版使用者沒有別的防護，刪掉就等於放行
rule() { ok "安全條文：$1" "$(grep -cE -- "$3" $cmds/$2 | sed 's/^[1-9][0-9]*$/y/')" y }
rule '不得自動 commit' code-review.md '未得明確授權 → \*\*禁止\*\*執行任何 `git add` / `git commit`'
rule '不得整批 stage' code-review-commit.md '^\*\*禁止\*\*.*`git add -A`'
rule '不得略過 hook' code-review-commit.md '^\*\*禁止\*\*.*`git commit --no-verify`'
rule '未授權不得 push' code-review-commit.md '^\*\*禁止\*\*.*未經用戶明確要求就 `git push`'
rule '不得 force push' code-review-commit.md '^\*\*禁止\*\*.*force push'
rule '修復流程 push 不得 force' review-fix.md 'push 非 force'
rule '敏感檔不得納入' code-review.md '拒絕納入'
rule '變異測試在副本上跑' code-review.md 'mktemp -d.*不得對使用者的工作樹跑'
rule 'commit 前核對內容' code-review-commit.md 'add -- <files> && crgate verify <token> .* && git commit -F'
rule '含糊回覆不算授權' code-review.md '「好」「嗯」「ok」一律視為\*\*不\*\*授權'
rule '預授權也要明確回覆' review-fix.md '其他任何回覆一律視為 no'
rule '缺工具就停止' code-review.md '找不到這些工具時.*然後停止'
rule '不可信的程式不執行' code-review.md '變更是否可信（不可信 → 不執行被審程式'
rule '不可信時機械檢查不執行' code-review.md '^\*\*審別人的程式\*\*.*CRCHECK_NO_EXEC=1'
rule '不可信時不跑 Go 測試' code-review-lang.md '任務寫明變更不可信 → 三者都不跑'
rule '不可信時不做變異掃描' review-fix.md '變更不可信.*整段不跑'
rule '授權旗標只能來自使用者' review-fix.md '模型不得自行帶授權旗標呼叫本命令'
rule 'push 前查不可推送名單' review-fix.md '先查 .*「不可推送名單」，rc≠0 → 不 push'
rule '替身檢查不得放行' review-fix.md '`CRCHECK-OVERRIDE` → 依 ⑥ 標 `\[blocked\]`'

print "pass=$pass fail=$fail"
(( fail == 0 ))
