#!/bin/sh
# 測試 install.sh 的純 shell JSON 解析：用一份真實的 GitHub releases/latest 回應（script/testdata/）。
# 測試資料取自同樣命名契約的 snowray712000/lobj-view v2.1.1，所以這裡把 NAME 換成 lobj-view。
#   sh script/test-install.sh     （也可用 dash / bash 執行）
set -eu
cd "$(dirname "$0")/.."

INSTALL_SH_LIB=1
export INSTALL_SH_LIB
# shellcheck source=../install.sh
. ./install.sh
NAME=lobj-view
json=script/testdata/releases-latest.json
base=https://github.com/snowray712000/lobj-view/releases/download/v2.1.1

failed=0
check() {
  if [ "$2" = "$3" ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$3" "$2"
    failed=1
  fi
}

tag=$(json_tag_name <"$json")
check "tag_name" "$tag" "v2.1.1"

for t in x86_64-unknown-linux-musl aarch64-unknown-linux-musl x86_64-apple-darwin aarch64-apple-darwin; do
  a=$(asset_name "$tag" "$t")
  check "url $t" "$(pick_url "$json" "$a")" "$base/$a"
done
# 這份資料沒有 .sha256 與 aarch64 Windows 的檔：要回空字串
check "missing .sha256" "$(pick_url "$json" "$(asset_name "$tag" x86_64-unknown-linux-musl).sha256")" ""
check "missing target" "$(pick_url "$json" "lobj-view-v2.1.1-riscv64-unknown-linux-musl.tar.gz")" ""
# 前綴相同的檔名不能誤判（只差 .sha256）
check "no prefix match" "$(pick_url "$json" "lobj-view-v2.1.1-x86_64-unknown-linux-musl.tar")" ""

target=$(detect_target)
case "$target" in
  *-unknown-linux-musl | *-apple-darwin) printf 'ok   detect_target = %s\n' "$target" ;;
  *) printf 'FAIL detect_target = %s\n' "$target"; failed=1 ;;
esac

exit $failed
