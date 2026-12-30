#!/bin/zsh
# 網路資訊查詢：ipinfo（單一 IP）、domaininfo（網域註冊資訊）

# ============================================
# ipinfo / domaininfo 共用 helper（_netinfo_*）
# ============================================
# 兩個入口函式以動態作用域共用下列區域變數（由入口函式宣告，helper 直接讀寫）：
#   _ni_tool _ni_usage _ni_input _ni_norm _ni_error _ni_uerr _ni_tmp _ni_data
#   _ni_json _ni_help _ni_whois _ni_has_input _ni_rc _ni_intr
#   _ni_pos（位置參數）_ni_srcs（來源鍵順序）
#   _ni_st / _ni_se / _ni_sr（來源狀態 / 錯誤 / 原因列舉）_ni_pids / _ni_dl / _ni_killed（背景程序 / 期限 / 被終止原因）
# 外部回應一律當資料：不 eval、不 source、不拼進指令字串；輸出前經 _netinfo_clean 淨化。

# 外部字串淨化：不合法 UTF-8 位元組換成 U+FFFD；換行 / CR / Tab → 空白，刪除其他 C0、DEL、C1 控制字元（含 ESC）與雙向控制字元（U+202A–202E、U+2066–2069）；
# 超過 512 字元（以 UTF-8 字元計）截斷並標記。全程以位元組處理，結果不受呼叫端 LC_ALL / LANG 影響
# 成本上界：驗證前先截到 512×4+3 = 2051 位元組（512 字元最多 2048 位元組，多留 3 位元組讓第 512 字元的判定與不截時相同），
#   未超過 2051 位元組的輸入結果與不截時逐位元相同；被位元組截斷但清理後仍 ≤512 字元（大量控制字元被刪）時同樣加截斷標記
# 用法: _netinfo_clean <字串>   → REPLY
_netinfo_clean() {
    emulate -L zsh
    setopt no_multibyte
    local s=$1 o="" ch
    local -i i=1 n k b c need lo hi ok cut=0
    s=${s//$'\0'/}
    if (( ${#s} > 2051 )); then
        s=${s[1,2051]}
        cut=1
    fi
    if [[ $s == *[$'\x80'-$'\xff']* ]]; then
        # 逐位元組驗證 UTF-8（RFC 3629：拒絕 overlong、surrogate、> U+10FFFF）
        n=${#s}
        while (( i <= n )); do
            ch=${s[i]}
            b=$(( #ch ))
            if (( b < 0x80 )); then
                o+=$ch
                (( i++ ))
                continue
            fi
            need=0 lo=0x80 hi=0xBF
            if (( b >= 0xC2 && b <= 0xDF )); then need=1
            elif (( b == 0xE0 )); then need=2 lo=0xA0
            elif (( b == 0xED )); then need=2 hi=0x9F
            elif (( b >= 0xE1 && b <= 0xEF )); then need=2
            elif (( b == 0xF0 )); then need=3 lo=0x90
            elif (( b == 0xF4 )); then need=3 hi=0x8F
            elif (( b >= 0xF1 && b <= 0xF3 )); then need=3
            fi
            ok=$(( need > 0 && i + need <= n ))
            for (( k = 1; ok && k <= need; k++ )); do
                ch=${s[i+k]}
                c=$(( #ch ))
                if (( k == 1 )); then
                    (( c >= lo && c <= hi )) || ok=0
                else
                    (( c >= 0x80 && c <= 0xBF )) || ok=0
                fi
            done
            if (( ok )); then
                o+=${s[i,i+need]}
                (( i += need + 1 ))
            else
                o+=$'\xef\xbf\xbd'
                (( i++ ))
            fi
        done
        s=$o
    fi
    s=${s//[$'\n\r\t']/ }
    s=${s//[$'\x01'-$'\x1f'$'\x7f']/}
    s=${s//$'\xc2'[$'\x80'-$'\x9f']/}
    s=${s//$'\xe2\x80'[$'\xaa'-$'\xae']/}
    s=${s//$'\xe2\x81'[$'\xa6'-$'\xa9']/}
    # 以字元計長度（UTF-8 接續位元組 0x80–0xBF 不計），截斷點落在字元邊界
    o=${s//[$'\x80'-$'\xbf']/}
    if (( ${#o} > 512 )); then
        n=${#s}
        k=0
        for (( i = 1; i <= n; i++ )); do
            ch=${s[i]}
            b=$(( #ch ))
            if (( b < 0x80 || b >= 0xC0 )); then
                (( ++k > 512 )) && break
            fi
        done
        s="${s[1,i-1]}…(已截斷)"
    elif (( cut )); then
        s+="…(已截斷)"
    fi
    REPLY=$s
}

# 字串 → JSON 字串常值（空字串 → null）；跳脫 \ " 與控制字元，非 ASCII 原樣輸出
# 用法: _netinfo_jstr <字串>   → REPLY
_netinfo_jstr() {
    emulate -L zsh
    local s=$1
    local -i c
    if [[ -z $s ]]; then
        REPLY=null
        return 0
    fi
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    if [[ $s == *[$'\x01'-$'\x1f'$'\x7f']* ]]; then
        for c in {1..31} 127; do
            s=${s//${(#)c}/\\u${(l:4::0:)$(( [##16] c ))}}
        done
    fi
    REPLY="\"$s\""
}

# 字串清單 → JSON 字串陣列（沒有元素 → null）
# 用法: _netinfo_jarr [字串...]   → REPLY
_netinfo_jarr() {
    emulate -L zsh
    local x j=""
    if (( ! $# )); then
        REPLY=null
        return 0
    fi
    for x in "$@"; do
        _netinfo_jstr "$x"
        j+="${j:+,}$REPLY"
    done
    REPLY="[$j]"
}

# 網址去掉協定後（$1），看不出哪一段是主機，回 0。只認得出下列形狀，其餘一律當成可能含帳密：
#   主機、主機:port、[IPv6]、[IPv6]:port，前面可帶「帳密@」（沒有中括號的 IPv6 也算看不出來，由 ipinfo 自己驗證）
#   後面（路徑、query）還有 @ 時只收主機、[IPv6]、[IPv6]:port，因為密碼可能含未編碼的 @ / ? #
# port 是 1 到 5 位數，帳密的密碼不可為空；「帳號:數字/…」和「主機:port/路徑」分不出來，這是已知限制
_netinfo_url_ambiguous() {
    emulate -L zsh
    setopt extended_glob
    local h=${1%%[/?#]*} name='[^:@%;&=,]##' v6='\[[0-9A-Fa-f:.]##(%[A-Za-z0-9._-]##|)\]'
    if [[ ${1#"$h"} == *@* ]]; then
        [[ $h != (${~name}|${~v6}(:[0-9](#c1,5)|)) ]]
    else
        [[ $h == *:@* || ${h##*@} != (|${~name}|${~v6})(:[0-9](#c1,5)|) ]]
    fi
}

# 供輸出用的網址 → REPLY：只留協定、主機、port 與單純的路徑；看不出主機時整段遮蔽，不印出密碼片段
_netinfo_show_url() {
    emulate -L zsh
    setopt extended_glob
    local a=$1 p h rest
    p=${(M)a##(#i)http(s|)://}   # 只認這兩種協定，否則「帳號://密碼」會被當成協定
    a=${a#"$p"}
    if _netinfo_url_ambiguous "$a"; then
        REPLY="$p(已遮蔽)"
        return 0
    fi
    h=${a%%[/?#]*}
    rest=${a#"$h"}
    if [[ $rest == *@* ]]; then
        h=${h%:[0-9]#} rest=''                  # 主機之後還有 @：只留協定與主機
    fi
    rest=${rest%%[?#\;]*}
    [[ $rest == *(:|%3[Aa]|%40)* ]] && rest=''  # 路徑裡可能有另一個帶帳密的網址
    REPLY=$p${h##*@}$rest
}

# 解析參數（只解析，不外連、不檢查依賴）；$1 = 1 表示接受 -w / --whois
# 寫入呼叫端：_ni_json _ni_help _ni_whois _ni_pos _ni_input _ni_has_input _ni_uerr（第一個用法錯誤）
# _ni_input 只供輸出：網址的帳密、?query、#fragment 與可能含帳密的部分已去除，看不出主機時為 (已遮蔽)；驗證與查詢一律用 _ni_pos[1] 原值
# 用法: _netinfo_parse_args <0|1> "$@"
_netinfo_parse_args() {
    setopt local_options extended_glob
    local a REPLY
    local -a shown
    local -i allow_w=$1 end_opts=0
    shift
    while (( $# )); do
        a=$1
        shift
        if (( end_opts )); then
            _ni_pos+=( "$a" )
            continue
        fi
        case "$a" in
            --) end_opts=1 ;;
            --json) _ni_json=1 ;;
            -h|--help) _ni_help=1 ;;
            -w|--whois)
                if (( allow_w )); then
                    _ni_whois=1
                elif [[ -z $_ni_uerr ]]; then
                    _netinfo_clean "${a%%=*}"; _ni_uerr="未知旗標：$REPLY"
                fi ;;
            -?*)
                if [[ -z $_ni_uerr ]]; then
                    _netinfo_clean "${a%%[^A-Za-z0-9-]*}"; _ni_uerr="未知旗標：$REPLY"
                fi ;;
            *) _ni_pos+=( "$a" ) ;;
        esac
    done
    for a in "${(@)_ni_pos[1,2]}"; do
        _netinfo_show_url "$a"; shown+=( "$REPLY" )
    done
    if (( ${#_ni_pos} )); then
        _ni_input=${shown[1]}
        _ni_has_input=1
    fi
    if [[ -z $_ni_uerr ]] && (( ${#_ni_pos} > 1 )); then
        _netinfo_clean "${shown[2]}"; _ni_uerr="多餘的參數：$REPLY（只接受一個查詢目標）"
    fi
    return 0
}

# 參數錯誤 / 缺依賴等「未查詢就結束」的共同出口：stderr 印訊息（rc=2 另附用法），--json 時輸出 data=null 的 JSON
# 用法: _netinfo_fail <rc> <訊息>   → 回傳 rc
_netinfo_fail() {
    local REPLY
    _ni_rc=$1
    _netinfo_clean "$2"
    _ni_error=$REPLY
    print -r -u 2 -- "❌ $_ni_tool: $_ni_error"
    (( _ni_rc == 2 )) && print -r -u 2 -- "   用法: $_ni_usage（$_ni_tool --help 看完整說明）"
    if (( _ni_json )); then
        _ni_data=""
        _netinfo_emit_json
    fi
    return $_ni_rc
}

# 記錄來源狀態（ok / failed / timeout / skipped）、錯誤訊息（淨化後）與原因列舉 reason
# reason 省略時：failed → error、timeout → timeout，其他為空（輸出時 ok → null、skipped → not_requested / interrupted）
# 用法: _netinfo_src <來源鍵> <狀態> [錯誤訊息] [reason]
_netinfo_src() {
    local REPLY r=$4
    _ni_st[$1]=$2
    _netinfo_clean "$3"
    _ni_se[$1]=$REPLY
    if [[ -z $r ]]; then
        case $2 in
            failed) r=error ;;
            timeout) r=timeout ;;
        esac
    fi
    _ni_sr[$1]=$r
}

# 背景啟動一個外部來源：stdout → $_ni_tmp/<鍵>.out、stderr → .err、結束碼 → .rc；記入 _ni_pids / _ni_dl
# 用法: _netinfo_spawn <來源鍵> <逾時秒> <指令> [參數...]
_netinfo_spawn() {
    local n=$1 d=${_ni_tmp:?}
    local -i secs=$2 pid
    shift 2
    ( trap - INT TERM HUP; "$@" < /dev/null >| "${d:?}/${n:?}.out" 2>| "${d:?}/${n:?}.err"; print -r -- $? >| "${d:?}/${n:?}.rc" ) &
    pid=$!   # 注意：zsh 的 a[k]=$! 不會展開 $!，須先存入一般變數
    _ni_pids[$n]=$pid
    _ni_dl[$n]=$(( SECONDS + secs + 1 ))
}

# 終止 pid 及其所有子孫（ps 快照；先 TERM，最多等 1 秒仍存活補 KILL）
# 用法: _netinfo_kill_tree <pid>
_netinfo_kill_tree() {
    local root=$1 l p
    local -A kids
    local -a all f q
    local -i i=0 alive
    [[ $root == <1-> ]] || return 0
    for l in "${(@f)$(ps -A -o pid= -o ppid= 2>/dev/null)}"; do
        f=( ${=l} )
        [[ ${f[1]} == <1-> && ${f[2]} == <-> ]] && kids[${f[2]}]+="${f[1]} "
    done
    q=( $root )
    while (( ${#q} )); do
        p=${q[1]}
        shift q
        (( ${all[(Ie)$p]} )) && continue
        all+=( $p )
        q+=( ${=kids[$p]} )
    done
    kill -TERM "${all[@]}" 2>/dev/null
    while (( i++ < 10 )); do
        alive=0
        for p in "${all[@]}"; do kill -0 $p 2>/dev/null && alive=1; done
        (( alive )) || break
        sleep 0.1
    done
    for p in "${all[@]}"; do kill -0 $p 2>/dev/null && kill -KILL $p 2>/dev/null; done
    return 0
}

# 等所有背景來源結束；逾時或收到中斷 → 終止整棵程序樹並記 _ni_killed[鍵]=timeout|interrupted
# 用法: _netinfo_wait
_netinfo_wait() {
    local n
    local -i left
    while :; do
        left=0
        for n in ${(k)_ni_pids}; do
            if [[ -s $_ni_tmp/$n.rc ]]; then
                wait ${_ni_pids[$n]} 2>/dev/null
                unset "_ni_pids[$n]"
            elif (( _ni_intr || SECONDS >= _ni_dl[$n] )); then
                _netinfo_kill_tree ${_ni_pids[$n]}
                wait ${_ni_pids[$n]} 2>/dev/null
                if (( _ni_intr )); then _ni_killed[$n]=interrupted; else _ni_killed[$n]=timeout; fi
                unset "_ni_pids[$n]"
            else
                left+=1
            fi
        done
        (( left )) || break
        sleep 0.1
    done
}

# 取背景來源的結束情況：被終止 → 記 timeout / failed 並回 1；否則 reply=(結束碼 stderr 前 300 byte) 回 0
# 用法: _netinfo_proc_status <來源鍵>
_netinfo_proc_status() {
    local n=$1 rc
    reply=()
    case ${_ni_killed[$n]-} in
        timeout) _netinfo_src $n timeout "逾時未完成，已終止"; return 1 ;;
        interrupted) _netinfo_src $n failed "被中斷，已終止" interrupted; return 1 ;;
    esac
    if [[ ! -s $_ni_tmp/$n.rc ]]; then
        _netinfo_src $n failed "未取得結束碼"
        return 1
    fi
    rc=$(<"$_ni_tmp/$n.rc")
    reply=( "${rc//[^0-9]/}" "$(command head -c 300 "$_ni_tmp/$n.err" 2>/dev/null)" )
    return 0
}

# whois 類來源的回應分類（不記 ok，由呼叫端依用途記錄）：
#   被終止 / 回應為空 / 被限流 → 記 failed（reason timeout|interrupted|error / empty / rate_limited），回 1
#   其餘回 0，REPLY = ok（$2=1：呼叫端已擷取到成功訊號，不再看限流 / 查無）| not_found（查無註冊 / 未註冊）| unparsed
#   判定順序：空回應 → [$2=1 → ok] → 限流（$2=2 時略過）→ 查無 → unparsed
#   ipinfo -w 傳 0 / 1；domaininfo 傳 2（成功訊號與逐行限流判定由 _domaininfo_extract 自行處理，這裡只取被終止 / 空 / 查無）
# 用法: _netinfo_whois_status <來源鍵> <0|1|2>
_netinfo_whois_status() {
    local n=$1 f=$_ni_tmp/$1.out
    local -a reply
    REPLY=""
    _netinfo_proc_status $n || return 1
    if ! command grep -aq '[^[:space:]]' "$f" 2>/dev/null; then
        _netinfo_src $n failed "whois 回應為空（結束碼 ${reply[1]}）${reply[2]:+：${reply[2]}}" empty
        return 1
    fi
    if (( $2 == 1 )); then
        REPLY=ok
        return 0
    fi
    if (( $2 != 2 )) && LC_ALL=C command grep -aiqE 'limit exceed|rate limit|query rate|too many (requests|queries|connections)|try again later|quota exceeded|excessive (querying|queries)|temporarily (denied|blocked)' "$f"; then
        _netinfo_src $n failed "whois 被限流或拒絕查詢（結束碼 ${reply[1]}）" rate_limited
        return 1
    fi
    if LC_ALL=C command grep -aiqE '^[[:space:]%#>]*(no match|not found|no data found|no entries found|no object found|no matching record|no found|domain not found|object does not exist|the queried object does not exist|this domain name has not been registered)|^[[:space:]]*(domain )?status:[[:space:]]*(free|available|not registered|no object found)[[:space:].]*$' "$f"; then
        REPLY=not_found
    else
        REPLY=unparsed
    fi
    return 0
}

# 依來源狀態算退出碼與 _ni_error：被中斷 129/130/143 > 必要來源全失敗 5 > 任一來源 failed / timeout 或 ok 但 reason=unparsed 4 > 0
# （skipped 與 ok 的 not_found / reserved_address 不影響退出碼）
# 用法: _netinfo_finish <必要來源鍵...>   → _ni_rc
_netinfo_finish() {
    local n bad="" inc=""
    local -i ok=0
    local -a reply
    for n in ${(k)_ni_killed}; do
        [[ -z ${_ni_st[$n]} ]] && _netinfo_proc_status $n
    done
    if (( _ni_intr )); then
        _ni_rc=$_ni_intr
        _ni_error="被中斷（結束碼 $_ni_intr）"
        return 0
    fi
    for n in "$@"; do [[ ${_ni_st[$n]} == ok ]] && ok+=1; done
    for n in "${_ni_srcs[@]}"; do
        if [[ ${_ni_st[$n]} == ok && ${_ni_sr[$n]} == unparsed ]]; then
            inc+="${inc:+；}$n${_ni_se[$n]:+（${_ni_se[$n]}）}"
            continue
        fi
        [[ ${_ni_st[$n]:-skipped} == (ok|skipped) ]] && continue
        bad+="${bad:+；}$n ${_ni_st[$n]}${_ni_se[$n]:+（${_ni_se[$n]}）}"
    done
    _ni_error=""
    if (( ! ok )); then
        _ni_rc=5
        _ni_error="所有必要來源都失敗：$bad"
    elif [[ -n $bad ]]; then
        _ni_rc=4
        _ni_error="部分來源失敗：$bad${inc:+；結果可能不完整：$inc}"
    elif [[ -n $inc ]]; then
        _ni_rc=4
        _ni_error="結果可能不完整：$inc"
    else
        _ni_rc=0
    fi
}

# 輸出 JSON 外層（stdout 一份，一行）；data 取 _ni_data（JSON 片段，空 → null）
# 用法: _netinfo_emit_json
_netinfo_emit_json() {
    local REPLY n j s r
    _netinfo_jstr "$_ni_tool"
    j="{\"schema_version\":1,\"tool\":$REPLY"
    if (( _ni_has_input )); then
        _netinfo_clean "$_ni_input"
        _netinfo_jstr "$REPLY"
        [[ $REPLY == null ]] && REPLY='""'
    else
        REPLY=null
    fi
    j+=",\"query\":{\"input\":$REPLY"
    _netinfo_jstr "$_ni_norm"
    j+=",\"normalized\":$REPLY}"
    if (( _ni_rc == 0 )); then j+=",\"complete\":true"; else j+=",\"complete\":false"; fi
    j+=",\"exit_code\":$_ni_rc"
    _netinfo_clean "$_ni_error"
    _netinfo_jstr "$REPLY"
    j+=",\"error\":$REPLY,\"sources\":{"
    s=""
    for n in "${_ni_srcs[@]}"; do
        _netinfo_jstr "${_ni_se[$n]}"
        s+="${s:+,}\"$n\":{\"status\":\"${_ni_st[$n]:-skipped}\",\"error\":$REPLY"
        r=${_ni_sr[$n]}
        if [[ -z $r && -z ${_ni_st[$n]} ]]; then
            if (( _ni_intr )); then r=interrupted; else r=not_requested; fi
        fi
        _netinfo_jstr "$r"
        s+=",\"reason\":$REPLY}"
    done
    j+="$s},\"data\":${_ni_data:-null}}"
    print -r -- "$j"
}

# ============================================
# ipinfo：單一 IP 的富資訊查詢（取代「找到 IP 就開瀏覽器查」的工作流）
# ============================================
# 用法: ipinfo [-w] [--json] [--] <ip>   （ipinfo --help 看旗標、退出碼與 JSON 欄位）
# 純 IP 查詢，不收 domain（要查 domain 先用 dig +short 拿 IP）
# 為什麼不整合 domain：避免大雜燴；要整合應該走工廠模式而非一個函式塞所有事
# 三引擎並行（各自帶逾時，逾時即終止）：
#   ipinfo.io      — ASN / Org / Country / City（已用，free tier 50k/月）
#   ip-api.com     — Hosting / Proxy / Mobile flag（最關鍵：判斷雲主機/VPN/手機網路）
#                    free tier 45 req/min、僅 HTTP（HTTPS 需付費）
#   dig -x         — PTR (reverse DNS)
# whois 預設關閉，-w flag 開啟（多 1-2 秒 query 延遲）
# 必要來源 = ipinfo.io / ip-api.com（至少一個成功才算有結果）；PTR 與 -w WHOIS 為可選來源

# 印 ipinfo 說明（用法、旗標、退出碼、JSON 欄位）
# 用法: _ipinfo_usage
_ipinfo_usage() {
    local -a t
    t=(
        '用法: ipinfo [-w] [--json] [--] <ip>'
        '  顯示 IP 的 ASN / Org / 位置 / 反向 DNS / 雲主機/代理/手機網路 標記'
        ''
        '  選項:'
        '    -w, --whois   額外顯示 WHOIS NetRange + RIR（慢 1-2 秒，預設關閉）'
        '    --json        stdout 只輸出一份 JSON（進度與錯誤走 stderr）'
        '    -h, --help    顯示本說明（退出碼 0；與 --json 併用為用法錯誤 2）'
        '    --            之後的參數一律視為位置參數'
        ''
        '  輸入: IPv4（四段 0-255，不收前導零 / 八進位 / 十六進位 / 簡寫）或 IPv6 字面值'
        '        （十六進位與冒號，可含內嵌 IPv4；不收 zone id 與中括號）。不收主機名。'
        '  私網段 IPv4（RFC1918 / loopback / link-local）不打 API，直接標示。'
        ''
        '  範例:'
        '    ipinfo 1.1.1.1'
        '    ipinfo 2606:4700::1111      # IPv6'
        '    ipinfo -w 8.8.8.8'
        '    ipinfo --json 8.8.8.8 | jq .data'
        ''
        '  Domain 查詢請先用 dig +short <domain> 拿 A 記錄，再 ipinfo <ip>'
        ''
        '  外部來源（平行執行；到期送 TERM，1 秒內未結束補 KILL）:'
        '    ipinfo_io / ip_api  curl --max-time 4，強制終止上限約 7 秒'
        '    ptr                 dig +time=2 +tries=1，強制終止上限約 5 秒'
        '    whois（-w）         強制終止上限約 13 秒'
        '    必要來源 = ipinfo_io、ip_api；ptr、whois 為可選'
        ''
        '  退出碼:'
        '    0    完整成功（complete=true）：已執行的來源皆 ok；包含下列不算失敗的情況：'
        '         找不到 dig（ptr=skipped）、PTR 查無記錄（ptr=ok、data.ptr 可能為 null）、'
        '         API 明確回覆保留 / 私有位址（reason=reserved_address）'
        '    1    缺依賴（jq / curl），或無法建立暫存目錄'
        '    2    用法 / 輸入錯誤：未知旗標、多餘的位置參數（只接受一個 IP）、缺 IP、非法 IP、--help 併 --json'
        '         （在任何外連與依賴檢查之前返回）'
        '    4    部分完成：至少一個必要來源 ok，但有來源 failed / timeout，例如：'
        '         ipinfo.io 或 ip-api 其中一個 HTTP 錯誤 / 被限流 / 非 JSON / API 錯誤 / 逾時；'
        '         dig 出錯或逾時；-w 時 whois 失敗、逾時、被限流或找不到 whois'
        '    5    兩個必要來源（ipinfo.io、ip-api）都失敗或逾時'
        '    130 / 143 / 129  被 INT / TERM / HUP 中斷'
        '  輸出: 錯誤與警告一律走 stderr。退出碼 1 / 2 / 中斷時人類模式 stdout 不輸出；'
        '        4 / 5 時 stdout 照常印欄位表（查不到的欄位顯示 -），失敗原因印在 stderr'
        ''
        '  JSON（--json，schema_version=1）:'
        '    外層   schema_version, tool, query{input, normalized}, complete, exit_code, error,'
        '           sources{ipinfo_io, ip_api, ptr, whois: {status, error, reason}}, data'
        '    status ok | failed | timeout | skipped（skipped = 未執行，不影響退出碼）'
        '    reason ok 且無特殊情況為 null；其餘為：not_found（PTR / whois 查無記錄）、rate_limited、'
        '           timeout、empty（空回應）、unparsed（非 JSON / 無可擷取欄位）、missing_dependency、'
        '           reserved_address（保留 / 私有位址）、error（其他錯誤）、interrupted（被中斷）、'
        '           not_requested（未要求或未執行，例：未帶 -w 的 whois）'
        '    data   ip, ptr, asn, org（含中文對照）, org_name, isp, location, country, region, city, timezone,'
        '           hosting, proxy, mobile（true/false/null）, private_range（布林）, whois（行陣列或 null）'
        '    取不到的欄位一律 null；參數錯誤 / 缺依賴 / 被中斷時 data 為 null'
        '    外部字串已清成合法 UTF-8（不合法位元組換成 U+FFFD）並濾除控制字元（含 ESC）與雙向控制字元；query.input 不含網址的帳密、?query、#fragment 與可能含帳密的部分，看不出主機時為 (已遮蔽)，'
        '    單一欄位上限 512 字元（以字元計，不受 locale 影響；超過截斷並加「…(已截斷)」）'
    )
    print -rl -- "${t[@]}"
}

# 驗證 IP（IPv4 / IPv6 字面值）；合法 → _ni_norm，回 0；不合法 → 回 1（已印提示）
# 用法: _ipinfo_validate
_ipinfo_validate() {
    local s=${_ni_pos[1]} v4="" l r g REPLY MATCH MBEGIN MEND
    local -a p match mbegin mend
    local -i ok=1 n=0
    if [[ $s == *:* ]]; then
        [[ $s =~ '^[0-9A-Fa-f:.]+$' && $s != *:::* ]] || ok=0
        if (( ok )) && [[ $s == *.* ]]; then
            v4=${s##*:}
            s="${s%:*}:0:0"
        fi
        if (( ok )) && [[ -n $v4 ]]; then
            p=( "${(@s:.:)v4}" )
            (( ${#p} == 4 )) || ok=0
            for g in "${p[@]}"; do
                [[ $g =~ '^(0|[1-9][0-9]?[0-9]?)$' ]] && (( g <= 255 )) || ok=0
            done
        fi
        if (( ok )); then
            if [[ $s == *::* ]]; then
                l=${s%%::*}
                r=${s#*::}
                [[ $r == *::* ]] && ok=0
                p=()
                [[ -n $l ]] && p+=( "${(@s.:.)l}" )
                [[ -n $r ]] && p+=( "${(@s.:.)r}" )
                (( ${#p} <= 7 )) || ok=0
            else
                p=( "${(@s.:.)s}" )
                (( ${#p} == 8 )) || ok=0
            fi
            for g in "${p[@]}"; do [[ $g =~ '^[0-9A-Fa-f]{1,4}$' ]] || ok=0; done
        fi
    elif [[ $s =~ '^[0-9.]+$' ]]; then
        p=( "${(@s:.:)s}" )
        (( ${#p} == 4 )) || ok=0
        for g in "${p[@]}"; do
            [[ $g =~ '^(0|[1-9][0-9]?[0-9]?)$' ]] && (( g <= 255 )) || ok=0
        done
    else
        ok=0
    fi
    if (( ok )); then
        _ni_norm=${_ni_pos[1]}
        _ni_input=$_ni_norm   # 已確定是 IP，不必遮蔽
        return 0
    fi
    _netinfo_clean "$_ni_input"
    _ni_uerr="不是合法 IP：$REPLY"
    if [[ $_ni_input == *'(已遮蔽)' && ${_ni_pos[1]} != *[@?#]* ]]; then
        _ni_uerr="不是合法 IP（內容可能含密碼，已遮蔽）"
    elif [[ $_ni_input != "${_ni_pos[1]}" ]]; then
        _ni_uerr="只收 IP 本身，請去掉帳密、路徑與 ? # 之後的內容"
    fi
    if [[ $_ni_input != *:* && $_ni_input == *[A-Za-z]* ]]; then
        print -r -u 2 -- "   要查 domain 先用：dig +short $REPLY  →  挑出 A 記錄  →  ipinfo <ip>"
    fi
    return 1
}

# 判定 ipinfo.io / ip-api.com（curl）結果：curl 失敗 / 逾時、HTTP 非 2xx、空 / 非 JSON 物件、API 錯誤物件都算失敗；
# API 明確回覆保留 / 私有位址（ipinfo.io bogon=true、ip-api status=fail 且 message 為 private / reserved range）→ ok、reason=reserved_address
# 用法: _ipinfo_http_status <來源鍵>   （body 在 $_ni_tmp/<鍵>.json，HTTP 碼在 .out）
_ipinfo_http_status() {
    local n=$1 f=$_ni_tmp/$1.json code e
    local -a reply
    _netinfo_proc_status $n || return 1
    if [[ ${reply[1]} == 28 ]]; then
        _netinfo_src $n timeout "curl 逾時（結束碼 28）"
        return 1
    elif [[ ${reply[1]} != 0 ]]; then
        _netinfo_src $n failed "curl 結束碼 ${reply[1]}${reply[2]:+：${reply[2]}}"
        return 1
    fi
    code=$(<"$_ni_tmp/$n.out")
    if [[ $code != 2[0-9][0-9] ]]; then
        if [[ $code == 429 ]]; then
            _netinfo_src $n failed "HTTP 429（被限流）" rate_limited
        else
            _netinfo_src $n failed "HTTP ${code:-（無狀態碼）}"
        fi
        return 1
    fi
    if ! command grep -aq '[^[:space:]]' "$f" 2>/dev/null; then
        _netinfo_src $n failed "回應為空（HTTP $code）" empty
        return 1
    fi
    if ! jq -es 'length == 1 and (.[0] | type) == "object"' "$f" >/dev/null 2>&1; then
        _netinfo_src $n failed "回應不是合法 JSON 物件" unparsed
        return 1
    fi
    if [[ $n == ipinfo_io ]] && jq -e '.bogon == true and (has("error") | not)' "$f" >/dev/null 2>&1; then
        _netinfo_src $n ok "" reserved_address
        return 0
    fi
    if [[ $n == ip_api ]] && jq -e '.status == "fail" and ((.message // "") | ascii_downcase | test("^(private|reserved) range$"))' "$f" >/dev/null 2>&1; then
        _netinfo_src $n ok "" reserved_address
        return 0
    fi
    if [[ $n == ipinfo_io ]]; then
        e=$(jq -r 'if has("error") then (.error | if type == "object" then (.message // .title // tostring) else tostring end) else empty end' "$f" 2>/dev/null)
    else
        e=$(jq -r 'if .status == "success" then empty else "status=\(.status // "null")：\(.message // "")" end' "$f" 2>/dev/null)
    fi
    if [[ -n $e ]]; then
        _netinfo_src $n failed "API 回錯誤：$e"
        return 1
    fi
    _netinfo_src $n ok
    return 0
}

# 平行查詢各來源並判定狀態（各自逾時；-w 時加 whois）
# 用法: _ipinfo_fetch
_ipinfo_fetch() {
    local ip=$_ni_norm d=${_ni_tmp:?}
    local -a reply
    _netinfo_spawn ipinfo_io 6 curl -sS --max-time 4 --connect-timeout 3 -o "$d/ipinfo_io.json" -w '%{http_code}' \
        "https://ipinfo.io/$ip/json"
    _netinfo_spawn ip_api 6 curl -sS --max-time 4 --connect-timeout 3 -o "$d/ip_api.json" -w '%{http_code}' \
        "http://ip-api.com/json/$ip?fields=status,message,country,countryCode,regionName,city,timezone,isp,org,as,asname,reverse,mobile,proxy,hosting,query"
    if command -v dig >/dev/null 2>&1; then
        _netinfo_spawn ptr 4 dig +short +time=2 +tries=1 -x "$ip"
    else
        _netinfo_src ptr skipped "找不到 dig，PTR 改用 ip-api reverse" missing_dependency
    fi
    if (( _ni_whois )); then
        if command -v whois >/dev/null 2>&1; then
            _netinfo_spawn whois 12 whois -- "$ip"
        else
            _netinfo_src whois failed "找不到 whois：$_ni_inst whois" missing_dependency
        fi
    fi
    _netinfo_wait
    _ipinfo_http_status ipinfo_io
    _ipinfo_http_status ip_api
    if [[ -z ${_ni_st[ptr]} ]] && _netinfo_proc_status ptr; then
        if [[ ${reply[1]} == 0 ]]; then
            # dig +short 結束碼 0 但沒有 PTR 記錄 = 確定查無，不算失敗
            if command grep -aq '^[^;[:space:]]' "$d/ptr.out" 2>/dev/null; then
                _netinfo_src ptr ok
            else
                _netinfo_src ptr ok "" not_found
            fi
        else
            _netinfo_src ptr failed "dig 結束碼 ${reply[1]}${reply[2]:+：${reply[2]}}"
        fi
    fi
}

# 擷取欄位到 _ii / _ii_whois（只讀判定為 ok 的來源；值皆經 _netinfo_clean）
# 用法: _ipinfo_extract
_ipinfo_extract() {
    local d=$_ni_tmp k v REPLY
    local -a match mbegin mend
    local MATCH MBEGIN MEND
    # AS 中文對照
    typeset -A as_zh=(
        [AS3462]="HiNet 中華電信" [AS9924]="台灣固網 TFN"
        [AS17421]="中華電信行動" [AS4780]="數位聯合 Seednet"
        [AS18182]="So-net 台灣" [AS9919]="新世紀資通 Sparq"
        [AS131596]="台灣寬頻通訊 TBC" [AS24158]="台灣大哥大" [AS24157]="台灣之星（原威寶）"
        [AS13335]="Cloudflare" [AS15169]="Google" [AS16509]="AWS" [AS14618]="AWS"
        [AS8075]="Microsoft" [AS32934]="Meta/Facebook"
        [AS20940]="Akamai" [AS54113]="Fastly" [AS2906]="Netflix"
        [AS2914]="NTT 通信" [AS2497]="IIJ" [AS4713]="OCN/NTT"
        [AS2516]="KDDI" [AS17676]="SoftBank"
        [AS4837]="中國聯通" [AS4134]="中國電信" [AS9808]="中國移動"
    )
    if [[ ${_ni_st[ipinfo_io]} == ok ]]; then
        for k in org country region city; do
            v=$(jq -r --arg k $k '.[$k] // empty | tostring' "$d/ipinfo_io.json" 2>/dev/null)
            _netinfo_clean "$v"
            _ii[$k]=$REPLY
        done
        if [[ ${_ii[org]} =~ '^(AS[0-9]+)[[:space:]]+(.+)$' ]]; then
            _ii[asn]=${match[1]}
            _ii[org_name]=${match[2]}
        else
            _ii[org_name]=${_ii[org]}
        fi
    fi
    if [[ ${_ni_st[ip_api]} == ok ]]; then
        for k in isp timezone reverse as; do
            v=$(jq -r --arg k $k '.[$k] // empty | tostring' "$d/ip_api.json" 2>/dev/null)
            _netinfo_clean "$v"
            _ii[api_$k]=$REPLY
        done
        for k in mobile proxy hosting; do
            _ii[$k]=$(jq -r --arg k $k '.[$k] | if type == "boolean" then tostring else empty end' "$d/ip_api.json" 2>/dev/null)
        done
        _ii[isp]=${_ii[api_isp]}
        _ii[timezone]=${_ii[api_timezone]}
        # ipinfo.io ASN 為空時，用 ip-api 的 as 補
        if [[ -z ${_ii[asn]} && ${_ii[api_as]} =~ '^(AS[0-9]+)[[:space:]]+(.+)$' ]]; then
            _ii[asn]=${match[1]}
            [[ -z ${_ii[org_name]} ]] && _ii[org_name]=${match[2]}
        fi
    fi
    # PTR 優先用 dig 結果，fallback ip-api 的 reverse
    if [[ ${_ni_st[ptr]} == ok ]]; then
        for v in "${(@f)$(<"$d/ptr.out")}"; do
            [[ -n $v && $v != \;* ]] && break
            v=""
        done
        _netinfo_clean "${v%.}"
        _ii[ptr]=$REPLY
    fi
    [[ -z ${_ii[ptr]} ]] && _ii[ptr]=${_ii[api_reverse]}
    # 中文對照命中
    _ii[org]=${_ii[org_name]}
    [[ -n ${_ii[asn]} && -n ${as_zh[${_ii[asn]}]} ]] && _ii[org]="${as_zh[${_ii[asn]}]}（${_ii[org_name]:--}）"
    # 位置組合
    if [[ -n ${_ii[country]} && ${_ii[country]} != (-|null) ]]; then
        _ii[location]=${_ii[country]}
        [[ -n ${_ii[region]} && ${_ii[region]} != (-|null) ]] && _ii[location]+=" / ${_ii[region]}"
        [[ -n ${_ii[city]} && ${_ii[city]} != (-|null) ]] && _ii[location]+=" / ${_ii[city]}"
    fi
    if (( _ni_whois )); then
        _ii_whois=()
        if [[ -z ${_ni_st[whois]} ]]; then
            for v in "${(@f)$(command grep -aiE '^(NetRange|CIDR|NetName|OrgName|Country|inetnum|netname|descr|country|origin|route):' "$d/whois.out" 2>/dev/null | command head -12)}"; do
                [[ -n $v ]] || continue
                _netinfo_clean "$v"
                _ii_whois+=( "$REPLY" )
            done
            if _netinfo_whois_status whois $(( ${#_ii_whois} > 0 )); then
                case $REPLY in
                    ok) _netinfo_src whois ok ;;
                    not_found) _netinfo_src whois ok "" not_found ;;
                    *) _netinfo_src whois failed "whois 回應中沒有可擷取的欄位" unparsed ;;
                esac
            fi
            [[ ${_ni_st[whois]} == ok && ${_ni_sr[whois]} != not_found ]] || _ii_whois=()
        fi
    fi
}

# ipinfo 人類可讀輸出（查不到的欄位顯示 -）
# 用法: _ipinfo_print
_ipinfo_print() {
    local flag_h="✗" flag_p="✗" flag_m="✗" isp=${_ii[isp]} tz=${_ii[timezone]}
    [[ ${_ii[hosting]} == true ]] && flag_h="✓"
    [[ ${_ii[proxy]} == true ]] && flag_p="✓"
    [[ ${_ii[mobile]} == true ]] && flag_m="✓"
    print -r -- "📍 $_ni_norm"
    print -r -- "─────────────────────────────────────"
    printf "%-10s: %s\n" "PTR" "${_ii[ptr]:-(無 PTR)}"
    printf "%-10s: %s\n" "ASN" "${_ii[asn]:--}"
    printf "%-10s: %s\n" "Org" "${_ii[org]:--}"
    if [[ -n $isp && $isp != (-|null) && $isp != "${_ii[org_name]:--}" ]]; then
        printf "%-10s: %s\n" "ISP" "$isp"
    fi
    printf "%-10s: %s\n" "Location" "${_ii[location]:--}"
    [[ -n $tz && $tz != (-|null) ]] && printf "%-10s: %s\n" "Timezone" "$tz"
    printf "%-10s: Hosting %s  Proxy %s  Mobile %s\n" "Type" "$flag_h" "$flag_p" "$flag_m"
    if (( _ni_whois )); then
        print ""
        print -r -- "── WHOIS ──"
        if (( ${#_ii_whois} )); then
            print -rl -- "${_ii_whois[@]}"
        else
            print -r -- "(WHOIS 查詢失敗或無資料)"
        fi
    fi
}

# ipinfo 的 JSON data 物件 → _ni_data
# 用法: _ipinfo_json_data
_ipinfo_json_data() {
    local j k REPLY
    _netinfo_jstr "$_ni_norm"
    j="\"ip\":$REPLY"
    for k in ptr asn org org_name isp location country region city timezone; do
        _netinfo_jstr "${_ii[$k]}"
        j+=",\"$k\":$REPLY"
    done
    for k in hosting proxy mobile; do
        if [[ ${_ii[$k]} == (true|false) ]]; then j+=",\"$k\":${_ii[$k]}"; else j+=",\"$k\":null"; fi
    done
    j+=",\"private_range\":${_ii[private_range]:-false}"
    _netinfo_jarr "${_ii_whois[@]}"
    j+=",\"whois\":$REPLY"
    _ni_data="{$j}"
}

ipinfo() {
    (( $+functions[_ensure_brew_pkg] )) || snapshot_restore_helpers  # CC snapshot 免疫
    emulate -L zsh
    setopt local_traps no_monitor no_notify
    local REPLY c MATCH MBEGIN MEND
    local -a reply match mbegin mend
    local _ni_tool=ipinfo _ni_usage='ipinfo [-w] [--json] [--] <ip>'
    local _ni_input="" _ni_norm="" _ni_error="" _ni_uerr="" _ni_tmp="" _ni_data=""
    local -i _ni_json=0 _ni_help=0 _ni_whois=0 _ni_has_input=0 _ni_rc=0 _ni_intr=0
    local -a _ni_pos _ni_srcs _ii_whois
    local -A _ni_st _ni_se _ni_sr _ni_pids _ni_dl _ni_killed _ii
    _ni_srcs=( ipinfo_io ip_api ptr whois )
    local _ni_inst="sudo apt install"
    [[ $OSTYPE == darwin* ]] && _ni_inst="brew install"

    # --- 純解析階段：help / 用法錯誤都在任何外連與依賴檢查之前返回 ---
    _netinfo_parse_args 1 "$@"
    if (( _ni_help && ! _ni_json )) && [[ -z $_ni_uerr ]]; then
        _ipinfo_usage
        return 0
    fi
    if [[ -n $_ni_uerr ]]; then _netinfo_fail 2 "$_ni_uerr"; return; fi
    if (( _ni_help )); then _netinfo_fail 2 "--help 不可與 --json 併用"; return; fi
    if (( ! _ni_has_input )); then _netinfo_fail 2 "缺少 IP"; return; fi
    if ! _ipinfo_validate; then _netinfo_fail 2 "$_ni_uerr"; return; fi

    for c in jq curl; do
        command -v $c >/dev/null 2>&1 || { _netinfo_fail 1 "需要 $c：$_ni_inst $c"; return; }
    done

    # 私網段直接顯示（不打 API 省 latency）
    if [[ $_ni_norm =~ '^(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.|127\.|169\.254\.)' ]]; then
        _ii[private_range]=true
        for c in ipinfo_io ip_api ptr; do _netinfo_src $c skipped "" reserved_address; done
        (( _ni_whois )) && _netinfo_src whois skipped "" reserved_address
        if (( _ni_json )); then
            _ipinfo_json_data
            _netinfo_emit_json
        else
            print -r -- "📍 $_ni_norm"
            print -r -- "─────────────────────────────────────"
            print -r -- "Type      : 私網段（RFC1918 / loopback / link-local），無外部資料"
        fi
        return 0
    fi

    _ni_tmp=$(mktemp -d "${TMPDIR:-/tmp}/netinfo.XXXXXX" 2>/dev/null)
    if [[ -z $_ni_tmp || ! -d $_ni_tmp ]]; then
        _ni_tmp=""
        _netinfo_fail 1 "無法建立暫存目錄"
        return
    fi
    # trap 只設旗標，由 _netinfo_wait 終止背景來源；local_traps 於返回時恢復呼叫端 trap
    trap '_ni_intr=130' INT
    trap '_ni_intr=143' TERM
    trap '_ni_intr=129' HUP
    {
        _ipinfo_fetch
        (( _ni_intr )) || _ipinfo_extract
        _netinfo_finish ipinfo_io ip_api
        if (( _ni_intr )); then
            print -r -u 2 -- "⚠️ ipinfo: $_ni_error"
            (( _ni_json )) && _netinfo_emit_json
        else
            if (( _ni_json )); then
                _ipinfo_json_data
                _netinfo_emit_json
            else
                _ipinfo_print
            fi
            (( _ni_rc )) && print -r -u 2 -- "⚠️ ipinfo: $_ni_error"
        fi
    } always {
        [[ -n $_ni_tmp ]] && rm -rf -- "${_ni_tmp:?}"
    }
    return $_ni_rc
}

# ============================================
# domaininfo — 網域詳細資訊（whois 為唯一來源）
# ============================================
# 用法: domaininfo [--json] [--] <domain>   （domaininfo --help 看旗標、退出碼與 JSON 欄位）
#   解析 whois 輸出，輸出 Registrar / Created / Updated / Expires + 剩餘天數 /
#   Status / Name Servers / DNSSEC / Registrant Org/Country / Abuse Contact
# 設計：純 whois 解析，不打 DNS 也不打 HTTP（要看 DNS 記錄請另外用 dig）
# 輸入先正規化（去 http(s):// / 路徑 / ?# / 帳密@ / port、轉小寫、去尾點）再驗證

# 印 domaininfo 說明（用法、旗標、退出碼、JSON 欄位）
# 用法: _domaininfo_usage
_domaininfo_usage() {
    local -a t
    t=(
        '用法: domaininfo [--json] [--] <domain>'
        '  以 whois 為唯一來源，輸出網域註冊詳細：'
        '    Registrar / 建立 / 更新 / 到期（+剩餘天數）/ Status / NS / DNSSEC /'
        '    Registrant Org/Country / Abuse Contact'
        ''
        '  選項:'
        '    --json        stdout 只輸出一份 JSON（進度與錯誤走 stderr）'
        '    -h, --help    顯示本說明（退出碼 0；與 --json 併用為用法錯誤 2）'
        '    --            之後的參數一律視為位置參數'
        ''
        '  輸入: 先正規化（去 http:// https://、路徑、?query / #fragment、帳密@、:port，轉小寫，去尾點）再驗證：'
        '    總長 ≤253、至少兩個 label、每個 label 1-63 字元且只含 a-z 0-9 -、首尾不得為 -、'
        '    不收底線與空 label、頂層 label 不得全為數字；IDN 請改用 punycode（xn--…）'
        ''
        '  範例:'
        '    domaininfo example.com'
        '    domaininfo https://example.com/path   # 自動剝成 example.com'
        '    domaininfo example.tw       # TWNIC 格式自動處理'
        '    domaininfo --json example.com | jq .data'
        ''
        '  Note:'
        '    - GDPR 後多數 gTLD 註冊人欄位被遮罩，可能顯示 REDACTED'
        '    - CF 橘雲後的網域 NS 會是 *.ns.cloudflare.com'
        '    - 純 whois 查詢（強制終止上限約 13 秒：到期送 TERM，1 秒內未結束補 KILL），'
        '      不打 DNS/HTTP；要看 A/MX 用 dig +short'
        ''
        '  退出碼:'
        '    0    完整成功（complete=true），包含：'
        '         已註冊（data.registered=true）'
        '         查無註冊資料（data.registered=false、reason=not_found：網域未註冊或該 TLD 不公開；'
        '         人類模式 stdout 只印一行說明）'
        '    1    缺依賴（whois），或無法建立暫存目錄'
        '    2    用法 / 輸入錯誤：未知旗標、多餘的位置參數（只接受一個網域）、缺網域、非法網域、'
        '         --help 併 --json（在任何外連與依賴檢查之前返回）'
        '    4    whois 有回應、不是限流也不是查無，但擷取不到註冊商 / 可解析的建立日或到期日 /'
        '         合法的 Name Server 等關鍵欄位（取得任一項即判為已註冊，優先於限流與查無判定）'
        '         （reason=unparsed、registered=null）：已擷取的欄位照常輸出，結果可能不完整'
        '    5    whois 失敗：逾時、空回應、被限流（reason=timeout / empty / rate_limited / error），data 各欄為 null'
        '    130 / 143 / 129  被 INT / TERM / HUP 中斷'
        '  輸出: 錯誤與警告一律走 stderr。退出碼 1 / 2 / 5 / 中斷時人類模式 stdout 不輸出；'
        '        4 時 stdout 照常印欄位表、stderr 提示結果可能不完整'
        ''
        '  JSON（--json，schema_version=1）:'
        '    外層   schema_version, tool, query{input, normalized}, complete, exit_code, error,'
        '           sources{whois: {status, error, reason}}, data'
        '    status ok | failed | timeout | skipped（skipped = 未執行）'
        '    reason ok 且無特殊情況為 null；其餘為：not_found（查無註冊）、unparsed（擷取不到關鍵欄位）、'
        '           rate_limited、timeout、empty（空回應）、error（其他錯誤）、interrupted（被中斷）、'
        '           not_requested（未執行，例：用法錯誤 / 缺依賴）'
        '    data   domain, registered（true 已註冊 / false 查無註冊 / null 無法判定）,'
        '           registrar, created, created_iso, updated, updated_iso, expires, expires_iso,'
        '           days_left（整數或 null）, dnssec, registrant, country, abuse_email, abuse_phone,'
        '           status（陣列）, name_servers（陣列）'
        '    日期保留 whois 原字串，*_iso 為可解析且日期合法（含各月天數 / 閏年）時的 ISO 8601；'
        '    無法解析或日期不合法時 *_iso 與 days_left 為 null；取不到的欄位一律 null'
        '    registered=false 或 whois 失敗時，domain 與 registered 以外的 data 欄位皆為 null'
        '    參數錯誤 / 缺依賴 / 被中斷時 data 為 null'
        '    外部字串已清成合法 UTF-8（不合法位元組換成 U+FFFD）並濾除控制字元（含 ESC）與雙向控制字元；query.input 不含網址的帳密、?query、#fragment 與可能含帳密的部分，看不出主機時為 (已遮蔽)，'
        '    單一欄位上限 512 字元（以字元計，不受 locale 影響；超過截斷並加「…(已截斷)」）'
    )
    print -rl -- "${t[@]}"
}

# 正規化並驗證網域；合法 → _ni_norm，回 0；不合法 → _ni_uerr，回 1
# 用法: _domaininfo_normalize
_domaininfo_normalize() {
    setopt local_options extended_glob
    local d=${_ni_pos[1]} l REPLY
    local -a labels
    # 去 protocol / path / query / 帳密 / port，留純 domain
    d=${d#(#i)http://}
    d=${d#(#i)https://}
    if _netinfo_url_ambiguous "$d"; then
        _ni_uerr="看不出網址裡哪一段是主機，請只給網域（不要帶帳號密碼）"
        return 1
    fi
    d=${d%%/*}
    d=${d%%[?#]*}
    d=${d##*@}
    d=${d%%:*}
    if [[ $d == *[^$'\x01'-$'\x7f']* ]]; then
        _netinfo_clean "$_ni_input"
        _ni_uerr="不支援非 ASCII 網域：$REPLY（IDN 請改用 punycode，例 xn--kpry57d.xn--kpry57d）"
        return 1
    fi
    d=${(L)d}
    d=${d%.}
    _netinfo_clean "$d"
    if [[ -z $d ]]; then
        _ni_uerr="缺少網域"
    elif (( ${#d} > 253 )); then
        _ni_uerr="網域總長超過 253 字元"
    elif [[ $d == *_* ]]; then
        _ni_uerr="網域不得含底線：$REPLY"
    elif [[ $d != *.* ]]; then
        _ni_uerr="網域至少要有兩個 label：$REPLY"
    else
        labels=( "${(@s:.:)d}" )
        for l in "${labels[@]}"; do
            if [[ -z $l ]]; then
                _ni_uerr="網域不得有空 label：$REPLY"
            elif (( ${#l} > 63 )); then
                _ni_uerr="label 超過 63 字元：${l[1,20]}…"
            elif [[ $l != [a-z0-9]([a-z0-9-]#[a-z0-9])# ]]; then
                _ni_uerr="label 只收 a-z 0-9 與連字號，且首尾不得為連字號：$REPLY"
            fi
            [[ -n $_ni_uerr ]] && break
        done
        if [[ -z $_ni_uerr && ${labels[-1]} == [0-9]## ]]; then
            _ni_uerr="頂層 label 不得全為數字（要查 IP 請用 ipinfo）：$REPLY"
        fi
    fi
    [[ -n $_ni_uerr ]] && return 1
    _ni_norm=$d
    return 0
}

# 從 whois 擷取用文字抓欄位（不分大小寫，以 C locale 逐位元組處理）；$1=first 回第一筆（REPLY），$1=all 回全部去重（reply）；值未淨化
# 擷取用文字 = whois.dat（_domaininfo_extract 產生：已剝除註解行與描述上層 TLD 的 IANA 轉介段）
# 用法: _domaininfo_pick <first|all> <欄位名 ERE>
_domaininfo_pick() {
    local f=${_ni_tmp:?}/whois.dat
    if [[ $1 == first ]]; then
        REPLY=$(LC_ALL=C command grep -aiE "^[[:space:]]*($2)[[:space:]]*:" "$f" 2>/dev/null | command head -1 | \
            LC_ALL=C sed -E 's/^[[:space:]]*[^:]+:[[:space:]]*//' | tr -d '\r' | LC_ALL=C sed -E 's/[[:space:]]+$//')
    else
        # 筆數上限 50：whois 回應長度由外部決定，避免逐筆清理與輸出的成本無上界
        reply=( "${(@f)$(LC_ALL=C command grep -aiE "^[[:space:]]*($2)[[:space:]]*:" "$f" 2>/dev/null | \
            LC_ALL=C sed -E 's/^[[:space:]]*[^:]+:[[:space:]]*//' | tr -d '\r' | LC_ALL=C sed -E 's/[[:space:]]+$//' | \
            LC_ALL=C awk 'NF && !seen[tolower($0)]++' | command head -n 50)}" )
        reply=( ${reply:#} )
    fi
}

# 日期字串 → REPLY=ISO 8601（無法解析為空）、reply=(距今天數)（無法解析為空陣列）
# 支援 YYYY-MM-DD / YYYY/MM/DD / YYYY.MM.DD（可帶 [T ]HH:MM[:SS][.frac][Z|UTC|±HH[:]MM]）與 DD-Mon-YYYY；檢查各月天數（含閏年）
# 天數以本地日曆日相減
# 用法: _domaininfo_date <字串>
_domaininfo_date() {
    local s=$1 tz="" t="" today
    local -a match mbegin mend
    local MATCH MBEGIN MEND
    local a
    local -i y=0 m=0 dd=0 i era yoe doy
    local -a dn months mdays
    months=( jan feb mar apr may jun jul aug sep oct nov dec )
    mdays=( 31 28 31 30 31 30 31 31 30 31 30 31 )
    REPLY=""
    reply=()
    if [[ $s =~ '([0-9]{4})[-/.]([0-9]{1,2})[-/.]([0-9]{1,2})([T ]([0-9]{2}):([0-9]{2})(:([0-9]{2}))?(\.[0-9]+)?[[:space:]]*(Z|UTC|[+-][0-9]{2}:?[0-9]{2})?)?' ]]; then
        y=$(( 10#${match[1]} )); m=$(( 10#${match[2]} )); dd=$(( 10#${match[3]} ))
        # 時分秒或時區偏移超出範圍（例 24:60:60、+24:00）→ 只留日期，不輸出無效的 ISO 時間
        if [[ -n ${match[4]} ]] && (( 10#${match[5]} <= 23 && 10#${match[6]} <= 59 && 10#${match[8]:-0} <= 59 )); then
            t="T${match[5]}:${match[6]}:${match[8]:-00}"
            tz=${match[10]}
            [[ $tz == UTC ]] && tz=Z
            [[ $tz == [+-][0-9][0-9][0-9][0-9] ]] && tz="${tz[1,3]}:${tz[4,5]}"
            if [[ $tz == [+-]* ]] && (( 10#${tz[2,3]} > 14 || 10#${tz[5,6]} > 59 )); then
                t=""
            else
                t+=$tz
            fi
        fi
    elif [[ $s =~ '(^|[^0-9])([0-9]{1,2})-([A-Za-z]{3})-([0-9]{4})' ]]; then
        dd=$(( 10#${match[2]} )); y=$(( 10#${match[4]} ))
        m=${months[(Ie)${(L)match[3]}]}
    fi
    (( y >= 1900 && m >= 1 && m <= 12 && dd >= 1 )) || return 0
    (( y % 4 == 0 && (y % 100 != 0 || y % 400 == 0) )) && mdays[2]=29
    (( dd <= mdays[m] )) || return 0   # 各月天數（含閏年）不合法 → iso 與天數皆為空
    REPLY="${(l:4::0:)y}-${(l:2::0:)m}-${(l:2::0:)dd}$t"
    today=${(%):-%D{%Y-%m-%d}}
    for a in "$y $m $dd" "${today//-/ }"; do
        dn=( ${=a} )
        y=$(( 10#${dn[1]} )); m=$(( 10#${dn[2]} )); i=$(( 10#${dn[3]} ))
        (( y -= m <= 2 ))
        (( era = (y >= 0 ? y : y - 399) / 400 ))
        (( yoe = y - era * 400 ))
        (( doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + i - 1 ))
        reply+=( $(( era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468 )) )
    done
    reply=( $(( reply[1] - reply[2] )) )
}

# 解析 whois 欄位到 _di / _di_status / _di_ns（值皆經 _netinfo_clean），並判定 whois 來源狀態與 _di[registered]
# 擷取用文字 whois.dat：從 whois 原文剝除
#   - 註解行（第一個非空白字元是 % 或 #）；
#   - IANA 轉介段（% IANA WHOIS server … source: IANA），但只在該段 domain 值是查詢網域的 TLD 或上層（而非查詢網域本身）時剝除；
#     段內沒有 domain 行則不剝除。缺結尾行時剝到檔尾（偏保守）。
#   欄位擷取、全部 fallback、強成功訊號只看 whois.dat；限流與查無判定看 whois 原文（含註解行）。
# 判定順序：被終止 / 空回應（failed）→ 擷取欄位 →
#   (a) 強成功訊號成立 → ok，registered=true（其後的轉介段即使回 No match / 限流也不影響）
#   (b) 否則逐行限流判定成立 → failed + rate_limited，data 除 domain 外全 null
#   (c) 否則查無判定成立 → ok + not_found，registered=false，其餘 null
#   (e) 否則 whois.dat 沒有任何非空白行：結束碼非 0 → failed + error；結束碼 0 → failed + empty（同空回應），data 除 domain 外全 null
#   (d) 否則 → ok + unparsed，registered 空 → null，保留已擷取欄位（rc 4）
# 強成功訊號（任一成立）：鍵: 值行取到非空 registrar；網域專屬建立日（不含 bare created）或到期日可被
#   _domaininfo_date 解析（到期日來源優先序：pat[expires] 明確鍵 > 行首鍵恰為 expires 的「expires: 值」> TWNIC fallback；
#   TWNIC fallback 只認行首 Record created on / Record expires on，同樣要可解析）；
#   至少一筆 Name Server 的第一個欄位通過主機名驗證。只有 status 不算。
# 限流（只在 (a) 不成立時評估）：任一 ≤160 位元組的行含明確限流片語（limit / quota exceeded、exceeded the … limit、
#   queries exceeded、too many requests / queries、excessive querying / queries、temporarily blocked / denied、
#   rate limit / rate limited / rate-limited、exceeded 與 rate / limit 同行，或 try again later 與 limit / quota / exceed 同行）
# 用法: _domaininfo_extract
_domaininfo_extract() {
    local f=$_ni_tmp/whois.out g=${_ni_tmp:?}/whois.dat k v cls REPLY MATCH MBEGIN MEND
    local -a reply match mbegin mend
    local -i sig=0 cbare=0
    typeset -A pat=(
        registrar "Registrar|Sponsoring Registrar|registrar"
        updated "Updated Date|Last Updated On|Last Modified|Domain Record Last Updated|Domain Last Updated Date"
        expires "Registry Expiry Date|Registrar Registration Expiration Date|Expiry Date|Expiration Date|Expiration Time|Expires On|Record expires on|paid-till"
        registrant "Registrant Organization|Registrant Organisation|Registrant Name|Organization|org"
        country "Registrant Country|Country"
        abuse_email "Registrar Abuse Contact Email|Abuse Contact Email"
        abuse_phone "Registrar Abuse Contact Phone|Abuse Contact Phone"
        dnssec "DNSSEC|dnssec"
    )
    _netinfo_whois_status whois 2 || return 0
    cls=$REPLY
    # 擷取用文字：剝除註解行與描述上層 TLD 的 IANA 轉介段（_ni_norm 已驗證只含 a-z 0-9 . -）
    LC_ALL=C awk -v q="$_ni_norm" '
        function flush(   d) {
            d = tolower(dom); sub(/\.$/, "", d)
            if (!(d != "" && d != q && substr(q, length(q) - length(d)) == "." d)) printf "%s", buf
            buf = ""; dom = ""; seg = 0
        }
        { l = $0; sub(/\r$/, "", l) }
        l ~ /^% IANA WHOIS server/ { if (seg) flush(); seg = 1; next }
        seg {
            if (dom == "" && tolower(l) ~ /^domain:[ \t]*[^ \t]/) { dom = l; sub(/^[^:]*:[ \t]*/, "", dom); sub(/[ \t].*$/, "", dom) }
            if (l !~ /^[ \t]*[%#]/) buf = buf $0 "\n"
            if (l ~ /^source:[ \t]*IANA/) flush()
            next
        }
        l !~ /^[ \t]*[%#]/ { print }
        END { if (seg) flush() }' "$f" >| "${_ni_tmp:?}/whois.dat" 2>/dev/null || : >| "${_ni_tmp:?}/whois.dat"
    for k in ${(k)pat}; do
        _domaininfo_pick first "${pat[$k]}"
        _di[$k]=$REPLY
    done
    # 注意：.cc 等 whois 開頭會有 TLD registry 自身的 stale `created:` 行（如 1997-10-13）
    # 必須優先抓 domain-specific keys，bare `Created`/`created` 留到最後 fallback（不計入成功訊號）
    _domaininfo_pick first "Creation Date|Created On|Domain Created|Registered On|Registration Time|Domain Record Activated|Record created on"
    _di[created]=$REPLY
    [[ -z ${_di[created]} ]] && { _domaininfo_pick first "Created|created"; _di[created]=$REPLY; [[ -n $REPLY ]] && cbare=1; }
    # 裸 expires 鍵（.se / .nu 的 expires:、.dk 的 Expires:）：鍵必須恰為 expires 一詞（不分大小寫），
    # 優先序低於上方 pat[expires] 的明確鍵、高於 TWNIC fallback；值照常保留，可解析才構成強成功訊號
    [[ -z ${_di[expires]} ]] && { _domaininfo_pick first "expires"; _di[expires]=$REPLY; }
    # TWNIC fallback：只認行首（可有空白）的「Record expires on YYYY-MM-DD」/「Record created on YYYY-MM-DD」（可解析為日期才採用）
    if [[ -z ${_di[expires]} ]]; then
        v=$(LC_ALL=C command grep -aiE "^[[:space:]]*Record expires on" "$g" 2>/dev/null | command head -1 | LC_ALL=C sed -E 's/^[[:space:]]*[Rr][Ee][Cc][Oo][Rr][Dd][[:space:]]+[Ee][Xx][Pp][Ii][Rr][Ee][Ss][[:space:]]+[Oo][Nn][[:space:]]*//' | tr -d '\r' | LC_ALL=C awk '{print $1}')
        _domaininfo_date "$v"
        [[ -n $REPLY ]] && _di[expires]=$v
    fi
    if [[ -z ${_di[created]} ]]; then
        v=$(LC_ALL=C command grep -aiE "^[[:space:]]*Record created on" "$g" 2>/dev/null | command head -1 | LC_ALL=C sed -E 's/.*[Oo][Nn][[:space:]]*//' | tr -d '\r' | LC_ALL=C awk '{print $1}')
        _domaininfo_date "$v"
        [[ -n $REPLY ]] && _di[created]=$v
    fi
    for k in ${(k)_di}; do
        _netinfo_clean "${_di[$k]}"
        _di[$k]=$REPLY
    done
    _domaininfo_pick all "Domain Status|status"
    for v in "${reply[@]}"; do _netinfo_clean "$v"; _di_status+=( "$REPLY" ); done
    _domaininfo_pick all "Name Server|nserver|Nameserver"
    for v in "${reply[@]}"; do _netinfo_clean "${(L)v}"; _di_ns+=( "$REPLY" ); done
    for k in created updated expires; do
        _domaininfo_date "${_di[$k]}"
        _di[${k}_iso]=$REPLY
        [[ $k == expires ]] && _di[days_left]=${reply[1]-}
    done
    # (a) 強成功訊號
    [[ -n ${_di[registrar]} || -n ${_di[expires_iso]} ]] && sig=1
    (( ! cbare )) && [[ -n ${_di[created_iso]} ]] && sig=1
    if (( ! sig )); then
        # Name Server（whois.dat 已剝除註解行與上層 TLD 的 IANA 段，其 nserver 是 TLD 本身的 NS）：取第一個欄位驗證主機名
        for v in "${(@f)$(LC_ALL=C command grep -aiE '^[[:space:]]*(Name Server|nserver|Nameserver)[[:space:]]*:' "$g" 2>/dev/null | \
            LC_ALL=C sed -E 's/^[[:space:]]*[^:]+:[[:space:]]*//' | tr -d '\r' | LC_ALL=C awk '{ print tolower($1) }')}"; do
            v=${v%.}
            if (( ${#v} <= 253 )) && [[ $v =~ '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' && ${v##*.} != <-> ]]; then
                sig=1
                break
            fi
        done
    fi
    if (( sig )); then
        _netinfo_src whois ok
        _di[registered]=true
        return 0
    fi
    v=$(<"$_ni_tmp/whois.rc")
    v=${v//[^0-9]/}
    # (b) 限流：逐行、短行、明確片語（長段免責聲明裡的政策文字不算）；看 whois 原文（註解行也算）
    if LC_ALL=C awk '{ sub(/\r$/, ""); l = tolower($0) }
        length($0) <= 160 && (l ~ /limits? (has been |have been |was )?(exceeded|reached)|quota (has been |was |is )?exceeded|exceeded (the |your |our )?([a-z]+ )?(limit|quota)|(queries|requests|lookups|connections) (have been |were )?exceeded|too many (requests|queries|lookups|connections)/ ||
            l ~ /excessive (querying|queries)|temporarily (blocked|denied)|rate[ -]limit/ ||
            (l ~ /exceeded/ && l ~ /(^|[^a-z])(rate|limit)/) ||
            (l ~ /try again later/ && l ~ /limit|quota|exceed/)) { hit = 1; exit }
        END { exit (hit ? 0 : 1) }' "$f" 2>/dev/null; then
        _di=()
        _di_status=()
        _di_ns=()
        _netinfo_src whois failed "whois 被限流或拒絕查詢（結束碼 $v）" rate_limited
        return 0
    fi
    # (c) 查無（看 whois 原文）/ (e) 剝除後無內容 / (d) 無法辨識
    if [[ $cls == not_found ]]; then
        _di=()
        _di_status=()
        _di_ns=()
        _netinfo_src whois ok "" not_found
        _di[registered]=false
    elif ! LC_ALL=C command grep -aq '[^[:space:]]' "$g" 2>/dev/null; then
        _di=()
        _di_status=()
        _di_ns=()
        k=$(command head -c 300 "$_ni_tmp/whois.err" 2>/dev/null)
        if [[ $v == 0 ]]; then
            _netinfo_src whois failed "whois 回應為空（只有註解或 IANA 轉介段，結束碼 $v）${k:+：$k}" empty
        else
            _netinfo_src whois failed "whois 查詢失敗（只取得註解或 IANA 轉介段，結束碼 ${v:-?}）${k:+：$k}" error
        fi
    else
        _netinfo_src whois ok "whois 有回應，但擷取不到註冊商 / 建立日 / 到期日 / Name Server 等關鍵欄位（格式無法辨識）" unparsed
    fi
}

# domaininfo 人類可讀輸出（剩餘天數 <30 紅、<90 黃、其餘綠）
# 用法: _domaininfo_print
_domaininfo_print() {
    local days=${_di[days_left]}
    local nc=$'\033[0m' red=$'\033[0;31m' green=$'\033[0;32m' yellow=$'\033[0;33m' exp_color=""
    # 顏色（過期/快過期警示）
    if [[ -n $days ]]; then
        if (( days < 30 )); then
            exp_color=$red
        elif (( days < 90 )); then
            exp_color=$yellow
        else
            exp_color=$green
        fi
    fi
    print -r -- "🌐 $_ni_norm"
    print -r -- "─────────────────────────────────────"
    printf "%-12s: %s\n" "Registrar"  "${_di[registrar]:-(無)}"
    printf "%-12s: %s\n" "Created"    "${_di[created]:-(無)}"
    printf "%-12s: %s\n" "Updated"    "${_di[updated]:-(無)}"
    if [[ -z $days ]]; then
        printf "%-12s: %s\n" "Expires" "${_di[expires]:-(無)}"
    else
        printf "%-12s: %s ${exp_color}(剩 %s 天)${nc}\n" "Expires" "${_di[expires]}" "$days"
    fi
    printf "%-12s: %s\n" "DNSSEC"     "${_di[dnssec]:-(無)}"
    printf "%-12s: %s\n" "Registrant" "${_di[registrant]:-(REDACTED / 無)}"
    [[ -n ${_di[country]} ]] && printf "%-12s: %s\n" "Country"    "${_di[country]}"
    [[ -n ${_di[abuse_email]} ]] && printf "%-12s: %s\n" "Abuse Mail" "${_di[abuse_email]}"
    [[ -n ${_di[abuse_phone]} ]] && printf "%-12s: %s\n" "Abuse Tel"  "${_di[abuse_phone]}"
    if (( ${#_di_status} )); then
        print ""
        print -r -- "── Status ──"
        print -rl -- "${_di_status[@]/#/  }"
    fi
    if (( ${#_di_ns} )); then
        print ""
        print -r -- "── Name Servers ──"
        print -rl -- "${_di_ns[@]/#/  }"
    fi
    return 0
}

# domaininfo 的 JSON data 物件 → _ni_data
# 用法: _domaininfo_json_data
_domaininfo_json_data() {
    local j k REPLY
    _netinfo_jstr "$_ni_norm"
    j="\"domain\":$REPLY"
    if [[ ${_di[registered]} == (true|false) ]]; then j+=",\"registered\":${_di[registered]}"; else j+=",\"registered\":null"; fi
    for k in registrar created created_iso updated updated_iso expires expires_iso; do
        _netinfo_jstr "${_di[$k]}"
        j+=",\"$k\":$REPLY"
    done
    if [[ ${_di[days_left]} == (|-)<-> ]]; then j+=",\"days_left\":${_di[days_left]}"; else j+=",\"days_left\":null"; fi
    for k in dnssec registrant country abuse_email abuse_phone; do
        _netinfo_jstr "${_di[$k]}"
        j+=",\"$k\":$REPLY"
    done
    _netinfo_jarr "${_di_status[@]}"
    j+=",\"status\":$REPLY"
    _netinfo_jarr "${_di_ns[@]}"
    j+=",\"name_servers\":$REPLY"
    _ni_data="{$j}"
}

domaininfo() {
    (( $+functions[_ensure_brew_pkg] )) || snapshot_restore_helpers  # CC snapshot 免疫
    emulate -L zsh
    setopt local_traps no_monitor no_notify
    local REPLY MATCH MBEGIN MEND
    local -a reply match mbegin mend
    local _ni_tool=domaininfo _ni_usage='domaininfo [--json] [--] <domain>'
    local _ni_input="" _ni_norm="" _ni_error="" _ni_uerr="" _ni_tmp="" _ni_data=""
    local -i _ni_json=0 _ni_help=0 _ni_whois=0 _ni_has_input=0 _ni_rc=0 _ni_intr=0
    local -a _ni_pos _ni_srcs _di_status _di_ns
    local -A _ni_st _ni_se _ni_sr _ni_pids _ni_dl _ni_killed _di
    _ni_srcs=( whois )
    local _ni_inst="sudo apt install"
    [[ $OSTYPE == darwin* ]] && _ni_inst="brew install"

    # --- 純解析階段：help / 用法錯誤都在任何外連與依賴檢查之前返回 ---
    _netinfo_parse_args 0 "$@"
    if (( _ni_help && ! _ni_json )) && [[ -z $_ni_uerr ]]; then
        _domaininfo_usage
        return 0
    fi
    if [[ -n $_ni_uerr ]]; then _netinfo_fail 2 "$_ni_uerr"; return; fi
    if (( _ni_help )); then _netinfo_fail 2 "--help 不可與 --json 併用"; return; fi
    if (( ! _ni_has_input )); then _netinfo_fail 2 "缺少網域"; return; fi
    if ! _domaininfo_normalize; then _netinfo_fail 2 "$_ni_uerr"; return; fi

    command -v whois >/dev/null 2>&1 || { _netinfo_fail 1 "系統無 whois 指令：$_ni_inst whois"; return; }

    _ni_tmp=$(mktemp -d "${TMPDIR:-/tmp}/netinfo.XXXXXX" 2>/dev/null)
    if [[ -z $_ni_tmp || ! -d $_ni_tmp ]]; then
        _ni_tmp=""
        _netinfo_fail 1 "無法建立暫存目錄"
        return
    fi
    # trap 只設旗標，由 _netinfo_wait 終止背景來源；local_traps 於返回時恢復呼叫端 trap
    trap '_ni_intr=130' INT
    trap '_ni_intr=143' TERM
    trap '_ni_intr=129' HUP
    {
        _netinfo_spawn whois 12 whois -- "$_ni_norm"
        _netinfo_wait
        (( _ni_intr )) || _domaininfo_extract
        _netinfo_finish whois
        if (( _ni_intr )); then
            print -r -u 2 -- "⚠️ domaininfo: $_ni_error"
            (( _ni_json )) && _netinfo_emit_json
        else
            if (( _ni_json )); then
                _domaininfo_json_data
                _netinfo_emit_json
            elif (( _ni_rc == 0 )) && [[ ${_di[registered]} == false ]]; then
                print -r -- "🌐 $_ni_norm：查無註冊資料：網域未註冊或該 TLD 不公開"
            elif (( _ni_rc == 0 || _ni_rc == 4 )); then
                _domaininfo_print
            fi
            if (( _ni_rc == 4 )); then
                print -r -u 2 -- "⚠️ domaininfo: $_ni_error"
            elif (( _ni_rc )); then
                print -r -u 2 -- "❌ domaininfo: $_ni_error"
            fi
        fi
    } always {
        [[ -n $_ni_tmp ]] && rm -rf -- "${_ni_tmp:?}"
    }
    return $_ni_rc
}
