#!/data/data/com.termux/files/usr/bin/bash
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
REPO="${DSH_REPO:-/data/data/com.termux/files/home/deepseek-harness}"
SRC="${ADDON_SRC:-$HOME/dsh-addon-src}"
REF="${ADDON_REF:-a58d3599a2e551d7d706d1ff796c9fd4bbaff63c}"
URL="${ADDON_URL:-https://github.com/deepseek-ai/dsh-node-addon-require-builtin.git}"
PATCH="$ROOT/patches/addon/node-addon-require-builtin.patch"
CACHE_DIR="${ADDON_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/dsh-builder/addon}"
log() { printf '[addon] %s\n' "$*"; }
die() { printf '[addon] FAIL %s\n' "$*"; exit 1; }
[ -d "$REPO" ] || die "找不到 dsh 仓库: $REPO"
[ -f "$PATCH" ] || die "找不到补丁: $PATCH"

PKG=$(find "$REPO/node_modules/.pnpm" -maxdepth 4 -type d -name node-addon-require-builtin 2>/dev/null | head -1)
[ -n "$PKG" ] || die "仓库里没有 node-addon-require-builtin，先跑 pnpm install"

PATCH_HASH=$(sha256sum "$PATCH" | cut -c1-12)
CACHED_BIN="$CACHE_DIR/require_builtin-${REF:0:12}-${PATCH_HASH}-napi-v9-android-arm64.node"

install_and_verify() {
  local src_bin="$1"
  mkdir -p "$PKG/build/napi/napi-v9-android-arm64"
  cp -f "$src_bin" "$PKG/build/napi/napi-v9-android-arm64/require_builtin.node"
  log "已写入 $PKG/build/napi/napi-v9-android-arm64/require_builtin.node ($(stat -c '%s' "$src_bin") 字节)"
  NARB_DISABLE_NATIVE_CACHE=1 NARB_DISABLE_OPTIONAL_PACKAGE=1 \
    node -e "const m=require('$PKG');const i=m.getBindingInfo();console.log('[addon] binding',JSON.stringify(i))"
}

if [ "${ADDON_FORCE_REBUILD:-0}" != "1" ] && [ -f "$CACHED_BIN" ]; then
  log "命中缓存: $CACHED_BIN"
  if install_and_verify "$CACHED_BIN"; then
    exit 0
  fi
  log "缓存产物加载失败，重新编译"
fi

if [ ! -d "$SRC/.git" ]; then
  log "浅克隆 $URL"
  rm -rf "$SRC"
  git clone --depth 1 "$URL" "$SRC" || die "克隆失败"
fi
log "检出 $REF"
if ! git -C "$SRC" cat-file -e "${REF}^{commit}" 2>/dev/null; then
  git -C "$SRC" fetch --depth 1 origin "$REF" || git -C "$SRC" fetch --all --tags --prune || die "fetch 失败"
fi
git -C "$SRC" checkout -q --force "$REF" || die "checkout 失败"
git -C "$SRC" clean -xdfq -e node_modules >/dev/null 2>&1 || true
if git -C "$SRC" apply --check "$PATCH" 2>/dev/null; then
  git -C "$SRC" apply "$PATCH" || die "打补丁失败"
  log "补丁已应用"
else
  log "补丁已存在，跳过"
fi
cd "$SRC" || die "进入源码目录失败"
[ -d node_modules ] || node -e "const fs=require('fs');const p=JSON.parse(fs.readFileSync('package.json','utf8'));delete p.packageManager;fs.writeFileSync('package.json',JSON.stringify(p,null,2)+'\n')"
pnpm install --frozen-lockfile --ignore-scripts --prefer-offline || pnpm install --frozen-lockfile --ignore-scripts || die "依赖安装失败"
NARB_PRODUCT=require-builtin NARB_BACKEND=napi node node_modules/tsx/dist/cli.mjs ./scripts/build.ts || die "编译失败"
BIN="$SRC/packages/require-builtin/entry/build/napi/napi-v9-android-arm64/require_builtin.node"
[ -f "$BIN" ] || die "找不到产物: $BIN"
if command -v strip >/dev/null 2>&1; then
  strip --strip-unneeded "$BIN" 2>/dev/null || true
fi
mkdir -p "$CACHE_DIR"
cp -f "$BIN" "$CACHED_BIN" 2>/dev/null || true
install_and_verify "$BIN" || die "加载失败"
