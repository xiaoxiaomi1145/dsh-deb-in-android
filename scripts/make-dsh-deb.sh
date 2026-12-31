#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail

SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
REPO="${REPO:-/data/data/com.termux/files/home/deepseek-harness}"
DEFAULT_VERSION=$(node -e "console.log(JSON.parse(require('fs').readFileSync(process.argv[1],'utf8')).version)" "$REPO/apps/cli/package.json" 2>/dev/null || echo "0.4.0-alpha.1")
VERSION="${1:-$DEFAULT_VERSION}"
ARCH="aarch64"
WORK="${WORK:-$(CDPATH= cd -- "$SELF_DIR/.." && pwd)/dist}"
PKG="$WORK/pkg"
PAYLOAD_REL="data/data/com.termux/files/usr/lib/dsh"
LAUNCHER_MODE="${LAUNCHER_MODE:-A}"
case "$LAUNCHER_MODE" in
  A) LAUNCHER_REL="data/data/com.termux/files/usr/bin/dsh";        EXTRA_LAUNCHER_REL="" ;;
  B) LAUNCHER_REL="data/data/com.termux/files/usr/bin/dsh-bundle"; EXTRA_LAUNCHER_REL="" ;;
  C) LAUNCHER_REL="data/data/com.termux/files/usr/bin/dsh";        EXTRA_LAUNCHER_REL="data/data/com.termux/files/usr/bin/dsh-bundle" ;;
  *) echo "LAUNCHER_MODE 只能是 A / B / C（当前: $LAUNCHER_MODE）" >&2; exit 2 ;;
esac
OUT="$WORK/dsh_${VERSION}_${ARCH}.deb"

echo "== 清理旧的 staging =="
rm -rf "$PKG" "$OUT"
mkdir -p "$PKG/DEBIAN" "$PKG/$PAYLOAD_REL" "$PKG/$(dirname "$LAUNCHER_REL")"

echo "== 复制仓库（先跳过明显无关目录，加速拷贝） =="
tar -C "$REPO" --hard-dereference \
  --exclude='./.git' \
  --exclude='./.pnpm-store' \
  --exclude='./apps/cli/lib-bundle' \
  --exclude='./apps/cli/tsdown.bundle.config.ts' \
  --exclude='./.v4fix-tmp' \
  --exclude='./_repair' \
  --exclude='*.bak' \
  --exclude='*.bak2' \
  --exclude='*.bak3' \
  --exclude='*.dshpurge.bak' \
  --exclude='./rg-output.txt' \
  --exclude='./node_modules/.cache' \
  --exclude='./.agents' \
  --exclude='./docs' \
  --exclude='./scripts' \
  --exclude='./snapshots' \
  --exclude='./benchmarks' \
  --exclude='./website' \
  --exclude='./python' \
  --exclude='./.github' \
  --exclude='./apps/desktop' \
  --exclude='./apps/desktop-host' \
  --exclude='*.tsbuildinfo' \
  --exclude='*.spec.ts' \
  --exclude='*.spec.tsx' \
  --exclude='*.spec.mjs' \
  --exclude='*.test.ts' \
  --exclude='*.test.tsx' \
  --exclude='*/tests' \
  --exclude='*.map' \
  --exclude='./node_modules/.pnpm/typescript@*' \
  --exclude='./node_modules/.pnpm/typescript7@*' \
  --exclude='./node_modules/.pnpm/@typescript+native-preview*' \
  --exclude='./node_modules/.pnpm/tsrs@*' \
  --exclude='./node_modules/.pnpm/@tsrs+*' \
  --exclude='./node_modules/.pnpm/vitest@*' \
  --exclude='./node_modules/.pnpm/@vitest+*' \
  --exclude='./node_modules/.pnpm/vite@*' \
  --exclude='./node_modules/.pnpm/@vitejs+*' \
  --exclude='./node_modules/.pnpm/esbuild@*' \
  --exclude='./node_modules/.pnpm/@esbuild+*' \
  --exclude='./node_modules/.pnpm/mermaid@*' \
  --exclude='./node_modules/.pnpm/@mermaid-js+*' \
  --exclude='./node_modules/.pnpm/chrome-devtools-frontend@*' \
  --exclude='./node_modules/.pnpm/playwright@*' \
  --exclude='./node_modules/.pnpm/playwright-core@*' \
  --exclude='./node_modules/.pnpm/electron-winstaller@*' \
  --exclude='./node_modules/.pnpm/electron@*' \
  --exclude='./node_modules/.pnpm/electron-builder@*' \
  --exclude='./node_modules/.pnpm/app-builder-bin@*' \
  --exclude='./node_modules/.pnpm/@rolldown+*' \
  --exclude='./node_modules/.pnpm/rolldown@*' \
  --exclude='./node_modules/.pnpm/tsdown@*' \
  --exclude='./node_modules/.pnpm/happy-dom@*' \
  --exclude='./node_modules/.pnpm/jsdom@*' \
  --exclude='./node_modules/.pnpm/@oxlint+*' \
  --exclude='./node_modules/.pnpm/oxlint@*' \
  --exclude='./node_modules/.pnpm/jscpd@*' \
  --exclude='./node_modules/.pnpm/pnpm@*' \
  --exclude='./node_modules/.pnpm/@types+*' \
  --exclude='./node_modules/.pnpm/typedoc@*' \
  --exclude='./node_modules/.pnpm/lefthook@*' \
  --exclude='./node_modules/.pnpm/lightningcss@*' \
  --exclude='./node_modules/.pnpm/tailwindcss@*' \
  --exclude='./node_modules/.pnpm/@tailwindcss+*' \
  --exclude='./node_modules/.pnpm/node-gyp@*' \
  --exclude='./node_modules/.pnpm/tsx@*' \
  -cf - . | tar -C "$PKG/$PAYLOAD_REL" -xf -

echo "== 按运行时依赖闭包精简产物 =="
node "$SELF_DIR/prune-deb-payload.mjs" "$PKG/$PAYLOAD_REL"

echo "== 写入 launcher =="
cat > "$PKG/$LAUNCHER_REL" <<'LAUNCHER'
#!/data/data/com.termux/files/usr/bin/sh
if [ -z "${DSH_HOME:-}" ]; then
  _dsh_shim_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
  for _dsh_rel in "$_dsh_shim_dir/.dsh" "$_dsh_shim_dir/../.dsh" "$_dsh_shim_dir/../../.dsh"; do
    if [ -d "$_dsh_rel" ]; then DSH_HOME=$(CDPATH= cd -- "$_dsh_rel" && pwd); export DSH_HOME; break; fi
  done
  unset _dsh_shim_dir _dsh_rel
fi
case " ${NODE_OPTIONS:-} " in
  *" --max-old-space-size="*) ;;
  *) export NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--max-old-space-size=4096" ;;
esac
case " ${NODE_OPTIONS:-} " in
  *" --max-semi-space-size="*) ;;
  *) export NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--max-semi-space-size=16" ;;
esac
export NODE_COMPILE_CACHE="${NODE_COMPILE_CACHE:-${HOME}/.cache/dsh-compile}"
export DSH_TELEMETRY_DISABLED="${DSH_TELEMETRY_DISABLED-1}"
export NARB_BACKEND="${NARB_BACKEND-napi}"
export NARB_DISABLE_NATIVE_CACHE="${NARB_DISABLE_NATIVE_CACHE-1}"
export NARB_DISABLE_OPTIONAL_PACKAGE="${NARB_DISABLE_OPTIONAL_PACKAGE-1}"
export UV_THREADPOOL_SIZE="${UV_THREADPOOL_SIZE-8}"
DSH_ROOT="/data/data/com.termux/files/usr/lib/dsh"
exec node "$DSH_ROOT/apps/cli/lib/bin.js" "$@"
LAUNCHER
chmod 755 "$PKG/$LAUNCHER_REL"
if [ -n "$EXTRA_LAUNCHER_REL" ]; then
  cp "$PKG/$LAUNCHER_REL" "$PKG/$EXTRA_LAUNCHER_REL"
  chmod 755 "$PKG/$EXTRA_LAUNCHER_REL"
  echo "== launcher: 同时安装 /usr/bin/dsh 与 /usr/bin/dsh-bundle =="
else
  echo "== launcher: 仅安装 /usr/bin/$(basename "$LAUNCHER_REL") =="
fi

echo "== 写入 control =="
INSTALLED_KB=$(du -sk "$PKG/$PAYLOAD_REL" | awk '{print $1}')
cat > "$PKG/DEBIAN/control" <<CONTROL
Package: dsh
Version: $VERSION
Architecture: $ARCH
Installed-Size: $INSTALLED_KB
Maintainer: Termux local build <dsh@localhost>
Section: utils
Priority: optional
Depends: nodejs-lts | nodejs, bash
Recommends: libvips (>= 8.18.7), libc++, ripgrep
Description: DeepSeek Harness (dsh) runtime bundle for Termux aarch64
 Self-contained dsh distribution for Termux aarch64: ships the pruned compiled
 deepseek-harness runtime closure with Android native modules, startup/IO
 optimizations, and a /usr/bin/dsh launcher. Node is the only hard requirement
 (nodejs-lts or nodejs); image processing uses system libvips (>= 8.18.7) and
 search uses system ripgrep when installed.
CONTROL
chmod 755 "$PKG/DEBIAN"
chmod 644 "$PKG/DEBIAN/control"

echo "== staging 冒烟测试（精简后编译产物 + 原生模块 + web 全量激活） =="
(
  SMOKE_HOME=$(mktemp -d /tmp/dsh-smoke-XXXXXX 2>/dev/null || mktemp -d "$WORK/dsh-smoke-XXXXXX")
  trap 'rm -rf "$SMOKE_HOME"' EXIT
  cd "$SMOKE_HOME"
  export DSH_HOME="$SMOKE_HOME/home"
  export DSH_TELEMETRY_DISABLED=1
  export NARB_BACKEND=napi
  export NARB_DISABLE_NATIVE_CACHE=1
  export NARB_DISABLE_OPTIONAL_PACKAGE=1

  echo "  [1/3] CLI --version"
  timeout 60 node "$PKG/$PAYLOAD_REL/apps/cli/lib/bin.js" --version

  echo "  [2/3] 原生模块加载 (@deepseek-ai/node-addon-system/flock)"
  SMOKE_PAYLOAD="$PKG/$PAYLOAD_REL" SMOKE_DIR="$SMOKE_HOME" timeout 30 node --input-type=module -e '
    import { createRequire } from "node:module";
    import { openSync, closeSync, unlinkSync } from "node:fs";
    import { join } from "node:path";
    import { pathToFileURL } from "node:url";
    const base = join(process.env.SMOKE_PAYLOAD, "packages/session/session-persistence-jsonl/lib/index.js");
    const req = createRequire(base);
    const entryPkg = req.resolve("@deepseek-ai/node-addon-system/package.json");
    const flockMod = await import(pathToFileURL(entryPkg.replace(/package\.json$/, "lib/flock.js")).href);
    const lockFile = join(process.env.SMOKE_DIR, "flock.test");
    const fd = openSync(lockFile, "w");
    try {
      await flockMod.tryLockExclusive(fd);
    } finally {
      closeSync(fd);
      unlinkSync(lockFile);
    }
    console.log("flock ok:", entryPkg);
  '

  echo "  [3/3] web profile 全量插件激活检查"
  BOOT_LOG="$SMOKE_HOME/boot.log"
  timeout 60 node "$PKG/$PAYLOAD_REL/apps/cli/lib/bin.js" web --help >"$BOOT_LOG" 2>&1 || {
    echo "!! dsh web --help 启动失败:"
    cat "$BOOT_LOG"
    exit 1
  }
  if grep -Eq 'did not activate|failed to import|ERR_MODULE_NOT_FOUND|startup failed' "$BOOT_LOG"; then
    echo "!! 检测到插件未激活或模块缺失:"
    cat "$BOOT_LOG"
    exit 1
  fi
  echo "  [3/3] web profile 激活通过（0 告警）"
) || {
  echo "!! staging 冒烟测试失败，终止打包"; exit 1; }

echo "== 打包 =="
DPKG_ARGS=(--build --root-owner-group)
COMPRESS="${DEB_COMPRESS:-xz}"
COMPRESS_LEVEL="${DEB_COMPRESS_LEVEL:-6}"
DPKG_ARGS+=(-Z"$COMPRESS" -z"$COMPRESS_LEVEL")
if dpkg-deb --help 2>&1 | grep -q -- '--threads-max'; then
  DPKG_ARGS+=(--threads-max=0)
fi
dpkg-deb "${DPKG_ARGS[@]}" "$PKG" "$OUT"

echo "== 结果 =="
ls -lh "$OUT"
du -sh "$PKG/$PAYLOAD_REL"
dpkg-deb -I "$OUT" | head -18

if [ "${KEEP_STAGING:-0}" != "1" ]; then
  rm -rf "$PKG"
fi
