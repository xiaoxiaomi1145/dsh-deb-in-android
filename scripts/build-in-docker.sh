#!/usr/bin/env bash
set -euo pipefail

TAG="${1:?用法: build-in-docker.sh <tag> [version]}"
VER="${2:-${TAG#dsh-v}}"
VER="${VER#v}"

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
IMAGE="${IMAGE:-termux/termux-docker:aarch64}"
CACHE_DIR="${BUILDER_CACHE_DIR:-$ROOT/.ci-cache}"

mkdir -p "$ROOT/dist" "$ROOT/logs" "$CACHE_DIR/pnpm-store" "$CACHE_DIR/apt" "$CACHE_DIR/addon" "$CACHE_DIR/sharp" "$CACHE_DIR/tsrs"
chmod -R 777 "$ROOT/dist" "$ROOT/logs" "$CACHE_DIR"

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  if ! docker pull "$IMAGE"; then
    IMAGE=termux/termux-docker:latest
    docker pull "$IMAGE"
  fi
fi

printf 'TAG=%s\nVER=%s\nTERMUX_FULL_UPGRADE=%s\n' "$TAG" "$VER" "${TERMUX_FULL_UPGRADE:-0}" > "$ROOT/dist/.ci-vars"

echo "镜像: $IMAGE"
echo "版本: $TAG / $VER"
echo "缓存: $CACHE_DIR"

SCRIPT="$ROOT/.ci-inner.sh"
cat > "$SCRIPT" <<'INNER'
set -e
export PATH="${PREFIX:-/data/data/com.termux/files/usr}/bin:$PATH"
export COREPACK_ENABLE_STRICT=0
export DEBIAN_FRONTEND=noninteractive
export PNPM_HOME="$HOME/.local/share/pnpm"
export ADDON_CACHE_DIR="/builder-cache/addon"
export SHARP_CACHE_DIR="/builder-cache/sharp"
export PNPM_STORE_DIR="/builder-cache/pnpm-store"
MIRROR="${TERMUX_MIRROR:-https://packages.termux.dev}"
printf 'deb %s/apt/termux-main stable main\n' "$MIRROR" > "$PREFIX/etc/apt/sources.list"
mkdir -p "$PREFIX/etc/apt/sources.list.d"
mv "$PREFIX/etc/apt/sources.list.d" "$PREFIX/etc/apt/sources.list.d.off" 2>/dev/null || true
mkdir -p "$PREFIX/etc/apt/sources.list.d"
export TERMUX_PKG_NO_MIRROR_SELECT=1
mkdir -p "$PREFIX/etc/apt/apt.conf.d" /builder-cache/apt/partial
cat > "$PREFIX/etc/apt/apt.conf.d/99ci-noninteractive" <<'APTCONF'
Dpkg::Options { "--force-confdef"; "--force-confold"; };
APT::Get::Assume-Yes "true";
APT::Get::allow-downgrades "true";
Dir::Cache::archives "/builder-cache/apt";
APTCONF

echo "== 容器 =="
uname -m
id
echo "PREFIX=$PREFIX HOME=$HOME"
. /builder/dist/.ci-vars
echo "TAG=$TAG VER=$VER"
df -h / | tail -2

pkg update -y </dev/null
if [ "${TERMUX_FULL_UPGRADE:-0}" = "1" ]; then
  pkg upgrade -y </dev/null || apt full-upgrade -y </dev/null || true
fi
pkg install -y </dev/null nodejs-lts git python clang make cmake pkg-config libvips libicu dpkg tar xz-utils coreutils ca-certificates binutils
node -v

npm i -g pnpm@11.28.5 node-gyp --silent || true
GYP="$PREFIX/lib/node_modules/npm/node_modules/node-gyp/bin/node-gyp.js"
if [ -f "$GYP" ]; then chmod +x "$GYP"; ln -sf "$GYP" "$PREFIX/bin/node-gyp"; fi
PNPM_JS="$(npm root -g)/pnpm/bin/pnpm.cjs"
mkdir -p "$PREFIX/tmp"
LAUNCH_TMP="$PREFIX/tmp/pnpm-launch.$$"
cat > "$LAUNCH_TMP" <<LAUNCH
#!$PREFIX/bin/bash
exec "$PREFIX/bin/node" "$PNPM_JS" "\$@"
LAUNCH
chmod +x "$LAUNCH_TMP"
mv -f "$LAUNCH_TMP" "$PREFIX/bin/pnpm"
pnpm -v

echo "== 拉源码 =="
SRC="$PREFIX/tmp/dsh"
rm -rf "$SRC"
git clone --depth 1 -b "$TAG" https://github.com/deepseek-ai/deepseek-harness.git "$SRC"

echo "== 打补丁 =="
cd /builder
bash scripts/apply-all-patches.sh --repo "$SRC" --force --tolerant

echo "== 依赖 =="
cd "$SRC"
printf 'pm-on-fail=ignore\nmanage-package-manager-versions=false\npackage-import-method=copy\nstore-dir=/builder-cache/pnpm-store\n' > "$HOME/.npmrc"
pnpm install --frozen-lockfile --ignore-scripts --prefer-offline || pnpm install --frozen-lockfile --ignore-scripts || pnpm install --no-frozen-lockfile --ignore-scripts

echo "== 原生模块（并行编译；跳过仅 Windows 使用的 koffi） =="
CPUS=$(nproc 2>/dev/null || echo 2)
AVAIL_MB=$(awk '/MemAvailable:/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 4096)
echo "CPU=${CPUS} AVAIL_MB=${AVAIL_MB}"

PTY=$(find node_modules/.pnpm -maxdepth 4 -type d -name node-pty -path '*node-pty@*' | head -1)
PIDS=""
if [ -n "$PTY" ]; then
  (cd "$PTY" && (node scripts/prebuild.js || node-gyp rebuild --jobs="$CPUS")) > /builder/logs/native-pty.log 2>&1 &
  PIDS="$PIDS $!:node-pty"
fi
DSH_REPO="$SRC" bash /builder/scripts/build-addon.sh > /builder/logs/native-addon.log 2>&1 &
PIDS="$PIDS $!:addon"
DSH_REPO="$SRC" SHARP_JOBS="$CPUS" bash /builder/scripts/sharp-setup.sh build > /builder/logs/native-sharp.log 2>&1 &
PIDS="$PIDS $!:sharp"

NATIVE_FAIL=0
for item in $PIDS; do
  pid="${item%%:*}"
  label="${item#*:}"
  if wait "$pid"; then
    echo "  ok  $label"
  else
    echo "  !!  $label 构建失败"
    [ "$label" != "node-pty" ] && NATIVE_FAIL=1
  fi
  tail -15 "/builder/logs/native-${label}.log" 2>/dev/null || true
done
[ "$NATIVE_FAIL" -eq 0 ] || exit 1

echo "== 编译（DSH_BUILD_NO_CHECK=1 DSH_SKIP_DESKTOP=1） =="
for v in $(ls -d node_modules/.pnpm/rolldown@* 2>/dev/null | sed 's|.*/rolldown@||'); do
  BIND="node_modules/.pnpm/@rolldown+binding-android-arm64@$v/node_modules/@rolldown/binding-android-arm64"
  DST="node_modules/.pnpm/rolldown@$v/node_modules/@rolldown/binding-android-arm64"
  mkdir -p "$(dirname "$DST")"
  rm -rf "$DST"
  if [ -d "$BIND" ]; then
    cp -a "$BIND" "$DST"
    echo "对齐 rolldown@$v -> 本地绑定 $v"
  else
    mkdir -p "$DST"
    if curl -fsSL "https://registry.npmjs.org/@rolldown/binding-android-arm64/-/binding-android-arm64-$v.tgz" | tar -xzf - --strip-components=1 -C "$DST"; then
      echo "下载 rolldown@$v -> 绑定 $v"
    else
      echo "跳过 rolldown@$v（无 $v 绑定）"
      rm -rf "$DST"
    fi
  fi
done

find node_modules -xtype l -delete 2>/dev/null || true
for d in node_modules/.pnpm/@rolldown+binding-android-arm64@*; do
  [ -d "$d/node_modules/@rolldown/binding-android-arm64" ] || rm -rf "$d"
done

fix_shim() {
  sed -i "1s|^#!/bin/sh$|#!$PREFIX/bin/sh|; 1s|^#!/bin/bash$|#!$PREFIX/bin/bash|; 1s|^#!/usr/bin/env node$|#!$PREFIX/bin/node|; 1s|^#!/usr/bin/env bash$|#!$PREFIX/bin/bash|; 1s|^#!/usr/bin/env sh$|#!$PREFIX/bin/sh|" "$1"
}
for f in node_modules/.bin/*; do [ -f "$f" ] && fix_shim "$f"; done
find node_modules -type d -name .bin 2>/dev/null | while read -r d; do
  for f in "$d"/*; do [ -f "$f" ] && fix_shim "$f"; done
done
for f in node_modules/.bin/*; do
  b=$(basename "$f")
  [ "$b" = "vite" ] && continue
  [ -e "$PREFIX/bin/$b" ] || ln -s "$PWD/$f" "$PREFIX/bin/$b"
done

V6=$(ls -d node_modules/.pnpm/vite@6.4.3*/node_modules/vite 2>/dev/null | head -1)
if [ -n "$V6" ]; then
  mkdir -p apps/web/node_modules/.bin
  rm -f apps/web/node_modules/.bin/vite
  cat > apps/web/node_modules/.bin/vite <<VITE_EOF
#!$PREFIX/bin/sh
exec "$PREFIX/bin/node" "$PWD/$V6/bin/vite.js" "\$@"
VITE_EOF
  chmod +x apps/web/node_modules/.bin/vite
fi

if [ -z "${DSH_TYPESCRIPT_COMPILER:-}" ]; then
  TSRS_PKG=$(ls -d node_modules/.pnpm/tsrs@*/node_modules/tsrs/package.json 2>/dev/null | head -1)
  if [ -n "$TSRS_PKG" ]; then
    TSRS_VER=$(node -p "require('./$TSRS_PKG').version" 2>/dev/null || true)
    TSRS_BIN="/builder-cache/tsrs/tsrs-${TSRS_VER}-linux-arm64-musl"
    if [ -n "$TSRS_VER" ] && [ ! -x "$TSRS_BIN" ]; then
      mkdir -p /builder-cache/tsrs
      TSRS_TMP=$(mktemp -d "$PREFIX/tmp/tsrs-XXXXXX")
      if curl -fsSL "https://registry.npmjs.org/@tsrs/linux-arm64-musl/-/linux-arm64-musl-${TSRS_VER}.tgz" | tar -xzf - -C "$TSRS_TMP" 2>/dev/null; then
        FOUND_TSRS=$(find "$TSRS_TMP" -type f \( -name tsrs -o -name 'tsrs-*' \) | head -1)
        if [ -n "$FOUND_TSRS" ]; then
          cp -f "$FOUND_TSRS" "$TSRS_BIN" && chmod +x "$TSRS_BIN"
        fi
      fi
      rm -rf "$TSRS_TMP"
    fi
    if [ -x "$TSRS_BIN" ] && "$TSRS_BIN" --version >/dev/null 2>&1; then
      export DSH_TYPESCRIPT_COMPILER=tsrs TSRS_BINARY="$TSRS_BIN"
      echo "TypeScript 编译器: tsrs $TSRS_VER (linux-arm64-musl: $TSRS_BIN)"
    else
      export DSH_TYPESCRIPT_COMPILER=typescript6
      echo "TypeScript 编译器: typescript6 (tsrs 不可用，自动回退)"
    fi
  fi
fi

GATE_CONC=$(( AVAIL_MB / 3072 ))
[ "$GATE_CONC" -lt 1 ] && GATE_CONC=1
[ "$GATE_CONC" -gt "$CPUS" ] && GATE_CONC="$CPUS"
[ "$GATE_CONC" -gt 4 ] && GATE_CONC=4
HEAP_MB=$(( AVAIL_MB * 60 / 100 ))
[ "$HEAP_MB" -lt 2048 ] && HEAP_MB=2048
[ "$HEAP_MB" -gt 6144 ] && HEAP_MB=6144
echo "构建参数: DSH_GATE_CONCURRENCY=$GATE_CONC NODE_HEAP=${HEAP_MB}MB COMPILER=${DSH_TYPESCRIPT_COMPILER:-auto}"

PATH="$PWD/apps/web/node_modules/.bin:$PATH" \
  DSH_GATE_CONCURRENCY="$GATE_CONC" \
  DSH_BUILD_NO_CHECK="${DSH_BUILD_NO_CHECK:-1}" \
  DSH_SKIP_DESKTOP="${DSH_SKIP_DESKTOP:-1}" \
  NODE_OPTIONS="--max-old-space-size=${HEAP_MB}" \
  pnpm run build:artifacts --profile official

echo "== 打包 =="
REPO="$SRC" WORK=/builder/dist bash /builder/scripts/build-all.sh --skip-install --only=deb --version="$VER"

echo "== 清理容器临时源码 =="
rm -rf "$SRC"
ls -lh /builder/dist
INNER

docker run --rm \
  -v "$ROOT:/builder" \
  -v "$CACHE_DIR:/builder-cache" \
  -w /builder \
  "$IMAGE" bash /builder/.ci-inner.sh </dev/null

ls -lh "$ROOT/dist"/*.deb
