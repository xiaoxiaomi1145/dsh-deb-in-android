#!/usr/bin/env bash
set -euo pipefail

REPO="${REPO:-/data/data/com.termux/files/home/deepseek-harness}"
OUT="${OUT:-$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/patches}"

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="$2"; shift 2 ;;
    --out)  OUT="$2";  shift 2 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

[ -e "$REPO/.git" ] || { echo "不是 git 仓库: $REPO" >&2; exit 1; }
mkdir -p "$OUT"
rm -f "$OUT"/*.patch

BASE_TAG="$(git -C "$REPO" describe --tags --always)"
BASE_COMMIT="$(git -C "$REPO" rev-parse HEAD)"

emit() { # emit <name> <desc> <paths...>
  local name="$1" desc="$2"; shift 2
  local file="$OUT/$name.patch"
  git -C "$REPO" diff --no-color --binary -- "$@" > "$file"
  if [ -s "$file" ]; then
    local n; n=$(grep -c '^diff --git' "$file")
    printf '  %-30s %2d 个文件  %6d 字节  %s\n' "$name" "$n" "$(stat -c%s "$file")" "$desc"
  else
    rm -f "$file"; printf '  %-30s (无改动，跳过)\n' "$name"
  fi
}

echo "仓库: $REPO"
echo "基线: $BASE_TAG ($BASE_COMMIT)"
echo "输出: $OUT"
echo

emit 01-plugin-manager-hang "dsh plugin 安装/卸载卡死修复" \
  apps/cli/src/plugin.ts \
  packages/boot/plugin-manager/src/operations.ts \
  packages/boot/plugin-manager/tests/operations.spec.ts

emit 02-telemetry-rows "遥测行默认禁用与 TMPDIR 兜底" \
  packages/boot/app-boot/src/profile-context.ts \
  packages/boot/app-boot/src/index.ts \
  packages/boot/app-boot/tests/app-boot.spec.ts \
  apps/cli/tests/telemetry-switch.spec.ts

emit 03-termux-fs "Termux 文件系统兼容（link 回退 / rg PATH 回退 / liveshare）" \
  packages/util/file-operations/src/index.ts \
  packages/fs/fs-local/tests/fsio.spec.ts \
  packages/util/ripgrep/src/index.ts \
  packages/fs/tool-fs-search/tests/rg-path.spec.ts \
  packages/fs/tool-fs-search/tests/tools.spec.ts \
  packages/experimental/liveshare/src/host/owner-host-claim.ts

emit 04-session-jsonl "会话持久化 Termux 兼容与读写加速（JSONL + SQLite）" \
  packages/session/session-persistence-jsonl/src/index.ts \
  packages/session/session-persistence-jsonl/src/generation.ts \
  packages/session/session-persistence-jsonl/src/zstd.ts \
  packages/session/session-persistence-sqlite/src/persistence.ts \
  packages/session/session-persistence-sqlite/src/cold.ts \
  packages/session/session-persistence-sqlite/src/sqlite.ts \
  packages/session/session-persistence-sqlite/src/row.ts \
  packages/session/session-persistence-sqlite/src/vacuum.ts

emit 05-native-android "native/system Android aarch64 构建与 flock（跳过 getReport 卡顿）" \
  native/system/packages/entry/src/flock.ts \
  native/system/packages/entry/src/index.ts \
  native/system/packages/linux-arm64/prebuilds.json \
  native/system/scripts/build.ts

emit 06-perf-misc "附件/JSON 存储 Termux 兼容、流式过滤与 lefthook 跳过" \
  packages/attachment/attachment-local/src/store.ts \
  packages/attachment/attachment-local/tests/file-store.spec.ts \
  packages/storage/storage-json/src/atomic.ts \
  packages/core/agent-loop/src/assistant-stream.ts \
  scripts/install-lefthook.mjs

emit 07-sharp-wasm32 "根依赖补 @img/sharp-wasm32（Android 无原生二进制时的回退）" \
  package.json

emit 08-lockfile "pnpm-lock.yaml" \
  pnpm-lock.yaml

emit 09-web-worker-context "apps/web 构建插件 getWatchFiles 兼容守卫" \
  apps/web/product-isolation.ts

emit 10-config-editor-composition "配置编辑器：每层配置只合并一次（N 次全量深拷贝 → 每层至多 1 次）" \
  packages/boot/config-editor/src/index.ts \
  packages/settings/settings/tests/configuration-inheritance.spec.ts

emit 12-mobile-startup-io-perf "手机端启动/静态资源/SQLite/检索加速、流式读取优化与快速构建开关" \
  packages/boot/app-boot/src/profile.ts \
  packages/boot/app-boot/src/profile-resolution/resolver.ts \
  apps/cli/src/profile-boot.ts \
  packages/fs/fs-local/src/fsio.ts \
  packages/host/frontend-static/src/index.ts \
  packages/session-search/session-search-sqlite/src/database.ts \
  packages/session-search/session-search-sqlite/src/text.ts \
  packages/session-search/session-search-sqlite/src/index.ts \
  packages/storage/storage-sqlite/src/schema.ts \
  packages/session-query/session-query-sqlite/src/schema.ts \
  scripts/build.ts \
  scripts/compile-referenced-projects.ts \
  tsdown.config.ts

{
  echo "base_tag=$BASE_TAG"
  echo "base_commit=$BASE_COMMIT"
  echo "generated=$(date -Iseconds)"
  echo "repo=$REPO"
  echo
  for f in "$OUT"/*.patch; do
    printf '%s  %s  %s\n' "$(sha256sum "$f" | cut -d' ' -f1)" "$(basename "$f")" "$(grep -c '^diff --git' "$f") files"
  done
} > "$OUT/MANIFEST.txt"

echo
echo "MANIFEST.txt 已写入；共 $(ls -1 "$OUT"/*.patch | wc -l) 个补丁。"
