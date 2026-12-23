#!/bin/sh
# rust-template 安裝程式（Linux / macOS）：
#   curl -fsSL https://github.com/snowray712000/rust-template/releases/latest/download/install.sh | sh
#
# 偵測 OS 與 CPU → 對映 target（Linux 一律 musl）→ 從 GitHub Release 下載 → 用 .sha256 驗證 → 解壓 → 放到使用者目錄。
# 環境變數：
#   INSTALL_DIR=...      安裝位置（預設 ~/.local/bin）
#   VERSION=v1.2.3       指定版本（預設 latest）
#   RUST_TEMPLATE_UPDATE_API=...  API 基底網址（測試用，預設 https://api.github.com）
# 不使用 sudo；不依賴 cargo / Rust / jq / python。
# 檔名契約與 .github/workflows/release.yml、Cargo.toml binstall、src/update.rs 一致。
set -eu

NAME=rust-template
REPO=snowray712000/rust-template
RELEASES_PAGE="https://github.com/$REPO/releases"

say() { printf '%s\n' "$*"; }
fail() {
  printf '錯誤: %s\n' "$*" >&2
  printf 'Release 頁面: %s\n' "$RELEASES_PAGE" >&2
  exit 1
}

# 偵測 target（與 src/update.rs 的 map_target 對應）
detect_target() {
  os=$(uname -s)
  arch=$(uname -m)
  case "$arch" in
    x86_64 | amd64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) fail "不支援的 CPU 架構: $arch" ;;
  esac
  case "$os" in
    Linux) echo "$arch-unknown-linux-musl" ;;
    Darwin) echo "$arch-apple-darwin" ;;
    *) fail "不支援的作業系統: ${os}（Windows 請用 install.ps1）" ;;
  esac
}

# 純 shell 解析 release JSON：把 , { } 換成換行，只比對 "tag_name" 與 "browser_download_url" 兩個欄位。
json_tag_name() {
  tr ',{}' '\n\n\n' | sed -n 's/^[[:space:]]*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
}
json_download_urls() {
  tr ',{}' '\n\n\n' | sed -n 's/^[[:space:]]*"browser_download_url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p'
}
# pick_url <json 檔> <檔名>：取出檔名完全相符的下載網址
pick_url() {
  json_download_urls <"$1" | grep -F "/$2" | while IFS= read -r u; do
    case "$u" in */"$2") echo "$u" ;; esac
  done | head -n 1
}
# asset_name <tag> <target>
asset_name() {
  echo "$NAME-$1-$2.tar.gz"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d ' ' -f 1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d ' ' -f 1
  else
    fail "找不到 sha256sum 或 shasum，無法驗證下載檔"
  fi
}

main() {
  command -v curl >/dev/null 2>&1 || fail "需要 curl"
  command -v tar >/dev/null 2>&1 || fail "需要 tar"
  api=${RUST_TEMPLATE_UPDATE_API:-https://api.github.com}
  api=${api%/}
  install_dir=${INSTALL_DIR:-$HOME/.local/bin}
  version=${VERSION:-}
  target=$(detect_target)

  if [ -n "$version" ]; then
    case "$version" in v*) ;; *) version="v$version" ;; esac
    query="$api/repos/$REPO/releases/tags/$version"
  else
    query="$api/repos/$REPO/releases/latest"
  fi

  tmp=$(mktemp -d 2>/dev/null || mktemp -d -t "$NAME")
  trap 'rm -rf "$tmp"' EXIT INT TERM

  say "查詢 $query"
  if ! curl -fsSL -H 'Accept: application/vnd.github+json' -o "$tmp/release.json" "$query"; then
    fail "查不到 Release（版本不存在、還沒發佈，或 GitHub API 被限流，請稍後再試）"
  fi
  tag=$(json_tag_name <"$tmp/release.json")
  [ -n "$tag" ] || fail "Release 回應裡沒有 tag_name"
  asset=$(asset_name "$tag" "$target")
  url=$(pick_url "$tmp/release.json" "$asset")
  sha_url=$(pick_url "$tmp/release.json" "$asset.sha256")
  [ -n "$url" ] || fail "$tag 沒有這個平台的檔案: $asset"
  [ -n "$sha_url" ] || fail "$tag 沒有 $asset.sha256，無法驗證"

  say "下載 $asset"
  curl -fSL --progress-bar -o "$tmp/$asset" "$url" || fail "下載失敗: $url"
  curl -fsSL -o "$tmp/$asset.sha256" "$sha_url" || fail "下載失敗: $sha_url"
  want=$(cut -d ' ' -f 1 <"$tmp/$asset.sha256" | tr 'A-F' 'a-f')
  got=$(sha256_of "$tmp/$asset")
  [ "$want" = "$got" ] || fail "sha256 不符（預期 ${want}，實際 ${got}）"
  say "sha256 驗證通過"

  tar xzf "$tmp/$asset" -C "$tmp"
  bin="$tmp/$NAME-$tag-$target/$NAME"
  [ -f "$bin" ] || fail "壓縮檔裡找不到 $NAME-$tag-$target/$NAME"
  mkdir -p "$install_dir"
  # 先複製成暫存名再改名：執行中的舊版也能安全替換
  cp "$bin" "$install_dir/.$NAME.new"
  chmod 755 "$install_dir/.$NAME.new"
  mv -f "$install_dir/.$NAME.new" "$install_dir/$NAME"
  say "已安裝 $NAME $tag 到 $install_dir/$NAME"
  "$install_dir/$NAME" --version || true

  case ":$PATH:" in
    *":$install_dir:"*) ;;
    *)
      say ""
      say "注意: $install_dir 不在 PATH 裡。請把下面這行加到 shell 設定檔（~/.bashrc、~/.zshrc 等）："
      say "  export PATH=\"$install_dir:\$PATH\""
      ;;
  esac
}

# INSTALL_SH_LIB=1 時只載入函式（給 script/test-install.sh 測試解析用）
if [ "${INSTALL_SH_LIB:-}" != 1 ]; then
  main "$@"
fi
