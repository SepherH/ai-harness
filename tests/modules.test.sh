#!/bin/zsh
# 模組基本行為：whereami、ipinfo、domaininfo（whois / curl / dig 用替身，不連網）
root=${0:A:h:h}
T=$(mktemp -d) || exit 1
T=${T:A}
trap 'rm -rf "${T:?}"' EXIT
integer pass=0 fail=0
has() { if [[ $2 == *$3* ]]; then (( ++pass )); else (( ++fail )); print -r -- "FAIL $1：輸出沒有「$3」"; print -r -- "$2" | head -5; fi }
hasnt() { if [[ $2 != *$3* ]]; then (( ++pass )); else (( ++fail )); print -r -- "FAIL $1：輸出不該有「$3」"; print -r -- "$2" | head -5; fi }
eq()  { if [[ $2 == $3 ]]; then (( ++pass )); else (( ++fail )); print -r -- "FAIL $1：預期 $3，實際 $2"; fi }

# git 與使用者的真實設定隔離（從 git hook 內執行時也不受 GIT_DIR 等變數影響）
export GIT_COMMON_DIR=/nonexistent GIT_OBJECT_DIRECTORY=/nonexistent   # 故意設定，下一行沒清乾淨時後面會失敗
unset $(git rev-parse --local-env-vars) XDG_CONFIG_HOME AI_HARNESS_HOME
mkdir -p "${T:?}/bin" "${T:?}/home"
export HOME=${T:?}/home GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

# 替身：STUB_LOG 記錄每次呼叫；STUB_WHOIS = whois 回應檔；STUB_CURL=ok 時 curl 回固定 JSON，否則回結束碼 7
cat >"${T:?}/bin/whois" <<'W'
#!/bin/sh
printf 'whois %s\n' "$*" >>"${STUB_LOG:?}"
cat "${STUB_WHOIS:?}"
W
cat >"${T:?}/bin/curl" <<'C'
#!/bin/sh
printf 'curl\n' >>"${STUB_LOG:?}"
[ "$STUB_CURL" = ok ] || exit 7
out= url=
while [ $# -gt 0 ]; do
    case $1 in -o) out=$2; shift ;; http*) url=$1 ;; esac
    shift
done
case $url in
    https://ipinfo.io/2001:db8::1/json) printf '%s' '{"ip":"2001:db8::1","org":"AS64496 Example Org"}' ;;
    https://ipinfo.io/192.0.2.1/json) printf '%s' '{"ip":"192.0.2.1","org":"AS64496 Example Org","country":"ZZ","region":"Test Region","city":"Test City"}' ;;
    http://ip-api.com/json/192.0.2.1\?*) printf '%s' '{"status":"success","isp":"Example ISP","timezone":"Etc/UTC","as":"AS64496 Example Org","mobile":false,"proxy":false,"hosting":true}' ;;
    *) exit 3 ;;
esac >"${out:?}"
printf 200
C
cat >"${T:?}/bin/dig" <<'D'
#!/bin/sh
printf 'dig %s\n' "$*" >>"${STUB_LOG:?}"
echo host.example.com.
D
chmod +x "${T:?}"/bin/*
cat >"${T:?}/whois.ok" <<'R'
Domain Name: EXAMPLE.COM
Registrar: Test Registrar, Inc.
Creation Date: 1995-08-14T04:00:00Z
Registry Expiry Date: 2099-08-13T04:00:00Z
Domain Status: clientTransferProhibited https://icann.org/epp#clientTransferProhibited
Name Server: NS1.EXAMPLE.COM
DNSSEC: unsigned
R
export STUB_LOG=$T/log STUB_WHOIS=$T/whois.ok STUB_CURL=fail PATH=$T/bin:$PATH; : >"${STUB_LOG:?}"
snapshot_restore_helpers() { : }
for f in $root/claude_start.d/{05-net-diag,08-netinfo-security}.zsh; do source $f; done

# ---- whereami ----
mkrepo() { git init -q -b main "${1:?}" && cd "${1:?}" && git commit -q --allow-empty -m init; }
line() { print -r -- "$1" | grep -a -- "$2"; }

cd "${T:?}" && out=$(whereami); has 'whereami：不在 git 內' "$out" '非 git work tree'
R=$T/r; git init -q -b main "${R:?}" && cd "${R:?}"
has 'whereami：尚無 commit 顯示分支名' "$(line "$(whereami)" Branch)" ': main'
echo a >"${R:?}/a" && git add a && git commit -qm a && echo b >>"${R:?}/a" && echo n >"${R:?}/new"
out=$(whereami); has 'whereami：分支' "$out" 'main'
has 'whereami：變更數' "$out" '1 modified, 1 untracked, 0 staged'
hasnt 'whereami：沒有衝突時不印 conflicted' "$out" conflicted
hasnt 'whereami：一般 repo 不印 Channel hint' "$out" 'Channel hint'
hasnt 'whereami：一般 repo 不印 dir 建議' "$out" code-review
hasnt 'whereami：一般 repo 不提 compose' "$out" compose
git checkout -q --detach; has 'whereami：detached' "$(line "$(whereami)" Branch)" '(detached)'
cd "${R:?}/.git" && has 'whereami：在 .git 目錄內' "$(whereami)" '非 git work tree'
git init -q --bare "${T:?}/bare" && cd "${T:?}/bare" && has 'whereami：bare repo' "$(whereami)" '非 git work tree'

# chpwd 有輸出時不可混進解析結果
out=$(cd "${R:?}"; chpwd() { ls }; whereami)
has 'whereami：chpwd 有輸出時的變更數' "$out" '1 modified, 1 untracked, 0 staged'
has 'whereami：chpwd 有輸出時的 submodule 清單' "$out" '此 repo 內無 submodule'

# git 拒絕存取：印出 git 的錯誤，不說成非 git work tree
out=$(cd "${R:?}"; GIT_TEST_ASSUME_DIFFERENT_OWNER=1 whereami)
has 'whereami：擁有者不同時印 git 的錯誤' "$out" 'dubious ownership'
hasnt 'whereami：擁有者不同時不說非 git' "$out" '非 git work tree'
# git 替身：訊息依語系不同；STUB_GIT 有值時改印該錯誤
mkdir -p "${T:?}/gitbin"
cat >"${T:?}/gitbin/git" <<'G'
#!/bin/sh
if [ -n "$STUB_GIT" ]; then printf '%s\n' "$STUB_GIT" >&2
elif [ "$LC_ALL" = C ]; then echo 'fatal: not a git repository' >&2
else echo '致命錯誤：不是 git 版本庫' >&2; fi
exit 128
G
chmod +x "${T:?}/gitbin/git"
has 'whereami：git 訊息為其他語言' "$(PATH=$T/gitbin:$PATH; LC_ALL=C.UTF-8 whereami)" '非 git work tree'
out=$(PATH=$T/gitbin:$PATH; export STUB_GIT=$'fatal: x\e]0;y\xe2\x80\xaez\nsecond'; whereami)
has 'whereami：git 錯誤去掉控制字元' "$out" '(git 無法讀取：fatal: x]0;yz)'
hasnt 'whereami：git 錯誤只印第一行' "$out" second

# 型別變更、git add -N 都算未暫存
R=$T/types; mkrepo "${R:?}"; echo a >"${R:?}/a"; git add a; git commit -qm a; rm "${R:?}/a"; ln -s b "${R:?}/a"
has 'whereami：型別變更' "$(whereami)" '1 modified, 0 untracked, 0 staged'
echo z >"${R:?}/z"; git add -N z
has 'whereami：git add -N' "$(whereami)" '2 modified, 0 untracked, 0 staged'

# 複製：同樣多帶一筆原路徑
R=$T/copy; mkrepo "${R:?}"; git -C "${R:?}" config status.renames copies
printf '%s\n' 1 2 3 4 5 6 7 8 >"${R:?}/a"; git add a; git commit -qm a
cp "${R:?}/a" "${R:?}/b"; echo 9 >>"${R:?}/a"; git add -A
has 'whereami：複製只算一筆' "$(whereami)" '0 modified, 0 untracked, 2 staged'

# 更名：-z 格式多帶一筆原路徑（這裡取 ?? 開頭），不可算成另一個檔
R=$T/mv; mkrepo "${R:?}"; echo a >"${R:?}/?? old"; git add -A; git commit -qm a; git mv '?? old' new
has 'whereami：更名只算一筆' "$(whereami)" '0 modified, 0 untracked, 1 staged'

# 衝突：UU 與 AA 各一
R=$T/conflict; mkrepo "${R:?}"; echo a >"${R:?}/a"; git add a; git commit -qm a
git checkout -qb x; echo x >"${R:?}/a"; echo x >"${R:?}/b"; git add -A; git commit -qm x
git checkout -q main; echo y >"${R:?}/a"; echo y >"${R:?}/b"; git add -A; git commit -qm y; git merge x >/dev/null 2>&1
has 'whereami：衝突獨立計數' "$(whereami)" '0 modified, 0 untracked, 0 staged, 2 conflicted'

R=$T/dd; mkrepo "${R:?}"; h=$(echo a | git hash-object -w --stdin)
printf '100644 %s 1\ta\n' $h | git update-index --index-info
has 'whereami：DD 衝突' "$(whereami)" '0 modified, 0 untracked, 0 staged, 1 conflicted'

# submodule：路徑含空白、括號；變數不外洩
mkrepo "${T:?}/sub"
R=$T/super; mkrepo "${R:?}"
git submodule --quiet add "${T:?}/sub" 'my sub (x)' 2>/dev/null; git submodule --quiet add "${T:?}/sub" plain 2>/dev/null; git commit -qm s
has 'whereami：submodule 路徑含空白' "$(whereami)" '- my sub (x) (clean)'
git -C 'my sub (x)' commit -q --allow-empty -m z; git -C plain commit -q --allow-empty -m z
out=$(whereami)
has 'whereami：含空白的 submodule 狀態' "$out" '- my sub (x) (dirty (commit ahead/behind))'
has 'whereami：含空白的 pointer 變更' "$out" "cd '$R/my sub (x)' && /code-review 'my sub (x)'"
has 'whereami：一般 pointer 變更' "$out" "cd $R/plain && /code-review plain"
mkdir -p "${R:?}/d"; has 'whereami：在子目錄時 cd 指令仍可用' "$(cd "${R:?}/d"; whereami)" "cd $R/plain && /code-review plain"
sm=keep; whereami >/dev/null; eq 'whereami：不覆寫使用者的 sm' "$sm" keep
eq 'whereami：沒有未宣告的變數' "$(setopt warn_create_global; whereami 2>&1 >/dev/null)" ''
cd "${R:?}/plain" && has 'whereami：在 submodule 內' "$(whereami)" "Submodule of : $T/super  (path: plain)"

# 外部字串：路徑中的字面 \033 不可變成 ESC，真正的控制字元要去掉
R=$T/esc; mkrepo "${R:?}"; h=$(git rev-parse HEAD)
print -r -- $'[submodule "s"]\n\tpath = "x\\\\033]0;PWNED\\\\007"\n\turl = ../sub' >"${R:?}/.gitmodules"
printf '160000 %s\t%s\n' $h 'x\033]0;PWNED\007' | git update-index --index-info
out=$(whereami)
has 'whereami：submodule 路徑原樣印出' "$out" '- x\033]0;PWNED\007 (not initialized)'
hasnt 'whereami：submodule 路徑不產生 ESC' "$out" $'\e'
for R in $T/$'d\e]0;x\a' $T/'e\033[2J'; do
    mkdir -p "${R:?}" && cd "${R:?}"; hasnt 'whereami：目錄名不產生 ESC（非 git）' "$(whereami)" $'\e'
    mkrepo "${R:?}"; hasnt 'whereami：目錄名不產生 ESC（git）' "$(whereami)" $'\e'
done

# 控制字元與雙向控制字元：每個會印出外部字串的欄位都要去掉，中文要保留；C 與 UTF-8 結果相同
clean() { hasnt "$1：ESC" "$2" $'\e'; hasnt "$1：U+202E" "$2" $'\xe2\x80\xae'; hasnt "$1：U+2066" "$2" $'\xe2\x81\xa6'; hasnt "$1：U+009B" "$2" $'\xc2\x9b'; }
evil=$'\e\xe2\x80\xae\xe2\x81\xa6\xc2\x9b'
mkdir -p "${T:?}/p${evil}q"; cd "${T:?}/p${evil}q"; clean 'whereami：非 git 的 PWD' "$(whereami)"
R=$T/p${evil}q/compose; mkrepo "${R:?}"; mkdir -p "${R:?}/projects/backend"
git submodule --quiet add "${T:?}/sub" "projects/中${evil}文" 2>/dev/null; git commit -qm s
git -C "projects/中${evil}文" commit -q --allow-empty -m z
for l in C C.UTF-8; do
    out=$(LC_ALL=$l; whereami); clean "whereami：superproject（$l）" "$out"
    has "whereami：submodule 清單保留中文（$l）" "$out" '- projects/中文 (dirty'
    out=$(LC_ALL=$l; cd "projects/中${evil}文"; whereami); clean "whereami：submodule 內（$l）" "$out"
    has "whereami：Channel hint 保留中文（$l）" "$out" 'Channel hint : 中文'
    out=$(LC_ALL=$l; cd "${T:?}/r"; git checkout -q -B $'b\xe2\x80\xae\xe2\x81\xa6\xc2\x9b中文'; whereami)
    eq "whereami：分支名（$l）" "$(line "$out" Branch)" '🌿 Branch       : b中文'
    eq "_whereami_clean：刪除後不可拼出新的控制字元（$l）" "$(LC_ALL=$l; _whereami_clean $'a\xc2\xc2\x9b\x9b\xe2\xe2\x80\xae\x80\xaeb')" ab
done
# shell snapshot 濾掉單底線函式時，由 snapshot_restore_helpers 補回
out=$(unfunction _whereami_clean; snapshot_restore_helpers() { source "$root/claude_start.d/05-net-diag.zsh" }; whereami 2>&1)
has 'whereami：helper 不在時補回' "$out" 'Branch       : main'
hasnt 'whereami：helper 不在時沒有錯誤' "$out" 'not found'

# compose 結構才印 Channel hint 與 dir 建議
R=$T/compose; mkrepo "${R:?}"
hasnt 'whereami：只有名稱叫 compose 不算' "$(whereami)" 'Channel hint'
git submodule --quiet add "${T:?}/sub" projects/backend 2>/dev/null; git commit -qm s
out=$(whereami)
has 'whereami：compose 的 Channel hint' "$out" 'Channel hint : compose'
has 'whereami：compose 的 dir 建議' "$out" 'dir 參數：compose'
echo a >"${R:?}/projects/frontend.txt"; mkdir -p "${R:?}/projects/frontend"; echo k >"${R:?}/projects/frontend/a b.txt"
git add -A; git commit -qm f; echo x >>"${R:?}/projects/frontend/a b.txt"
has 'whereami：compose 檔名含空白的 Channel hint' "$(whereami)" 'Channel hint : frontend'
git checkout -q .; echo n >"${R:?}/projects/frontend/中文.txt"
has 'whereami：compose 中文檔名的 Channel hint' "$(whereami)" 'Channel hint : frontend'
rm "${R:?}/projects/frontend/中文.txt"
cd "${R:?}/projects/backend"; out=$(whereami)
has 'whereami：compose 子專案的 Channel hint' "$out" 'Channel hint : backend'
has 'whereami：compose 子專案的 dir 建議' "$out" 'dir 參數：backend'
cd "${T:?}"

# ---- domaininfo ----
q() { jq -r "$1" <<<$out; }
out=$(domaininfo --json -- 'https://Example.com/path'); eq 'domaininfo：rc' $? 0
eq 'domaininfo：網址剝成網域' "$(q .query.normalized)" example.com
eq 'domaininfo：註冊商' "$(q .data.registrar)" 'Test Registrar, Inc.'
eq 'domaininfo：到期日' "$(q .data.expires_iso | cut -c1-10)" 2099-08-13
eq 'domaininfo：已註冊' "$(q .data.registered)" true
eq 'domaininfo：送給 whois 的值' "$(cat "$STUB_LOG")" 'whois -- example.com'

# 帳密、query、fragment：不查錯網域，也不進入輸出
# 格式：輸入|預期 normalized|預期 query.input
for c in \
    'https://john.doe:SECRET@example.com/|example.com|https://example.com/' \
    'https://u:SEC@RET@example.com:8080/a?token=SECRET#SECRET|example.com|https://example.com:8080/a' \
    'john.doe:SECRET@example.com|example.com|example.com' \
    'u:SECRET@example.com/r/https://foo/|example.com|example.com' \
    'https://example.com/r/https://u:SECRET/|example.com|https://example.com' \
    'https://example.com/r/john.doe%3ASECRET|example.com|https://example.com' \
    'https://example.com/r/john.doe%3aSECRET|example.com|https://example.com' \
    'https://example.com/r/john.doe%40SECRET|example.com|https://example.com' \
    'https://example.com/app;jsessionid=SECRET|example.com|https://example.com/app' \
    'https://example.com/cb?token=SECRET|example.com|https://example.com/cb' \
    'https://example.com/cb#SECRET|example.com|https://example.com/cb' \
    'https://example.com?mail=a@example.net&token=SECRET|example.com|https://example.com' \
    'https://example.com/@user/x|example.com|https://example.com'; do
    f=( "${(@s:|:)c}" )
    : >"${STUB_LOG:?}"; out=$(domaininfo --json -- "${f[1]}" 2>&1)
    eq "domaininfo：正規化 ${f[1]}" "$(q .query.normalized)" "${f[2]}"
    eq "domaininfo：query.input ${f[1]}" "$(q .query.input)" "${f[3]}"
    eq "domaininfo：whois 收到 ${f[1]}" "$(cat "$STUB_LOG")" "whois -- ${f[2]}"
    hasnt "domaininfo：不洩漏 ${f[1]}" "$out" SEC
done
: >"${STUB_LOG:?}"
for c in 'https://u:SECRET@例.example/?t=SECRET' 'https://u.example:p/SECRET@bad_host/' 'https://u.example:SECRET/x@example.com' 'https://u:SECRET@bad_host/?t=SECRET'; do
    hasnt "domaininfo：錯誤訊息不洩漏 $c" "$(STUB_WHOIS=/dev/null domaininfo --json -- $c 2>&1)" SECRET
done
hasnt 'domaininfo：多餘參數不洩漏' "$(domaininfo --json -- example.com 'https://u:SECRET@example.net/?t=SECRET' 2>&1)" SECRET
hasnt 'domaininfo：多餘參數不洩漏（沒寫協定）' "$(domaininfo -- example.com 'u:SECRET@example.net/r/https://foo/' 2>&1)" SECRET
eq 'domaininfo：未知旗標只印旗標名' "$(domaininfo '-uhttps://u:SECRET@example.com' 2>&1 | head -1)" '❌ domaininfo: 未知旗標：-uhttps'
hasnt 'domaininfo：未知旗標不洩漏' "$(domaininfo --json --url='https://u:SECRET@example.net/' 2>&1)" SECRET
# 看不出哪一段是主機（密碼含未編碼的 @ / #，或被 shell 切斷）：拒絕、不查 whois、不印片段
for c in 'https://user:p@ss.example/SECRET@example.com' 'https://john@doe.example/SECRET@example.com' 'https://john.doe:pa/SECRET@example.com' \
    'https://john.doe:p#SECRET@example.com' 'https://john.doe:SECRET' 'john.doe:SECRET' \
    'https://ada:dead:beef/xSECRET@example.com' 'https://ab.cd:12:34/SECRET@example.com' '//john.doe:SECRET' \
    'https:/john.doe:SECRET' 'https:///john.doe:SECRET' 'https://https://john.doe:SECRET' \
    'https://john.doe:/SECRET@example.com' 'https://john.doe:?SECRET@example.com' 'https://john.doe:SE:SECRET' \
    'https://john.doe:123456/SECRET@example.com' 'https://john.doe%3ASECRET' 'https://ada:dead:beef' 'https://ab.cd::5%SECRET' 'https://ab.cd::12' 'https://ab.cd;t=SECRET' 'https://ab.cd&t=SECRET' 'https://ab.cd,SECRET' 'ab.cd::5%SECRET' \
    'john.doe://SECRET' 'john.doe://p/SECRET@example.com' 'https://john.doe:123456' \
    'https://john.doe:/SECRET' 'https://john.doe:@SECRET' \
    'https://john.doe:12/SECRET@example.com' 'https://host.example:8443/@me' 'https://john.doe:12/SECRET#@example.com'; do
    : >"${STUB_LOG:?}"; out=$(domaininfo --json -- "$c" 2>&1); eq "domaininfo：看不出主機 → 2 $c" $? 2
    hasnt "domaininfo：看不出主機不洩漏 $c" "$out" SECRET; hasnt "domaininfo：不印片段 $c" "$out" .example
    eq "domaininfo：看不出主機不查 whois $c" "$(cat "$STUB_LOG")" ''
    hasnt "ipinfo：看不出主機不洩漏 $c" "$(ipinfo --json -- "$c" 2>&1)" SECRET
done
for c in 'https://john@doe.example/SECRET@192.0.2.1' 'u:SECRET@192.0.2.1' 'https://u:SECRET@192.0.2.1' '192.0.2.1?t=SECRET'; do
    out=$(ipinfo --json -- "$c" 2>&1); eq "ipinfo：帶帳密或 query → 2 $c" $? 2
    hasnt "ipinfo：不洩漏 $c" "$out" SECRET; has "ipinfo：說明只收 IP $c" "$out" '只收 IP 本身'
done
for c in 2001:db8::g 192.0.2.1:http; do
    has "ipinfo：打錯的 IP 不叫人去掉 @ $c" "$(ipinfo --json -- "$c" 2>&1)" '不是合法 IP（'
done
for c in 'https://[2001:db8::1]:8443/@me|https://[2001:db8::1]' 'https://[fe80::1%eth0]/|https://[fe80::1%eth0]/'; do
    REPLY=''; _netinfo_show_url "${c%%|*}"; eq "IPv6 的冒號不當成帳密 $c" "$REPLY" "${c#*|}"
done
hasnt 'ipinfo：輸入網址不洩漏' "$(ipinfo --json -- 'https://u:SECRET@example.com/?t=SECRET' 2>&1)" SECRET

: >"${STUB_LOG:?}"
domaininfo -- 'a;id' >/dev/null 2>&1; eq 'domaininfo：不合法輸入 → 2' $? 2
domaininfo -- 192.0.2.1 >/dev/null 2>&1; eq 'domaininfo：IP → 2' $? 2
for c in not-an-ip 'x@192.0.2.1' '192.0.2.1?x'; do ipinfo -- $c >/dev/null 2>&1; eq "ipinfo：不合法輸入 $c → 2" $? 2; done
for c in 2001:db8::g 1:2:3:4:5:6:7 1::2::3; do ipinfo -- $c >/dev/null 2>&1; eq "ipinfo：不合法 IPv6 $c → 2" $? 2; done
eq 'ipinfo：IP 帶多餘內容時說明要去掉什麼' "$(ipinfo --json -- '192.0.2.1#53' 2>/dev/null | jq -r .error)" '只收 IP 本身，請去掉帳密、路徑與 ? # 之後的內容'
eq 'ipinfo：一般不合法輸入的訊息' "$(ipinfo --json -- 192.0.2.999 2>/dev/null | jq -r .error)" '不是合法 IP：192.0.2.999'
eq '不合法輸入不對外查詢' "$(cat "$STUB_LOG")" ''

# whois 的其他回應
export STUB_WHOIS=$T/whois.case
print -r -- $'Registrar: A\e]0;PWNED\aB\xe2\x80\xaeC\xe2\x81\xa6D\xc2\x9bE' >"${STUB_WHOIS:?}"
out=$(domaininfo --json -- example.com); eq 'whois 含 ESC 與雙向控制字元：已移除' "$(q .data.registrar)" 'A]0;PWNEDBCDE'
hasnt 'whois 含 ESC：人類模式' "$(domaininfo -- example.com | grep Registrar)" $'\e'
print -r -- 'No match for "EXAMPLE.COM".' >"${STUB_WHOIS:?}"
out=$(domaininfo --json -- example.com); eq '未註冊：rc' $? 0
eq '未註冊：registered / reason' "$(q '"\(.data.registered) \(.sources.whois.reason)"')" 'false not_found'
print -r -- 'Query rate limit exceeded. Try again later.' >"${STUB_WHOIS:?}"
out=$(domaininfo --json -- example.com 2>/dev/null); eq '限流：rc' $? 5
eq '限流：registered / reason' "$(q '"\(.data.registered) \(.sources.whois.reason)"')" 'null rate_limited'
: >"${STUB_WHOIS:?}"
out=$(domaininfo --json -- example.com 2>/dev/null); eq '空回應：rc' $? 5
eq '空回應：registered / reason' "$(q '"\(.data.registered) \(.sources.whois.reason)"')" 'null empty'

print -r -- 'hello world' >"${STUB_WHOIS:?}"
out=$(domaininfo --json -- example.com 2>/dev/null); eq '無法辨識：rc' $? 4
eq '無法辨識：registered / reason' "$(q '"\(.data.registered) \(.sources.whois.reason)"')" 'null unparsed'

# ---- ipinfo ----
: >"${STUB_LOG:?}"
out=$(ipinfo --json -- 192.0.2.1 2>/dev/null); eq 'ipinfo：來源全失敗 → 5' $? 5
export STUB_CURL=ok
out=$(ipinfo --json -- 192.0.2.1); eq 'ipinfo：成功 rc' $? 0
eq 'ipinfo：asn' "$(q .data.asn)" AS64496
eq 'ipinfo：org' "$(q .data.org)" 'Example Org'
eq 'ipinfo：isp' "$(q .data.isp)" 'Example ISP'
eq 'ipinfo：location' "$(q .data.location)" 'ZZ / Test Region / Test City'
eq 'ipinfo：ptr（dig 替身）' "$(q .data.ptr)" host.example.com
has 'ipinfo：dig 用的是替身' "$(cat "$STUB_LOG")" '-x 192.0.2.1'

for c in 2001:db8:0:0:0:0:0:1 2001:DB8::1 0:0:0:0:0:ffff:192.0.2.1; do
    : >"${STUB_LOG:?}"; ipinfo --json -- $c >/dev/null 2>&1; has "ipinfo：查詢 IPv6 $c" "$(cat "$STUB_LOG")" "-x $c"
    eq "ipinfo：IPv6 照原樣顯示 $c" "$(ipinfo --json -- $c 2>/dev/null | jq -r .query.input)" "$c"
done
out=$(ipinfo --json -- 2001:db8::1 2>/dev/null); eq 'ipinfo：只有一個來源成功 → 4' $? 4
eq 'ipinfo：IPv6 的 asn' "$(q .data.asn)" AS64496
: >"${STUB_LOG:?}"; out=$(ipinfo --json -- 192.168.0.1); eq 'ipinfo：私網段 rc' $? 0
eq 'ipinfo：私網段' "$(q .data.private_range)" true
eq 'ipinfo：私網段不對外查詢' "$(cat "$STUB_LOG")" ''
ipinfo --json -w -- 192.0.2.1 >/dev/null 2>&1
eq 'ipinfo：-w 送給 whois 的值' "$(grep '^whois' "$STUB_LOG")" 'whois -- 192.0.2.1'

# 缺依賴時依平台提示安裝方式
mkdir -p "${T:?}/nodeps" && ln -s "$(command -v jq)" "${T:?}/nodeps/jq"
for c in 'darwin23.0|brew install' 'linux-gnu|sudo apt install'; do
    has "ipinfo：缺 curl（${c%%|*}）" "$(PATH=$T/nodeps; OSTYPE=${c%%|*}; ipinfo 192.0.2.1 2>&1)" "${c#*|} curl"
    has "domaininfo：缺 whois（${c%%|*}）" "$(PATH=$T/nodeps; OSTYPE=${c%%|*}; domaininfo example.com 2>&1)" "${c#*|} whois"
done

# slash command：沒有 AI_HARNESS_HOME 時停下，不建立目錄
cmds=( domaininfo ipinfo )
[[ -d $root/cc-profiles ]] || { cmds=(); echo 'SKIP slash command：沒有 cc-profiles/（只複製了部分檔案）'; }
for c in $cmds; do
    l=$(grep '^TS=' "$root/cc-profiles/global/.claude/commands/$c.md")
    out=$(HOME=${T:?}/home zsh -fc "$l; echo CONTINUED" 2>&1)
    has "/$c：提示載入 claude_start.sh" "$out" claude_start.sh
    hasnt "/$c：不繼續執行" "$out" CONTINUED
done
eq 'slash command 不在家目錄建立檔案' "$(ls -A "${T:?}/home")" ''

# pre-commit 測試與呼叫端隔離：帶 GIT_DIR 時不可動到該 repo，也不受全域 gpgsign 影響（gitleaks 用替身）
cat >"${T:?}/bin/gitleaks" <<'L'
#!/bin/sh
[ -z "$(git diff --cached 2>&1 >/dev/null)" ] || echo 'git error encountered'
! git diff --cached 2>/dev/null | grep -q '^+.*ghp_[A-Za-z0-9]'
L
chmod +x "${T:?}/bin/gitleaks"
mkrepo "${T:?}/victim"; cd "${T:?}"; cp "${T:?}/victim/.git/config" "${T:?}/victim.config"
printf '[commit]\n\tgpgsign = true\n[gpg]\n\tprogram = false\n' >"${T:?}/gpg.config"
out=$(GIT_DIR=$T/victim/.git sh "$root/tests/pre-commit.test.sh" 2>&1); eq 'pre-commit 測試：帶 GIT_DIR' "$out" 'pass=5 fail=0'
eq 'pre-commit 測試：不在呼叫端 repo 建 commit' "$(git -C "${T:?}/victim" rev-list --count HEAD)" 1
eq 'pre-commit 測試：不改呼叫端 repo 設定' "$(cat "$T/victim/.git/config")" "$(cat "$T/victim.config")"
out=$(GIT_CONFIG_GLOBAL=$T/gpg.config sh "$root/tests/pre-commit.test.sh" 2>&1); eq 'pre-commit 測試：全域 gpgsign' "$out" 'pass=5 fail=0'
out=$(GIT_CONFIG_NOSYSTEM=0 GIT_CONFIG_SYSTEM=$T/gpg.config sh "$root/tests/pre-commit.test.sh" 2>&1); eq 'pre-commit 測試：系統 gpgsign' "$out" 'pass=5 fail=0'

print "pass=$pass fail=$fail"
(( fail == 0 ))
