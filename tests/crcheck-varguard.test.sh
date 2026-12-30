#!/bin/zsh
# crcheck varguard 判定測試：直接呼叫 crcheck_varguard_line / crcheck_varguard_scan（06-crcheck.zsh）
# 用法：zsh tests/crcheck-varguard.test.sh   全綠 exit 0；任一失敗 exit 1
# 末段做變異自驗：把判定函式換成「永遠 PASS」後重跑同一批 FAIL 案例，必須全數變紅，否則本測試判失敗。
emulate -R zsh
setopt no_nomatch

HERE="${0:A:h}"
source "${HERE:h}/claude_start.d/06-crcheck.zsh" || { print -r -- "FAIL: 無法 source 06-crcheck.zsh"; exit 1; }

typeset -i PASS=0 FAILN=0
ok()  { PASS+=1;  print -r -- "  ok   $1" }
bad() { FAILN+=1; print -r -- "  FAIL $1" }

# want: FAIL = 應判違規（回傳 1）、PASS = 應判合格（回傳 0）
typeset -a CASES=(
    'FAIL' 'rm -rf "$D/x"'
    'PASS' 'rm -rf "${D:?}/x"'
    'PASS' 'rm -rf "${D:?D 未設}/x"'
    'FAIL' 'rm -rf "${D}/x"'
    'FAIL' 'rm -fr $D'
    'FAIL' 'rm -r -f "$D"'
    'PASS' 'rm -f "$D"'
    'FAIL' 'mv "$SRC" "$DST/y"'
    'PASS' 'mv "${SRC:?}" "${DST:?}/y"'
    'FAIL' 'echo x > "$OUT"'
    'FAIL' 'echo x >> "${OUT}"'
    'FAIL' 'cmd 2> "$ERR"'
    'PASS' 'echo x >/dev/null'
    'PASS' 'echo x > /dev/null 2>&1'
    'PASS' 'echo x >&2'
    'PASS' 'echo "a > $b"'
    'PASS' '(( n > $max )) && echo hi'
    'PASS' '[[ $a > $b ]] && echo ok'
    'PASS' '# rm -rf "$D"'
    'PASS' 'rm -rf "$HOME/.cache/x"'
    'FAIL' 'rm -rf "$TMPDIR/x"'
    'PASS' 'rm -rf "${TMPDIR:-/tmp}/x"'
    'FAIL' 'rm -rf "${TMPDIR:-}/x"'
    'FAIL' 'rm -rf "$1/x"'
    'PASS' 'rm -rf "$@"'
    'PASS' 'rm -rf "${files[@]}"'
    'FAIL' 'cd x && rm -rf "$d" || true'
    'PASS' 'cat < "$IN"'
)

run_cases() {
    local -i k
    for (( k = 1; k < ${#CASES}; k += 2 )); do
        crcheck_varguard_line "${CASES[k+1]}"
        if (( $? )); then got=FAIL; else got=PASS; fi
        if [[ "$got" == "${CASES[k]}" ]]; then ok "[$got] ${CASES[k+1]}"; else bad "want ${CASES[k]} got $got: ${CASES[k+1]}"; fi
    done
}

# scan：只看 diff 的 + 行、只看 shell 檔、無副檔名看 shebang
run_scan() {
    local tdir out rc
    tdir="$(mktemp -d)"
    print -r -- '#!/usr/bin/env bash' >| "${tdir:?}/tool"
    print -r -- 'just text' >| "${tdir:?}/notes"
    local -a diff=(
        'diff --git a/a.sh b/a.sh'
        '--- a/a.sh'
        '+++ b/a.sh'
        '@@ -10,2 +10,3 @@'
        '-rm -rf "$OLD/x"'
        ' rm -rf "$CTX/x"'
        '+rm -rf "$D/x"'
        '+rm -rf "${D:?}/y"'
        'diff --git a/tool b/tool'
        '--- a/tool'
        '+++ b/tool'
        '@@ -0,0 +1 @@'
        '+echo x > "$OUT"'
        'diff --git a/notes b/notes'
        '--- a/notes'
        '+++ b/notes'
        '@@ -0,0 +1 @@'
        '+rm -rf "$D/x"'
        'diff --git a/README.txt b/README.txt'
        '--- a/README.txt'
        '+++ b/README.txt'
        '@@ -0,0 +1 @@'
        '+rm -rf "$D/x"'
    )
    out="$(print -rl -- "${diff[@]}" | _crcheck_flatten_added | crcheck_varguard_scan "$tdir")"; rc=$?
    local -a locs=("${(@f)out}"); locs=("${(@)locs%%$'\t'*}"); locs=(${locs:#})
    [[ "$rc" == 1 ]] && ok "scan rc=1" || bad "scan rc=$rc (want 1)"
    [[ "${(j: :)locs}" == "a.sh:10 tool:1" ]] && ok "scan 只報 + 行 shell 違規: ${(j: :)locs}" \
        || bad "scan 位置不符: '${(j: :)locs}' (want 'a.sh:10 tool:1')"
    out="$(print -rl -- 'x.md:3'$'\t''rm -rf "$D"' | crcheck_varguard_scan "$tdir")"; rc=$?
    [[ "$rc" == 3 && -z "$out" ]] && ok "scan 無 shell 行 rc=3" || bad "scan 無 shell 行 rc=$rc out=$out"
    out="$(print -rl -- 'y.zsh:1'$'\t''rm -rf "${D:?}"' | crcheck_varguard_scan "$tdir")"; rc=$?
    [[ "$rc" == 0 && -z "$out" ]] && ok "scan 全過 rc=0" || bad "scan 全過 rc=$rc out=$out"
    rm -rf "${tdir:?}"
}

# 哪一種寫法違規：rm -rf 與其他要分得開，呼叫端才能給不同級別
run_kind() {
    local l w
    for l w in 'rm -rf "$D/x"' rm  'mv "$A" b' other  'echo x > "$OUT"' other  'mv "$A" b; rm -rf "$D"' rm  'rm -rf "${D:?}"; mv "$A" b' other; do
        crcheck_varguard_line "$l"
        [[ "${reply[1]}" == "$w" ]] && ok "[$w] $l" || bad "want $w got ${reply[1]}: $l"
    done
}

# 內文交給 shell 執行的 heredoc 與跨行引號要判；同樣寫法但當資料用的不判。變數名 y 開頭 = 該報、n 開頭 = 不該報
run_exec() {
    local tdir out line; local -i ln=0
    tdir="$(mktemp -d)"
    cat >| "${tdir:?}/a.sh" <<'SH'
#!/bin/bash
ssh h bash <<EOF
rm -rf "$y01"
EOF
cat <<EOF | sudo bash
rm -rf "$y02"
EOF
ssh h "cat > /x" <<EOF
rm -rf "$n01"
EOF
bash run.sh <<EOF
rm -rf "$n02"
EOF
x=$(ssh $SSH_OPTS u@h <<EOF
rm -rf "$y03"
EOF
)
(zsh <<EOF
rm -rf "$y04"
EOF
)
su - u -c "rm -rf \"$y05\"
rm -rf $y06"; rm -rf "$y07"
python3 -c "
rm -rf $n03
"
eval '
rm -rf "$y08"
'
bash -s arg 2>&1 <<-EOF
	rm -rf "$y09"
	EOF
sudo -u x \
  sh -c '
rm -rf "$y10"
'
cat >bash <<EOF
rm -rf "$n04"
EOF
bash -c "$(cat <<EOF
rm -rf "$y11"
EOF
)"
ssh -p 22 "$h" <<'EOF'
rm -rf "$y12"
EOF
ssh h "
rm -rf $y13
"
git commit -m bash -F - <<EOF
rm -rf "$n05"
EOF
bash -c "true" "
rm -rf $n06
"
/bin/sh -e <<A; cat <<B
rm -rf "$y14"
A
rm -rf "$n07"
B
docker exec -i c bash -o pipefail <<EOF
rm -rf "$y15"
EOF
su <<EOF
rm -rf "$y16"
EOF
rm -rf "$y17"
bash -c "
true"; mv "$y18" b
ssh -T \
  host <<EOF
mv "$y19" b
EOF
SH
    bash -n "$tdir/a.sh" || bad "exec 測試檔本身語法錯"
    out="$(while IFS= read -r line; do ln+=1; print -r -- "a.sh:$ln"$'\t'"$line"; done < "$tdir/a.sh" | crcheck_varguard_scan "$tdir" | cut -f2 | command grep -oE '[yn][0-9]+' | tr '\n' ' ')"
    local -a want=(y{01..19})
    [[ "$out" == "${(j: :)want} " ]] && ok "交給 shell 執行的內文照判，資料不判" || bad "交給 shell 執行的內文不符: $out"
    rm -rf "${tdir:?}"
}

# heredoc 與跨行引號內文不判，但它們前後與中間的指令照判
run_ctx() {
    local tdir out line; local -i ln=0
    tdir="$(mktemp -d)"
    cat >| "${tdir:?}/a.sh" <<'SH'
#!/bin/bash
cat <<HTML
<p>$title</p>
rm -rf "$in_heredoc"
HTML
awk '
  $3 > $4 { print }
' "$f"; rm -rf "$after_quote"
x="$(
  rm -rf "$in_subst"
)"
y="$(case $1 in a) echo "$in_case" ;; esac
  rm -rf "$after_case")"
cat <<-'E1' <<E2
	rm -rf "$one"
	E1
rm -rf "$two"
E2
rm -rf "$after_heredoc"
echo $((1 << 2)) "${x#"${x%%'"'*}"}" $# # it's a comment
rm -rf "$after_arith"
echo "中文
rm -rf $in_dquote 中文"; rm -rf "$after_dquote"
cat <<< "$here"
rm -rf "$after_herestr"
SH
    bash -n "$tdir/a.sh" || bad "ctx 測試檔本身語法錯"
    out="$(while IFS= read -r line; do ln+=1; print -r -- "a.sh:$ln"$'\t'"$line"; done < "$tdir/a.sh" | crcheck_varguard_scan "$tdir" | cut -f2 | tr -d '"$' | tr '\n' ' ')"
    [[ "$out" == "after_quote in_subst after_case after_heredoc after_arith after_dquote after_herestr " ]] && ok "ctx: $out" || bad "ctx 不符: $out"
    print -r -- $'#!/bin/bash\necho "沒關的引號\nrm -rf "$D"' >| "${tdir:?}/b.sh"
    out="$(print -r -- 'b.sh:3'$'\t''rm -rf "$D"' | crcheck_varguard_scan "$tdir")"
    [[ -n "$out" ]] && ok "ctx: 引號對不起來時退回單行判定" || bad "ctx: 引號對不起來就漏掉 rm -rf"
    rm -rf "${tdir:?}"
}

# 真實樣式的部署腳本：同一行的 ssh / bash -c 內文、\$ 在遠端才展開的寫法要判；引號內文與設定檔內容不判。y 開頭 = 該報、n 開頭 = 不該報
run_deploy() {
    local tdir out line; local -i ln=0
    tdir="$(mktemp -d)"
    cat >| "${tdir:?}/a.sh" <<'SH'
#!/bin/bash
# y = 該報，n = 不該報
ssh h "rm -rf $y01/old"
ssh -p 22 "$h" "rm -rf \"\$y02/old\"" >/dev/null 2>&1
bash -c "rm -rf $y03"
bash -c 'rm -rf "$y04"' _ a
out=$(ssh h "rm -rf \$y05/x; echo done")
if ! sudo -u u sh -c "cd /x && rm -rf \$y06"; then echo; fi
docker exec "$c" bash -lc "rm -rf $y07/*"
eval "rm -rf \"$y08\""
echo "result: $(ssh h "cat f") -> $n01"
echo "ssh h rm -rf $n02 > $n03"
printf 'bash -c "%s"\n' "rm -rf $n04"
ssh h "echo \"a > \$n05\""
ssh h "awk '\$3 > \$n06 {print}' f; sed -n \"s/a > \$n07/b/p\" f"
ssh h "rm -rf \"\${n08:?}/x\"; rm -rf \$HOME/x; test \$((a > n09)) = 1"
ssh h 'jq ".a > \$n10" f' | jq --arg v "$n11" '.a > $n12'
sed -i "s/bash -c/rm -rf $n13/" f
awk "\$3 > $n14" f
trap 'rm -rf "$n15"' EXIT
bash run.sh "rm -rf $n16"
ssh "rm -rf $n17"
ssh h bash <<EOF
rm -rf "\$y09/old"
awk '
  \$3 > \$n18 { print }
' f
# don't
rm -rf \$y10
cat > /etc/x.conf <<CONF
<p>\$n19</p>
echo it's > \$n20
CONF
echo "a
 > \$n21"
rm -rf \\\$n22; echo "x > \$n23"
rm -rf "\${n24:?}"; mv \$y11 b
EOF
ssh h bash <<'EOF'
rm -rf \$n25
rm -rf "$y12"
EOF
cat <<EOF
rm -rf \$n26
EOF
ssh h "
rm -rf \$y13
awk '
 \$1 > \$n27 {print}
' f
rm -rf \"\$y14\"; echo \"b > \$n28\"
"; echo "\$n29 > $n30"; rm -rf "$y15"
X=("$a" "bash" "rm > $n31"); bash -c > "$y22log" "rm -rf $y16"
ssh h "true" && ssh h "rm -rf $y17"; bash -c "true" "rm -rf $n33"
su - app -c "rm -rf ${y18}/tmp"; curl "$u" -d "a > $n34"
psql -c "select 1 where a > $n35"; ssh h "psql -c \"select a > \$n36\""
docker run --rm -v "$PWD:/w" -e "A=$b" img \
  bash -c "rm -rf \$y19"
/usr/bin/ssh -i "$k" -o "ProxyCommand=ssh -W %h:%p $n37" "$h" "rm -rf \$y20"
ssh h "ls /中文; rm -rf \$y21/中文"
ssh h <<< "
rm -rf $y23/old
"
ssh h <<< "rm -rf $y24/x"
ssh h <<<"rm -rf $y25/x"
ssh h bash <<< "rm -rf $y26/x"
bash <<< "rm -rf \"\$y27/x\""
bash -s a <<< 'rm -rf "$y28/x"'
sudo bash <<< "rm -rf $y29" >/dev/null
cat <<< "rm -rf $n38"
while read -r a; do echo "$a"; done <<< "rm -rf $n39"
bash -c 'cat' <<< "rm -rf $n40"
bash run.sh <<< "rm -rf $n41"
ssh h "cat > f" <<< "rm -rf $n42"
ssh h cat <<< "rm -rf $n43"
grep x <<< "a > $n44"; rm -rf "$y30"
jq . <<< "$json" > "$y31"
eval "$(cat <<< "rm -rf $n45")"
read -r a b <<< "bash x > $n46"
ssh h <<< "
awk '\$1 > \$n47' f
echo \"a > \$n48\"
rm -rf \$y32
"; echo "ssh > $n49"
x=$(ssh h <<< "rm -rf $y33"); mv a "$y34"
ssh h <<< 'rm -rf "${n50:?}"'
ssh h <<< "uptime" > "$y35"
SH
    bash -n "$tdir/a.sh" || bad "deploy 測試檔本身語法錯"
    out="$(while IFS= read -r line; do ln+=1; print -r -- "a.sh:$ln"$'\t'"$line"; done < "$tdir/a.sh" | crcheck_varguard_scan "$tdir" | cut -f2 | command grep -oE '[yn][0-9]+' | sort | tr '\n' ' ')"
    local -a want=(y{01..35})
    [[ "$out" == "${(j: :)want} " ]] && ok "部署腳本：會執行的內文照判，資料不判" || bad "部署腳本不符: $out"
    rm -rf "${tdir:?}"
}

# 單行裡有上萬個帶引號的字時，時間不得隨長度平方增加
run_long() {
    local -F SECONDS=0
    print -r -- "X=(${(pl:80000::"item1" :)})" | crcheck_varguard_ctx >/dev/null
    (( SECONDS < 3 )) && ok "很長的單行陣列不卡住" || bad "很長的單行陣列花了 ${SECONDS}s"
}

print -r -- "── 判定案例"
run_cases
run_kind
print -r -- "── scan"
run_scan
run_ctx
run_exec
run_deploy
run_long

# 變異自驗：判定函式換成永遠 PASS → 原本 FAIL 的案例必須全部被測出來（子 shell 隔離）
print -r -- "── 變異自驗（crcheck_varguard_line ≡ return 0）"
mut="$(
    crcheck_varguard_line() { REPLY=""; return 0 }
    PASS=0; FAILN=0
    run_cases >/dev/null
    run_scan >/dev/null
    print -r -- "$FAILN"
)"
typeset -i want_red=0 k
for (( k = 1; k < ${#CASES}; k += 2 )); do [[ "${CASES[k]}" == FAIL ]] && want_red+=1; done
want_red+=2   # scan rc=1 與 scan 位置兩項也必須變紅
if (( mut >= want_red )); then
    ok "變異後 ${mut} 項變紅（預期 ≥ ${want_red}）"
else
    bad "變異後僅 ${mut} 項變紅（預期 ≥ ${want_red}）→ 測試抓不到判定失效"
fi

print -r -- "pass=${PASS} fail=${FAILN}"
(( FAILN == 0 ))
