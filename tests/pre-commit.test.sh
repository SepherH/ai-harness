#!/bin/sh
# .githooks/pre-commit：擋金鑰、放行乾淨內容、gitleaks 沒裝時不可靜默通過
# git 與使用者的真實設定、呼叫端的 repo（GIT_DIR 等）隔離
# shellcheck disable=SC2046 # 要拆成多個變數名
unset $(git rev-parse --local-env-vars)
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
command -v gitleaks >/dev/null 2>&1 || { echo 'SKIP：沒有 gitleaks，無法測試 pre-commit'; exit 1; }
root=$(cd "$(dirname "$0")/.." && pwd) || exit 1
T=$(mktemp -d) || exit 1
trap 'rm -rf "${T:?}"' EXIT
pass=0 fail=0
ok() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1：預期 $3，實際 $2"; fi; }

git init -q "${T:?}/r" && cd "${T:?}/r" || exit 1
git config user.name t && git config user.email t@example.invalid
cp -R "$root/.githooks" "$root/.gitleaks.toml" "${T:?}/r/" && git config core.hooksPath .githooks

echo hello >"${T:?}/r/a.txt" && git add a.txt
git commit -qm ok >/dev/null 2>&1; ok '乾淨內容放行' $? 0

# 假金鑰在執行時才組出來，避免本檔自己被掃到
printf 'token = "%s_%s"\n' ghp "$(printf 'a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8')" >"${T:?}/r/b.txt" && git add b.txt
git commit -qm secret >/dev/null 2>&1; ok '金鑰擋下' $? 1
ok '金鑰沒有進入歷史' "$(git rev-list --count HEAD)" 1
git rm -q --cached b.txt && rm "${T:?}/r/b.txt"

# .gitattributes 的否定樣式會讓 git 印警告、gitleaks 掃描出錯卻回 0
printf '!x text\n' >"${T:?}/r/.gitattributes" && git add .gitattributes 2>/dev/null
git commit -qm warn >/dev/null 2>&1; ok '掃描出錯時擋下' $? 1
git rm -qf --cached .gitattributes 2>/dev/null; rm -f "${T:?}/r/.gitattributes"

mkdir "${T:?}/bin" && for c in git sh; do ln -s "$(command -v $c)" "${T:?}/bin/$c"; done
echo more >>"${T:?}/r/a.txt" && git add a.txt
PATH="$T/bin" git commit -qm nogl >/dev/null 2>&1; ok 'gitleaks 沒裝時擋下' $? 1

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
