#!/data/data/com.termux/files/usr/bin/bash
set -uo pipefail

REPO="${REPO:-$HOME/deepseek-harness}"
B="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
export WORK="${WORK:-$B/dist}"
LOGDIR="$B/logs"
mkdir -p "$LOGDIR"
LOG="$LOGDIR/build-all-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

SKIP_INSTALL=0
ONLY_DEB=0
DO_VERIFY=0
LAUNCHER_MODE="${LAUNCHER_MODE:-A}"
VERSION=""
for arg in "$@"; do
  case "$arg" in
    --skip-install) SKIP_INSTALL=1 ;;
    --only=deb)     ONLY_DEB=1 ;;
    --verify)       DO_VERIFY=1 ;;
    --version=*)    VERSION="${arg#*=}" ;;
    -h|--help)
      echo "用法: build-all.sh [--skip-install] [--only=deb] [--verify] [--version=X]"
      echo "环境: REPO=仓库路径 LAUNCHER_MODE=A|B|C DSH_BUILD_NO_CHECK=1 DSH_SKIP_DESKTOP=1"
      exit 0 ;;
    *) echo "未知参数: $arg" >&2; exit 2 ;;
  esac
done

STEP="preflight"
on_err() {
  rc=$?
  echo
  echo "############ 失败 ############"
  echo "步骤 : $STEP (exit=$rc)"
  echo "日志 : $LOG"
  echo "常见原因: 内存不足(需要 ~2GB 空闲)、pnpm 网络超时、磁盘满"
  exit "$rc"
}
trap on_err ERR

hr() { echo; echo "===== [$1] $(date +%H:%M:%S) ====="; }
ts() { date +%s%N; }

STEP="preflight"
hr "0. 环境检查"
echo "repo      : $REPO"
echo "node      : $(node -v 2>&1) ($(command -v node))"
echo "pnpm      : $(pnpm --version 2>&1) ($(command -v pnpm))"
echo "launcher  : $LAUNCHER_MODE"
free -m | sed -n '1,2p'
df -h "$HOME" | tail -1
AVAIL_MB=$(free -m | awk '/^Mem:/{print $7}')
if [ "${AVAIL_MB:-0}" -lt 1200 ]; then
  echo "!! 警告: 可用内存只有 ${AVAIL_MB}MB，构建可能 OOM。建议先停掉占用大的进程。"
  sleep 5
fi
[ -d "$REPO" ] || { echo "仓库不存在: $REPO"; exit 1; }
cd "$REPO"

STEP="install"
if [ "$ONLY_DEB" = "0" ] && [ "$SKIP_INSTALL" = "0" ]; then
  hr "1. pnpm install --frozen-lockfile --prefer-offline"
  s=$(ts); pnpm install --frozen-lockfile --prefer-offline || pnpm install --frozen-lockfile; e=$(ts)
  echo "install 用时 $(( (e-s)/1000000 ))ms"
else
  echo "== 跳过 install =="
fi

STEP="native"
if [ "$ONLY_DEB" = "0" ] && [ "$SKIP_INSTALL" = "0" ]; then
  hr "1b. 原生模块 addon + sharp（并行）"
  DSH_REPO="$REPO" bash "$B/scripts/build-addon.sh" > "$LOGDIR/addon.log" 2>&1 &
  PID_ADDON=$!
  DSH_REPO="$REPO" bash "$B/scripts/sharp-setup.sh" build > "$LOGDIR/sharp.log" 2>&1 &
  PID_SHARP=$!
  RC_ADDON=0; wait "$PID_ADDON" || RC_ADDON=$?
  RC_SHARP=0; wait "$PID_SHARP" || RC_SHARP=$?
  cat "$LOGDIR/addon.log" "$LOGDIR/sharp.log"
  [ "$RC_ADDON" -eq 0 ] || { echo "addon 编译失败"; exit 1; }
  [ "$RC_SHARP" -eq 0 ] || { echo "sharp 编译失败"; exit 1; }
else
  echo "== 跳过原生模块 =="
fi

STEP="build:artifacts"
if [ "$ONLY_DEB" = "0" ]; then
  CPUS=$(nproc 2>/dev/null || echo 2)
  GATE_CONC="${DSH_GATE_CONCURRENCY:-$(( ${AVAIL_MB:-2048} / 2500 ))}"
  [ "$GATE_CONC" -lt 1 ] && GATE_CONC=1
  [ "$GATE_CONC" -gt "$CPUS" ] && GATE_CONC="$CPUS"
  [ "$GATE_CONC" -gt 4 ] && GATE_CONC=4
  HEAP_MB=$(( ${AVAIL_MB:-2048} * 65 / 100 ))
  [ "$HEAP_MB" -lt 2048 ] && HEAP_MB=2048
  [ "$HEAP_MB" -gt 6144 ] && HEAP_MB=6144
  if [ -z "${DSH_TYPESCRIPT_COMPILER:-}" ]; then
    TSRS_PKG=$(ls -d node_modules/.pnpm/tsrs@*/node_modules/tsrs/package.json 2>/dev/null | head -1)
    if [ -n "$TSRS_PKG" ]; then
      TSRS_VER=$(node -p "require('./$TSRS_PKG').version" 2>/dev/null || true)
      TSRS_CACHE="${TSRS_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/dsh-builder/tsrs}"
      TSRS_BIN="$TSRS_CACHE/tsrs-${TSRS_VER}-linux-arm64-musl"
      if [ -n "$TSRS_VER" ] && [ ! -x "$TSRS_BIN" ]; then
        mkdir -p "$TSRS_CACHE"
        TSRS_TMP=$(mktemp -d "${TMPDIR:-/tmp}/tsrs-XXXXXX")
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
        echo "TypeScript 编译器: tsrs $TSRS_VER (linux-arm64-musl)"
      else
        export DSH_TYPESCRIPT_COMPILER=typescript6
        echo "TypeScript 编译器: typescript6 (tsrs 回退)"
      fi
    fi
  fi
  hr "2. build:artifacts --profile official (CONC=$GATE_CONC, heap=${HEAP_MB}MB, compiler=${DSH_TYPESCRIPT_COMPILER:-auto}, noCheck=${DSH_BUILD_NO_CHECK:-1}, skipDesktop=${DSH_SKIP_DESKTOP:-1})"
  s=$(ts)
  DSH_GATE_CONCURRENCY="$GATE_CONC" \
    DSH_BUILD_NO_CHECK="${DSH_BUILD_NO_CHECK:-1}" \
    DSH_SKIP_DESKTOP="${DSH_SKIP_DESKTOP:-1}" \
    NODE_OPTIONS="--max-old-space-size=${HEAP_MB}" \
    pnpm run build:artifacts --profile official
  e=$(ts)
  echo "build 用时 $(( (e-s)/1000000 ))ms"
else
  echo "== 跳过构建 =="
fi

STEP="version"
if [ -z "$VERSION" ]; then
  VERSION=$(node -p "require('$REPO/package.json').version")
fi
echo "版本: $VERSION"

STEP="deb"
hr "3. 打包 .deb (LAUNCHER_MODE=$LAUNCHER_MODE)"
s=$(ts)
REPO="$REPO" LAUNCHER_MODE="$LAUNCHER_MODE" bash "$B/scripts/make-dsh-deb.sh" "$VERSION"
e=$(ts)
DEB="$WORK/dsh_${VERSION}_aarch64.deb"
[ -f "$DEB" ] || { echo "没找到产物: $DEB"; exit 1; }
echo "打包用时 $(( (e-s)/1000000 ))ms"

STEP="inspect"
hr "4. 产物检查"
ls -lh "$DEB"
echo "-- control --"
dpkg-deb -f "$DEB" Package Version Architecture Installed-Size Depends 2>&1
echo "-- launcher --"
dpkg-deb -c "$DEB" 2>/dev/null | grep -E 'usr/bin/(dsh|dsh-bundle)$'
echo "-- 包内文件数 --"
dpkg-deb -c "$DEB" 2>/dev/null | wc -l

if [ "$DO_VERIFY" = "1" ]; then
  STEP="verify"
  hr "5. 安装验证（会 apt install 再卸载）"
  SHIM_BACKUP=$(ls -t "$B"/dsh-shim-backup-* 2>/dev/null | head -1)
  [ -n "$SHIM_BACKUP" ] || { echo "没有 shim 备份，跳过 verify"; SHIM_BACKUP=/dev/null; }
  bash "$B/scripts/verify-dsh-deb.sh" "$DEB" "$SHIM_BACKUP"
fi

hr "完成"
echo "deb    : $DEB"
echo "大小   : $(du -h "$DEB" | cut -f1)"
echo "日志   : $LOG"
echo
echo "安装:  apt install -y $DEB"
echo "卸载:  apt remove -y dsh"
