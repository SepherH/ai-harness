#!/bin/zsh
# 目錄定位：whereami

# 去掉控制字元（C0、DEL、C1）與雙向控制字元（U+202A–202E、U+2066–2069）
# 以位元組處理，結果不受 LC_ALL / LANG 影響；重複到不再變化，避免刪除後前後位元組又拼成控制字元
# 用法: _whereami_clean <字串>   → stdout
_whereami_clean() {
    emulate -L zsh
    setopt no_multibyte
    local s=$1 o=""
    while [[ "$s" != "$o" ]]; do
        o=$s
        s=${s//[$'\x01'-$'\x1f'$'\x7f']/}
        s=${s//$'\xc2'[$'\x80'-$'\x9f']/}
        s=${s//$'\xe2\x80'[$'\xaa'-$'\xae']/}
        s=${s//$'\xe2\x81'[$'\xa6'-$'\xa9']/}
    done
    print -r -- "$s"
}

# 一次印出 PWD、repo 根、submodule 關係、branch、變更數；compose 結構的專案另印 /code-review 的建議目錄
# 給 Claude Code 在 /code-review 之類流程的開頭呼叫，避免在有 submodule 的專案裡跑錯資料夾，
# 或把 submodule pointer 的變更當成內容變更來審。
# 用法: whereami
whereami() {
    (( $+functions[_whereami_clean] )) || snapshot_restore_helpers  # CC snapshot 免疫
    local cwd repo_root super_root super_path branch git_err
    cwd=$(pwd)

    # 在 .git 目錄或 bare repo 內會印 false 但結束碼為 0，所以比對輸出
    if [[ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" != "true" ]]; then
        print -r -- "📍 PWD          : $(_whereami_clean "$cwd")"
        # git 拒絕存取（例如擁有者不同）不等於不是 repo：印出 git 的錯誤第一行
        git_err=$(LC_ALL=C git rev-parse --is-inside-work-tree 2>&1 >/dev/null)
        if [[ $? -ne 0 && $'\n'"$git_err" != *$'\n''fatal: not a git repository'* ]]; then
            print -r -- "📦 Repo root    : (git 無法讀取：$(_whereami_clean "${git_err%%$'\n'*}"))"
        else
            echo "📦 Repo root    : (此目錄非 git work tree)"
        fi
        return 0
    fi

    repo_root=$(git rev-parse --show-toplevel 2>/dev/null)
    super_root=$(git rev-parse --show-superproject-working-tree 2>/dev/null)
    branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null)   # detached 時為空

    # status 摘要（porcelain v1 解析）
    local modified=0 untracked=0 staged=0 conflicted="" sm
    local -a submod_ptr _files
    local _line _x _y _entry
    while IFS= read -r -d '' _line; do
        [[ -z "$_line" ]] && continue
        _x="${_line[1]}"; _y="${_line[2]}"; _entry="${_line[4,-1]}"
        _files+=( "$_entry" )
        [[ "$_x$_y" == *[RC]* ]] && IFS= read -r -d '' _line   # -z 格式：更名 / 複製多帶一筆原路徑，略過
        if [[ "$_x$_y" == (*U*|AA|DD) ]]; then (( conflicted++ )); continue; fi
        [[ "$_x" != " " && "$_x" != "?" ]] && (( staged++ ))
        [[ "$_y" == [MDTARC] ]] && (( modified++ ))
        [[ "$_x" == "?" ]] && (( untracked++ ))
        # submodule pointer 變更偵測（在 superproject 看到的形態）
        if [[ "$_x" == "M" || "$_y" == "M" ]] && [[ -d "$repo_root/$_entry" ]] && [[ -f "$repo_root/$_entry/.git" || -d "$repo_root/$_entry/.git" ]]; then
            submod_ptr+=( "$_entry" )
        fi
    done < <(git -C "$repo_root" status --porcelain -z 2>/dev/null)

    # compose 結構：最上層 repo 名為 compose，且含 projects/{backend,backoffice,frontend} 任一目錄
    # 只有這種結構才印 Channel hint 與 /code-review dir 建議
    local top_root="${super_root:-$repo_root}" is_compose=""
    [[ "${top_root:t}" == "compose" && ( -d "$top_root/projects/backend" || -d "$top_root/projects/backoffice" || -d "$top_root/projects/frontend" ) ]] && is_compose=1

    # channel hint — 在 compose root 時依實際變更檔案的分布推導，指出變更落在哪個子專案
    local hint_base channel_hint channel_breakdown=""
    hint_base=$(basename "$repo_root")

    if [[ -n "$super_root" ]]; then
        # 在 submodule 內 — 直接用 basename
        case "$hint_base" in
            backend|backoffice|frontend) channel_hint="$hint_base" ;;
            *) channel_hint="$hint_base" ;;
        esac
    elif [[ "$hint_base" == "compose" ]]; then
        # compose root — 統計變更檔案落在哪個 bucket
        local cnt_compose=0 cnt_backend=0 cnt_backoffice=0 cnt_frontend=0
        local _f
        for _f in "${_files[@]}"; do
            case "$_f" in
                projects/backend/*|projects/backend)       (( cnt_backend++ )) ;;
                projects/backoffice/*|projects/backoffice) (( cnt_backoffice++ )) ;;
                projects/frontend/*|projects/frontend)     (( cnt_frontend++ )) ;;
                *) (( cnt_compose++ )) ;;
            esac
        done

        local total=$(( cnt_compose + cnt_backend + cnt_backoffice + cnt_frontend ))
        local nonzero=0
        (( cnt_compose > 0 )) && (( nonzero++ ))
        (( cnt_backend > 0 )) && (( nonzero++ ))
        (( cnt_backoffice > 0 )) && (( nonzero++ ))
        (( cnt_frontend > 0 )) && (( nonzero++ ))

        if (( total == 0 )); then
            channel_hint="compose"
        elif (( nonzero == 1 )); then
            (( cnt_backend > 0 ))    && channel_hint="backend"
            (( cnt_backoffice > 0 )) && channel_hint="backoffice"
            (( cnt_frontend > 0 ))   && channel_hint="frontend"
            (( cnt_compose > 0 ))    && channel_hint="compose"
        else
            channel_hint="(混合，請依 review 焦點挑選)"
            (( cnt_compose > 0 ))    && channel_breakdown="${channel_breakdown}compose=${cnt_compose} "
            (( cnt_backend > 0 ))    && channel_breakdown="${channel_breakdown}backend=${cnt_backend} "
            (( cnt_backoffice > 0 )) && channel_breakdown="${channel_breakdown}backoffice=${cnt_backoffice} "
            (( cnt_frontend > 0 ))   && channel_breakdown="${channel_breakdown}frontend=${cnt_frontend} "
        fi
    else
        channel_hint="$hint_base"
    fi

    # /code-review dir 參數建議
    local cr_param
    if [[ -n "$super_root" ]]; then
        # 在 submodule 內 — 依 basename 給對應 dir
        case "$hint_base" in
            backend|backoffice|frontend) cr_param="$hint_base" ;;
            *) cr_param="(未知 submodule，請手動指定)" ;;
        esac
    else
        case "$hint_base" in
            compose) cr_param="compose" ;;
            backend|backoffice|frontend) cr_param="$hint_base" ;;
            *) cr_param="(非 compose 體系 repo)" ;;
        esac
    fi

    print -r -- "📍 PWD          : $(_whereami_clean "$cwd")"
    print -r -- "📦 Repo root    : $(_whereami_clean "$repo_root")"
    if [[ -n "$super_root" ]]; then
        super_path="${repo_root#$super_root/}"
        print -r -- "🪆 Submodule of : $(_whereami_clean "$super_root")  (path: $(_whereami_clean "$super_path"))"
    else
        echo "🪆 Submodule of : (此目錄非 submodule)"
    fi
    print -r -- "🌿 Branch       : ${$(_whereami_clean "$branch"):-(detached)}"
    echo "📊 Status       : ${modified} modified, ${untracked} untracked, ${staged} staged${conflicted:+, ${conflicted} conflicted}"
    if [[ -z "$is_compose" ]]; then
        :
    elif [[ -n "$channel_breakdown" ]]; then
        echo "🏷  Channel hint : ${channel_hint}"
        echo "                  變更檔案分布：${channel_breakdown}"
    else
        print -r -- "🏷  Channel hint : $(_whereami_clean "$channel_hint")"
    fi

    # 列出當前 repo 內的 submodule 與其 dirty 狀態
    local sm_list
    sm_list=$(git -C "$repo_root" submodule status --recursive 2>/dev/null)
    if [[ -n "$sm_list" ]]; then
        echo "🔗 Submodules   :"
        local sm_line sm_prefix sm_path sm_state
        print -r -- "$sm_list" | while IFS= read -r sm_line; do
            sm_prefix="${sm_line[1]}"
            # 格式: <flag><sha> <path> (<desc>) — path 可含空白；只有 ' ' 與 '+' 會帶 (<desc>)
            sm_path="${sm_line[2,-1]#* }"
            [[ "$sm_prefix" == [\ +] ]] && sm_path="${sm_path% \(*\)}"
            case "$sm_prefix" in
                ' ') sm_state="clean" ;;
                '+') sm_state="dirty (commit ahead/behind)" ;;
                '-') sm_state="not initialized" ;;
                'U') sm_state="merge conflict" ;;
                *)   sm_state="?" ;;
            esac
            print -r -- "                  - $(_whereami_clean "$sm_path") (${sm_state})"
        done
    else
        echo "🔗 Submodules   : (此 repo 內無 submodule)"
    fi

    (( ${#submod_ptr} )) || [[ -n "$is_compose" ]] && echo "─────────────────────────────────────────"
    if (( ${#submod_ptr} )); then
        for sm in {1..${#submod_ptr}}; do submod_ptr[sm]=$(_whereami_clean "${submod_ptr[sm]}"); done
        print -r -- "⚠  偵測到 submodule pointer 變更：${(j: :)${(@q-)submod_ptr}}"
        echo "   實質內容變更在子模組內，要 review 內容請改："
        for sm in "${submod_ptr[@]}"; do
            local sm_base=$(basename "$sm")
            print -r -- "      cd ${(q-)$(_whereami_clean "$repo_root/$sm")} && /code-review ${(q-)sm_base}"
        done
    elif [[ -n "$is_compose" ]]; then
        echo "✅ /code-review 建議 dir 參數：${cr_param}"
    fi
}
