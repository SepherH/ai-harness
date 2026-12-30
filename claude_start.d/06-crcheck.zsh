# ============================================
# crcheck — code review 一鍵機械前檢（可手動執行，也供 code review 流程呼叫）
# ============================================
# 設計動機：code review 若全靠模型推理，「通過」就沒有指令輸出支撐。
#   crcheck 把可機械化的檢查壓成「一次 Bash call、固定格式」，
#   審查時只讀輸出、不重跑指令；FAIL 行直接視為必修，不交給模型判斷。
#
# 用法：crcheck [--staged] [@path ...]
#   --staged   只看已 stage 的變更（預設看 working tree 對 HEAD 的全部變更）
#   @path      scope filter，可給多個（不帶 @ 的路徑也接受）；相對路徑以 cwd 解讀（cwd 下找不到才當 repo 根相對）。
#              逐檔指名的未追蹤檔會當成新增檔檢查內容；沒指名的只列名（待決定是否納入）
#
# 會執行什麼：預設會實際執行被審 repo 的程式與設定（go vet / build / test、staticcheck、tsc）。
#   審查不信任的分支時設 CRCHECK_NO_EXEC=1，這些項目改印 Skipped；只讀檔的語法檢查照跑。
#   CRCHECK_SEMGREP=1：才跑 semgrep（規則集要連網下載，所以預設不跑）
#
# 輸出：每行 `[tag] 描述 ..... 結果`，末行固定
#   `═══ N FAIL / M WARN / fast-path: YES|NO ═══`
# 回傳：有 FAIL → 1；沒辦法檢查（不在 git work tree、git 低於 2.31、輔助函式不全等）→ 2；其餘 0
#
# 原則：
#   - 不適用（沒有這類變更、非 Laravel、semgrep 預設不跑…）印 `Skipped (<原因>)`；
#     本次有相關變更卻沒查到（缺工具、CRCHECK_NO_EXEC、工具沒跑完…）印 `Skipped — 未檢查：<原因>`，並停用 fast-path，絕不靜默通過。
#     其他工具會比對「Skipped — 未檢查」這個開頭，格式不要改
#   - 任何子步驟失敗都不得中止整個函式（逐項 `|| true` / 收 rc，不依賴 set -e）
#   - 缺 shellcheck / gitleaks 時只提示安裝指令；環境有 _ensure_brew_pkg 才會自動安裝
#
# 自我匹配防護：本函式內的 debug / 專案硬規則 pattern 刻意把結尾字元寫成 `[x]` 形式
#   （regex 等價、但原始碼文字本身不會命中自己），否則 review claude_start.sh 本身時
#   會被自己的 pattern 定義行洗版。

# 輸出一行 `[tag]<pad>描述<dots> 結果`
_crcheck_line() {
    local tag="[$1]" desc="$2" res="$3"
    # 檔名可含換行或跳脫字元：原樣印出會多出一行假結果
    desc="${desc//[[:cntrl:]]/?}"; res="${res//[[:cntrl:]]/?}"
    # ${(m)#x} = 顯示寬度（CJK 算 2），中文描述才不會把點線排歪
    while (( ${(m)#tag} < 11 )); do tag+=" "; done
    desc="$desc "
    while (( ${(m)#desc} < 44 )); do desc+="."; done
    print -r -- "${tag}${desc} ${res}"
}
_crcheck_ok()   { _crcheck_line "$1" "$2" "OK${3:+ ($3)}" }
_crcheck_skip() { _crcheck_line "$1" "$2" "Skipped${3:+ ($3)}" }   # 不適用
_crcheck_unchecked() { _CRCHECK_NOFAST+=("$2 未檢查"); _crcheck_line "$1" "$2" "Skipped — 未檢查：$3" }   # 該查卻沒查到
_crcheck_warn() { _CRCHECK_WARNS=$(( _CRCHECK_WARNS + 1 )); _crcheck_line "$1" "$2" "⚠ WARN${3:+ — $3}" }
_crcheck_fail() { _CRCHECK_FAILS=$(( _CRCHECK_FAILS + 1 )); _crcheck_line "$1" "$2" "❌ FAIL${3:+ — $3}" }
_crcheck_note() { print -r -- "           ↳ ${1//[[:cntrl:]]/?}" }
# 印工具訊息前先遮蔽：輸出會留在終端機、CI 與對話紀錄。機敏關鍵字之後全部遮掉，引號內的長字串與像金鑰的長字串單獨遮掉。
# 只給工具訊息用；檔案內容一律不印，遮蔽不可能涵蓋所有寫法
_crcheck_mask() {
    emulate -L zsh
    setopt extended_glob no_case_match
    local s="${1[1,400]}"   # 訊息可能夾帶壓縮過的單行原始碼，逐段遮蔽的時間隨長度平方增加
    (( ${#1} > 400 )) && s="${s%%[^[:space:]]#}…"   # 截斷處可能切在金鑰中間，剩下的半截會認不出來
    local LC_ALL=C out="" r MATCH dir="${sroot:-}/" p=$'\x01' u=$'\x02'   # C locale：內容不是合法 UTF-8 時正則仍能比對
    local -i MBEGIN MEND
    local -a match mbegin mend
    [[ "$dir" == / ]] || s="${s//$dir/}"                # 只留 repo 內路徑
    s="${s//nexpected token/$p}"                        # 語法錯誤訊息的固定用語，不是機敏關鍵字
    s="${s//string \"[^\"]#\"/string \"***\"}"           # php 會把字串內容印進語法錯誤訊息
    if [[ "$s" =~ '(api[_-]?key|secret|token|passw(or)?d|passphrase|pwd|pgpass|sshpass|_pass|private[_-]?key|credential|authorization|bearer)[A-Za-z0-9_-]*' ]] && (( MEND < ${#s} )); then
        s="${s[1,MEND]}***"
    fi
    while [[ "$s" =~ '://[^/@[:space:]]+@' ]]; do s="${s[1,MBEGIN-1]}$u${s[MEND+1,-1]}"; done
    while [[ "$s" =~ '(^|[[:space:]])(-[a-z]*u|--(proxy-)?user)[[:space:]=]*[^[:space:]:]+:[^[:space:]]+' ]]; do   # curl -u 帳號:密碼
        s="${s[1,MBEGIN-1]} -u ***${s[MEND+1,-1]}"
    done
    # 引號依序配對，結尾引號才不會被當成下一個字串的開頭；單引號前面是英數字的是撇號（don't）
    while [[ "$s" =~ '"([^"\\]|\\.)*("|$)|(^|[^A-Za-z0-9])'\''[^'\'']*('\''|$)' ]]; do
        r="$MATCH"; out+="${s[1,MBEGIN-1]}"; s="${s[MEND+1,-1]}"
        if (( ${#r} >= 10 )); then
            [[ "$r" == \"* ]] && r='"***"' || r="${${r%%\'*}}'***'"
        fi
        out+="$r"
    done
    s="$out$s"; out=""
    while [[ "$s" =~ '[A-Za-z0-9_+-]{20,}' ]]; do
        r="$MATCH"; out+="${s[1,MBEGIN-1]}"; s="${s[MEND+1,-1]}"
        [[ "$r" == *[0-9]* && "$r" == *[A-Za-z]* ]] && [[ "$r" != *[_-]* || "$r" == sk-* || ( "$r" == *[a-z]* && "$r" == *[A-Z]* ) ]] && r="***"
        out+="$r"
    done
    out+="$s"
    out="${out//$u/://***@}"
    print -r -- "${out//$p/nexpected token}"
}
# 工具可不可用：已安裝回 0；環境有 _ensure_brew_pkg（選配的自動安裝函式）才交給它裝，否則回 1、不動使用者的系統
_crcheck_have() {
    command -v "$1" >/dev/null 2>&1 && return 0
    (( $+functions[_ensure_brew_pkg] )) || return 1
    _ensure_brew_pkg "$1" "$1" "$1" >/dev/null 2>&1 && command -v "$1" >/dev/null 2>&1
}
_crcheck_install_hint() {
    if [[ "$OSTYPE" == darwin* ]]; then print -r -- "安裝：brew install $1"; else print -r -- "安裝：sudo apt install $1"; fi
}
# overlay 值清洗：去前後空白 + 剝掉成對的 "…" / '…'
_crcheck_unquote() {
    local v="$1"
    v="${v#"${v%%[^[:space:]]*}"}"
    v="${v%"${v##*[^[:space:]]}"}"
    if (( ${#v} >= 2 )); then
        case "$v" in
            \"*\") v="${v[2,-2]}" ;;
            \'*\') v="${v[2,-2]}" ;;
        esac
    fi
    print -r -- "$v"
}
# overlay 行尾註解：去掉引號外「空白加 #」之後的內容 → REPLY
_crcheck_uncomment() {
    local c q="" prev=" "
    local -i i
    REPLY="$1"
    for (( i = 1; i <= ${#1}; i++ )); do
        c="${1[i]}"
        if [[ -n "$q" ]]; then
            [[ "$c" == "$q" ]] && q=""
        elif [[ "$c" == [\"\'] && "$prev" == [[:space:],] ]]; then   # 字中間的是撇號，不是引號
            q="$c"
        elif [[ "$c" == '#' && "$prev" == [[:space:]] ]]; then
            REPLY="${1[1,i-1]}"; return 0
        fi
        prev="$c"
    done
}
# 印出去掉註解與結尾逗號的 JSON（字串內的 // 與逗號不動）：很多設定檔允許這兩種寫法，jq 不認得
_crcheck_json_relaxed() {
    LC_ALL=C awk '
        {
            n = length($0); base = 0; s = substr($0, 1, 402)
            for (i = 1; i <= n; i++) {
                if (i - base > 400) { base = i - 1; s = substr($0, i, 402) }   # 分段取字：壓縮成一行的大檔才不會每次都從頭數
                c = substr(s, i - base, 1); nc = substr(s, i - base + 1, 1)
                if (cm) { if (c == "*" && nc == "/") { cm = 0; i++ } continue }
                if (q) { if (c == "\\") { c = c nc; i++ } else if (c == "\"") q = 0; printf "%s", c; continue }
                if (c == "/" && nc == "/") break
                if (c == "/" && nc == "*") { cm = 1; i++; continue }
                if (c ~ /[ \t\r]/) { printf " "; continue }
                if (c == "," && !pend && last !~ /^[[{,:]?$/) { pend = 1; continue }   # 先記著，後面接的不是 } ] 才印
                if (pend) { if (c !~ /[]}]/) printf ","; pend = 0 }
                if (c == "\"") q = 1
                printf "%s", c; last = c
            }
            print ""
        }
        END { if (pend) print "," }
    ' "$1"
}

# git 會把含雙引號、反斜線、控制字元的檔名加引號跳脫；先把 +++ 行還原，後續才認得出是哪個檔。
# 含 tab / 換行的名稱沒辦法放進「檔:行<TAB>內容」，維持原樣（不會被認得），由呼叫端報 FAIL
_crcheck_dequote_headers() {
    LC_ALL=C awk '
        BEGIN { h = 1; e["a"] = 7; e["b"] = 8; e["v"] = 11; e["f"] = 12; e["r"] = 13; e["\""] = 34; e["\\"] = 92 }
        /^diff / { h = 1 }
        /^@@/    { h = 0 }
        h && /^\+\+\+ "b\// {
            r = substr($0, 6); sub(/"\t?$/, "", r); o = ""; ok = 1
            while ((p = index(r, "\\")) > 0) {
                o = o substr(r, 1, p - 1); c = substr(r, p + 1, 1)
                if (c ~ /[0-3]/) {
                    v = substr(r, p + 1, 1) * 64 + substr(r, p + 2, 1) * 8 + substr(r, p + 3, 1); r = substr(r, p + 4)
                } else { v = e[c]; r = substr(r, p + 2) }
                if (v == 0 || v == 9 || v == 10) { ok = 0; break }
                o = o sprintf("%c", v)
            }
            if (ok) { print "+++ " o r; next }
        }
        { print }
    '
}

# 把 unified diff 攤平成 `<檔案>:<行號>\t<新增行內容>`，供各 grep 區塊共用（只算新增行）
_crcheck_flatten_added() {
    LC_ALL=C awk '
        BEGIN { h = 1 }                       # h = 1 表示在檔頭；內文也可能以 ++ 開頭（例如內嵌的 patch），不得當成檔頭
        /^diff /             { h = 1; f = ""; next }
        h && /^\+\+\+ b\// { f = substr($0, 7); sub(/\t$/, "", f); next }   # 檔名含空白時 git 會在行尾補一個 tab
        h && /^\+\+\+/     { f = ""; next }
        /^@@/ { h = 0; s = $3; sub(/^\+/, "", s); sub(/,.*/, "", s); ln = s + 0; next }
        /^\+/ { if (f != "") { print f ":" ln "\t" substr($0, 2); ln++ } }
    '
}

# 從 unified diff 取出每個 hunk 觸及的新檔行範圍 `<檔案>\t<起>\t<迄>`
_crcheck_hunks() {
    LC_ALL=C awk '
        BEGIN { h = 1 }
        /^diff /             { h = 1; f = ""; next }
        h && /^\+\+\+ b\// { f = substr($0, 7); sub(/\t$/, "", f); next }
        h && /^\+\+\+/     { f = ""; next }
        /^@@/ {
            h = 0
            if (f == "") next
            s = $3; sub(/^\+/, "", s)
            n = 1; st = s
            if (s ~ /,/) { st = s; sub(/,.*/, "", st); n = s; sub(/.*,/, "", n) }
            n = n + 0; if (n < 1) n = 1
            print f "\t" (st + 0) "\t" (st + n - 1)
        }
    '
}

# 解析 php -l 的執行載體 → _CRCHECK_PHP_MODE / _CRCHECK_PHP_CONTAINER / _CRCHECK_PHP_WORKDIR
# 順序：本機 php → overlay 的 php_container 指定的容器 → 本機已有的 php:8.4-cli image → none
_crcheck_php_runner() {
    local root="$1" override="$2" c running
    _CRCHECK_PHP_MODE="none"; _CRCHECK_PHP_CONTAINER=""; _CRCHECK_PHP_WORKDIR=""
    if command -v php >/dev/null 2>&1; then
        _CRCHECK_PHP_MODE="local"
        return 0
    fi
    command -v docker >/dev/null 2>&1 || return 0
    local -a cands=()
    [[ -n "$override" ]] && cands+=("$override")
    running=$(docker ps --format '{{.Names}}' 2>/dev/null)
    for c in $cands; do
        if print -r -- "$running" | command grep -qx -- "$c"; then
            _CRCHECK_PHP_WORKDIR=$(docker inspect -f '{{.Config.WorkingDir}}' "$c" 2>/dev/null)
            [[ "$_CRCHECK_PHP_WORKDIR" == /?* ]] || _CRCHECK_PHP_WORKDIR=$(docker exec "$c" sh -c \
                'for d in /var/www/html /app; do [ -d "$d" ] && { echo "$d"; break; }; done' 2>/dev/null)
            [[ -n "$_CRCHECK_PHP_WORKDIR" ]] || continue   # 不知道 repo 掛在哪：硬跑只會得到「找不到檔案」的假 FAIL
            _CRCHECK_PHP_MODE="docker"; _CRCHECK_PHP_CONTAINER="$c"
            return 0
        fi
    done
    if docker image inspect php:8.4-cli >/dev/null 2>&1; then
        _CRCHECK_PHP_MODE="image"
    fi
    return 0
}

# 對單一 php 檔跑 php -l（載體由 _crcheck_php_runner 先決定），輸出訊息、rc 表結果
_crcheck_php_lint() {
    local root="$1" f="$2"
    case "$_CRCHECK_PHP_MODE" in
        local)  php -l "$root/$f" 2>&1 ;;
        docker) docker exec "$_CRCHECK_PHP_CONTAINER" sh -c "cd ${(q)_CRCHECK_PHP_WORKDIR} && php -l ${(q)f}" 2>&1 ;;
        image)  docker run --rm -v "$root":/app -w /app php:8.4-cli php -l "$f" 2>&1 ;;
        *)      return 127 ;;
    esac
}

# 列出檔案內的函式範圍 `<名稱>\t<起行>\t<迄行>`（shell：頂層 fn()；php：function name(）
_crcheck_fnranges() {
    local file="$1" lang="$2"
    if [[ "$lang" == "shell" ]]; then
        LC_ALL=C awk '
            /^[A-Za-z_][A-Za-z0-9_.-]*\(\)[ \t]*[{]?[ \t]*$/ {
                nm = $0; sub(/\(\).*/, "", nm); st = NR; inf = 1; next }
            inf && /^[}]/ { print nm "\t" st "\t" NR; inf = 0 }
        ' "$file"
    else
        LC_ALL=C awk '
            /function[ \t]+&?[A-Za-z_][A-Za-z0-9_]*[ \t]*\(/ {
                if (inf) { print nm "\t" st "\t" NR - 1; inf = 0 }
                l = $0; sub(/.*function[ \t]+&?/, "", l); sub(/[ \t]*\(.*/, "", l)
                nm = l; st = NR; inf = 1; next }
            inf && /^[ \t]*[}][ \t]*$/ { print nm "\t" st "\t" NR; inf = 0 }
        ' "$file"
    fi
}

# --staged 時，只能對工作樹跑的檢查（要整個專案的脈絡）若遇到 index 與工作樹不同，結果不代表要提交的內容
_crcheck_wt_differs() {
    (( staged )) && [[ -n "$(git -C "$root" --literal-pathspecs diff --name-only -- "$@" 2>/dev/null)" ]] \
        && _crcheck_warn syntax "$desc" "index 與工作樹內容不同，這項檢查的是工作樹，不是要提交的內容" \
        && _CRCHECK_NOFAST+=("$desc 檢查的不是要提交的內容")
    return 0
}

# ── 區塊 1：語法 ────────────────────────────────────────────
# 讀 $sroot：平常是 repo 根；--staged 時是從 index 匯出的暫存副本
_crcheck_syntax() {
    local f interp out rc n desc
    local -a pyfiles=() jsfiles=() flist=()
    local -a shfiles=() sc_targets=() phpfiles=() jsonfiles=() yamlfiles=() composefiles=() tsfiles=()
    for f in $files; do
        [[ -f "$sroot/$f" && -r "$sroot/$f" ]] || continue
        [[ -n "${shinterp[$f]}" ]] && shfiles+=("$f")
        case "$f" in
            *.py)              pyfiles+=("$f") ;;
            *.js|*.mjs|*.cjs)  jsfiles+=("$f") ;;
            *.php)             phpfiles+=("$f") ;;
            *.json)            jsonfiles+=("$f") ;;
            *.ts|*.tsx)        tsfiles+=("$f") ;;
        esac
        case "${f:t}" in
            compose*.yml|compose*.yaml|docker-compose*.yml|docker-compose*.yaml) composefiles+=("$f") ;;
            *.yml|*.yaml) yamlfiles+=("$f") ;;
        esac
    done

    if (( ${#shfiles} + ${#phpfiles} + ${#jsonfiles} + ${#yamlfiles} + ${#composefiles} + ${#tsfiles} + ${#pyfiles} + ${#jsfiles} == 0 )); then
        _crcheck_line syntax "語法檢查" "無需檢查（沒有可檢查語法的變更檔）"
        [[ -n "${dset[php]}" ]] || return 0
    fi

    # shell：以 shebang 決定直譯器；claude_start.sh 這類「shebang 寫 bash、實為 zsh 語法」
    # 的檔案不能直接判 FAIL（專案硬規則要求的驗證指令本來就是 zsh -n），故 fallback 並註記
    for f in $shfiles; do
        interp="${shinterp[$f]:-zsh}"
        if [[ "$interp" == "bash" ]]; then
            if out=$(bash -n "$sroot/$f" 2>&1); then
                _crcheck_ok syntax "bash -n ${f:t}"
                sc_targets+=("$f")
            elif zsh -n "$sroot/$f" >/dev/null 2>&1; then
                _crcheck_ok syntax "zsh -n ${f:t}" "shebang 宣告 bash，實為 zsh 語法"
            else
                _crcheck_fail syntax "bash -n ${f:t}" "$(_crcheck_mask "${out%%$'\n'*}")"   # 第二行是原始碼原文，可能含金鑰
            fi
        else
            if out=$(zsh -n "$sroot/$f" 2>&1); then
                _crcheck_ok syntax "zsh -n ${f:t}" "${shmismatch[$f]}"
            elif [[ -n "${shmismatch[$f]}" ]] && bash -n "$sroot/$f" >/dev/null 2>&1; then   # 有 zsh 慣用法但仍是合法 bash（兩邊都能 source 的檔）
                _crcheck_ok syntax "bash -n ${f:t}"
                sc_targets+=("$f")
            else
                _crcheck_fail syntax "zsh -n ${f:t}" "$(_crcheck_mask "$(print -r -- "$out" | head -2 | tr '\n' ' ')")"
            fi
        fi
    done
    if (( ${#sc_targets} )); then
        if _crcheck_have shellcheck; then
            # SC2148（沒有 shebang）不算問題：被 source 的函式庫本來就沒有
            out=$( (cd "$sroot" && shellcheck -S warning -e SC2148 -f gcc -- "${sc_targets[@]}") 2>&1 ); rc=$?
            n=$(print -r -- "$out" | command grep -cE ':[0-9]+:[0-9]+:' 2>/dev/null)
            if (( rc > 1 || (rc == 1 && n == 0) )); then   # 0 = 沒問題、1 = 有警告；其餘是它自己沒跑成，數到 0 筆不代表通過
                _crcheck_unchecked syntax "shellcheck -S warning (${#sc_targets} 檔)" "沒跑完 rc=$rc：$(_crcheck_mask "${out%%$'\n'*}")"
            elif (( n == 0 )); then
                _crcheck_ok syntax "shellcheck -S warning (${#sc_targets} 檔)"
            else
                _crcheck_warn syntax "shellcheck -S warning" "$n warnings: $(print -r -- "$out" | command grep -oE 'SC[0-9]+' | sort | uniq -c | sort -rn | head -3 | awk '{printf "%s ×%s ", $2, $1}')"
            fi
        else
            _crcheck_unchecked syntax "shellcheck -S warning" "未安裝；$(_crcheck_install_hint shellcheck)"
        fi
    elif (( ${#shfiles} )); then
        if (( ${(M)#shinterp:#bash} )); then
            _crcheck_unchecked syntax "shellcheck" "沒有通過 bash -n 的檔"
        else
            _crcheck_skip syntax "shellcheck" "變更的 shell 檔皆為 zsh，shellcheck 不支援"
        fi
    fi

    # php
    if (( ${#phpfiles} )); then
        _crcheck_php_runner "$root" "$ov_php"
        if [[ "$_CRCHECK_PHP_MODE" == "none" ]]; then
            _crcheck_unchecked syntax "php -l (${#phpfiles} 檔)" "no runtime：本機無 php、無可用容器、無 php:8.4-cli image"
        else
            local bad=0 first=""
            desc="php -l（容器內）"
            [[ "$_CRCHECK_PHP_MODE" == docker ]] && _crcheck_wt_differs $phpfiles
            for f in $phpfiles; do
                out=$(_crcheck_php_lint "$sroot" "$f"); rc=$?
                if (( rc != 0 )); then
                    bad=$(( bad + 1 ))
                    [[ -z "$first" ]] && first="$f: $(_crcheck_mask "$(print -r -- "$out" | command grep . | head -1)")"
                fi
            done
            if (( bad )); then
                _crcheck_fail syntax "php -l (${_CRCHECK_PHP_MODE}${_CRCHECK_PHP_CONTAINER:+:$_CRCHECK_PHP_CONTAINER})" "$bad/${#phpfiles} 檔語法錯 — $first"
            else
                _crcheck_ok syntax "php -l ×${#phpfiles}" "${_CRCHECK_PHP_MODE}${_CRCHECK_PHP_CONTAINER:+:$_CRCHECK_PHP_CONTAINER}"
            fi
        fi
    elif [[ -n "${dset[php]}" ]]; then
        # 沒改 php 檔也要把 runtime 解析結果印出來，供審查者決定要不要跑容器內測試
        _crcheck_php_runner "$root" "$ov_php"
        _crcheck_line syntax "php -l" "無需檢查（無 *.php 變更；runtime=${_CRCHECK_PHP_MODE}${_CRCHECK_PHP_CONTAINER:+:$_CRCHECK_PHP_CONTAINER}）"
    fi

    # docker compose
    if (( ${#composefiles} )); then
        if command -v docker >/dev/null 2>&1 && ! docker compose version >/dev/null 2>&1; then
            _crcheck_unchecked syntax "docker compose config -q" "有 docker 但沒有 compose 外掛"
        elif command -v docker >/dev/null 2>&1; then
            desc="docker compose config -q"; _crcheck_wt_differs $composefiles
            for f in $composefiles; do
                if out=$( (cd "$root" && docker compose -f "$f" config -q) 2>&1 ); then
                    _crcheck_ok syntax "docker compose -f ${f:t} config -q"
                else
                    _crcheck_fail syntax "docker compose -f ${f:t} config -q" "$(_crcheck_mask "$(print -r -- "$out" | head -1)")"
                fi
            done
        else
            _crcheck_unchecked syntax "docker compose config -q" "本機無 docker"
        fi
    fi

    # json
    if (( ${#jsonfiles} )); then
        if command -v jq >/dev/null 2>&1; then
            local jbad=0 jc
            for f in $jsonfiles; do
                # 不用 jq -e：內容是 null / false 時它也回非 0。空檔要自己擋，jq 會當成沒有輸入而通過
                if jq -n 'if [inputs] == [] then error("empty") else empty end' "$sroot/$f" >/dev/null 2>&1; then
                    flist+=("$f")
                    continue
                fi
                # 套件管理工具一律不接受註解與結尾逗號，放行會讓專案裝不起來
                if [[ "${f:t}" != (package|package-lock|composer).json ]] \
                    && _crcheck_json_relaxed "$sroot/$f" | jq -n 'if [inputs] == [] then error("empty") else empty end' >/dev/null 2>&1; then
                    case "$f" in
                        .vscode/*|*/.vscode/*|.devcontainer/*|*/.devcontainer/*) jc=1 ;;
                        *) [[ "${f:t}" == (tsconfig*|jsconfig*|.eslintrc.json|.devcontainer.json) ]] && jc=1 || jc=0 ;;
                    esac
                    if (( jc )); then
                        _crcheck_skip syntax "jq ${f:t}" "有註解或結尾逗號，去掉後可解析；這個檔允許這種寫法"
                    else   # 看檔名不知道讀它的程式接不接受
                        _crcheck_warn syntax "jq ${f:t}" "有註解或結尾逗號，去掉後可解析；請確認讀它的程式接受這種寫法"
                        _CRCHECK_NOFAST+=("${f:t} 語法待確認")
                    fi
                    continue
                fi
                jbad=$(( jbad + 1 )); _crcheck_fail syntax "jq ${f:t}" "JSON 解析失敗"
            done
            (( jbad == 0 && ${#flist} )) && _crcheck_ok syntax "jq 解析 ×${#flist}"
        else
            _crcheck_unchecked syntax "jq 解析" "本機無 jq"
        fi
    fi

    # 其餘 yaml
    if (( ${#yamlfiles} )); then
        # 先 cd /：python3 -c 會優先從目前目錄 import，repo 裡的 yaml.py 會被當成模組執行
        if command -v python3 >/dev/null 2>&1 && (cd / && python3 -c 'import yaml') >/dev/null 2>&1; then
            local ybad=0; flist=()
            for f in $yamlfiles; do
                # 只解析語法、不建構物件：多文件（---）與自訂標籤（!Ref 等）都是合法 YAML
                if ! out=$(cd / && python3 -c 'import sys,yaml;[0 for _ in yaml.parse(open(sys.argv[1],"rb"))]' "$sroot/$f" 2>&1); then
                    if LC_ALL=C command grep -qF '{{' "$sroot/$f"; then   # Helm 等範本要先展開才是 YAML
                        _crcheck_unchecked syntax "yaml.parse ${f:t}" "含 {{ 的範本，展開前不是合法 YAML"; continue
                    fi
                    ybad=$(( ybad + 1 )); _crcheck_fail syntax "yaml.parse ${f:t}" "$(_crcheck_mask "$(print -r -- "$out" | tail -1)")"
                else
                    flist+=("$f")
                fi
            done
            (( ybad == 0 && ${#flist} )) && _crcheck_ok syntax "yaml.parse ×${#flist}"
        else
            _crcheck_unchecked syntax "yaml.parse" "無 python3 或未裝 pyyaml"
        fi
    fi

    # python：只編譯不執行，也不寫 __pycache__；-I 避免 repo 內的同名模組被載入
    if (( ${#pyfiles} )); then
        if command -v python3 >/dev/null 2>&1; then
            flist=()
            for f in $pyfiles; do
                [[ "$(head -1 "$sroot/$f" 2>/dev/null)" == '#!'*python2* ]] && _crcheck_unchecked syntax "python3 ${f:t}" "shebang 指定 python2" || flist+=("$f")
            done
            out=$(python3 -I -W ignore -c '
import sys
for i, p in enumerate(sys.argv[1:], 1):
    try:
        with open(p, "rb") as fh: compile(fh.read(), "f", "exec", 0, True)
    except SyntaxError as e: print(i, "第 %s 行：%s" % (e.lineno, " ".join(str(e.msg).split())))
    except ValueError as e: print(i, e)
print("DONE")' "${(@)flist/#/$sroot/}" 2>&1)
            if [[ "$out" != *DONE ]]; then
                _crcheck_unchecked syntax "python3 語法 (${#flist} 檔)" "沒跑完：$(_crcheck_mask "${out##*$'\n'}")"
            elif [[ "$out" != DONE ]]; then
                # 只 WARN：專案用的 Python 可能比本機新，新語法在這裡會被當成語法錯
                interp="$(python3 -I -c 'import platform;print(platform.python_version())' 2>/dev/null)"
                for n in "${(@f)${out%$'\n'DONE}}"; do
                    _crcheck_warn syntax "python3 語法 ${flist[${n%% *}]:t}" "$(_crcheck_mask "${n#* }")（本機 python3 ${interp:-版本不明}；專案若用更新的版本，請以該版本確認）"
                    _CRCHECK_NOFAST+=("${flist[${n%% *}]:t} 語法待確認")
                done
            elif (( ${#flist} )); then
                _crcheck_ok syntax "python3 語法 ×${#flist}"
            fi
        else
            _crcheck_unchecked syntax "python3 語法" "本機無 python3"
        fi
    fi

    # js：複製成 .cjs / .mjs 再檢查。node 靠副檔名與 package.json 決定 .js 的模組格式，猜錯會把合法檔判成語法錯
    if (( ${#jsfiles} )); then
        if command -v node >/dev/null 2>&1; then
            local ext jsout; flist=()
            for f in $jsfiles; do
                out=""; rc=1
                for ext in cjs mjs; do
                    [[ "$f" == *.js || "$f" == *.$ext ]] || continue
                    command cp -- "$sroot/$f" "${tmp:?}/check.$ext"
                    jsout=$(cd "$tmp" && env -u NODE_OPTIONS node --check "check.$ext" 2>&1) && { rc=0; break; }
                    [[ -z "$out" || "$out" == *[\ \']'import'[\ .\']* || "$out" == *"token 'export'"* ]] && out="$jsout"
                done
                if (( rc == 0 )); then
                    flist+=("$f")
                elif [[ "$f" == *.js && ( "$out" == *"Unexpected token '<'"* || "$(head -5 "$sroot/$f")" == *@flow* ) ]]; then
                    _crcheck_unchecked syntax "node --check ${f:t}" "看起來是 JSX / Flow，node 不支援"
                else
                    local -a jserr=(${(f)out})   # 只取行號與錯誤名稱；中間夾的是原始碼原文
                    local -a jsln=(${(M)jserr:#*check.[cm]js:<->})
                    jserr=(${(M)jserr:#[A-Z]*Error*})
                    # 只 WARN：decorator 等語法要先轉譯，node 版本也可能比專案舊
                    _crcheck_warn syntax "node --check ${f:t}" "${jsln:+第 ${jsln[1]##*:} 行：}$(_crcheck_mask "${jserr[1]:-node 執行失敗}")（本機 node $(node --version 2>/dev/null)；專案若會先轉譯或用更新的版本，請以專案的工具確認）"
                    _CRCHECK_NOFAST+=("${f:t} 語法待確認")
                fi
            done
            (( ${#flist} )) && _crcheck_ok syntax "node --check ×${#flist}"
        else
            _crcheck_unchecked syntax "node --check" "本機無 node"
        fi
    fi

    # typescript
    if (( ${#tsfiles} )); then
        if [[ -f "$root/tsconfig.json" ]] && (( noexec )); then
            _crcheck_unchecked syntax "tsc --noEmit -p ." "CRCHECK_NO_EXEC=1：不載入 repo 的 node_modules 與設定"
        elif [[ -f "$root/tsconfig.json" ]]; then
            local tsrun=""
            if command -v bun >/dev/null 2>&1; then
                tsrun="bun x tsc"
            elif command -v bunx >/dev/null 2>&1; then
                tsrun="bunx tsc"
            fi
            if [[ -n "$tsrun" ]]; then
                desc="$tsrun --noEmit -p ."; _crcheck_wt_differs $tsfiles
                if out=$( (cd "$root" && ${=tsrun} --noEmit -p .) 2>&1 ); then
                    _crcheck_ok syntax "$tsrun --noEmit -p ."
                else
                    # tsc 自己起不來時（離線／typescript 拉不到）out 不含 'error TS'，
                    # 只 grep 會讓 FAIL 行的原因欄變空字串 → 回退取前兩行原文。
                    local tsmsg=$(print -r -- "$out" | command grep -E 'error TS' | head -2 | tr '\n' ' ')
                    [[ -n "$tsmsg" ]] || tsmsg=$(print -r -- "$out" | head -2 | tr '\n' ' ')
                    _crcheck_fail syntax "$tsrun --noEmit -p ." "$(_crcheck_mask "$tsmsg")"
                fi
            else
                _crcheck_unchecked syntax "tsc --noEmit -p ." "有 tsconfig.json 但本機找不到 bun / bunx"
            fi
        else
            _crcheck_unchecked syntax "tsc --noEmit" "無 tsconfig.json"
        fi
    fi
}

# ── 區塊 3：debug 殘留 ──────────────────────────────────────
_crcheck_debug() {
    local -a pats=(
        'console\.(lo[g]|debu[g]|trac[e]|di[r])'
        'debugge[r]'
        'var_dum[p]'
        'print_[r]\('
        '(^|[^A-Za-z_>$-])d[d]\('
        '(^|[^A-Za-z_>$-])dum[p]\('
        'binding\.pr[y]'
        'byebu[g]'
        'ipdb\.set_trac[e]'
        '(^|[[:space:];{])set -[x]([[:space:]]|$)'
        'setopt[[:space:]]+xtrac[e]'
        'echo "DEBU[G]'
        'echo "her[e]'
    )
    local pat="${(j:|:)pats}" p nm
    local -i i
    local -a match mbegin mend   # (#b) 會設定這三個變數，不可留在使用者的 shell
    local -A names=()
    local -a hits=("${(@f)$(LC_ALL=C command grep -E -- "$pat" "$tmp/added.code.txt" 2>/dev/null | cut -f1)}")   # 只留位置：內容可能含金鑰，不印
    hits=(${hits:#})
    if (( ${#hits} == 0 )); then
        _crcheck_ok debug "debug 殘留 grep" "0 hits"
        return 0
    fi
    _crcheck_warn debug "debug 殘留 grep" "${#hits} hits"
    setopt local_options extended_glob
    LC_ALL=C command grep -E -m 8 -- "$pat" "$tmp/added.code.txt" > "${tmp:?}/top.txt" 2>/dev/null
    for p in $pats; do
        nm="${${p#\(\^\|*\]\)}%\(\[\[:space:\]\]\|\$\)}"   # 名稱 = 正則去掉前後界線與跳脫，才讀得懂
        nm="${${nm//\[\[:space:\]\]+/ }//(#b)\[([A-Za-z])\]/$match[1]}"; nm="${nm//\\/}"
        for i in ${(f)"$(LC_ALL=C command grep -nE -- "$p" "$tmp/top.txt" | cut -d: -f1)"}; do names[$i]+="${names[$i]:+, }$nm"; done
    done
    for (( i = 1; i <= ${#hits} && i <= 8; i++ )); do _crcheck_note "${hits[i]}  ${names[$i]}"; done
    (( ${#hits} > 8 )) && _crcheck_note "…及其他 $(( ${#hits} - 8 )) 筆"
    return 0
}

# ── 區塊 4：secret ─────────────────────────────────────────
# 不帶底線前綴：shell snapshot 不會濾掉（同 crcheck_varguard_line）。建 $tmp/index.gl = 實際會提交的內容：真實（或已含指名新檔的）index
# 加上範圍內的工作樹變更，範圍外已 stage 的新增與修改退回 HEAD；再由 gitleaks --staged 與 HEAD 比對，改名、移出版控、檔案與目錄互換都由 git 自己判。
# 呼叫端須先設好 GIT_OBJECT_DIRECTORY（新物件只寫暫存目錄，不把機敏內容留在 repo）；失敗回 126
crcheck_gitleaks_index() {
    local gi="$tmp/index.gl" src
    local -a ex=() back=()
    src="${GIT_INDEX_FILE:-$(git -C "$root" rev-parse --path-format=absolute --git-path index 2>/dev/null)}"
    [[ -f "$src" ]] && command cp -p "$src" "${gi:?}"
    local -x GIT_INDEX_FILE="$gi"
    # 先移除再加入：檔案與目錄互換時路徑會撞名。刪除不帶新內容，不限範圍，git 才配得出改名
    git -C "$root" diff --name-only -z --no-renames --diff-filter=D > "${tmp:?}/gl.del" || return 126
    git -C "$root" diff --name-only -z --no-renames --diff-filter=d -- $scopes > "${tmp:?}/gl.mod" || return 126
    git -C "$root" update-index --force-remove -z --stdin < "$tmp/gl.del" || return 126
    git -C "$root" update-index --add --remove -z --stdin < "$tmp/gl.mod" || return 126   # --remove：衝突中兩邊都已刪除的路徑不在磁碟上
    (( ${#scopes} )) || return 0
    for src in $scopes; do ex+=(":(exclude)$src"); done
    git -C "$root" diff --cached --name-only -z --no-renames --diff-filter=A -- . $ex > "${tmp:?}/gl.del" || return 126
    git -C "$root" update-index --force-remove -z --stdin < "$tmp/gl.del" || return 126
    back=("${(@0)$(git -C "$root" diff --cached --name-only -z --no-renames --diff-filter=ad -- . $ex)}"); back=(${back:#})
    (( ${#back} )) || return 0
    git -C "$root" ls-tree -z --full-tree HEAD -- $back > "${tmp:?}/gl.mod" && git -C "$root" update-index -z --index-info < "$tmp/gl.mod" || return 126
}

_crcheck_secret() {
    local bk='(.([Bb][Aa][Kk]|[Oo][Ll][Dd]|[Oo][Rr][Ii][Gg])|\~)' f base out rc sflag="" h inc=0
    local -a sens=() hits=()
    for f in $files $untracked; do
        (( ${gone[(Ie)$f]} && ! ${untracked[(Ie)$f]} )) && continue          # 已從版控移除：內容不會進 commit；沒 ignore 者仍算未追蹤檔，照判
        (( staged )) || [[ -e "$root/$f" || -L "$root/$f" ]] || continue     # 工作樹已刪除
        base=${f:t}; while [[ $base == ?*${~bk} ]]; do base=${base%${~bk}}; done   # 備份檔與原檔同樣判定
        case "$base" in
            *.example|*.sample|*.template|*.dist|.env(rc|)[_-](example|sample|template|dist)) continue ;;   # 範本本來就該進版控
        esac
        case "$base" in
            .env|.env[._-]*|.envrc|.envrc[._-]*|*.pem|*.key|*.p12|id_rsa|id_dsa|id_ecdsa|id_ed25519) sens+=("$f") ;;
            credentials*|secrets*)   # 只認資料檔；secrets.go、credentials_test.py 是原始碼
                case "${(L)base:e}" in
                    ''|json|yml|yaml|ini|toml|xml|env|conf|cfg|properties|txt|csv|tfvars) sens+=("$f") ;;
                esac ;;
        esac
    done
    (( ${#sens} )) && _crcheck_fail secret "敏感檔名" "${(j:, :)sens} 出現在 changed/untracked"

    if [[ -n "$_CRCHECK_DIFF_ERR" ]]; then   # 清單或內容不可信：不能印 Skipped 或 0 hits，否則 [scope] 被忽略後機敏就沒人擋
        _crcheck_fail secret "機敏掃描" "掃描沒跑完：取不到變更內容（見 [scope]）"
        inc=1   # 仍往下掃：掃得到的命中要列出來，只是不印「沒問題」
    elif (( ${#files} == 0 )); then
        _crcheck_skip secret "gitleaks" "無檔案變更"
        return 0
    fi
    (( staged )) && sflag=" --staged"
    if _crcheck_have gitleaks; then
        # 命中清單從報告檔取，只留檔名、行號、規則名；--redact 讓訊息與報告都不含金鑰本身
        local -a glopt=(--redact --report-format json --report-path "${tmp:?}/gl.json")
        if (( staged )); then
            out=$( (cd "$root" && gitleaks protect --staged --no-banner $glopt) 2>&1 ); rc=$?
        else
            # gitleaks 不帶 --staged 只看「工作樹 vs index」：改以暫存 index 組出實際會提交的內容，再用 --staged 與 HEAD 比對
            # 原物件庫寫進 info/alternates，不用環境變數：後者以冒號分隔，repo 路徑含冒號就讀不到
            command mkdir -p "${tmp:?}/obj/info"
            git -C "$root" rev-parse --path-format=absolute --git-path objects > "${tmp:?}/obj/info/alternates"
            out=$( { local -x GIT_OBJECT_DIRECTORY="$tmp/obj"
                crcheck_gitleaks_index && cd "$root" && GIT_INDEX_FILE="$tmp/index.gl" gitleaks protect --staged --no-banner $glopt; } 2>&1 ); rc=$?
            command rm -rf -- "${tmp:?}/obj"
        fi
        # gitleaks 呼叫的 git 只要印出警告（例：.gitattributes 有否定樣式）就中途停掃，卻仍回 0、印 no leaks found；後一個字串是 8.16（Ubuntu apt）的寫法
        if (( rc == 0 )) && [[ "$out" == *"stderr is not empty"* || "$out" == *"git error encountered"* ]]; then
            rc=126; out="git 有警告，gitleaks 中途停掃：${${${out#*\[git\] }%%$'\n'*}%%$'\e'*}"
        fi
        if (( rc == 0 )); then
            (( inc )) || _crcheck_ok secret "gitleaks protect${sflag}" "0 leaks"
        elif (( rc == 1 )); then
            hits=("${(@f)$(LC_ALL=C awk '
                function val(l) { sub(/^[^:]*:[ \t]*/, "", l); sub(/,?[ \t\r]*$/, "", l); gsub(/^"|"$/, "", l); return l }
                /^[ \t]*"RuleID":/    { r = val($0) }
                /^[ \t]*"File":/      { f = val($0) }
                /^[ \t]*"StartLine":/ { n = val($0) }
                /^[ \t]*\}/ { if (f != "") print f ":" n "  " r; f = ""; n = ""; r = "" }
            ' "$tmp/gl.json" 2>/dev/null)}")
            hits=(${hits:#})
            if (( ${#hits} )); then
                _crcheck_fail secret "gitleaks protect${sflag}" "${#hits} 筆"
                for h in ${hits[1,8]}; do _crcheck_note "$h"; done
                (( ${#hits} > 8 )) && _crcheck_note "…及其他 $(( ${#hits} - 8 )) 筆"
            else
                _crcheck_fail secret "gitleaks protect${sflag}" "rc=1，讀不到命中清單：$(_crcheck_mask "$(print -r -- "$out" | tail -1)")"
            fi
        else
            # 掃描沒跑完不能當作沒問題：一律擋下，不印 Skipped
            (( inc )) || _crcheck_fail secret "gitleaks protect${sflag}" "掃描沒跑完 rc=$rc：$(_crcheck_mask "$(print -r -- "$out" | tail -1)")"
        fi
        return 0
    fi
    _crcheck_unchecked secret "gitleaks" "未安裝 → 降級為正則，只比對關鍵字、可能漏掉；$(_crcheck_install_hint gitleaks)"
    # 關鍵字與分隔符之間可夾後綴與引號（AWS_SECRET_ACCESS_KEY=、"password":、'password' =>）；私鑰標頭後面沒有分隔符，獨立一段
    local pat='(api[_-]?key|secret|token|passwd|password)[A-Za-z0-9_]*["'\'']?[[:space:]]*[:=]|BEGIN [A-Z ]*PRIVATE KEY'
    hits=("${(@f)$(LC_ALL=C command grep -iE -- "$pat" "$tmp/added.txt" 2>/dev/null)}")
    hits=(${hits:#})
    if (( ${#hits} == 0 )); then
        (( inc )) || _crcheck_ok secret "secret 正則" "0 hits（僅正則，非 gitleaks）"
    else
        _crcheck_warn secret "secret 正則" "${#hits} hits（僅正則，非 gitleaks，需人工判讀）"
        _CRCHECK_NOFAST+=("secret 正則命中")
        for h in ${hits[1,5]}; do
            _crcheck_note "${h%%$'\t'*}"   # 只印位置，不印內容
        done
    fi
    return 0
}

# ── 區塊 5：conflict / whitespace ────────────────────────────
_crcheck_conflict() {
    local out l f
    local -a real=() rule=()
    out=$(git -C "$root" diff --check $dopt -- $scopes 2>&1)
    # git 把整行七個 = 也當衝突標記，但那也是 reStructuredText / Markdown 的標題底線：同檔有 <<<<<<< 或 >>>>>>> 才算衝突
    for l in ${(M)${(f)out}:#*:<->: leftover conflict marker*}; do
        l="${l%: leftover conflict marker*}"; f="${l%:*}"
        if [[ -r "$sroot/$f" ]] && ! LC_ALL=C command grep -qE '^(<{7,}|>{7,})([[:space:]]|$)' "$sroot/$f"; then rule+=("$l"); else real+=("$l"); fi
    done
    if [[ -z "$out" ]]; then
        _crcheck_ok conflict "git diff --check"
    elif (( ${#real} )); then
        _crcheck_fail conflict "git diff --check" "leftover conflict marker: ${(j:, :)real[1,3]}"
    elif (( ${#rule} )); then
        _crcheck_warn conflict "git diff --check" "整行 =======，沒有其他衝突標記（標題底線？）: ${(j:, :)rule[1,3]}"
    else
        _crcheck_warn conflict "git diff --check" "$(print -r -- "$out" | command grep -c . | tr -d ' ') 行 whitespace 問題"
    fi
    return 0
}

# ── 區塊 6：高風險 pattern + 高風險路徑 ──────────────────────
_crcheck_risk() {
    local -a pats=(
        'chmod' 'chown' '0777' '0666' 'umask' 'privileged' 'cap_add'
        '--no-verify' '--force' 'rm -rf' 'sudo' 'eval '
        'curl.*\| *(ba|z)?sh'
        'allowed_origins' 'Access-Control-' 'cors' 'csrf' 'VerifyCsrf'
        'withoutMiddleware' 'Route::any'
        'passwd' 'password' 'secret' 'token' 'api[_-]?key'
        'expire' 'ttl' 'timeout' 'retry'
        '0\.0\.0\.0' 'ports:' 'volumes:'
        'set [-+]e' 'pipefail' ':-' ':='
    )
    local p n i f joined top
    local -a psum=() hits=()
    local -A names=()
    joined="${(j:|:)pats}"
    hits=("${(@f)$(LC_ALL=C command grep -E -- "$joined" "$tmp/added.code.txt" 2>/dev/null | cut -f1)}")   # 只留位置：內容可能含金鑰，不印
    hits=(${hits:#})
    _CRCHECK_RISK_HITS=${#hits}
    if (( ${#hits} == 0 )); then
        _crcheck_ok risk "high-risk pattern" "0 hits"
    else
        LC_ALL=C command grep -E -m 8 -- "$joined" "$tmp/added.code.txt" > "${tmp:?}/top.txt" 2>/dev/null
        for p in $pats; do
            n=$(LC_ALL=C command grep -cE -- "$p" "$tmp/added.code.txt" 2>/dev/null)
            (( n > 0 )) || continue
            psum+=("$n $p")
            for i in ${(f)"$(LC_ALL=C command grep -nE -- "$p" "$tmp/top.txt" | cut -d: -f1)"}; do names[$i]+="${names[$i]:+, }${p//\\/}"; done
        done
        top=$(print -l -- $psum | sort -rn | head -6 | LC_ALL=C awk '{c=$1; $1=""; sub(/^ /,"",$0); printf "%s ×%s, ", $0, c}')
        _crcheck_line risk "high-risk pattern" "${#hits} hits (${top%, })  → fast-path DISABLED"
        for (( i = 1; i <= ${#hits} && i <= 8; i++ )); do _crcheck_note "${hits[i]}  ${names[$i]}"; done
        (( ${#hits} > 8 )) && _crcheck_note "…及其他 $(( ${#hits} - 8 )) 筆"
    fi

    local -a hr=()
    for f in $files $untracked; do
        for p in $hr_paths; do
            if [[ "$f" == ${~p} || "$f" == */${~p} || "$f" == *"$p"* ]]; then
                hr+=("$f")
                break
            fi
        done
    done
    _CRCHECK_RISK_PATHS=${#hr}
    if (( ${#hr} == 0 )); then
        _crcheck_ok risk "高風險路徑表 (${#hr_paths} 條)" "0 hits"
    else
        _crcheck_line risk "高風險路徑表 (${#hr_paths} 條)" "${#hr} hits: ${(j:, :)hr[1,4]}$( (( ${#hr} > 4 )) && print -n " …") → fast-path DISABLED，建議 --independent"
    fi
    return 0
}

# ── 區塊 7：Laravel 後門 / 鑑權機械項 ─────────────────
_crcheck_laravel() {
    [[ -n "${dset[laravel]}" ]] || return 0
    local f h pat out cf
    local -a dirs=() hits=() newh=() oldh=() miss=()

    [[ -d "$root/routes" ]]   && dirs+=(routes)
    [[ -d "$root/app/Http" ]] && dirs+=(app/Http)
    # 本次新增從 diff 判定（--staged 時工作樹可能已經不同），工作樹只用來找既有殘留
    pat='(Route::any|->withoutMiddleware|(mock|skip|bypass|fake)_?([Ss]ign|[Aa]uth|[Vv]erify))'
    newh=(${(f)"$(LC_ALL=C command grep -E -- "^(routes|app/Http)/[^"$'\t'"]*"$'\t'".*$pat" "$tmp/added.txt" 2>/dev/null | cut -f1)"})
    if (( ${#dirs} + ${#newh} == 0 )); then
        _crcheck_skip laravel "Route::any / withoutMiddleware / 略過驗證" "routes/ 與 app/Http/ 皆不存在"
    else
        (( ${#dirs} )) && hits=(${(f)"$(cd "$root" && LC_ALL=C command grep -rnE -- "$pat" $dirs 2>/dev/null | cut -d: -f1,2)"})
        oldh=(${hits:|newh})
        (( ${#newh} )) && _crcheck_fail laravel "Route::any/withoutMiddleware/略過驗證" "本次新增 ${#newh} 筆: ${(j:, :)newh[1,3]}"
        (( ${#oldh} )) && _crcheck_warn laravel "Route::any/withoutMiddleware/略過驗證 既有殘留" "${#oldh} 筆: ${(j:, :)oldh[1,3]}"
        (( ${#newh} + ${#oldh} == 0 )) && _crcheck_ok laravel "Route::any/withoutMiddleware/略過驗證" "0 hits"
    fi

    hits=(); newh=(); oldh=()
    if [[ -f "$root/config/cors.php" || -f "$sroot/config/cors.php" ]]; then
        cf="$root/config/cors.php"; [[ -r "$sroot/config/cors.php" ]] && cf="$sroot/config/cors.php"
        # 只看這個 key 自己的陣列（到第一個 ] 為止，最多往下 4 行）：allowed_headers 的 '*' 是常見的正常值
        hits=(${(f)"$(LC_ALL=C awk -v S="'*'" '
            /\047allowed_origins\047/ { a = 1; s = NR; sub(/.*\047allowed_origins\047/, "") }
            a { if (index($0, S) && (!index($0, "]") || index($0, S) < index($0, "]"))) { for (i = s; i <= NR; i++) print i; a = 0 }
                else if (index($0, "]") || NR >= s + 4) a = 0 }' "$cf" 2>/dev/null)"})
        for h in $hits; do
            LC_ALL=C command grep -qF -- "config/cors.php:$h"$'\t' "$tmp/added.txt" 2>/dev/null && newh+=("$h")
        done
        if (( ${#newh} )); then
            _crcheck_fail laravel "config/cors.php allowed_origins" "本次改成含萬用 '*'"
        elif (( ${#hits} )); then
            _crcheck_warn laravel "config/cors.php allowed_origins 既有設定" "含萬用 '*'"
        else
            _crcheck_ok laravel "config/cors.php allowed_origins"
        fi
    else
        _crcheck_skip laravel "config/cors.php" "檔案不存在"
    fi

    local vc="$root/app/Http/Middleware/VerifyCsrfToken.php"
    [[ -r "$sroot/${vc#$root/}" ]] && vc="$sroot/${vc#$root/}"
    if [[ -f "$vc" ]]; then
        # 只取行號：路徑裡可能有當密碼用的隨機字串。一行可以有好幾筆，每筆印一次行號
        hits=(${(f)"$(LC_ALL=C awk '/\$except/{f=1} f{s=$0; while (match(s, /\047[^\047]+\047/)) {print NR; s=substr(s, RSTART+RLENGTH)}} f&&/\];/{exit}' "$vc" 2>/dev/null)"})
        if (( ${#hits} )); then
            _crcheck_warn laravel "VerifyCsrfToken \$except" "${#hits} 筆: 第 ${(j:, :)${(@u)hits}[1,8]} 行"
        else
            _crcheck_ok laravel "VerifyCsrfToken \$except" "空清單"
        fi
    else
        _crcheck_skip laravel "VerifyCsrfToken.php" "檔案不存在"
    fi

    for f in $files $untracked; do
        [[ "$f" == database/migrations/*.php ]] || continue
        git -C "$root" cat-file -e "HEAD:$f" >/dev/null 2>&1 && continue   # 既有 migration 不管
        cf="$root/$f"; [[ -r "$sroot/$f" ]] && cf="$sroot/$f"
        [[ -r "$cf" ]] || continue
        LC_ALL=C command grep -q 'function down' "$cf" || miss+=("${f:t}")
    done
    (( ${#miss} )) && _crcheck_warn laravel "新 migration 缺 down()" "${(j:, :)miss}"

    local -a gdirs=()
    for f in app database/migrations config; do
        [[ -d "$root/$f" ]] && gdirs+=("$f")
    done
    if (( ${#gdirs} )); then
        # 本次新增才 FAIL，既有的只 WARN：沒碰到的舊設定不該擋住這次提交
        pat='\$guarded[[:space:]]*=[[:space:]]*\[[[:space:]]*\]'
        newh=(${(f)"$(LC_ALL=C command grep -E -- "^(app|database/migrations|config)/.*$pat" "$tmp/added.txt" 2>/dev/null | cut -f1)"})
        hits=(${(f)"$(cd "$root" && LC_ALL=C command grep -rnE -- "$pat" $gdirs 2>/dev/null | cut -d: -f1,2)"})
        oldh=(${hits:|newh})
        (( ${#newh} )) && _crcheck_fail laravel "\$guarded = []" "本次新增 ${#newh} 筆: ${(j:, :)newh[1,3]}"
        (( ${#oldh} )) && _crcheck_warn laravel "\$guarded = [] 既有殘留" "${#oldh} 筆: ${(j:, :)oldh[1,3]}"
        if (( ${#newh} + ${#oldh} == 0 )); then
            _crcheck_ok laravel "\$guarded = []" "0 hits"
        fi
        pat='(DB::raw|whereRaw)\(.*\$'
        hits=(${(f)"$(LC_ALL=C command grep -E -- "^(app|database/migrations|config)/[^"$'\t'"]*"$'\t'".*$pat" "$tmp/added.txt" 2>/dev/null | cut -f1)"}
              ${(f)"$(cd "$root" && LC_ALL=C command grep -rnE -- "$pat" $gdirs 2>/dev/null | cut -d: -f1,2 | head -3)"})
        hits=(${(u)hits})
        if (( ${#hits} )); then
            _crcheck_warn laravel "DB::raw/whereRaw 含變數" "${(j: :)hits[1,3]}"
        else
            _crcheck_ok laravel "DB::raw/whereRaw 含變數" "0 hits"
        fi
    else
        _crcheck_skip laravel "\$guarded / DB::raw 掃描" "app/ 不存在"
    fi
    return 0
}

# ── 區塊 7.5：semgrep（php / ts / js；設 CRCHECK_SEMGREP=1 且本機已裝才跑，不自動安裝）────
# --config auto 與 --metrics=off 互斥（semgrep 1.142 實測會直接報錯），故依語言選 p/* ruleset
_crcheck_semgrep() {
    local f out rc line sev loc rule
    local -a tgt=() cfg=() cargs=() rows=()
    for f in $files; do
        [[ -r "$sroot/$f" ]] || continue
        case "$f" in
            *.php)            tgt+=("$f"); cfg+=(p/php) ;;
            *.ts|*.tsx)       tgt+=("$f"); cfg+=(p/typescript) ;;
            *.js|*.mjs|*.cjs) tgt+=("$f"); cfg+=(p/javascript) ;;
        esac
    done
    if (( ${#tgt} == 0 )); then
        _crcheck_skip semgrep "semgrep" "無 php/ts/js 變更檔"
        return 0
    fi
    if [[ "${CRCHECK_SEMGREP:-}" != 1 ]]; then
        _crcheck_skip semgrep "semgrep" "預設不跑：規則集要連網下載；設 CRCHECK_SEMGREP=1 才跑"
        return 0
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        _crcheck_unchecked semgrep "semgrep" "本機無 python3，無法解析結果"
        return 0
    fi
    if ! command -v semgrep >/dev/null 2>&1; then
        _crcheck_unchecked semgrep "semgrep" "not installed（本機無 semgrep，刻意不自動安裝）"
        return 0
    fi
    cfg=(${(u)cfg})
    for f in $cfg; do cargs+=(--config "$f"); done
    out=$( (cd "$sroot" && semgrep "${cargs[@]}" --quiet --json --timeout 30 --metrics=off -- "${tgt[@]}") 2>"${tmp:?}/semgrep.err" ); rc=$?
    local parsed
    parsed=$(print -r -- "$out" | python3 -I -c '
import sys, json
raw = sys.stdin.read()
try:
    d = json.loads(raw)
except Exception:
    print("ERR " + " ".join(raw.split())[:120]); raise SystemExit
e = w = 0; rows = []
for r in d.get("results", []):
    sev = ((r.get("extra") or {}).get("severity") or "INFO").upper()
    if sev == "ERROR": e += 1
    elif sev == "WARNING": w += 1
    else: continue
    rows.append("HIT %s %s:%s %s" % (sev, r.get("path", ""), (r.get("start") or {}).get("line", 0), r.get("check_id", "")))
print("COUNT %d %d %d" % (e, w, len(d.get("errors") or [])))
for x in rows[:8]: print(x)
' 2>&1)
    if [[ "$parsed" != COUNT\ * ]]; then   # 沒有計數行就是沒有結果，不能當成 0 findings
        _crcheck_unchecked semgrep "semgrep (${#tgt} 檔)" "執行失敗 rc=$rc：${$(_crcheck_mask "${${parsed#ERR}:-$(tail -1 "$tmp/semgrep.err")}")[1,110]}"
        return 0
    fi
    local ne=0 nw=0 nx=0
    for line in ${(f)parsed}; do
        case "$line" in
            COUNT*) ne="${${(z)line}[2]}"; nw="${${(z)line}[3]}"; nx="${${(z)line}[4]}" ;;
            HIT*)   rows+=("${line#HIT }") ;;
        esac
    done
    if (( ne > 0 )); then
        _crcheck_fail semgrep "semgrep ${(j:,:)cfg} (${#tgt} 檔)" "${ne} ERROR / ${nw} WARNING"
    elif (( nw > 0 )); then
        _crcheck_warn semgrep "semgrep ${(j:,:)cfg} (${#tgt} 檔)" "${nw} WARNING"
    elif (( rc == 0 && nx == 0 )); then
        _crcheck_ok semgrep "semgrep ${(j:,:)cfg} (${#tgt} 檔)" "0 findings"
    fi
    # rc=1 只有在有命中時才是正常結束
    (( nx || rc > 1 || (rc == 1 && ne + nw == 0) )) && _crcheck_warn semgrep "semgrep (${#tgt} 檔)" "掃描不完整：rc=$rc，${nx} 個錯誤" \
        && _CRCHECK_NOFAST+=("semgrep 掃描不完整")
    for line in $rows; do _crcheck_note "$line"; done
    return 0
}

# ── 區塊 7.6：涵蓋測試對照（只列出，不執行）────────────────────
_crcheck_tests() {
    setopt local_options bare_glob_qual  # Claude Code 的 Bash shell 開 nobareglobqual，(N) 等 qualifier 會 NOMATCH 中止
    local f cls g first_hit="" have=0 miss=0
    local -a cands=() found=() notes=()
    for f in $files; do
        case "$f" in
            app/*.php)                                        cls="${${f:t}%.php}" ;;
            src/*.ts|src/*.tsx|src/*.js|src/*.mjs|src/*.cjs)  cls="${${f:t}%.*}" ;;
            *) continue ;;
        esac
        cands+=("$cls")
    done
    if (( ${#cands} == 0 )); then
        _crcheck_skip tests "涵蓋測試對照" "無 app/**/*.php 或 src/**/*.{ts,js} 變更"
        return 0
    fi
    if [[ ! -d "$root/tests" ]]; then
        _crcheck_skip tests "涵蓋測試對照" "no tests/ dir"
        return 0
    fi
    cands=(${(u)cands})
    for cls in ${cands[1,10]}; do
        found=( "$root"/tests/**/${cls}Test.php(N) "$root"/tests/**/${cls}.test.ts(N) \
                "$root"/tests/**/${cls}.test.js(N) "$root"/tests/**/${cls}.spec.ts(N) \
                "$root"/tests/**/${cls}.spec.js(N) )
        found=(${found#$root/})
        if (( ${#found} == 0 )); then
            g=$(cd "$root" && LC_ALL=C command grep -rl -- "$cls" tests 2>/dev/null | head -2)
            [[ -n "$g" ]] && found=(${(f)g})
        fi
        if (( ${#found} )); then
            have=$(( have + 1 ))
            [[ -z "$first_hit" ]] && first_hit="$cls"
            notes+=("${cls}  涵蓋測試：${(j:, :)found[1,2]}")
        else
            miss=$(( miss + 1 ))
            notes+=("${cls}  無對應測試")
        fi
    done
    _crcheck_line tests "涵蓋測試對照 (${#cands} 個 Class)" "${have} 有 / ${miss} 無（不執行測試）"
    for g in $notes; do _crcheck_note "$g"; done
    (( ${#cands} > 10 )) && _crcheck_note "…及其他 $(( ${#cands} - 10 )) 個 Class 未對照"
    if [[ -n "$ov_test" ]]; then
        _crcheck_note "建議：${ov_test//<Class>/${first_hit:-<Class>}}"
        _CRCHECK_HINT_SHOWN=1
    fi
    return 0
}

# ── 區塊 8：同質批次變更離群核對 ──────────────────────
_crcheck_batch() {
    if (( ${#files} < 5 )); then
        _crcheck_skip batch "同質批次離群核對" "變更檔 ${#files} < 5"
        return 0
    fi
    local f k s mode best printed=0
    local -A grp=() cnt=()
    for f in $files; do
        k="${f:h}|${f:e}"
        grp[$k]+="$f"$'\0'   # 檔名可含空白，用 NUL 分隔
    done
    for k in ${(k)grp}; do
        local -a g=("${(@0)grp[$k]}"); g=(${g:#})
        (( ${#g} >= 5 )) || continue
        cnt=(); mode=""; best=0
        for f in $g; do
            s="${fstat[$f]:-?}"
            cnt[$s]=$(( ${cnt[$s]:-0} + 1 ))
        done
        for s in ${(k)cnt}; do
            (( ${cnt[$s]} > best )) && { best=${cnt[$s]}; mode="$s"; }
        done
        _crcheck_line batch "${k%|*}/*.${k#*|} (${#g} 檔)" "眾數 ${mode} ×${best}"
        for f in $g; do
            if [[ "${fstat[$f]:-?}" == "$mode" ]]; then
                _crcheck_note "${f}  ${fstat[$f]:-?}"
            else
                _crcheck_note "${f}  ${fstat[$f]:-?}  ⚠ outlier → 必 Read"
            fi
        done
        printed=1
    done
    (( printed )) || _crcheck_skip batch "同質批次離群核對" "無「同目錄同副檔名 ≥5 檔」的群組"
    return 0
}

# ── 區塊 9：被改動的函式範圍（供審查者只讀該段）───────
_crcheck_funcs() {
    local f lang out
    local -a rows=()
    for f in $files; do
        case "$f" in
            *.php)             lang=php ;;
            *)                 [[ -n "${shinterp[$f]}" ]] && lang=shell || continue ;;
        esac
        [[ -r "$sroot/$f" ]] || continue
        _crcheck_fnranges "$sroot/$f" "$lang" > "${tmp:?}/fn.txt" 2>/dev/null
        out=$(FILE="$f" LC_ALL=C awk -F'\t' '
            BEGIN { FILE = ENVIRON["FILE"] }   # 不用 -v：它會解讀檔名裡的反斜線
            FNR == NR { nm[FNR]=$1; st[FNR]=$2+0; en[FNR]=$3+0; nfn=FNR; next }
            $1 == FILE {
                hs=$2+0; he=$3+0; found=0
                for (i=1;i<=nfn;i++) if (hs<=en[i] && he>=st[i]) { seen[i]=1; found=1 }
                if (!found) outside++
            }
            END {
                for (i=1;i<=nfn;i++) if (seen[i]) printf "%s (L%d–%d), ", nm[i], st[i], en[i]
                if (outside) printf "[%d 處在函式外], ", outside
            }' "$tmp/fn.txt" "$tmp/hunks.txt")
        out="${out%, }"
        [[ -n "$out" ]] && rows+=("${f}: ${out}")
    done
    if (( ${#rows} == 0 )); then
        _crcheck_skip funcs "被改函式" "無 shell / php 變更"
        return 0
    fi
    _crcheck_line funcs "被改函式" "${#rows} 檔"
    local r
    for r in $rows; do
        _crcheck_note "$r"
    done
    return 0
}

# ── 區塊 8.5：Go 閘門（gofmt / vet / build / test / race / staticcheck 實跑）──
# 單位 = 變更檔（.go / go.mod / go.sum）往上最近的 go.mod 目錄（去重）；套件 = 變更檔所在目錄，
#   go.mod / go.sum / vendor/ 變更或找不到套件 → ./...；testdata/ 下的檔算到含 testdata 的套件。
#   所有 go 指令帶 GOTOOLCHAIN=local（不下載 toolchain）
# 套件以 go list -e 展開：Go/Cgo/Test/XTest 檔數全 0 的套件不跑 vet/build/test、不判 FAIL；
#   只有 _test.go 的套件（e2e / integration）只排除 go build，vet / test / race / staticcheck 照跑；
#   無測試 = TestGoFiles+XTestGoFiles 皆 0。gofmt 只看變更的 .go（排除 testdata/ vendor/）
# --staged：gofmt 檢查 index 內容（git show :路徑 經 stdin）；vet / build / test 仍對工作樹執行
# gofmt 有輸出 / 任一步驟非 0 → FAIL（擋 commit）；無測試 → WARN；本機 go 低於 go.mod 宣告 → WARN
#   （其餘步驟照跑）；darwin 無 cgo（test / race）/ 無 go / cgo 不可用（race）/ 無 staticcheck → Skipped — 未檢查
_crcheck_go() {
    [[ -n "${dset[go]}" ]] || return 0
    if ! command -v go >/dev/null 2>&1; then
        if (( ${#${(M)files:#(*.go|(|*/)go.(mod|sum))}} )); then
            _crcheck_unchecked lang:go "Go 閘門" "找不到 go 指令"
        else
            _crcheck_skip lang:go "Go 閘門" "本次變更無 .go / go.mod / go.sum"
        fi
        return 0
    fi
    local f d m rel relf gv modv out rc st sl lbl l i older cgo=0 ccv gofmt_bin
    local -a mods=() pairs=() gfs=() pk=() gf=() lf=() cmd=() lv=() mv=() notest=() ol=() nomod=()
    local -a ge=() xl=() lst=() nogo=() bpk=()
    for f in $files; do
        case "${f:t}" in *.go|go.mod|go.sum) ;; *) continue ;; esac
        d="${f:h}"; [[ "$d" == "." ]] && d=""
        m="$root${d:+/$d}"
        while [[ ! -f "$m/go.mod" ]]; do  # 往上找最近 go.mod，不越過 repo 根
            [[ "$m" == "$root" || "$m" == "/" ]] && { m=""; break }
            m="${m:h}"
        done
        [[ -n "$m" ]] || { nomod+=("$f"); continue }
        mods+=("$m")
        rel="$root${d:+/$d}"; rel=".${rel#$m}"
        relf="/${${:-$root/$f}#$m/}"   # module 內路徑（前置 /，方便比對 */testdata/*）
        if [[ "${f:t}" == go.mod || "${f:t}" == go.sum || "$relf" == */vendor/* ]]; then
            pairs+=("$m"$'\t'"./...")
        elif [[ "$relf" == */testdata/* ]]; then  # testdata 不是套件：不 gofmt，改測含 testdata 的套件
            pairs+=("$m"$'\t'".${relf%%/testdata/*}")
        elif () { (( $# )) } "$m/$rel"/*.go(N); then  # 已刪光的目錄不列套件
            pairs+=("$m"$'\t'"$rel")
            if [[ -f "$root/$f" ]] || (( staged )); then gfs+=("$m"$'\t'"$f"); fi
        fi
    done
    (( ${#nomod} )) && _crcheck_unchecked lang:go "找不到所屬 go.mod" "${(j:, :)nomod[1,3]}"
    mods=(${(u)mods})
    if (( ${#mods} == 0 )); then
        (( ${#nomod} )) || _crcheck_skip lang:go "Go 閘門" "本次變更無 .go / go.mod / go.sum"
        return 0
    fi
    gv=$(GOTOOLCHAIN=local go env GOVERSION 2>/dev/null)
    # race 需要 cgo：CGO_ENABLED=1 且 $(go env CC) --version 成功才跑
    ge=("${(@f)$(GOTOOLCHAIN=local go env GOOS CGO_ENABLED CC 2>/dev/null)}")
    ccv="${ge[3]}"
    if [[ "${ge[2]}" == 1 && -n "$ccv" ]] && ${=ccv} --version >/dev/null 2>&1; then cgo=1; fi
    # go1.22.4 在新版 macOS 以內建 linker 產出的測試執行檔缺 LC_UUID，dyld 直接 abort；
    # 改走 external linker 即可（需 cgo 可用），go test / go test -race 都帶
    [[ "${ge[1]}" == darwin ]] && (( cgo )) && xl=(-ldflags=-linkmode=external)
    gofmt_bin=$(command -v gofmt 2>/dev/null) || gofmt_bin="$(GOTOOLCHAIN=local go env GOROOT 2>/dev/null)/bin/gofmt"
    for m in $mods; do
        lbl=".${m#$root}"
        pk=(${(u)${(M)pairs:#$m$'\t'*}#$m$'\t'})
        (( ${#pk} == 0 || ${pk[(Ie)./...]} )) && pk=(./...)
        gf=(${(u)${(M)gfs:#$m$'\t'*}#$m$'\t'})
        modv=$(LC_ALL=C awk '$1 == "go" { print $2; exit }' "$m/go.mod" 2>/dev/null)
        _crcheck_line lang:go "Go 模組 $lbl" "${gv:-go?}；go.mod 宣告 go ${modv:-?}"
        # 版本比較：逐段比 major.minor.patch（rc / devel 尾綴去掉）
        older=0; lv=(${(s:.:)${gv#go}}); mv=(${(s:.:)modv})
        [[ -n "$gv" ]] && for i in 1 2 3; do  # 取不到 go version → 不比較
            (( ${${lv[i]%%[^0-9]*}:-0} > ${${mv[i]%%[^0-9]*}:-0} )) && break
            (( ${${lv[i]%%[^0-9]*}:-0} < ${${mv[i]%%[^0-9]*}:-0} )) && { older=1; break }
        done
        # go list -e 展開套件（./... 自動略過 testdata / vendor）；每行 Dir、Go+Cgo 檔數、測試檔數
        lst=("${(@f)$(cd "$m" && GOTOOLCHAIN=local go list -e \
            -f '{{.Dir}}{{"\t"}}{{len .GoFiles}}{{"\t"}}{{len .CgoFiles}}{{"\t"}}{{len .TestGoFiles}}{{"\t"}}{{len .XTestGoFiles}}' \
            $pk 2>/dev/null)}")
        lst=(${(M)lst:#*$'\t'<->$'\t'<->$'\t'<->$'\t'<->})
        notest=(); nogo=(); bpk=($pk)
        if (( ${#lst} )); then
            pk=(); bpk=()
            for l in $lst; do
                ol=("${(@ps:\t:)l}"); d="${ol[1]}"
                if [[ "$d" == "$m" ]]; then d=.; elif [[ "$d" == "$m/"* ]]; then d="./${d#$m/}"; fi
                (( ol[2] + ol[3] + ol[4] + ol[5] )) || { nogo+=("$d"); continue }
                pk+=("$d")
                (( ol[2] + ol[3] )) && bpk+=("$d")  # 只有 _test.go 的套件不進 go build
                (( ol[4] + ol[5] )) || notest+=("$d")
            done
            _crcheck_note "套件: ${${(j: :)pk[1,8]}:-（無可建置套件）}${pk[9]:+ …（共 ${#pk}）}"
        else
            _crcheck_note "套件: ${(j: :)pk}（go list 無結果，略過無測試判斷）"
        fi
        (( staged )) && _crcheck_note "--staged：gofmt 檢查 index 內容；vet / build / test 仍對工作樹執行"
        (( older )) && _crcheck_warn lang:go "go 版本低於 go.mod（$lbl）" "本機 ${gv} < go ${modv}，GOTOOLCHAIN=local 不下載"
        (( ${#nogo} )) && _crcheck_unchecked lang:go "無可建置的 Go 檔（$lbl）" "不跑 vet/build/test：${(j: :)nogo[1,5]}"
        for st in gofmt vet build test race staticcheck; do
            sl="$st（$lbl）"; [[ "$st" == race ]] && sl="go test -race（$lbl）"
            [[ "$st" == gofmt ]] || (( ${#pk} )) || continue
            [[ "$st" == gofmt ]] || (( ! noexec )) || { _crcheck_unchecked lang:go "$sl" "CRCHECK_NO_EXEC=1：不執行 repo 的程式"; continue }
            cmd=()
            case "$st" in
                gofmt)
                    (( ${#gf} )) || continue
                    lf=(); for f in $gf; do lf+=("${${:-$root/$f}#$m/}"); done
                    if (( staged )); then  # index 內容經 stdin 給 gofmt；檔名回報用 module 內路徑
                        out=""; rc=0
                        for i in {1..${#gf}}; do
                            git -C "$root" cat-file -e ":${gf[i]}" 2>/dev/null || continue
                            l=$(git -C "$root" show ":${gf[i]}" | "$gofmt_bin" -l 2>&1) || l="${l:-gofmt rc=$?}"
                            [[ -n "$l" ]] || continue
                            [[ "$l" == "<standard input>" ]] && l=""
                            out+="${lf[i]}${l:+: $l}"$'\n'
                        done
                    else
                        cmd=("$gofmt_bin" -l -- $lf)
                    fi ;;
                vet)   cmd=(go vet $pk) ;;
                build)
                    (( ${#bpk} )) || { _crcheck_skip lang:go "$sl" "只有測試檔的套件，不跑 go build"; continue }
                    cmd=(go build -o /dev/null $bpk) ;;
                test|race)
                    if [[ "${ge[1]}" == darwin ]] && (( ! cgo )); then
                        _crcheck_unchecked lang:go "$sl" "darwin 無 cgo，內建 linker 產物缺 LC_UUID 無法執行測試"; continue
                    fi
                    if [[ "$st" == test ]]; then
                        cmd=(go test $xl $pk)
                    else
                        (( cgo )) || { _crcheck_unchecked lang:go "$sl" "cgo 不可用（CGO_ENABLED=${ge[2]:-?}，CC=${ccv:-?}）"; continue }
                        cmd=(go test -race $xl $pk)
                    fi ;;
                staticcheck)
                    command -v staticcheck >/dev/null 2>&1 \
                        || { _crcheck_unchecked lang:go "$sl" "未安裝，不自動安裝"; continue }
                    cmd=(staticcheck $pk) ;;
            esac
            if (( ${#cmd} )); then out=$(cd "$m" && env -u GIT_INDEX_FILE -u GIT_CONFIG_COUNT GOTOOLCHAIN=local "${cmd[@]}" 2>&1); rc=$?; fi
            [[ "$st" == gofmt && $rc -eq 0 && -n "$out" ]] && rc=1
            if (( rc )); then
                _crcheck_fail lang:go "$sl" "rc=$rc"
                ol=("${(@f)out}"); ol=(${ol:#})
                for l in "${(@)ol[1,5]}"; do _crcheck_note "$(_crcheck_mask "$l")"; done
            else
                _crcheck_ok lang:go "$sl"
            fi
        done
        (( ${#notest} )) && _crcheck_warn lang:go "無測試（$lbl）" "${(j: :)notest} 無 _test.go"
    done
    return 0
}
# ── 區塊：varguard（rm -rf / mv / 輸出重導 的目標變數須寫成 ${VAR:?}）──────────
# crcheck_varguard_line <一行 shell>：判定單行；違規 → REPLY=違規參數（空白分隔）、reply=(rm|other)（有沒有 rm -rf 的目標違規）、回傳 1；合格 → 0。
# 刻意不帶底線前綴：Claude Code 的 shell snapshot 不會濾掉；tests/crcheck-varguard.test.sh 直接呼叫。
# 豁免：$HOME / $PWD（shell 恆設）、$$ $# $? $!（恆非空）、整個參數就是 "$@" / "$*" / "${arr[@]}"
#   （展開為空時參數直接消失，不會變成 /）、${V:-字面} / ${V:=字面}（預設非空且不含 $）。
#   $1 等位置參數、$TMPDIR 不豁免：漏給參數 / Linux 未設 TMPDIR 正是 rm -rf "/x" 的典型成因。
# 限制：單行近似詞法（引號 / $( ) / ${ } / (( )) / [[ ]] 有處理），跨行續行不追；當資料用的 heredoc 與跨行引號由 crcheck_varguard_scan 先排除。
#   交給 shell 執行的內文只看一層，以下看不到：內文裡再包一層的 ssh / bash -c、本機會先展開但寫在單引號裡的變數（ssh h "rm -rf '$D'"），
#   以及內文裡跨行引號或 heredoc 中的 \$D；trap 的內文也不判。
crcheck_varguard_line() {
    emulate -L zsh
    setopt extended_glob
    REPLY=""; reply=()
    local line="$1" c nc q="" w="" t cmd="" expect="" open close
    local -i i=1 j n depth inw=0 incond=0 dd=0 hr=0 hf=0
    local -a tok=() targ=() cands=() ck=() bad=()   # ck 與 cands 對齊：這個參數來自哪種寫法
    n=${#line}
    # 1) 詞法：W:<word> / R:out|dup|in（重導）/ S（命令分隔）
    while (( i <= n )); do
        c="${line[i]}"; nc="${line[i+1]}"
        if [[ "$q" == "'" ]]; then
            w+="$c"; [[ "$c" == "'" ]] && q=""; i+=1; continue
        fi
        if [[ "$c" == '$' && ( "$nc" == '(' || "$nc" == '{' ) ]] \
           || [[ -z "$q" && ( "$c" == '<' || "$c" == '>' ) && "$nc" == '(' ]]; then
            open="$nc"; [[ "$open" == '(' ]] && close=')' || close='}'
            depth=0; j=i+1
            while (( j <= n )); do
                if [[ "${line[j]}" == "$open" ]]; then depth+=1
                elif [[ "${line[j]}" == "$close" ]]; then depth=depth-1; (( depth == 0 )) && break
                fi
                j+=1
            done
            w+="${line[i,j]}"; inw=1; i=j+1; continue
        fi
        if [[ "$q" == '"' ]]; then
            if [[ "$c" == '\' ]]; then w+="$c$nc"; i+=2; continue; fi
            w+="$c"; [[ "$c" == '"' ]] && q=""; i+=1; continue
        fi
        case "$c" in
            "'"|'"') q="$c"; w+="$c"; inw=1 ;;
            '\') w+="$c$nc"; inw=1; i+=1 ;;
            ' '|$'\t') (( inw )) && { tok+=("W:$w"); w=""; inw=0 } ;;
            '#') if (( inw )); then w+="$c"; else break; fi ;;
            ';'|'|'|'&'|'('|')'|'<'|'>')
                [[ ( "$c" == '>' || "$c" == '<' ) && "$w" == <-> ]] && { w=""; inw=0 }   # 2> / 2>&1 的 fd 前綴
                (( inw )) && { tok+=("W:$w"); w=""; inw=0 }
                case "$c$nc" in
                    '>>'|'>|') tok+=("R:out"); i+=1; [[ "${line[i+1]}" == '|' ]] && i+=1 ;;
                    '>&')      tok+=("R:dup"); i+=1 ;;
                    '&>')      tok+=("R:out"); i+=1; [[ "${line[i+1]}" == '>' ]] && i+=1 ;;
                    '<<')      tok+=("R:in"); i+=1; [[ "${line[i+1]}" == '<' ]] && i+=1 ;;
                    '((')      # (( )) 算術：> 是比較不是重導，整段跳過
                               j=i+2; while (( j < n )) && [[ "${line[j,j+1]}" != '))' ]]; do j+=1; done
                               tok+=("S"); i=j+1 ;;
                    '&&'|'||'|'|&'|';;') tok+=("S"); i+=1 ;;
                    '>'*)      tok+=("R:out") ;;
                    '<'*)      tok+=("R:in") ;;
                    *)         tok+=("S") ;;
                esac ;;
            *) w+="$c"; inw=1 ;;
        esac
        i+=1
    done
    (( inw )) && tok+=("W:$w")
    tok+=("S")
    # 2) 逐 token 走：收集 rm -rf / mv 的運算元與輸出重導目標
    for t in "${tok[@]}"; do
        case "$t" in
            S)
                if [[ "$cmd" == rm ]] && (( hr && hf )); then cands+=("${targ[@]}"); ck+=("${(@)targ/*/rm}")
                elif [[ "$cmd" == mv ]]; then cands+=("${targ[@]}"); ck+=("${(@)targ/*/other}")
                fi
                cmd=""; targ=(); dd=0; hr=0; hf=0; incond=0; expect="" ;;
            R:*) (( incond )) || expect="${t#R:}" ;;
            W:*)
                w="${t#W:}"
                if [[ -n "$expect" ]]; then
                    case "$expect" in
                        out) cands+=("$w"); ck+=(other) ;;
                        dup) [[ "$w" == (<->|-|<->-) ]] || { cands+=("$w"); ck+=(other) } ;;
                    esac
                    expect=""; continue
                fi
                if (( incond )); then [[ "$w" == ']]' ]] && incond=0; continue; fi
                if [[ -z "$cmd" ]]; then
                    case "$w" in
                        '[[') incond=1; continue ;;
                        '!'|'{'|'}'|then|do|else|elif|if|while|until|time|command|builtin|exec|nocorrect|noglob|sudo|env) continue ;;
                        [A-Za-z_]##([[]*[]])#(+|)=*) continue ;;   # VAR=x 前綴賦值
                    esac
                    cmd="${${w//[\\\"\']/}:t}"; continue
                fi
                [[ "$cmd" == (rm|mv) ]] || continue
                if (( ! dd )) && [[ "$w" == -- ]]; then dd=1
                elif (( ! dd )) && [[ "$w" == -?* ]]; then
                    case "$w" in
                        --recursive) hr=1 ;;
                        --force)     hf=1 ;;
                        --*) ;;
                        *) [[ "$w" == *[rR]* ]] && hr=1; [[ "$w" == *f* ]] && hf=1 ;;
                    esac
                else
                    targ+=("$w")
                fi ;;
        esac
    done
    # 3) 每個候選參數找未加 :? 的變數展開
    local e nm rest whole kd=other
    local -i ci=0 nb=0
    for w in "${cands[@]}"; do
        ci+=1
        [[ "$w" == /dev/* ]] && continue
        whole="${w//[\"\']/}"
        [[ "$whole" == ('$@'|'$*'|'${@}'|'${*}'|'${'[A-Za-z_]##'['[@*]']}') ]] && continue
        i=1; n=${#w}; q=""
        while (( i <= n )); do
            c="${w[i]}"; nc="${w[i+1]}"
            if [[ "$q" == "'" ]]; then [[ "$c" == "'" ]] && q=""; i+=1; continue; fi
            case "$c" in
                "'") [[ -z "$q" ]] && q="'"; i+=1; continue ;;
                '"') [[ -z "$q" ]] && q='"' || q=""; i+=1; continue ;;
                '\') i+=2; continue ;;
                '$') ;;
                *) i+=1; continue ;;
            esac
            if [[ "$nc" == '(' || "$nc" == '{' ]]; then
                open="$nc"; [[ "$open" == '(' ]] && close=')' || close='}'
                depth=0; j=i+1
                while (( j <= n )); do
                    if [[ "${w[j]}" == "$open" ]]; then depth+=1
                    elif [[ "${w[j]}" == "$close" ]]; then depth=depth-1; (( depth == 0 )) && break
                    fi
                    j+=1
                done
                e="${w[i+2,j-1]}"; i=j+1
                [[ "$open" == '(' ]] && continue          # $( ) / $(( )) 不在本檢查範圍
                e="${e#\([^\)]#\)}"                       # zsh 旗標 ${(q)V}
                [[ "$e" == '#'?* ]] && continue           # ${#V} 長度恆非空
                e="${e#!}"
                if [[ "$e" =~ '^([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[@*#?$!-])(\[[^]]*\])?(.*)$' ]]; then
                    nm="${match[1]}"; rest="${match[3]}"
                else
                    bad+=("$w"); break
                fi
                [[ "$rest" == (:|)'?'* ]] && continue
                [[ "$rest" =~ '^:?[-=]([^$]+)$' ]] && continue
            elif [[ "$nc" == [A-Za-z_] ]]; then
                nm="${${w[i+1,n]}%%[^A-Za-z0-9_]*}"; i+=${#nm}+1
            elif [[ "$nc" == [0-9@*#?\$!-] ]]; then
                nm="$nc"; i+=2
            else
                i+=1; continue
            fi
            [[ "$nm" == (HOME|PWD|'$'|'#'|'?'|'!'|'-') ]] && continue
            bad+=("$w"); break
        done
        (( ${#bad} > nb )) && [[ "${ck[ci]}" == rm ]] && kd=rm
        nb=${#bad}
    done
    (( ${#bad} )) || return 0
    REPLY="${(j: :)bad}"; reply=("$kd")
    return 1
}

# 無副檔名的檔看 shebang：是 shell 就印 sh / bash / zsh，否則不印（語法檢查與 varguard 共用，兩邊認定才會一致）
crcheck_shell_shebang() {
    emulate -L zsh
    local LC_ALL=C sheb="" MATCH; local -i MBEGIN MEND; local -a match mbegin mend
    [[ -f "$1" && -r "$1" ]] && IFS= read -r sheb < "$1"
    [[ "$sheb" =~ '^#!.*[/[:space:]]((ba|z)?sh)([[:space:]]|$)' ]] && print -r -- "${match[1]}"
    return 0
}

# crcheck_varguard_ctx < 檔案：找出「行首在 heredoc 內文、跨行引號或跨行算術裡」的行，印 `<行號> <略過到第幾個 byte> <切點>`；0 = 整行略過。
# 那些是資料不是指令（HTML 的 <p>$x</p>、awk 的 $3 > $4）；引號收尾之後的部分仍是指令，照判。
# 例外：交給 sh / bash / zsh / ssh / su 執行的 heredoc，與 -c、eval、ssh 後面的跨行引號，內文就是指令，照判。
# 這種引號的開頭與結尾記成切點（以逗號分隔的 byte 位置，沒有就印 -）：引號內外要分開判，否則單行詞法會把引號內外看反。
# 同一行內開始並結束的引號記成「開頭-結尾」：外面照原樣判，內文另外判一次。
# 位置後面的 d / h 表示那一段在雙引號 / 沒加引號的 heredoc 裡，\$ 要還原成 $ 才是實際執行的內容。
# 讀到檔尾還對不起來（語法錯或看不懂的寫法）就什麼都不印：退回單行判定，寧可多報也不漏掉 rm -rf。
crcheck_varguard_ctx() {
    LC_ALL=C awk '
        function fresh(s) { ph[s] = 0; sk[s] = 0; delete cb[s] }
        function push(m) { st[++sp] = m; par[sp] = 0; cas[sp] = 0; ex[sp] = 0; fresh(sp); sg[sp] = i + (m == "Q" ? 1 : 2); if (m ~ /[PQ]/) p0 = qn + 1 }
        function seg() { return (sp in cb ? cb[sp] : "") substr($0, sg[sp], i - sg[sp]) }   # 目前這個指令還沒讀過的原文
        # 這個指令會不會把 heredoc（what = "h"）或接下來的引號（"q"）當成 shell 指令執行
        # 一個指令可能有數千個引號：每次只讀上次之後新增的字，讀到哪裡記在 ph（0 還沒看到指令、1 找 shell、2 讀 shell 的參數、3 不會執行、4 eval、5 -s）
        function runs(what,   t, a, k, m, x) {
            t = seg()
            if (what == "q" && sub(/<<<[ \t]*$/, " ", t)) what = "h"   # <<< 的內文等同 heredoc
            else if (what == "q" && t ~ /[<>][&|]?[ \t]*$/) return 0   # 引號是重導的目標；連同目標一起留到下次讀
            sg[sp] = i; delete cb[sp]
            gsub(/<<-?[ \t]*[^ \t]+/, " ", t); gsub(/[0-9&]*[<>]+[&|]?[ \t]*[^ \t]+/, " ", t)
            m = split(t, a, /[ \t]+/)
            for (k = 1; k <= m && ph[sp] < 3; k++) {
                x = a[k]; if (x == "") continue
                if (sk[sp]) { sk[sp] = 0; continue }
                if (!ph[sp]) {
                    if (x ~ /^([A-Za-z_]+=.*|if|then|do|else|elif|while|until|!|[{]|sudo|env|exec|command|time)$/) continue
                    ph[sp] = (x ~ /^(cat|echo|printf|grep|tee|git|read)$/) ? 3 : (x == "eval" ? 4 : 1)   # 3：bash、ssh 只是它的參數
                }
                if (ph[sp] == 1 && x ~ /^(\/.*\/)?(sh|bash|zsh|ssh|su)$/) { sub(/.*\//, "", x); sh[sp] = x; ph[sp] = 2; cflag[sp] = 0; op[sp] = 0; continue }   # op = 非選項參數的個數
                if (ph[sp] != 2) continue
                gsub(/["\047]/, "", x)
                if (x == "") continue
                if (x ~ /^(sh|bash|zsh|\/.*\/(sh|bash|zsh))$/) { cflag[sp] = 0; op[sp] = 0; sh[sp] = "sh"; continue }
                if (sh[sp] != "ssh" && x ~ /^-[A-Za-z]*c$/) { cflag[sp] = 1; op[sp] = 0; continue }
                if (sh[sp] == "ssh" && x ~ /^-[bcDEeFIiJLlmOopQRSWw]$/) { sk[sp] = 1; continue }
                if (sh[sp] !~ /^(su|ssh)$/ && x ~ /^([-+][A-Za-z]*[oO]|--(rcfile|init-file))$/) { sk[sp] = 1; continue }
                if (sh[sp] != "ssh" && x ~ /^-[A-Za-z]*s$/) { ph[sp] = 5; continue }
                if (x ~ /^[-+]/ || x ~ /^[$].*([Oo][Pp][Tt]|[Aa][Rr][Gg]|\[@\])/) continue   # 選項，或放選項的變數
                if (sh[sp] != "ssh" || !op[sp] || x !~ /^[$]|@/) op[sp]++
            }
            if (ph[sp] >= 4) return what == (ph[sp] == 4 ? "q" : "h")
            if (ph[sp] != 2) return 0
            if (what == "q") return sh[sp] == "ssh" ? op[sp] > 0 : cflag[sp] && !op[sp]   # -c 的內文是緊接在後的那個參數
            if (sh[sp] == "ssh") return op[sp] < 2          # 有遠端指令（例如 cat > 檔）時，heredoc 是它的輸入
            return !cflag[sp] && (sh[sp] == "su" || !op[sp])    # bash 檔名 <<EOF：heredoc 是那支腳本的輸入
        }
        # 逐行追蹤「會執行的內文」裡還有沒有沒關的引號或 heredoc（iq[key] 非空 = 有）：那幾行是資料（awk 程式、設定檔），不還原跳脫
        function inner(key, s, dq,   j, c, d, e, w) {
            if (iq[key] ~ /^</) { sub(/^\t+/, "", s); if (s == substr(iq[key], 2)) iq[key] = ""; return }
            e = 0; w = 1
            for (j = 1; j <= length(s); j++) {
                c = substr(s, j, 1)
                if (c == "\\") { d = substr(s, j + 1, 1); if (d ~ /[$`\\]/ || (dq && d == "\"")) { c = d; j++ } }   # 先還原外層的跳脫
                if (e) e = 0
                else if (iq[key] == SQ) { if (c == SQ) iq[key] = "" }
                else if (c == "\\") e = 1
                else if (iq[key] != "") { if (c == "\"") iq[key] = "" }
                else if (c == SQ || c == "\"") iq[key] = c
                else if (c == "#" && w) return
                else if (c == "<" && substr(s, j, 3) == "<<<") j += 2
                else if (c == "<" && match(substr(s, j, 200), /^<<-?[ \t]*[\\"\047]*[A-Za-z_][A-Za-z0-9_]*/)) {
                    d = substr(s, j, RLENGTH); gsub(/[^A-Za-z0-9_]/, "", d); iq[key] = "<" d; return
                }
                w = (c ~ /[ \t;&|(]/)
            }
        }
        function endseg(last,   k, x) {   # 指令結束。同一管線裡前面的 heredoc 也會流進來（cat <<EOF | bash）
            if (qn >= p0) {
                x = runs("h") || (sp > 1 && st[sp] == "P" && ex[sp - 1])   # 後者：bash -c "$(cat <<EOF"
                for (k = p0; x && k <= qn; k++) hx[k] = 1
            }
            sg[sp] = i + 1; fresh(sp)
            if (last) p0 = qn + 1
        }
        function word() {   # case 的樣式 a) 沒有左括號：記住在 case 內，才不會誤關外層的 $(
            if (pos && w == "case") cas[sp]++
            else if (pos && w == "esac" && cas[sp] > 0) cas[sp]--
            if (w != "") pos = (w ~ /^(then|do|else|elif|if|while|until|in|[{!])$/)
            w = ""
        }
        function dollar(   t, r) {   # $( 、$(( 、${ ：處理到就回傳 1
            t = substr($0, i + 1, 2)
            if (t == "((") { push("A"); i += 2 }
            else if (nc == "(") { push("P"); i++; ws = 1; pos = 1; w = "" }
            else if (nc == "{") {   # par = 1：${x:-…} 這類；放在雙引號內時單引號是普通字元，${x%…} 等樣式則仍是引號
                r = substr($0, i + 2); push("E"); i++
                par[sp] = (r ~ /^[#!]?[A-Za-z0-9_@*]+(\[[^]]*\])?:?[-=+?]/)
            }
            else return 0
            return 1
        }
        function heredoc(   j, d, k, q, got) {
            j = i + 2; d = ""; k = 0; got = 0
            if (substr($0, j, 1) == "-") { k = 1; j++ }
            while (substr($0, j, 1) ~ /[ \t]/) j++
            for (; j <= n; j++) {
                q = substr($0, j, 1)
                if (q == SQ || q == "\"") {
                    got = 1
                    for (j++; j <= n && substr($0, j, 1) != q; j++) d = d substr($0, j, 1)
                } else if (q == "\\") { got = 1; j++; d = d substr($0, j, 1) }
                else if (q ~ /[ \t;|&<>()]/) break
                else d = d q
            }
            if (d != "" || got) { hd[++qn] = d; dash[qn] = k; hx[qn] = 0; raw[qn] = got }
            i = j - 1
        }
        BEGIN { SQ = sprintf("%c", 39); sp = 0; p0 = 1 }
        hi {
            l = $0; if (dash[hi]) sub(/^\t+/, "", l)
            if (!hx[hi]) mark[NR] = 0
            else if (!raw[hi]) { if (iq["h"] == "") cut[NR] = "0h,"; inner("h", $0, 0) }
            if (l == hd[hi]) { iq["h"] = ""; if (++hi > qn) { hi = 0; qn = 0; p0 = 1 } }
            next
        }
        {
            n = length($0); ws = 1; pos = 1; w = ""; s0 = 0; x0 = 0
            if (!esc) for (i = 0; i <= sp; i++) fresh(i)
            esc = 0
            for (i = 0; i <= sp; i++) sg[i] = 1
            if (sp && ex[sp]) { x0 = sp; if (st[sp] == "D" && iq[sp] == "") cut[NR] = "0d," }
            else if (sp && st[sp] !~ /[PQ]/) { s0 = sp; mark[NR] = 0 }
            for (i = 1; i <= n; i++) {
                c = substr($0, i, 1); nc = substr($0, i + 1, 1); m = sp ? st[sp] : "N"; t0 = sp
                if (m == "S") { if (c == SQ) sp-- }
                else if (c == "\\") { if (i == n) esc = 1; i++; ws = 0; w = w "x" }
                else if (m == "C") { if (c == SQ) sp-- }
                else if (m == "D") {
                    if (c == "\"") sp--
                    else if (c == "`") { push("Q"); ws = 1; pos = 1; w = "" }
                    else if (c == "$") dollar()
                } else if (m == "E") {
                    if (c == "}") sp--
                    else if (c == "\"") push("D")
                    else if (c == "`") { push("Q"); ws = 1; pos = 1; w = "" }
                    else if (c == "$") dollar()
                    else if (c == SQ && !(par[sp] && sp > 1 && st[sp - 1] == "D")) push("S")
                } else if (m == "A") {
                    if (c == "(") par[sp]++
                    else if (c == ")") { if (par[sp] > 0) par[sp]--; else { sp--; if (nc == ")") i++ } }
                    else if (c == "$") dollar()
                } else if (c == " " || c == "\t") { word(); ws = 1 }
                else if (c == "#" && ws) break
                else if (c == ";" || c == "|" || c == "&") {
                    b = substr($0, i - 1, 1); word(); ws = 1; pos = 1
                    if (c == "|") endseg(nc == "|")
                    else if (c == ";" || (b !~ /[<>|]/ && nc != ">")) endseg(1)   # 2>&1、&>、|& 不是指令結尾
                } else if (c == "(") {
                    word(); if (nc != "(" || !ws) endseg(1)
                    if (nc == "(" && ws) { push("A"); i++ } else { push("P"); sg[sp] = i + 1; ws = (nc != "#"); pos = 1 }
                } else if (c == ")") { word(); endseg(1); if (m == "P" && !cas[sp]) sp--; ws = 1; pos = 1 }
                else if (c == "<" && nc == "<") {
                    word(); if (substr($0, i + 2, 1) == "<") i += 2; else heredoc()
                    ws = 1
                } else if (c == "`") { word(); if (m == "Q") { endseg(1); sp-- } else { push("Q"); pos = 1 } ws = (m != "Q") }
                else {
                    if (c == SQ || c == "\"" || (c == "$" && nc == SQ)) {
                        k = ws && runs("q")   # ws：引號是這個參數的開頭
                        push(c == SQ ? "S" : (c == "$" ? "C" : "D")); if (c == "$") i++
                        ex[sp] = k; on[sp] = NR; oc[sp] = i
                    }
                    else if (c == "$" && nc == "#") i++
                    else if (c == "$" && dollar()) continue
                    w = w c; ws = 0
                }
                if (s0 && sp < s0) { mark[NR] = i; s0 = 0 }
                if (x0 && sp < x0) { cut[NR] = cut[NR] i ","; x0 = 0 }
                else if (sp < t0 && ex[t0] && on[t0] == NR) one[NR] = one[NR] oc[t0] "-" i (m == "D" ? "d" : "") ","   # 同一行內開始並結束
            }
            if (x0 && st[x0] == "D") inner(x0, $0, 1)
            for (k = 1; k <= sp; k++) if (ex[k] && on[k] == NR) {
                cut[NR] = cut[NR] oc[k] (st[k] == "D" ? "d" : "") ","
                iq[k] = ""; if (st[k] == "D") inner(k, substr($0, oc[k] + 1), 1)
            }
            if (esc) cb[sp] = (sp in cb ? cb[sp] : "") substr($0, sg[sp], n - sg[sp]) " "   # 續行：指令還沒結束
            else if (!sp || st[sp] ~ /[PQ]/) { word(); endseg(1); if (qn) hi = 1 }
        }
        END { if (!sp && !hi) for (i = 1; i <= NR; i++) if ((i in mark) || (i in cut) || (i in one)) print i, (i in mark) ? mark[i] : "-", ((i in cut) || (i in one)) ? cut[i] one[i] : "-" }
    '
}

# crcheck_varguard_scan [root]：stdin 吃 _crcheck_flatten_added 格式（`檔:行<TAB>內容`，即 diff 的 + 行），
# 只看 shell 檔（*.sh / *.zsh / *.bash；無副檔名則讀 root/檔 的 shebang 判 sh/bash/zsh）。
# 違規逐行印 `檔:行<TAB>違規參數<TAB>rm|other`。回傳：有違規 1、有 shell 行但全過 0、沒有任何 shell 行 3。
crcheck_varguard_scan() {
    emulate -L zsh
    local root="${1:-.}" ent loc f txt a b c kd REPLY
    local -i rc=3
    local -a reply part bad
    local -A kind=() ctx=() cuts=()
    while IFS= read -r ent; do
        [[ "$ent" == *$'\t'* ]] || continue
        loc="${ent%%$'\t'*}"; txt="${ent#*$'\t'}"; f="${loc%:*}"
        if [[ -z "${kind[$f]}" ]]; then
            case "${f:t}" in
                *.sh|*.zsh|*.bash) kind[$f]=y ;;
                *.*) kind[$f]=n ;;
                *)   [[ -n "$(crcheck_shell_shebang "$root/$f")" ]] && kind[$f]=y || kind[$f]=n ;;
            esac
            if [[ "${kind[$f]}" == y && -f "$root/$f" && -r "$root/$f" ]]; then
                while read -r a b c; do ctx[$f:$a]=${b#-}; cuts[$f:$a]=${c#-}; done < <(crcheck_varguard_ctx < "$root/$f")
            fi
        fi
        [[ "${kind[$f]}" == y ]] || continue
        (( rc == 3 )) && rc=0
        [[ "$txt" == *'$'* ]] || continue
        b="${ctx[$loc]}"
        [[ "$b" == 0 ]] && continue
        () {   # awk 算的是 byte
            setopt local_options extended_glob
            local LC_ALL=C md="" x; local -i k=${b:-0} e; local -a match mbegin mend
            part=()
            for c in ${(s:,:)cuts[$loc]} end; do
                case "$c" in
                    0*)  md="${c#0}"; continue ;;
                    end) x="${txt[k+1,-1]}" ;;
                    *-*) e=${${c#*-}%d}; x="${txt[${c%-*}+1,e-1]}" ;;
                    *)   e=${c%d}; x="${txt[k+1,e-1]}"; k=e ;;
                esac
                [[ "$c" == *-* ]] && set -- "${c##*[0-9]}" || { set -- "$md"; md="${c##*[0-9]}" }
                case "$1" in
                    d) x="${x//(#b)\\([\$\`\"\\])/$match[1]}" ;;
                    h) x="${x//(#b)\\([\$\`\\])/$match[1]}" ;;
                esac
                part+=("$x")
            done
        }
        bad=(); kd=other
        for c in "${part[@]}"; do
            crcheck_varguard_line "$c" || { bad+=("$REPLY"); [[ "${reply[1]}" == rm ]] && kd=rm }
        done
        if (( ${#bad} )); then
            print -r -- "${loc}"$'\t'"${(j: :)bad}"$'\t'"$kd"
            rc=1
        fi
    done
    return rc
}

crcheck() {
    emulate -L zsh   # 使用者的選項（noclobber、nounset、ksh_arrays…）會讓檢查中途失敗；也順帶恢復 (N) 等 glob qualifier
    setopt null_glob no_nomatch
    # Claude Code 的 shell snapshot 會濾掉單底線函式，缺了就由入口提供的 snapshot_restore_helpers 重建；
    # 仍缺就停下：少了輔助函式，每一項都不會執行，末行卻是 0 FAIL
    local _h _try
    local -a _lost=()
    for _try in 1 2; do
        _lost=()
        for _h in line ok skip unchecked warn fail note mask have install_hint unquote uncomment json_relaxed dequote_headers flatten_added hunks php_runner php_lint fnranges \
                  wt_differs syntax debug secret conflict risk laravel semgrep tests batch funcs go; do
            (( $+functions[_crcheck_$_h] )) || _lost+=("_crcheck_$_h")
        done
        (( ${#_lost} )) || break
        (( _try == 1 && $+functions[snapshot_restore_helpers] )) && snapshot_restore_helpers
    done
    if (( ${#_lost} )); then
        echo "❌ crcheck：缺少輔助函式（${(j:, :)_lost[1,3]}$( (( ${#_lost} > 3 )) && print -n " …")），沒有檢查；請重新 source 06-crcheck.zsh" >&2
        return 2
    fi
    zmodload zsh/datetime 2>/dev/null
    local t0=$EPOCHREALTIME

    local staged=0 arg
    local -a scopes=()
    for arg in "$@"; do
        case "$arg" in
            --staged) staged=1 ;;
            -h|--help)
                echo "用法: crcheck [--staged] [@path ...]   — code review 一鍵機械前檢"
                echo "  --staged   只檢查已 stage 的變更（預設：working tree vs HEAD 的全部變更）"
                echo "  @path      只看指定路徑（可多個；不帶 @ 亦可）"
                echo "  注意：預設會執行被審 repo 的程式與設定（go vet / build / test、staticcheck、tsc）；審查不信任的分支請設 CRCHECK_NO_EXEC=1"
                echo "  Skipped (<原因>)：不適用，沒有東西要查；Skipped — 未檢查：<原因>：本次有相關變更卻沒查到（缺工具、CRCHECK_NO_EXEC、工具沒跑完等），會停用 fast-path"
                echo "  環境變數: CRCHECK_NO_EXEC=1 不執行 repo 的程式，改印 Skipped — 未檢查；CRCHECK_SEMGREP=1 才跑 semgrep（會連網下載規則集）"
                echo "  overlay（.claude/code-review.local.md）: high_risk_paths / php_container / test_hint / varguard: strict（mv 與重導也判 FAIL）"
                echo "  區塊: scope / syntax / project / debug / varguard / secret / conflict / risk / laravel / lang:go / batch / funcs / overlay"
                echo "  末行固定 ═══ N FAIL / M WARN / fast-path: YES|NO ═══；有 FAIL 回傳 1、沒辦法檢查（非 git repo、git 低於 2.31 等）回傳 2"
                return 0 ;;
            @*) scopes+=("${arg#@}") ;;
            *)  scopes+=("$arg") ;;
        esac
    done

    local root
    root=$(git rev-parse --show-toplevel 2>/dev/null)
    if [[ -z "$root" ]]; then
        echo "❌ crcheck：當前目錄不是 git work tree（$PWD）" >&2
        return 2
    fi

    # GIT_CONFIG_COUNT 與 rev-parse --path-format 都是 2.31 才有；舊版會忽略它們，結果是靜默漏檢
    local _gv="$(git version 2>/dev/null)"; _gv="${_gv#git version }"
    local _gmaj="${_gv%%.*}" _gmin="${${_gv#*.}%%[^0-9]*}"
    if [[ "$_gmaj" != <-> || "$_gmin" != <-> ]] || (( _gmaj < 2 || (_gmaj == 2 && _gmin < 31) )); then
        echo "❌ crcheck：需要 git 2.31 以上（目前：${_gv:-無法辨識}），沒有檢查" >&2
        return 2
    fi

    # 固定所有會改變 git diff 輸出的使用者設定（檔名跳脫、上色、前綴、併段、submodule 內文、複製偵測；fsmonitor 失效時的訊息會讓 gitleaks 停掃），否則後續各區塊認不得就靜默跳過；
    # 用環境變數傳，gitleaks 內部呼叫的 git 也會套用。外部 diff 在下方 raw.diff 以參數停用（gitleaks 自己也帶）；
    # textconv 逐一改成「文字檔原樣輸出、二進位檔不輸出」，gitleaks 才會掃到實際要提交的內容（例如 sops 不解密）
    local -a _gk=(core.quotePath false color.diff false diff.noprefix false diff.mnemonicPrefix false diff.dstPrefix b/
        diff.interHunkContext 0 diff.submodule short diff.renames true core.safecrlf false core.fsmonitor false)
    local _gn=${GIT_CONFIG_COUNT:-0} _k _v
    for _k in "${(@0)$(git -C "$root" config -z --name-only --get-regexp '^diff\..*\.textconv$' 2>/dev/null)}"; do
        [[ -n "$_k" ]] && _gk+=("$_k" "sh -c 'LC_ALL=C grep -Iq \"\" \"\$1\" && cat \"\$1\"; :' -" "${_k%.*}.cachetextconv" false)
    done
    local -x GIT_DIFF_OPTS=
    for _k _v in $_gk; do
        local -x "GIT_CONFIG_KEY_${_gn}=$_k" "GIT_CONFIG_VALUE_${_gn}=$_v"
        (( ++_gn ))
    done
    local -x GIT_CONFIG_COUNT=$_gn

    local _CRCHECK_FAILS=0 _CRCHECK_WARNS=0
    local _CRCHECK_RISK_HITS=0 _CRCHECK_RISK_PATHS=0
    local _CRCHECK_PHP_MODE="none" _CRCHECK_PHP_CONTAINER="" _CRCHECK_PHP_WORKDIR=""
    local _CRCHECK_HINT_SHOWN=""
    local -a _CRCHECK_NOFAST=()   # 停用 fast-path 的原因：沒查到或查不準的項目，看起來沒問題不代表沒問題

    local noexec=0; [[ -n "${CRCHECK_NO_EXEC:-}" && "$CRCHECK_NO_EXEC" != 0 ]] && noexec=1

    # 內含完整 diff（可能有金鑰）：名稱要隨機、權限 700，同機其他人才讀不到，也沒辦法預先放 symlink
    local tmp _sig _pid
    tmp=$(command mktemp -d "${TMPDIR:-/tmp}/crcheck.XXXXXX" 2>/dev/null) && [[ -d "$tmp" ]] || { echo "❌ crcheck：無法在 ${TMPDIR:-/tmp} 建立暫存目錄" >&2; return 2; }
    tmp="${tmp:A}"
    # 中斷也要清掉。互動 shell 的 Ctrl-C 由下方 always 處理、本來就忽略 TERM；非互動時訊號直接結束行程，always 不會執行，要用 trap。
    # 接管線或放在 $( ) 裡時 interactive 仍成立，但實際在子 shell 執行，行為同非互動；此時 $$ 是外層 shell，訊號要送給自己
    setopt traps_async
    zmodload zsh/system 2>/dev/null; _pid=${sysparams[pid]:-$$}
    for _sig in HUP INT TERM; do
        [[ "$_sig" != HUP && -o interactive ]] && (( ZSH_SUBSHELL == 0 )) && continue
        trap "command rm -rf -- ${(q)tmp:?}; trap - $_sig; kill -$_sig $_pid" $_sig
    done
    {   # 對應函式結尾的 always

    # ── diff 範圍 ────────────────────────────────
    local -a dopt=()
    if (( staged )); then
        dopt=(--cached)
    elif git -C "$root" rev-parse --verify -q HEAD >/dev/null 2>&1; then
        dopt=(HEAD)
    else
        dopt=($(git -C "$root" hash-object -t tree /dev/null 2>/dev/null))   # 還沒有 commit：以空樹為基準，已 stage 的檔才看得到
    fi
    # @path 換成 repo 根相對（下方一律 git -C "$root"）
    local _p _abs _rel _pfx _CRCHECK_SCOPE_EMPTY=0
    _pfx=$(git rev-parse --show-prefix 2>/dev/null)
    local -a _norm=()
    for _p in $scopes; do
        if [[ "$_p" == /* ]]; then _abs="${_p:a}"; _abs="${_abs:h:A}/${_abs:t}"; else _abs="${${:-${PWD:A}/$_p}:a}"; fi
        _rel="${_abs#${root:A}/}"; [[ "$_abs" == "${root:A}" ]] && _rel="."
        if [[ -n "$_pfx" && "$_p" != /* && ! -e "$_abs" && ! -L "$_abs" ]] \
            && [[ -z "$(git -C "$root" --literal-pathspecs ls-tree --name-only HEAD -- "$_rel" 2>/dev/null)" ]]; then
            _rel="$_p"   # cwd 下沒有這個路徑：相容舊用法，當 repo 根相對
        fi
        _norm+=("$_rel")
    done
    scopes=($_norm)

    local _CRCHECK_DIFF_ERR=""   # 非空 = 取不到變更（≠ 沒有變更），下方印 FAIL
    # 逐檔指名的未追蹤檔：在暫存 index 標 intent-to-add，後續所有 git diff / gitleaks 就看得到內容；真實 index 不動
    if (( ! staged && ${#scopes} )); then
        local -a _named=()
        git -C "$root" ls-files --others --exclude-standard -z -- $scopes > "${tmp:?}/untracked.txt" 2> "${tmp:?}/diff.err" \
            || _CRCHECK_DIFF_ERR="git ls-files rc=$?：$(tail -1 "$tmp/diff.err")"
        for _p in "${(@0)$(<"$tmp/untracked.txt")}"; do
            [[ -n "$_p" ]] && (( ${scopes[(Ie)$_p]} )) && _named+=("$_p")
        done
        if (( ${#_named} )); then
            local _idx; _idx=$(git rev-parse --path-format=absolute --git-path index 2>/dev/null)
            [[ -f "$_idx" ]] && command cp -p "$_idx" "${tmp:?}/index"
            local -x GIT_INDEX_FILE="$tmp/index"
            if ! git -C "$root" --literal-pathspecs add -N -- $_named 2>/dev/null; then
                echo "❌ crcheck：無法讀取指名的新檔：${(j:, :)_named}" >&2
                return 2
            fi
        fi
    fi

    local -a files=() untracked=()
    # 清單一律用 -z：含雙引號、反斜線等的檔名否則會被加引號跳脫，後面就找不到檔案
    git -C "$root" diff --name-only -z $dopt -- $scopes > "${tmp:?}/files.txt" 2> "${tmp:?}/diff.err" \
        || _CRCHECK_DIFF_ERR="git diff rc=$?：$(tail -1 "$tmp/diff.err")"
    if (( ! staged )); then   # 目錄讀不到時 git diff 仍回 0，並把底下的檔當成已刪除：逐檔看 errno，只有 2（不存在）與 20（上層不是目錄）才是真的刪除
        local ERRNO=0   # 賦值後 zsh 才會更新它
        for _p in "${(@0)$(git -C "$root" ls-files -z -- $scopes 2>/dev/null)}"; do
            [[ -z "$_p" || -e "$root/$_p" || -L "$root/$_p" ]] || (( ERRNO == 2 || ERRNO == 20 )) \
                || { _CRCHECK_DIFF_ERR="讀不到 ${_p}（errno $ERRNO）"; break; }
        done
    fi
    files=("${(@0)$(<"$tmp/files.txt")}")
    files=(${files:#})
    git -C "$root" ls-files --others --exclude-standard -z -- $scopes > "${tmp:?}/untracked.txt" 2> "${tmp:?}/diff.err" \
        || _CRCHECK_DIFF_ERR="git ls-files rc=$?：$(tail -1 "$tmp/diff.err")"
    untracked=("${(@0)$(<"$tmp/untracked.txt")}")
    untracked=(${untracked:#})
    # 已從 index 移除的檔（git rm、git rm --cached；檔案可能還在磁碟）：內容不會進 commit。又被指名納入者在暫存 index 內，不算。不限範圍：改名的舊路徑可能在範圍外
    local -a gone=() _idxf=()
    gone=("${(@0)$(git -C "$root" diff --cached --name-only -z --no-renames --diff-filter=D $dopt 2>/dev/null)}")
    gone=(${gone:#})
    if (( ${#gone} )); then
        _idxf=("${(@0)$(git -C "$root" ls-files -z 2>/dev/null)}")
        gone=(${gone:|_idxf})
    fi

    local add=0 del=0 nl a d rest i
    local -A fstat=()
    local -a _ns=() opaque=() badname=()   # opaque = 子模組與二進位檔：diff 看不到內容
    _ns=("${(@0)$(git -C "$root" diff --numstat -z $dopt -- $scopes 2>/dev/null)}")
    for (( i = 1; i <= ${#_ns}; i++ )); do
        nl="${_ns[i]}"
        [[ -z "$nl" ]] && continue
        a="${nl%%$'\t'*}"; rest="${nl#*$'\t'}"; d="${rest%%$'\t'*}"; rest="${rest#*$'\t'}"
        [[ -n "$rest" ]] || { rest="${_ns[i+2]}"; (( i += 2 )) }   # 改名：路徑欄是空的，後面接舊名、新名兩項
        [[ "$a" == <-> ]] && add=$(( add + a )) || opaque+=("$rest")
        [[ "$d" == <-> ]] && del=$(( del + d ))
        [[ "$a" != 0 && "$rest" == *[$'\t\n']* ]] && badname+=("$rest")
        fstat[$rest]="+${a}/-${d}"
    done
    _ns=("${(@0)$(git -C "$root" diff --raw -z --no-renames $dopt -- $scopes 2>/dev/null)}")
    for (( i = 1; i < ${#_ns}; i += 2 )); do
        [[ "${_ns[i]}" == :(160000\ *|<->\ 160000\ *) ]] && opaque+=("${_ns[i+1]}")
    done

    # --staged 要檢查的是 index 內容，工作樹可能已經不同：把變更檔匯出到暫存目錄，讀檔的檢查都改讀 $sroot
    local sroot="$root"
    if (( staged )); then
        sroot="$tmp/idx"; command mkdir -p "${sroot:?}"
        if [[ -n "$(git -C "$root" ls-files -u 2>/dev/null | head -1)" ]]; then
            _CRCHECK_DIFF_ERR="有未解決的合併衝突，index 還不能提交"
        elif ! { git -C "$root" diff --cached --name-only -z --diff-filter=d -- $scopes
                 git -C "$root" ls-files -z -- ':(glob)**/.shellcheckrc' ':(glob)**/shellcheckrc'   # shellcheck 從檔案所在目錄往上找設定
               } 2>/dev/null | GIT_LFS_SKIP_SMUDGE=1 git -C "$root" checkout-index -f -q -z --stdin --prefix="${sroot:?}/" 2> "${tmp:?}/diff.err"; then
            _CRCHECK_DIFF_ERR="取不到 index 內容：$(tail -1 "$tmp/diff.err")"
        fi
    fi

    if (( ${#scopes} && ${#files} == 0 && ${#untracked} == 0 )); then
        _CRCHECK_SCOPE_EMPTY=1
    fi

    git -C "$root" diff --no-ext-diff --no-textconv --unified=0 $dopt -- $scopes > "${tmp:?}/raw.diff" 2> "${tmp:?}/diff.err" \
        || _CRCHECK_DIFF_ERR="git diff rc=$?：$(tail -1 "$tmp/diff.err")"
    _crcheck_dequote_headers < "$tmp/raw.diff" > "${tmp:?}/names.diff"
    _crcheck_flatten_added < "$tmp/names.diff" > "${tmp:?}/added.txt"
    # added.code.txt = added.txt 去掉 *.md：文件「提到」debug 關鍵字 / worktree / rm -rf 不算引入，
    # 否則規則文件每次都會被自己列的關鍵字清單洗版。
    # secret 掃描仍用完整 added.txt（.md 一樣可能貼到金鑰）。
    LC_ALL=C awk -F'\t' '{ p=$1; sub(/:[0-9]+$/, "", p); if (p !~ /\.md$/) print }' \
        "$tmp/added.txt" > "${tmp:?}/added.code.txt"
    _crcheck_hunks         < "$tmp/names.diff" > "${tmp:?}/hunks.txt"

    # ── overlay（先載入，供 risk / php 使用；輸出行排在後面）──
    # 找檔順序：本 repo 根 → superproject 根（overlay 只放在 superproject 時，
    # 底下的 submodule 也要一併生效）
    local ov_file="" ov_src="" ov_note="none" ov_php="" ov_test="" ov_vg="" ol v p _super
    local -a ov_paths=() _tp=() ov_cands=("$root/.claude/code-review.local.md")
    _super=$(git -C "$root" rev-parse --show-superproject-working-tree 2>/dev/null)
    [[ -n "$_super" ]] && ov_cands+=("$_super/.claude/code-review.local.md")
    for p in $ov_cands; do
        [[ -r "$p" ]] && { ov_file="$p"; break; }
    done
    local -a hr_paths=(
        # 只放各專案通用的框架路徑；業務相關的路徑由 overlay 的 high_risk_paths 補
        'routes/' 'config/cors.php' 'config/auth.php' 'VerifyCsrfToken.php' 'nginx*.conf'
        'database/seeders/' 'migrations/' '.github/workflows/' '.gitlab-ci.yml' 'Jenkinsfile'
    )
    if [[ -n "$ov_file" ]]; then
        local in_list=0 REPLY
        while IFS= read -r ol; do
            ol="${ol#"${ol%%[^[:space:]]*}"}"          # 去前導空白：YAML list 通常縮排
            [[ -z "$ol" || "$ol" == '#'* ]] && continue  # 空行 / 註解不影響 list 狀態
            [[ "$ol" == *[[:space:]]'#'* ]] && { _crcheck_uncomment "$ol"; ol="$REPLY" }
            case "$ol" in
                'high_risk_paths:'*)
                    v="${ol#high_risk_paths:}"
                    if [[ -n "${v//[[:space:]]/}" ]]; then ov_paths+=(${(s:,:)v}); in_list=0; else in_list=1; fi ;;
                'php_container:'*) ov_php=$(_crcheck_unquote "${ol#php_container:}"); in_list=0 ;;
                'test_hint:'*)     ov_test=$(_crcheck_unquote "${ol#test_hint:}"); in_list=0 ;;
                'varguard:'*)      ov_vg=$(_crcheck_unquote "${ol#varguard:}"); in_list=0 ;;
                '- '*)             (( in_list )) && ov_paths+=("${ol#- }") ;;
                *)                 in_list=0 ;;
            esac
        done < "$ov_file"
        for p in $ov_paths; do
            p=$(_crcheck_unquote "$p")
            [[ -n "$p" ]] && _tp+=("$p")
        done
        ov_paths=("${_tp[@]}")
        (( ${#ov_paths} )) && hr_paths+=("${ov_paths[@]}")
        [[ "$ov_file" == "$root/"* ]] && ov_src="" || ov_src=" @superproject"
        ov_note="loaded (${#ov_paths} paths)${ov_src}${ov_php:+, php_container=$ov_php}${ov_vg:+, varguard=$ov_vg}"
    fi

    # ── Detected fingerprint ─────────────────────
    local f sheb declared
    local -A dset=() shinterp=() shmismatch=()
    for f in $files; do
        case "$f" in
            *.php)      dset[php]=1 ;;
            *.json)     dset[json]=1 ;;
            *.ts|*.tsx) dset[ts]=1 ;;
            *.js|*.mjs|*.cjs) dset[js]=1 ;;
            *.py)       dset[py]=1 ;;
            *.go)       dset[go]=1 ;;
        esac
        case "${f:t}" in
            go.mod|go.sum) dset[go]=1 ;;  # 只改子 module 的 go.mod / go.sum 也要觸發 Go 閘門
            compose*.yml|compose*.yaml|docker-compose*.yml|docker-compose*.yaml) dset[docker-compose]=1 ;;
            *.yml|*.yaml) dset[yaml]=1 ;;
        esac
        case "${f:t}" in
            *.sh|*.zsh|*.bash) [[ -r "$sroot/$f" ]] || { shinterp[$f]=zsh; continue } ;;
            *.*) continue ;;
            *)   [[ -n "$(crcheck_shell_shebang "$sroot/$f")" ]] || continue ;;
        esac
        sheb=$(crcheck_shell_shebang "$sroot/$f")
        case "$f" in
            *.zsh)  declared=zsh ;;
            *.bash) declared=bash ;;
            *)      [[ "$sheb" == zsh ]] && declared=zsh || declared=bash ;;   # 沒有 shebang 的函式庫先當 bash，下面再實測
        esac
        # shebang 不可信：claude_start.sh 寫 #!/bin/bash 卻全是 zsh 語法。先 grep zsh-only 慣用法（註解行不算），
        # 再退回「bash -n 失敗但 zsh -n 過」的實測，Detected 才會印 shell(zsh)，
        # 審查者的 zsh 專屬檢查項（1-based 陣列 / read -A / ${=var} / null_glob）才不會被跳過
        if [[ "$declared" == "bash" ]]; then
            if LC_ALL=C command grep -vE '^[[:space:]]*#' "$sroot/$f" 2>/dev/null | LC_ALL=C command grep -qE '(^|[;&])[[:space:]]*setopt[[:space:]]|\$\{=|\(\([[:space:]]*\$\+functions|read -A' \
               || { ! bash -n "$sroot/$f" >/dev/null 2>&1 && zsh -n "$sroot/$f" >/dev/null 2>&1; }; then
                declared=zsh; shmismatch[$f]="${${sheb:+shebang 宣告 $sheb}:-沒有 shebang}，實為 zsh 語法"
            fi
        fi
        shinterp[$f]=$declared
        [[ "$declared" == "bash" ]] && dset[shell-bash]=1 || dset[shell-zsh]=1
    done
    [[ -f "$root/artisan" && -f "$root/composer.json" ]] && { dset[laravel]=1; dset[php]=1; }
    [[ -f "$root/composer.json" ]]   && dset[php]=1
    [[ -f "$root/go.mod" ]]          && dset[go]=1
    [[ -f "$root/tsconfig.json" ]]   && dset[ts]=1
    [[ -f "$root/package.json" ]]    && dset[js]=1
    [[ -f "$root/pyproject.toml" || -f "$root/requirements.txt" ]] && dset[py]=1
    [[ -f "$root/docker-compose.yml" || -f "$root/docker-compose.yaml" || -f "$root/compose.yml" ]] && dset[docker-compose]=1

    local -a det=() order=(shell-zsh shell-bash php laravel docker-compose json yaml ts js py go)
    local k
    for k in $order; do
        [[ -n "${dset[$k]}" ]] || continue
        case "$k" in
            shell-zsh)  det+=("shell(zsh)") ;;
            shell-bash) det+=("shell(bash)") ;;
            *)          det+=("$k") ;;
        esac
    done

    # ── 輸出 ─────────────────────────────────────
    echo "═══ crcheck ═══"
    local dline="${(j: :)det}"
    [[ -n "$dline" ]] || dline="（無可辨識類型）"
    echo "Detected: $dline"
    local uline="   Untracked: 0"
    if (( ${#untracked} )); then
        uline="   Untracked: ${#untracked} → ${(j:, :)untracked[1,5]}$( (( ${#untracked} > 5 )) && print -n " …")  ← 需決定是否納入"
    fi
    echo "Files: ${#files} (+${add} / -${del})${uline}"

    [[ -n "$_CRCHECK_DIFF_ERR" ]] && _crcheck_fail scope "取得變更內容" "沒有成功，等於沒檢查；$_CRCHECK_DIFF_ERR"
    (( ${#badname} )) && _crcheck_fail scope "有檔案沒檢查" "檔名含 tab 或換行，逐行掃描認不得，請改名：${(j:, :)badname[1,3]}"
    (( ${#opaque} )) && _crcheck_line scope "子模組 / 二進位檔" "沒有檢查內容: ${(j:, :)opaque[1,4]}$( (( ${#opaque} > 4 )) && print -n " …")  → fast-path DISABLED"
    (( _CRCHECK_SCOPE_EMPTY )) && _crcheck_warn scope "指定範圍" "沒有任何變更檔，等於沒檢查；確認路徑是否寫錯"
    _crcheck_syntax
    # 外掛：自訂檢查放在 claude_start.d/06-crcheck-project.zsh（該檔不進版控），在裡面定義 _crcheck_project 函式，crcheck 與 crgate 都會讀到。
    # 可讀 root / tmp / files / untracked / scopes / staged / dopt / dset / noexec，以 _crcheck_ok / skip / unchecked / warn / fail project "描述" "說明" 輸出（skip = 不適用、unchecked = 該查卻沒查到）；
    # 若要執行會呼叫 git 的程式，先 env -u GIT_INDEX_FILE -u GIT_CONFIG_COUNT，否則會用到這裡的暫存 index 與設定
    if (( $+functions[_crcheck_project] )); then
        _crcheck_project
    else
        _crcheck_skip project "專案硬規則" "沒有外掛函式 _crcheck_project"
    fi
    _crcheck_debug
    # varguard：新增 shell 行裡 rm -rf / mv / 輸出重導 的目標變數須寫成 ${VAR:?}（只看 + 行）
    local vg_out vg_rc vg_h
    vg_out="$(crcheck_varguard_scan "$sroot" < "$tmp/added.code.txt")"; vg_rc=$?
    local -a vg_all=("${(@f)vg_out}") vg_hits=(); vg_all=(${vg_all:#})
    if (( vg_rc == 3 )); then
        _crcheck_skip varguard "rm -rf / mv / > 目標 \${VAR:?}" "無新增 shell 行"
    elif (( ${#vg_all} )); then
        # rm -rf 展開成空字串會刪錯地方，一律擋；mv / 重導多半只是當場失敗，預設提醒，overlay 寫 varguard: strict 才擋
        local vg_k
        for vg_k in rm other; do
            vg_hits=(${(M)vg_all:#*$'\t'$vg_k})
            [[ "$ov_vg" == strict ]] && { [[ "$vg_k" == rm ]] && vg_hits=($vg_all) || vg_hits=() }
            (( ${#vg_hits} )) || continue
            [[ "$vg_k" == rm ]] && vg_h=_crcheck_fail || vg_h=_crcheck_warn
            $vg_h varguard "rm -rf / mv / > 目標 \${VAR:?}" "${#vg_hits} 處: ${(j:, :)${(@)vg_hits[1,5]%%$'\t'*}}"
            for vg_h in ${vg_hits[1,8]}; do   # 只印變數名：目標的其餘部分是檔案內容
                vg_out="${${vg_h#*$'\t'}%$'\t'*}"
                vg_out="${(j: :)${(u)${(f)"$(print -r -- "$vg_out" | LC_ALL=C command grep -oE '\$\{?[#!]?([A-Za-z_][A-Za-z0-9_]*|[0-9@*])')"}//[\{\#\!]/}}"
                _crcheck_note "${vg_h%%$'\t'*}  ${vg_out[1,90]}"
            done
            (( ${#vg_hits} > 8 )) && _crcheck_note "…及其他 $(( ${#vg_hits} - 8 )) 筆"
        done
    else
        _crcheck_ok varguard "rm -rf / mv / > 目標 \${VAR:?}" "0 hits"
    fi
    _crcheck_secret
    _crcheck_conflict
    _crcheck_risk
    if [[ -n "${dset[laravel]}" ]]; then
        _crcheck_laravel
    else
        _crcheck_skip laravel "Laravel 機械項" "此 repo 非 Laravel（無 artisan）"
    fi
    if [[ -n "${dset[go]}" ]]; then
        _crcheck_go
    fi
    if [[ -n "${dset[php]}" || -n "${dset[ts]}" || -n "${dset[js]}" ]]; then
        _crcheck_semgrep
        _crcheck_tests
    fi
    _crcheck_batch
    _crcheck_funcs
    _crcheck_line overlay ".claude/code-review.local.md" "$ov_note"
    [[ -n "$ov_vg" && "$ov_vg" != strict ]] && _crcheck_warn overlay "varguard" "不認得的值「${ov_vg[1,40]}」，只支援 strict；mv 與重導照預設只提醒"
    [[ -n "$ov_test" && -z "$_CRCHECK_HINT_SHOWN" ]] && _crcheck_note "test_hint: $ov_test"

    local elapsed fp="NO"
    elapsed=$(printf '%.1f' $(( EPOCHREALTIME - t0 )))
    _crcheck_line time "elapsed" "${elapsed}s"
    (( ${#_CRCHECK_NOFAST} )) && _crcheck_line fast "fast-path 停用原因" "${(j:、:)_CRCHECK_NOFAST[1,5]}$( (( ${#_CRCHECK_NOFAST} > 5 )) && print -n " …共 ${#_CRCHECK_NOFAST} 項")"
    (( ${#files} == 1 && (add + del) < 50 && _CRCHECK_FAILS == 0 && ${#_CRCHECK_NOFAST} == 0 \
       && ${#opaque} == 0 && _CRCHECK_RISK_HITS == 0 && _CRCHECK_RISK_PATHS == 0 && ${#untracked} == 0 )) && fp="YES"
    echo "═══ ${_CRCHECK_FAILS} FAIL / ${_CRCHECK_WARNS} WARN / fast-path: ${fp} ═══"

    (( _CRCHECK_FAILS > 0 )) && return 1
    return 0
    } always {
        command rm -rf -- "${tmp:?}" 2>/dev/null
    }
}
