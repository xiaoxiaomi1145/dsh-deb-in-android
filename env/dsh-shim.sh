#!/data/data/com.termux/files/usr/bin/sh
if [ -z "${DSH_HOME:-}" ]; then
  _dsh_shim_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
  for _dsh_rel in "$_dsh_shim_dir/.dsh" "$_dsh_shim_dir/../.dsh" "$_dsh_shim_dir/../../.dsh"; do
    if [ -d "$_dsh_rel" ]; then DSH_HOME=$(CDPATH= cd -- "$_dsh_rel" && pwd); export DSH_HOME; break; fi
  done
  unset _dsh_shim_dir _dsh_rel
fi

export PATH="$HOME/.local/bin:$PATH"
case " ${NODE_OPTIONS:-} " in
  *" --max-old-space-size="*) ;;
  *) export NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--max-old-space-size=4096" ;;
esac
case " ${NODE_OPTIONS:-} " in
  *" --max-semi-space-size="*) ;;
  *) export NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--max-semi-space-size=16" ;;
esac
export NODE_COMPILE_CACHE="${NODE_COMPILE_CACHE:-$HOME/.cache/dsh-compile}"
export DSH_TELEMETRY_DISABLED="${DSH_TELEMETRY_DISABLED-1}"
export NARB_BACKEND="${NARB_BACKEND-napi}"
export NARB_DISABLE_NATIVE_CACHE="${NARB_DISABLE_NATIVE_CACHE-1}"
export NARB_DISABLE_OPTIONAL_PACKAGE="${NARB_DISABLE_OPTIONAL_PACKAGE-1}"
export UV_THREADPOOL_SIZE="${UV_THREADPOOL_SIZE-8}"

PROJECT_DIR="${DSH_PROJECT_DIR:-$HOME/deepseek-harness}"
[ -d "$PROJECT_DIR" ] || { echo "dsh: 项目目录不存在: $PROJECT_DIR" >&2; exit 1; }

if [ "${DSH_USE_SOURCE:-0}" != "1" ] && [ -f "$PROJECT_DIR/apps/cli/lib/bin.js" ]; then
  exec node "$PROJECT_DIR/apps/cli/lib/bin.js" "$@"
fi
cd "$PROJECT_DIR" || exit 1
exec ./node_modules/.bin/tsx apps/cli/src/bin.ts "$@"
