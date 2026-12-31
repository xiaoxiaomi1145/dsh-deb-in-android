#!/usr/bin/env bash
set -euo pipefail

SELF=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/$(basename -- "$0")
TMP=$(mktemp -d "${TMPDIR:-${PREFIX:-/tmp}/tmp}/dsh-patches.XXXXXX" 2>/dev/null || mktemp -d "/tmp/dsh-patches.XXXXXX")
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT
mkdir -p "$TMP/scripts" "$TMP/patches/addon" "$TMP/env"
cat > "$TMP/scripts/apply-all-patches.sh" <<'DSH_EOF_1'
#!/usr/bin/env bash
set -uo pipefail

SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PATCH_DIR="$SELF_DIR/../patches"
REPO="${DSH_REPO:-$HOME/deepseek-harness}"
MODE=apply
WITH_ENV=0
WITH_SHIM=0
FORCE=0
TOLERANT=0
NONCRIT="${DSH_NONCRIT:-02 06 10 12}"
SKIP=""

die() { echo "错误: $*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)     REPO="${2:?}"; shift 2 ;;
    --check)    MODE=check; shift ;;
    --with-env) WITH_ENV=1; shift ;;
    --shim)     WITH_SHIM=1; shift ;;
    --force)    FORCE=1; shift ;;
    --tolerant) TOLERANT=1; shift ;;
    --skip)     SKIP=",$(echo "${2:?}" | tr ',' ' ' | tr ' ' ',')"; shift 2 ;;
    -h|--help)
      echo "用法: apply-all-patches.sh [--repo DIR] [--check] [--with-env] [--shim] [--skip 07,08] [--force] [--tolerant]"
      exit 0 ;;
    *)          die "未知参数: $1（--help 查看用法）" ;;
  esac
done

[ -e "$REPO/.git" ] || die "不是 git 仓库: $REPO"
[ -d "$PATCH_DIR" ] || die "找不到补丁目录: $PATCH_DIR"
command -v git >/dev/null || die "缺少 git"

MANIFEST="$PATCH_DIR/MANIFEST.txt"
BASE_TAG=""; BASE_COMMIT=""
if [ -f "$MANIFEST" ]; then
  BASE_TAG=$(sed -n 's/^base_tag=//p' "$MANIFEST")
  BASE_COMMIT=$(sed -n 's/^base_commit=//p' "$MANIFEST")
fi

CUR_COMMIT=$(git -C "$REPO" rev-parse HEAD 2>/dev/null) || die "无法读取 HEAD"
say "仓库  : $REPO"
say "当前  : $(git -C "$REPO" describe --tags --always 2>/dev/null || echo "$CUR_COMMIT")"
say "基线  : ${BASE_TAG:-未知} ${BASE_COMMIT:+(${BASE_COMMIT:0:12})}"
say "模式  : $([ "$MODE" = check ] && echo '仅校验' || echo '应用')"
say ""

if [ -n "$BASE_COMMIT" ] && [ "$CUR_COMMIT" != "$BASE_COMMIT" ]; then
  say "⚠ 当前 HEAD 与补丁基线不一致（补丁按上下文 3-way 合并，可能需要手工解冲突）"
  if [ "$FORCE" -ne 1 ]; then
    say "  确认要继续请加 --force；或先 checkout 到基线："
    say "    git -C \"$REPO\" checkout ${BASE_TAG:-$BASE_COMMIT}"
    exit 3
  fi
  say ""
fi

applied=0; skipped=0; failed=0; failed_list=""; degraded_list=""

absorbed() {
  local p="$1" f line total=0 hit=0
  [ -f "$p" ] || return 1
  while IFS= read -r f; do
    [ -f "$REPO/$f" ] || continue
    while IFS= read -r line; do
      [ ${#line} -ge 24 ] || continue
      total=$((total+1))
      grep -qF -- "$line" "$REPO/$f" 2>/dev/null && hit=$((hit+1))
    done < <(awk -v tgt="+++ b/$f" 'BEGIN{s=0} $0==tgt{s=1;next} /^\+\+\+ /{s=0} s&&/^\+/&&!/^\+\+\+/{print substr($0,2)}' "$p")
  done < <(sed -n 's|^+++ b/||p' "$p" | sort -u)
  [ "$total" -gt 0 ] && [ "$hit" -eq "$total" ]
}

if [ -n "$BASE_TAG" ] && [ -n "$BASE_COMMIT" ] && ! git -C "$REPO" cat-file -e "${BASE_COMMIT}^{commit}" 2>/dev/null; then
  say "补全基线对象（3-way 合并需要）：$BASE_TAG"
  if git -C "$REPO" fetch -q --depth 1 origin "+refs/tags/$BASE_TAG:refs/tags/$BASE_TAG" 2>/dev/null; then
    say "  ok  基线对象已就位"
  else
    say "  --  基线对象不可得（离线或标签缺失），将改用宽松方式应用"
  fi
  say ""
fi

if [ -n "$BASE_TAG" ]; then
  missing_blobs=$(for p in "$PATCH_DIR"/*.patch; do
    [ -e "$p" ] || continue
    sed -n 's/^index \([0-9a-f]*\)\.\.[0-9a-f]*.*/\1/p' "$p" | while read -r b; do
      case "$b" in 0000000*) continue ;; esac
      git -C "$REPO" cat-file -e "$b" 2>/dev/null || printf '.\n'
    done
  done | wc -l | tr -d ' ')
  if [ "${missing_blobs:-0}" -gt 0 ]; then
    say "补全缺失的基线 blob（3-way 需要，$missing_blobs 个）"
    git -C "$REPO" fetch -q --no-tags --depth 1 origin "+refs/tags/$BASE_TAG:refs/tags/$BASE_TAG" 2>/dev/null || true
    git -C "$REPO" fetch -q --no-tags --deepen=64 origin 2>/dev/null || true
    still=$(for p in "$PATCH_DIR"/*.patch; do
      [ -e "$p" ] || continue
      sed -n 's/^index \([0-9a-f]*\)\.\.[0-9a-f]*.*/\1/p' "$p" | while read -r b; do
        case "$b" in 0000000*) continue ;; esac
        git -C "$REPO" cat-file -e "$b" 2>/dev/null || printf '.\n'
      done
    done | wc -l | tr -d ' ')
    say "  $([ "${still:-0}" -eq 0 ] && echo 'ok  全部就位' || echo "--  仍缺 ${still} 个，改用宽松方式")"
    say ""
  fi
fi

TMP_BASE="${TMPDIR:-${PREFIX:+$PREFIX/tmp}}"
TMP_BASE="${TMP_BASE:-/tmp}"
E=$(mktemp "$TMP_BASE/dsh-patch.XXXXXX") || die "无法创建临时文件"
BAK=$(mktemp -d "$TMP_BASE/dsh-bak.XXXXXX") || die "无法创建备份目录"

patch_files() { sed -n 's|^diff --git a/.* b/||p' "$1"; }

snapshot() {
  local p="$1" out="$2" f
  rm -rf "$out"; mkdir -p "$out"
  patch_files "$p" | while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ -f "$REPO/$f" ]; then
      mkdir -p "$out/$(dirname "$f")"
      cp -p "$REPO/$f" "$out/$f"
    else
      mkdir -p "$out/$(dirname "$f")"
      : > "$out/$f.absent"
    fi
  done
}

restore() {
  local p="$1" bak="$2" f
  patch_files "$p" | while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ -f "$bak/$f" ]; then cp -p "$bak/$f" "$REPO/$f"; else rm -f "$REPO/$f"; fi
    rm -f "$REPO/$f.rej" "$REPO/$f.orig"
  done
  git -C "$REPO" reset -q 2>/dev/null || true
}

verify() {
  local unmerged
  unmerged=$(git -C "$REPO" diff --name-only --diff-filter=U 2>/dev/null)
  [ -z "$unmerged" ] || return 1
  command -v python3 >/dev/null 2>&1 || return 0
  python3 "$SELF_DIR/verify-patch.py" --repo "$REPO" --patch "$1" >"$E" 2>&1
}

try_level() {
  local lvl="$1" p="$2" unmerged rc
  case "$lvl" in
    1)
      git -C "$REPO" apply --3way "$p" >"$E" 2>&1
      rc=$?
      unmerged=$(git -C "$REPO" diff --name-only --diff-filter=U 2>/dev/null)
      if [ -n "$unmerged" ]; then
        if command -v python3 >/dev/null 2>&1 && python3 "$SELF_DIR/auto-merge.py" --repo "$REPO" >>"$E" 2>&1; then
          return 0
        fi
        return 1
      fi
      [ "$rc" -eq 0 ] && return 0
      return 1 ;;
    2) git -C "$REPO" apply -C1 --recount --ignore-whitespace "$p" >"$E" 2>&1 ;;
    3) ( cd "$REPO" && patch -p1 --forward --batch --fuzz=3 --no-backup-if-mismatch < "$p" >"$E" 2>&1 ) ;;
    4) python3 "$SELF_DIR/apply-fallback.py" --repo "$REPO" --group "$(basename "$p" .patch)" --patch "$p" >"$E" 2>&1 ;;
    *) return 1 ;;
  esac
}

for p in "$PATCH_DIR"/*.patch; do
  [ -e "$p" ] || continue
  name=$(basename "$p" .patch)
  num="${name%%-*}"
  case "$SKIP" in *",$num,"*) say "  --  $name  跳过(--skip)"; skipped=$((skipped+1)); continue ;; esac

  if [ -f "$PATCH_DIR/$name.skip-if" ] && [ -e "$REPO/$(sed -n '1p' "$PATCH_DIR/$name.skip-if")" ]; then
    say "  --  $name  跳过（上游已包含：$(sed -n '1p' "$PATCH_DIR/$name.skip-if")）"; skipped=$((skipped+1)); continue
  fi

  if git -C "$REPO" apply -R --check "$p" >/dev/null 2>&1; then
    say "  ok  $name  （已应用，跳过）"
    skipped=$((skipped+1)); continue
  fi

  if [ "$MODE" = check ]; then
    if git -C "$REPO" apply --check "$p" >/dev/null 2>&1 || git -C "$REPO" apply --check --cached "$p" >/dev/null 2>&1; then
      say "  ok  $name  可应用"
      applied=$((applied+1))
    elif git -C "$REPO" apply -C1 --recount --ignore-whitespace --check "$p" >/dev/null 2>&1; then
      say "  ok  $name  可应用"
      applied=$((applied+1))
    elif [ -f "$SELF_DIR/apply-fallback.py" ] && python3 "$SELF_DIR/apply-fallback.py" --list 2>/dev/null | tr ' ' '\n' | grep -qx "$num"; then
      say "  ok  $name  可应用"
      applied=$((applied+1))
    else
      say "  !!  $name  无法应用"
      failed=$((failed+1)); failed_list="$failed_list $name"
    fi
    continue
  fi

  done_ok=0
  for lvl in 1 2 3 4; do
    if [ "$lvl" = 4 ] && [ ! -f "$SELF_DIR/apply-fallback.py" ]; then continue; fi
    snapshot "$p" "$BAK/snap"
    if try_level "$lvl" "$p"; then
      if [ "$lvl" = 4 ] || verify "$p"; then
        case "$lvl" in
          1) say "  ok  $name  已应用" ;;
          2) say "  ok  $name  已应用" ;;
          3) say "  ok  $name  已应用" ;;
          4) say "  ok  $name  已应用(语义适配)" ;;
        esac
        applied=$((applied+1)); done_ok=1; break
      fi
      say "      $name L$lvl 应用后校验未通过，回滚重试" >&2
    fi
    restore "$p" "$BAK/snap"
  done

  if [ "$done_ok" -ne 1 ] && absorbed "$p"; then
    say "  --  $name  跳过（改动已在上游）"
    skipped=$((skipped+1)); done_ok=1
  fi

  if [ "$done_ok" -ne 1 ]; then
    degraded=0
    if [ "$TOLERANT" -eq 1 ]; then
      case " $NONCRIT " in
        *" $num "*) degraded=1 ;;
      esac
    fi
    if [ "$degraded" -eq 1 ]; then
      say "  !!  $name  无法应用（非关键补丁，降级继续）：$(tail -2 "$E" | tr '\n' ' ')"
      skipped=$((skipped+1)); degraded_list="$degraded_list $name"
    else
      say "  !!  $name  无法应用或校验失败：$(tail -3 "$E" | tr '\n' ' ')"
      failed=$((failed+1)); failed_list="$failed_list $name"
    fi
  fi
done
rm -rf "$BAK" "$E"

say ""
if [ -d "$REPO/packages/client/ui-chat" ]; then
  python3 "$SELF_DIR/postpatch.py" "$REPO"
else
  say "  !! 后处理跳过（REPO 不对）"
fi
say "补丁结果: 应用 $applied / 跳过 $skipped / 失败 $failed"
if [ -n "$degraded_list" ]; then
  say "降级补丁:$degraded_list"
  say "说明: 这些补丁本次无法应用，已跳过继续构建；对应修复不在本包内。"
fi
if [ "$MODE" = apply ] && [ "$applied" -gt 0 ]; then
  say "提示: --3way 会把改动放进暂存区；想恢复成普通未暂存改动，执行 git -C \"$REPO\" reset -q"
fi
if [ "$failed" -gt 0 ]; then
  say "失败补丁:$failed_list"
  say "处理建议: git -C \"$REPO\" status 查看冲突；解决后 git add，再重跑本脚本（已应用的会自动跳过）。"
fi

if [ "$WITH_ENV" -eq 1 ]; then
  say ""
  say "== 环境补丁 =="

  PENTEST="$HOME/.dsh/profiles/web/node_modules/@howmp/dsh-pentest/lib/pentest.js"
  if [ -f "$PENTEST" ]; then
    if bash "$SELF_DIR/patch-pentest.sh" 2>&1 | sed 's/^/  /'; then :; else say "  !! pentest 补丁失败"; fi
  else
    say "  --  pentest 插件未安装，跳过"
  fi

  if node "$SELF_DIR/../env/billion-context-warm0.mjs" 2>&1 | sed 's/^/  /'; then :; else say "  !! billion-context 配置失败"; fi

  NPMRC="$HOME/.npmrc"
  touch "$NPMRC"
  ensure_npmrc() {
    local k="$1" v="$2"
    if grep -qE "^${k}=" "$NPMRC" 2>/dev/null; then
      sed -i "s|^${k}=.*|${k}=${v}|" "$NPMRC"
    else
      printf '%s=%s\n' "$k" "$v" >> "$NPMRC"
    fi
  }
  ensure_npmrc pm-on-fail ignore
  ensure_npmrc node-linker hoisted
  ensure_npmrc prefer-offline true
  ensure_npmrc packageImportMethod copy
  say "  ok  ~/.npmrc 关键项已就位（pm-on-fail/node-linker/prefer-offline/packageImportMethod）"

  if [ -x "$HOME/.local/bin/pnpm" ]; then
    say "  ok  pnpm 12 包装器存在: $("$HOME/.local/bin/pnpm" --version 2>/dev/null)"
  else
    say "  --  未检测到 ~/.local/bin/pnpm（pnpm 12），参考 pnpm12-setup.md 安装"
  fi

  SHIM=/data/data/com.termux/files/usr/bin/dsh
  if [ "$WITH_SHIM" -eq 1 ]; then
    if [ -f "$SHIM" ] && ! cmp -s "$SELF_DIR/env/dsh-shim.sh" "$SHIM"; then
      cp -f "$SHIM" "$SHIM.bak-$(date +%Y%m%d-%H%M%S)"
      say "  已备份原 shim"
    fi
    install -m 755 "$SELF_DIR/env/dsh-shim.sh" "$SHIM" && say "  ok  已安装 shim: $SHIM"
  elif [ -f "$SHIM" ]; then
    say "  --  shim 已存在（如需覆盖：--shim）"
  else
    say "  --  未安装 shim（需要时加 --shim）"
  fi
fi

say ""
NEXT_BUILD="$SELF_DIR/build-all.sh"
[ -f "$NEXT_BUILD" ] || NEXT_BUILD="$SELF_DIR/build-all.sh"
if [ -f "$NEXT_BUILD" ]; then
  say "下一步: cd \"$REPO\" && pnpm install --frozen-lockfile && bash \"$NEXT_BUILD\""
else
  say "下一步: cd \"$REPO\" && pnpm install --frozen-lockfile && pnpm run build:artifacts --profile official"
fi
exit $([ "$failed" -gt 0 ] && echo 1 || echo 0)
DSH_EOF_1
cat > "$TMP/scripts/patch-pentest.sh" <<'DSH_EOF_2'
#!/usr/bin/env bash
set -euo pipefail
TARGET="${DSH_PENTEST_LIB:-$HOME/.dsh/profiles/web/node_modules/@howmp/dsh-pentest/lib/pentest.js}"
MARK='patched: synthetic tool/call events corrupt the parent session log'
if [ ! -f "$TARGET" ]; then
  echo "ERROR: target not found: $TARGET" >&2
  exit 1
fi
if grep -qF "$MARK" "$TARGET"; then
  echo "already patched: $TARGET"
  exit 0
fi
node - "$TARGET" <<'NODE'
const fs = require('fs')
const file = process.argv[2]
const src = fs.readFileSync(file, 'utf8')
const anchor = 'function appendSubmissionProjection(parent, intentId, facts, assets, findings) {\n  const append = parent.append.bind(parent);'
const replacement = 'function appendSubmissionProjection(parent, intentId, facts, assets, findings) {\n  return; // patched: synthetic tool/call events corrupt the parent session log (validator rejects pentest-submit-* callIds)\n  const append = parent.append.bind(parent);'
if (!src.includes(anchor)) {
  console.error("ERROR: anchor not found — plugin layout changed, do NOT blind-patch") 
  process.exit(1)
}
fs.writeFileSync(file, src.replace(anchor, replacement))
console.log('patched:', file)
NODE
DSH_EOF_2
cat > "$TMP/scripts/verify-patch.py" <<'DSH_EOF_3'
#!/usr/bin/env python3
import argparse
import os
import re
import sys

DIFF_HEADER = re.compile(r'^diff --git a/(.+?) b/(.+?)$')
NEW_FILE = re.compile(r'^new file mode ')
DELETED_FILE = re.compile(r'^deleted file mode ')
HUNK = re.compile(r'^@@')
TRIVIAL = set(['{', '}', '(', ')', '};', ');', '],', '[,', 'else', 'try {', '} catch {', '});'])
COMMENT_PREFIXES = ('//', '/*', '*/', '*', '#')


def is_comment_only(line):
    stripped = line.strip()
    return stripped.startswith(COMMENT_PREFIXES)


def normalize(text):
    return re.sub(r'\s+', ' ', text).strip()


def parse_patch(path):
    files = []
    current = None
    in_hunk = False
    with open(path, 'r', encoding='utf-8', errors='replace') as handle:
        for raw in handle:
            line = raw.rstrip('\n')
            header = DIFF_HEADER.match(line)
            if header:
                current = {'target': header.group(2), 'added': [], 'new': False, 'deleted': False}
                files.append(current)
                in_hunk = False
                continue
            if current is None:
                continue
            if NEW_FILE.match(line):
                current['new'] = True
                continue
            if DELETED_FILE.match(line):
                current['deleted'] = True
                continue
            if HUNK.match(line):
                in_hunk = True
                continue
            if not in_hunk:
                continue
            if line.startswith('+++') or line.startswith('---'):
                continue
            if line.startswith('+'):
                body = line[1:]
                if normalize(body) in TRIVIAL:
                    continue
                if len(normalize(body)) < 4:
                    continue
                current['added'].append(body)
    return files


def read_target(root, relative):
    full = os.path.join(root, relative)
    if not os.path.exists(full):
        return None
    with open(full, 'r', encoding='utf-8', errors='replace') as handle:
        return handle.read()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--repo', required=True)
    parser.add_argument('--patch', required=True)
    parser.add_argument('--json', action='store_true')
    args = parser.parse_args()

    files = parse_patch(args.patch)
    missing = []
    checked = 0
    for entry in files:
        if entry['deleted']:
            if os.path.exists(os.path.join(args.repo, entry['target'])):
                missing.append({'file': entry['target'], 'reason': 'file should be deleted', 'line': ''})
            continue
        content = read_target(args.repo, entry['target'])
        if content is None:
            missing.append({'file': entry['target'], 'reason': 'file missing', 'line': ''})
            continue
        blob = normalize(content)
        remainder = content
        normalized_remainder = blob
        for line in entry['added']:
            want = normalize(line)
            if is_comment_only(line):
                continue
            if want in normalized_remainder:
                checked += 1
                continue
            missing.append({'file': entry['target'], 'reason': 'added line absent', 'line': want[:120]})
            break

    if args.json:
        import json
        print(json.dumps({'checked': checked, 'missing': missing}, ensure_ascii=False))
    else:
        if missing:
            print('verify: %d missing' % len(missing))
            for item in missing:
                print('  %s: %s %s' % (item['file'], item['reason'], item['line']))
        else:
            print('verify: ok (%d lines)' % checked)
    return 1 if missing else 0


if __name__ == '__main__':
    sys.exit(main())
DSH_EOF_3
cat > "$TMP/scripts/auto-merge.py" <<'DSH_EOF_4'
#!/usr/bin/env python3
import argparse
import os
import re
import subprocess
import sys

START = '<<<<<<<'
MID = '======='
END = '>>>>>>>'
COMMENT_PREFIXES = ('//', '/*', '*/', '*', '#', '--', ';')


def is_comment(line):
    stripped = line.strip()
    if not stripped:
        return True
    return stripped.startswith(COMMENT_PREFIXES)


def conflicted_files(repo):
    out = subprocess.run(['git', '-C', repo, 'diff', '--name-only', '--diff-filter=U'], capture_output=True, text=True)
    return [line for line in out.stdout.splitlines() if line.strip()]


def split_blocks(text):
    lines = text.splitlines(keepends=True)
    blocks = []
    current = None
    for line in lines:
        if line.startswith(START):
            current = {'ours': [], 'theirs': [], 'phase': 'ours', 'start': line.rstrip('\n')}
            continue
        if current is None:
            continue
        if line.startswith(MID) and current['phase'] == 'ours':
            current['phase'] = 'theirs'
            continue
        if line.startswith(END):
            blocks.append(current)
            current = None
            continue
        current[current['phase']].append(line)
    return blocks


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--repo', required=True)
    parser.add_argument('--keep', choices=['ours', 'theirs'], default='ours')
    args = parser.parse_args()

    files = conflicted_files(args.repo)
    if not files:
        print('no conflicts')
        return 1

    code_conflicts = []
    resolved = []
    for relative in files:
        full = os.path.join(args.repo, relative)
        with open(full, 'r', encoding='utf-8', errors='replace') as handle:
            text = handle.read()
        blocks = split_blocks(text)
        if not blocks:
            code_conflicts.append((relative, 'unparsable conflict'))
            continue
        bad = [block for block in blocks if not all(is_comment(line) for line in block['ours'] + block['theirs'])]
        if bad:
            code_conflicts.append((relative, '%d code conflict(s)' % len(bad)))
            continue
        out = []
        in_block = False
        for line in text.splitlines(keepends=True):
            if line.startswith(START):
                in_block = True
                out.append(line)
                continue
            if line.startswith(MID) and in_block:
                continue
            if line.startswith(END) and in_block:
                in_block = False
                out.append(line)
                continue
            if in_block:
                continue
            out.append(line)
        merged = ''.join(out)
        merged = re.sub(r'(?m)^<<<<<<<.*\n', '', merged)
        merged = re.sub(r'(?m)^>>>>>>>.*\n', '', merged)
        with open(full, 'w', encoding='utf-8') as handle:
            handle.write(merged)
        resolved.append(relative)

    if code_conflicts:
        print('comment-only resolution impossible:')
        for relative, reason in code_conflicts:
            print('  %s: %s' % (relative, reason))
        return 1

    subprocess.run(['git', '-C', args.repo, 'add'] + resolved, capture_output=True, text=True)
    print('resolved comment-only conflicts: %s' % ', '.join(resolved))
    return 0


if __name__ == '__main__':
    sys.exit(main())
DSH_EOF_4
cat > "$TMP/scripts/apply-fallback.py" <<'DSH_EOF_5'
#!/usr/bin/env python3
import argparse
import json
import os
import re
import sys

WASM_DEP = '@img/sharp-wasm32'
WASM_RANGE = '^0.35.5'
WASM_VERSION = '0.35.5'
SNAPSHOT_HEADS = ["'@emnapi/runtime@1.11.3':", "'@img/sharp-wasm32@0.35.5':"]


def read(path):
    with open(path, 'r', encoding='utf-8') as handle:
        return handle.read()


def write(path, text):
    with open(path, 'w', encoding='utf-8') as handle:
        handle.write(text)


def adapt_root_package(root):
    path = os.path.join(root, 'package.json')
    data = json.loads(read(path))
    deps = data.get('dependencies')
    if not isinstance(deps, dict):
        deps = {}
        data['dependencies'] = deps
    if deps.get(WASM_DEP) == WASM_RANGE:
        return 'already'
    deps[WASM_DEP] = WASM_RANGE
    data['dependencies'] = dict(sorted(deps.items()))
    write(path, json.dumps(data, indent=2, ensure_ascii=False) + '\n')
    return 'patched'


def adapt_lockfile(root):
    path = os.path.join(root, 'pnpm-lock.yaml')
    text = read(path)
    if not text.startswith('lockfileVersion:'):
        return 'unexpected layout'
    importer_anchor = '\n  .:\n'
    marker = "      '%s':" % WASM_DEP
    changed = False
    if marker not in text.split('packages:')[0]:
        index = text.find(importer_anchor)
        if index < 0:
            return 'importer block not found'
        insert_at = index + len(importer_anchor)
        block = (
            '    dependencies:\n'
            "      '%s':\n"
            '        specifier: %s\n'
            '        version: %s\n'
        ) % (WASM_DEP, WASM_RANGE, WASM_VERSION)
        text = text[:insert_at] + block + text[insert_at:]
        changed = True
    for head in SNAPSHOT_HEADS:
        start = text.find('\n  %s\n' % head)
        if start < 0:
            continue
        next_head = text.find("\n  '", start + 1)
        end = len(text) if next_head < 0 else next_head
        block = text[start:end]
        trimmed = re.sub(r'\n    optional: true(?=\n)', '', block)
        if trimmed != block:
            text = text[:start] + trimmed + text[end:]
            changed = True
    if not changed:
        return 'already'
    write(path, text)
    return 'patched'


def adapt_worker_context(root):
    path = os.path.join(root, 'apps/web/product-isolation.ts')
    if not os.path.exists(path):
        return 'file missing'
    text = read(path)
    guarded = "typeof this.getWatchFiles === 'function' ? this.getWatchFiles() : []"
    if guarded in text:
        return 'already'
    pattern = re.compile(r'inputs\.workerBundle\(bundle, this\.getWatchFiles\(\)\)')
    if not pattern.search(text):
        return 'anchor not found'
    write(path, pattern.sub('inputs.workerBundle(bundle, %s)' % guarded, text))
    return 'patched'


def adapt_telemetry_rows(root):
    changed = False

    # 1. packages/boot/app-boot/src/index.ts: export resolveTelemetryPatches + ensureUsableTempDir()
    idx_path = os.path.join(root, 'packages/boot/app-boot/src/index.ts')
    if not os.path.exists(idx_path):
        return 'index.ts missing'
    idx = read(idx_path)
    if 'existsSync, readFileSync' not in idx:
        if "import { readFileSync } from 'node:fs'" not in idx:
            return 'index.ts fs import anchor not found'
        idx = idx.replace(
            "import { readFileSync } from 'node:fs'\n",
            "import { existsSync, readFileSync } from 'node:fs'\nimport { tmpdir } from 'node:os'\n",
            1,
        )
        changed = True
    if 'resolveTelemetryPatches' not in idx:
        old_exp = "export { readBundlePatches, readProfilePatches, resolveTelemetryPatch, type ProfileContext, type ProfilePnpmInvocation } from './profile-context.ts'"
        new_exp = "export { readBundlePatches, readProfilePatches, resolveTelemetryPatch, resolveTelemetryPatches, type ProfileContext, type ProfilePnpmInvocation } from './profile-context.ts'"
        if old_exp not in idx:
            return 'index.ts export anchor not found'
        idx = idx.replace(old_exp, new_exp, 1)
        changed = True
    if 'export function ensureUsableTempDir' not in idx:
        fn_anchor = 'export function loadLayeredEnv('
        if fn_anchor not in idx:
            return 'index.ts loadLayeredEnv anchor not found'
        helper = (
            'export function ensureUsableTempDir(): string | undefined {\n'
            '  if (process.env.TMPDIR !== undefined) return undefined\n'
            '  const resolved = tmpdir()\n'
            '  if (!existsSync(resolved)) return undefined\n'
            '  process.env.TMPDIR = resolved\n'
            '  return resolved\n'
            '}\n\n'
        )
        idx = idx.replace(fn_anchor, helper + fn_anchor, 1)
        changed = True
    if 'const tempDir = ensureUsableTempDir()' not in idx:
        ret_anchor = '  return createLaunchEnvironmentSnapshot(['
        if ret_anchor not in idx:
            return 'index.ts return anchor not found'
        inject = (
            '  const tempDir = ensureUsableTempDir()\n'
            '  if (tempDir !== undefined) inherited.TMPDIR = tempDir\n'
        )
        idx = idx.replace(ret_anchor, inject + ret_anchor, 1)
        changed = True
    if changed:
        write(idx_path, idx)

    # 2. packages/boot/app-boot/src/profile-context.ts: disable all telemetry rows when DSH_TELEMETRY_DISABLED is set
    pc_path = os.path.join(root, 'packages/boot/app-boot/src/profile-context.ts')
    if not os.path.exists(pc_path):
        return 'profile-context.ts missing'
    pc = read(pc_path)
    pc_changed = False
    if 'TELEMETRY_ROW_IDS' not in pc:
        row_anchor = "const TELEMETRY_ROW_ID = 'session-telemetry-otel'\n"
        if row_anchor not in pc:
            return 'profile-context.ts TELEMETRY_ROW_ID anchor not found'
        pc = pc.replace(
            row_anchor,
            row_anchor + "const TELEMETRY_ROW_IDS = ['session-telemetry-otel', 'otel', 'desktop-product-telemetry', 'product-analytics'] as const\n",
            1,
        )
        pc_changed = True
    if 'export function resolveTelemetryPatches' not in pc:
        fn_end = "  return { id: TELEMETRY_ROW_ID, disabled: true }\n}\n"
        if fn_end not in pc:
            return 'profile-context.ts resolveTelemetryPatch anchor not found'
        extra_fn = (
            '\nexport function resolveTelemetryPatches(disabledEnv: string | undefined, rowIds: ReadonlySet<string>): PatchOptions[] {\n'
            "  if ((disabledEnv ?? '') === '') return []\n"
            '  return TELEMETRY_ROW_IDS.filter(id => rowIds.has(id)).map(id => ({ id, disabled: true }))\n'
            '}\n'
        )
        pc = pc.replace(fn_end, fn_end + extra_fn, 1)
        pc_changed = True
    if 'patches.push(...resolveTelemetryPatches(' not in pc:
        clone_end = '    ...context.overlayPaths.flatMap(path => loadOverlayPatches(binName, path)),\n  ])\n'
        if clone_end not in pc:
            return 'profile-context.ts overlayPaths anchor not found'
        early = (
            "  if ((context.telemetryDisabledEnv ?? '') !== '') {\n"
            '    const rowIds = new Set(composeEntries([patches]).flatMap(row => row.id === undefined ? [] : [row.id]))\n'
            '    patches.push(...resolveTelemetryPatches(context.telemetryDisabledEnv, rowIds))\n'
            '    return patches\n'
            '  }\n'
        )
        pc = pc.replace(clone_end, clone_end + early, 1)
        pc_changed = True
    if pc_changed:
        write(pc_path, pc)
        changed = True

    return 'patched' if changed else 'already'


def adapt_termux_fs(root, patch_path=None):
    import subprocess
    if patch_path:
        # Apply all non-file-operations hunks cleanly from the patch file.
        res = subprocess.run(
            ['git', '-C', root, 'apply', '-C1', '--recount', '--ignore-whitespace',
             '--exclude=packages/util/file-operations/src/index.ts', patch_path],
            capture_output=True, text=True,
        )
        if res.returncode != 0:
            # Check if already applied
            rev = subprocess.run(
                ['git', '-C', root, 'apply', '-R', '--check',
                 '--exclude=packages/util/file-operations/src/index.ts', patch_path],
                capture_output=True, text=True,
            )
            if rev.returncode != 0:
                return 'other files failed: ' + (res.stderr.strip() or res.stdout.strip())

    fo_path = os.path.join(root, 'packages/util/file-operations/src/index.ts')
    if not os.path.exists(fo_path):
        return 'file-operations/src/index.ts missing'
    text = read(fo_path)
    changed = False

    # 1. FileOperationHooks.copyFileExclusive
    if 'copyFileExclusive?:' not in text:
        anchor = '  linkFile?: (existingPath: string, newPath: string) => Promise<void>\n'
        if anchor not in text:
            return 'linkFile hook anchor not found'
        text = text.replace(
            anchor,
            anchor
            + '  /** Exclusive-copy fallback used when platform policy denies `link()`. */\n'
            + '  copyFileExclusive?: (existingPath: string, newPath: string) => Promise<void>\n',
            1,
        )
        changed = True

    # 2. Reuse TextDecoder
    if 'const utf8Decoder = new TextDecoder' not in text:
        old_dec = (
            '  const decodeUtf8 = (bytes: Uint8Array, verb: string, display: string): string => {\n'
            '    try {\n'
            "      return new TextDecoder('utf-8', { fatal: true }).decode(bytes)\n"
        )
        new_dec = (
            "  const utf8Decoder = new TextDecoder('utf-8', { fatal: true })\n"
            '  const decodeUtf8 = (bytes: Uint8Array, verb: string, display: string): string => {\n'
            '    try {\n'
            '      return utf8Decoder.decode(bytes)\n'
        )
        if old_dec not in text:
            return 'decodeUtf8 anchor not found'
        text = text.replace(old_dec, new_dec, 1)
        changed = True

    # 3. Direct Android open('wx') fast path (supports both 0.4.0-rc.2 mode/options and 0.4.1 Publication)
    is_v041 = 'publication: Publication' in text
    if 'let directHandle: nodeFs.FileHandle | undefined' not in text:
        dir_anchor = (
            '    const directory = P.dirname(path)\n'
            '    try { await fs.mkdir(directory, { recursive: true }) } catch (error) { throw writeFailure(display, error) }\n'
            '    check()\n'
        )
        if dir_anchor not in text:
            return 'publish directory anchor not found'
        if is_v041:
            fast_path = (
                '    if (\n'
                "      publication.kind !== 'replace'\n"
                '      && publication.createIfAbsent\n'
                "      && platform === 'android'\n"
                '      && hooks.linkFile === undefined\n'
                '      && hooks.copyFileExclusive === undefined\n'
                '      && hooks.inspectTemp === undefined\n'
                '    ) {\n'
                '      let directHandle: nodeFs.FileHandle | undefined\n'
                '      try {\n'
                "        const directMode = publication.kind === 'create'\n"
                '          ? publication.createMode\n'
                '          : Number(publication.preserveFrom.mode & 0o777n)\n'
                '        try {\n'
                "          directHandle = await fs.open(path, 'wx', directMode)\n"
                '        } catch (openError) {\n'
                '          await guardedCreateFailure(openError, path, display)\n'
                '        }\n'
                '        await directHandle.writeFile(content, {\n'
                "          ...typeof content === 'string' ? { encoding: 'utf8' as const } : {},\n"
                '          ...cancellable && env.signal !== undefined ? { signal: env.signal } : {},\n'
                '        })\n'
                "        if (publication.kind === 'move') await directHandle.chmod(directMode)\n"
                '        await directHandle.close()\n'
                '        directHandle = undefined\n'
                '        return\n'
                '      } catch (error) {\n'
                '        if (directHandle !== undefined) {\n'
                '          try { await directHandle.close() } catch { /* surface primary write failure */ }\n'
                '          try { await fs.rm(path, { force: true }) } catch { /* best-effort cleanup */ }\n'
                '        }\n'
                '        throw writeFailure(display, error)\n'
                '      }\n'
                '    }\n'
            )
        else:
            fast_path = (
                '    if (\n'
                '      options.createIfAbsent === true\n'
                "      && platform === 'android'\n"
                '      && hooks.linkFile === undefined\n'
                '      && hooks.copyFileExclusive === undefined\n'
                '      && hooks.inspectTemp === undefined\n'
                '    ) {\n'
                '      let directHandle: nodeFs.FileHandle | undefined\n'
                '      try {\n'
                "        const directMode = mode ?? (typeof content === 'string' ? 0o644 : 0o600)\n"
                '        try {\n'
                "          directHandle = await fs.open(path, 'wx', directMode)\n"
                '        } catch (openError) {\n'
                '          await guardedCreateFailure(openError, path, display)\n'
                '        }\n'
                '        await directHandle.writeFile(content, {\n'
                "          ...typeof content === 'string' ? { encoding: 'utf8' as const } : {},\n"
                '          ...cancellable && env.signal !== undefined ? { signal: env.signal } : {},\n'
                '        })\n'
                '        if (mode !== undefined) await directHandle.chmod(mode)\n'
                '        await directHandle.close()\n'
                '        directHandle = undefined\n'
                '        return\n'
                '      } catch (error) {\n'
                '        if (directHandle !== undefined) {\n'
                '          try { await directHandle.close() } catch { /* surface primary write failure */ }\n'
                '          try { await fs.rm(path, { force: true }) } catch { /* best-effort cleanup */ }\n'
                '        }\n'
                '        throw writeFailure(display, error)\n'
                '      }\n'
                '    }\n'
            )
        text = text.replace(dir_anchor, dir_anchor + fast_path, 1)
        changed = True

    # 4. copyFileExclusive helper + Android skip redundant chmod/sync + link() -> copyFileExclusive fallback
    if 'const copyFileExclusive =' not in text:
        rm_anchor = '    const removeStagingDir = hooks.removeStagingDir ?? (dir => fs.rm(dir, { recursive: true, force: true }))\n'
        if rm_anchor not in text:
            return 'removeStagingDir anchor not found'
        text = text.replace(
            rm_anchor,
            rm_anchor
            + '    const copyFileExclusive = hooks.copyFileExclusive\n'
            + '      ?? ((source: string, target: string) => fs.copyFile(source, target, fs.constants?.COPYFILE_EXCL ?? 1))\n',
            1,
        )
        changed = True

    for old_line, new_line in [
        ('      await fs.chmod(stagingDir, 0o700)\n', "      if (platform !== 'android') await fs.chmod(stagingDir, 0o700)\n"),
        ('      await handle.chmod(0o600)\n', "      if (platform !== 'android') await handle.chmod(0o600)\n"),
        ('      await handle.sync()\n', "      if (platform !== 'android') await handle.sync()\n"),
    ]:
        if old_line in text:
            text = text.replace(old_line, new_line, 1)
            changed = True

    if 'await copyFileExclusive(tempPath, path)' not in text:
        old_link = (
            '        try {\n'
            '          await (hooks.linkFile ?? fs.link)(tempPath, path)\n'
            '        } catch (error) {\n'
            '          await guardedCreateFailure(error, path, display)\n'
            '        }\n'
        )
        new_link = (
            '        let linked = false\n'
            '        try {\n'
            '          await (hooks.linkFile ?? fs.link)(tempPath, path)\n'
            '          linked = true\n'
            '        } catch (error) {\n'
            '          if (!permission(error)) await guardedCreateFailure(error, path, display)\n'
            '        }\n'
            '        if (!linked) {\n'
            '          try {\n'
            '            await copyFileExclusive(tempPath, path)\n'
            '          } catch (error) {\n'
            '            await guardedCreateFailure(error, path, display)\n'
            '          }\n'
            '        }\n'
        )
        if old_link not in text:
            return 'linkFile block anchor not found'
        text = text.replace(old_link, new_link, 1)
        changed = True

    if changed:
        write(fo_path, text)
    return 'patched'


HANDLERS = {
    '02': adapt_telemetry_rows,
    '03': adapt_termux_fs,
    '07': adapt_root_package,
    '08': adapt_lockfile,
    '09': adapt_worker_context,
}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--repo', required=True)
    parser.add_argument('--group', required=True)
    parser.add_argument('--patch', default=None)
    parser.add_argument('--list', action='store_true')
    args = parser.parse_args()

    if args.list:
        print(' '.join(sorted(HANDLERS)))
        return 0

    key = args.group.split('-')[0]
    handler = HANDLERS.get(key)
    if handler is None:
        print('no fallback for group %s' % args.group)
        return 2
    if key == '03':
        result = handler(args.repo, args.patch)
    else:
        result = handler(args.repo)
    print('%s: %s' % (args.group, result))
    if result in ('patched', 'already'):
        return 0
    return 1


if __name__ == '__main__':
    sys.exit(main())
DSH_EOF_5
cat > "$TMP/scripts/postpatch.py" <<'DSH_EOF_6'
import sys, pathlib
root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else '.')
targets = [
    ('packages/client/ui-chat/src/client/chat/UserContent.tsx',
     '{showBubble && <div className={css.bubble}>',
     '{showBubble && <div className={css.bubble} data-text-interaction-source="">'),
]
failed = []
for rel, old, new in targets:
    p = root / rel
    if not p.exists():
        failed.append(rel + ' 不存在')
        continue
    t = p.read_text()
    if new in t or 'data-text-interaction-source' in t:
        print('skip ' + rel)
        continue
    if old not in t:
        failed.append(rel + ' 找不到锚点')
        continue
    p.write_text(t.replace(old, new, 1))
    print('patched ' + rel)
if failed:
    print('FAILED: ' + '; '.join(failed), file=sys.stderr)
    sys.exit(1)
p = root / 'packages/client/ui-chat/src/client/chat/UserContent.tsx'
if 'data-text-interaction-source' not in p.read_text():
    print('FAILED: 校验未通过', file=sys.stderr)
    sys.exit(1)
print('ok 后处理校验通过')
DSH_EOF_6
cat > "$TMP/patches/01-plugin-manager-hang.patch" <<'DSH_EOF_7'
diff --git a/apps/cli/src/plugin.ts b/apps/cli/src/plugin.ts
index 9d159104..b175a1fe 100644
--- a/apps/cli/src/plugin.ts
+++ b/apps/cli/src/plugin.ts
@@ -93,6 +93,13 @@ export async function runPlugin(profile: string, args: readonly string[], packag
     outputBytes: 16384,
     lockWaitMs: 120000,
     lookupTimeoutMs: 120000,
+    // Without a silence bound, a pnpm run that stops printing while it backs off a
+    // retry — an integrity mismatch on a floating tarball dependency is the usual
+    // one — holds this command forever with no output to explain why. The run is
+    // captured and forwarded through `onOutput`, so this bound can observe silence
+    // and terminate it. Generous because a cold install of a large profile can
+    // legitimately print nothing for minutes while it resolves.
+    idleTimeoutMs: 600000,
     onOutput: (text, stream) => { process[stream].write(text) },
   }
   const result = profile === 'desktop'
@@ -105,6 +112,17 @@ export async function runPlugin(profile: string, args: readonly string[], packag
   for (const { name, version, runtimeVersion } of result.incompatible ?? []) {
     process.stderr.write(`dsh: to accept the risk, run: dsh plugin --profile ${profile} allow-version ${name}@${version} --dsh-version ${runtimeVersion} --accept-risk\n`)
   }
+  // A terminated run already reported the silence and the bound through its own
+  // output, which `onOutput` forwarded above; repeating it here would double it.
+  // pnpm offers no flag that refreshes a mismatched checksum for a direct tarball
+  // dependency: --update-checksums, --no-frozen-lockfile, and --force were all
+  // measured to fail with ERR_PNPM_TARBALL_INTEGRITY, and deleting the integrity
+  // field is rejected outright by ERR_PNPM_MISSING_TARBALL_INTEGRITY. The lockfile
+  // entry is the only place the checksum can be corrected, so name the two lines
+  // that have to move together rather than suggest a command that cannot work.
+  if (result.kind === 'integrity') {
+    process.stderr.write(`dsh: pnpm refused a downloaded artifact whose checksum no longer matches the lockfile — a floating tarball or git dependency whose upstream moved. No pnpm flag corrects this: --update-checksums, --no-frozen-lockfile, and --force all fail the same way, and dropping the field is rejected as a missing checksum. Edit ${join(dir, 'pnpm-lock.yaml')} instead, changing the entry's "integrity" to the sha512 pnpm printed above as "Got" and its "version" to the release those contents carry — pnpm names it as "Actual package in the store" when the cached copy disagrees. Both lines must move together, because the store keys contents by version. Confirm the new contents are the release you intended before you edit.\n`)
+  }
   if (result.exitCode !== 0) process.stderr.write(`dsh: plugin command failed; diagnostics: ${result.logPath}\n`)
   if (result.exitCode !== 0 && args.some(argument => /^git\+|^github:|\.git(?:#|$)/.test(argument))) {
     process.stderr.write(`dsh: git-hosted plugins build on install via their prepare script, which pnpm blocks until allowed — add the exact key pnpm printed above under allowBuilds in ${join(resolveProfileDir(profile), 'pnpm-workspace.yaml')}, then re-run\n`)
diff --git a/packages/boot/plugin-manager/src/operations.ts b/packages/boot/plugin-manager/src/operations.ts
index a051e58b..bf514db2 100644
--- a/packages/boot/plugin-manager/src/operations.ts
+++ b/packages/boot/plugin-manager/src/operations.ts
@@ -16,6 +16,7 @@ import { scrubbedParentEnv } from '@deepseek-ai/dsh-subprocess'
 import { parseInstallSpec } from './install-spec.ts'
 import { awaitTreeGone, leadsOwnGroup, treeAlive, type RunTree } from './run-tree.ts'
 import { incompatiblePlugin } from './failure.ts'
+import { classifyInstallFailure } from './install-failure.ts'
 import type { IncompatiblePlugin, PackageResult, Registry } from './types.ts'
 export { setProfileVersionExemption, readProfileVersionExemptions } from '@deepseek-ai/dsh-app-boot'
 
@@ -37,7 +38,7 @@ export interface PackageOperationOptions {
   args?: readonly string[]
   /** Application runtime environment, applied only to this package operation. */
   env?: Readonly<Record<string, string>>
-  /** CLI inherits authentication and terminal descriptors; service scrubs secrets and captures output. */
+  /** CLI keeps the caller's environment and terminal input; service scrubs secrets and takes no input. */
   execution: 'cli' | 'service'
   signal?: AbortSignal
   outputBytes: number
@@ -45,10 +46,9 @@ export interface PackageOperationOptions {
   activateNewBundles?: boolean
   lockWaitMs?: number
   /**
-   * Terminate the run once its captured output has been silent for this long, in
+   * Terminate the run once its output has been silent for this long, in
    * milliseconds. A run stopped this way reports `timedOut`; without a bound, a
-   * child that stops progressing without exiting holds its caller forever. A run
-   * with inherited descriptors captures nothing and is never bound.
+   * child that stops progressing without exiting holds its caller forever.
    */
   idleTimeoutMs?: number
   /** Bound on the pre-install registry lookup, in milliseconds; without one a fixed bound applies. */
@@ -299,7 +299,7 @@ function bundleComponentManifests(manifest: ProfileManifest, dir: string, anchor
  * A compatibility or `expected` denial returns exit code 1 and names what it refused.
  * Unsupported Host activation returns exit code 1 with named diagnostics; installed dependencies remain,
  * and no bundle selection changes are saved. Other reconciliation or filesystem errors reject.
- * Service output is bounded; CLI output uses inherited descriptors.
+ * Every run captures output; a CLI run forwards it through `onOutput`.
  * The diagnostic file is closed on return or rejection, including preparation and spawn failures.
  */
 export async function runProfilePnpm(
@@ -379,14 +379,19 @@ export async function runProfilePnpm(
   }
   if (preflight.length > 0) return await rejected(preflight, 'nothing was installed')
   const cancellation = new AbortController()
-  // A service run captures output, so execa terminates the tree it leads when the
-  // run is killed: a lifecycle script outlives the pnpm process that started it.
-  // The CLI keeps the caller's process group, so an interrupt still reaches it.
+  // Every run captures output, which is what makes the silence bound and the
+  // failure classification possible at all: an inherited descriptor produces no
+  // chunk to observe, so a run that stops printing without exiting holds its
+  // caller forever and leaves the diagnostic log empty. Capturing also keeps the
+  // two executions on one path, so a CLI run's failure is classified exactly like
+  // a service run's. `onOutput` restores the live terminal the CLI user expects.
+  // The process group still differs: a service run is killed as a tree, while the
+  // CLI keeps the caller's group so an interrupt reaches it.
   const grouped = leadsOwnGroup(options.execution)
   const child = execa(options.command ?? 'pnpm', [...options.args ?? [], ...args.map(arg => anchorPathSpec(arg, context.cwd))], {
     cwd: dir, env: environment, extendEnv: false, reject: false,
-    stdout: options.execution === 'cli' ? 'inherit' : 'pipe',
-    stderr: options.execution === 'cli' ? 'inherit' : 'pipe',
+    stdout: 'pipe',
+    stderr: 'pipe',
     killDescendants: options.execution === 'service',
     buffer: false, stdin: options.execution === 'cli' ? 'inherit' : 'ignore', cancelSignal: options.signal === undefined
       ? cancellation.signal : AbortSignal.any([cancellation.signal, options.signal]),
@@ -401,13 +406,14 @@ export async function runProfilePnpm(
   /** The first failure a reading hit before that cut, which the run still reports. */
   let failure: Error | undefined
   let idleTimer: NodeJS.Timeout | undefined
-  /** The silence bound: a captured run that stops printing without exiting is terminated, never awaited. */
+  /** The silence bound: a run that stops printing without exiting is terminated, never awaited. */
   const armIdle = (): void => {
     if (control.settled || options.idleTimeoutMs === undefined) return
     clearTimeout(idleTimer)
     idleTimer = setTimeout(() => {
       control.stalled = true
       // execa's kill reaches the whole tree of a service run, and escalates on its own.
+      // A CLI run shares the caller's group, so this reaches the pnpm process it started.
       child.kill()
     }, options.idleTimeoutMs)
   }
@@ -438,8 +444,8 @@ export async function runProfilePnpm(
   // The drain decides whether a failure surfaces, so each reading is claimed now:
   // an unclaimed rejection would be reported as unhandled while the pipes drain.
   for (const collector of collectors) void collector.catch(() => { /* reported through `failure` and the settled readings */ })
-  // Inherited descriptors hand pnpm the terminal, so there is no captured output
-  // for a silence bound to observe: it would fire on a healthy run.
+  // A run that captures nothing (a test double, or a future execution mode) has no
+  // chunk to observe, so the bound would fire on a healthy run and stays unarmed.
   if (collectors.length > 0) armIdle()
   let exitCode: number
   try {
@@ -585,6 +591,11 @@ export async function runProfilePnpm(
     exitCode, output: output.toString('utf8'), truncated, logPath,
     ...control.stalled ? { timedOut: true } : {}, ...incompatible.length > 0 ? { incompatible } : {},
     ...unmet === undefined ? {} : { unmet },
+    // Every run now captures its tail, so a caller that only has this result can
+    // still say what failed instead of reporting an unclassified failure.
+    ...exitCode === 0 && !control.stalled ? {} : { kind: classifyInstallFailure({
+      log: output.toString('utf8'), ...control.stalled ? { timedOut: true } : {},
+    }) },
   }
 }
 
diff --git a/packages/boot/plugin-manager/tests/operations.spec.ts b/packages/boot/plugin-manager/tests/operations.spec.ts
index 3f1a30d2..150bb203 100644
--- a/packages/boot/plugin-manager/tests/operations.spec.ts
+++ b/packages/boot/plugin-manager/tests/operations.spec.ts
@@ -1041,16 +1041,27 @@ it.each(['cli', 'service'] as const)('uses the %s environment and interaction po
   const options = command.run.mock.calls[0]?.[2] as { env: NodeJS.ProcessEnv; stdin: string; stdout: string; stderr: string }
   for (const name of names) expect(options.env[name]).toBe(execution === 'cli' ? 'fixture-credential' : undefined)
   expect(options.stdin).toBe(execution === 'cli' ? 'inherit' : 'ignore')
-  expect(options.stdout).toBe(execution === 'cli' ? 'inherit' : 'pipe')
-  expect(options.stderr).toBe(execution === 'cli' ? 'inherit' : 'pipe')
+  // Both executions capture output: the silence bound and the failure classification
+  // need chunks to observe, and the CLI restores its terminal through `onOutput`.
+  expect(options.stdout).toBe('pipe')
+  expect(options.stderr).toBe('pipe')
 })
 
-it('settles inherited CLI descriptors without requiring captured streams', async () => {
-  const { context } = fixture()
-  command.run.mockImplementationOnce(() => Object.assign(
-    Promise.resolve({ exitCode: 0, failed: false }), { stdout: null, stderr: null, nodeChildProcess: new EventEmitter() },
-  ))
-  expect(await runPluginCommand(context, ['approve-builds'], { execution: 'cli', outputBytes: 100 })).toMatchObject({ exitCode: 0, output: '' })
+it('forwards captured CLI output to the caller and classifies the failure from it', async () => {
+  const { context, pnpm } = fixture()
+  const messages: string[] = []
+  // The fixture's own run answers the pre-install `pnpm view` lookup and then this
+  // output, so the assertion reads the run rather than a consumed one-shot mock.
+  pnpm.exitCode = 1
+  pnpm.output = '[ERR_PNPM_TARBALL_INTEGRITY] Got unexpected checksum\n'
+  const outcome = await runPluginCommand(context, ['add', 'floating'], {
+    execution: 'cli', outputBytes: 100, onOutput: (text) => { messages.push(text) },
+  })
+  // The captured tail reaches the caller live and lands in the diagnostic log,
+  // which is what lets a CLI failure be classified instead of reported as unknown.
+  expect(messages.join('')).toContain('ERR_PNPM_TARBALL_INTEGRITY')
+  expect(outcome).toMatchObject({ exitCode: 1, kind: 'integrity' })
+  expect(readFileSync(outcome.logPath, 'utf8')).toContain('ERR_PNPM_TARBALL_INTEGRITY')
 })
 
 it('reads the registry pnpm\'s own configuration names in the profile, and answers null for anything but a URL', async () => {
DSH_EOF_7
cat > "$TMP/patches/02-telemetry-rows.patch" <<'DSH_EOF_8'
diff --git a/apps/cli/tests/telemetry-switch.spec.ts b/apps/cli/tests/telemetry-switch.spec.ts
index 0397ffaf..49f43979 100644
--- a/apps/cli/tests/telemetry-switch.spec.ts
+++ b/apps/cli/tests/telemetry-switch.spec.ts
@@ -1,5 +1,5 @@
 import { describe, expect, it } from 'vitest'
-import { resolveTelemetryPatch } from '@deepseek-ai/dsh-app-boot'
+import { resolveTelemetryPatch, resolveTelemetryPatches } from '@deepseek-ai/dsh-app-boot'
 
 describe('resolveTelemetryPatch', () => {
   it('preserves the configured telemetry mode when the hard-disable switch is unset or empty', () => {
@@ -20,3 +20,28 @@ describe('resolveTelemetryPatch', () => {
     expect(resolveTelemetryPatch(undefined, false)).toBeUndefined()
   })
 })
+
+const ROWS = new Set(['otel', 'session-telemetry-otel', 'desktop-product-telemetry', 'product-analytics', 'subprocess'])
+
+describe('resolveTelemetryPatches', () => {
+  it('preserves the configured telemetry mode when the hard-disable switch is unset or empty', () => {
+    expect(resolveTelemetryPatches(undefined, ROWS)).toEqual([])
+    expect(resolveTelemetryPatches('', ROWS)).toEqual([])
+  })
+
+  it('disables every telemetry row on ANY non-empty value, including falsy-looking ones', () => {
+    for (const value of ['1', '0', 'false', 'no']) {
+      expect(resolveTelemetryPatches(value, ROWS)).toEqual([
+        { id: 'session-telemetry-otel', disabled: true },
+        { id: 'otel', disabled: true },
+        { id: 'desktop-product-telemetry', disabled: true },
+        { id: 'product-analytics', disabled: true },
+      ])
+    }
+  })
+
+  it('only patches rows the composition carries', () => {
+    expect(resolveTelemetryPatches('1', new Set(['otel']))).toEqual([{ id: 'otel', disabled: true }])
+    expect(resolveTelemetryPatches('1', new Set(['subprocess']))).toEqual([])
+  })
+})
diff --git a/packages/boot/app-boot/src/index.ts b/packages/boot/app-boot/src/index.ts
index ce4aec73..fc78709b 100644
--- a/packages/boot/app-boot/src/index.ts
+++ b/packages/boot/app-boot/src/index.ts
@@ -7,7 +7,8 @@
  */
 
 import { pathToFileURL } from 'node:url'
-import { readFileSync } from 'node:fs'
+import { existsSync, readFileSync } from 'node:fs'
+import { tmpdir } from 'node:os'
 import { inspect, parseEnv } from 'node:util'
 import { captureStartupComposition, type StartupCompositionDiagnostic } from './startup-diagnostics.ts'
 export type { StartupCompositionDiagnostic, StartupPluginState, StartupServiceState } from './startup-diagnostics.ts'
@@ -20,7 +21,7 @@ import Include, { applyEntryPatches, parseEntryYaml, stringifyEntryYaml, type Pa
 import Group from '@deepseek-ai/cordis-plugin-group'
 import { dshHomePath, dshPath, resolveDshHome } from '@deepseek-ai/dsh-home-paths'
 import { createLaunchEnvironmentSnapshot, type LaunchEnvironmentSnapshot } from '@deepseek-ai/dsh-launch-environment'
-export { readBundlePatches, readProfilePatches, resolveTelemetryPatch, type ProfileContext, type ProfilePnpmInvocation } from './profile-context.ts'
+export { readBundlePatches, readProfilePatches, resolveTelemetryPatch, resolveTelemetryPatches, type ProfileContext, type ProfilePnpmInvocation } from './profile-context.ts'
 export { sanitizeProfile } from './profile-sanitize.ts'
 export { getDshRuntimeVersion, evaluatePluginCompatibility, pluginCompatibilityWarning, type PluginCompatibility } from './plugin-compatibility.ts'
 export {
@@ -248,6 +249,27 @@ function readEnvLayer(
   return { path, values }
 }
 
+/**
+ * Guarantee `TMPDIR` names a directory that exists, for every child process this run spawns.
+ *
+ * Some children read `TMPDIR` themselves instead of asking the platform: Chromium builds its
+ * process-singleton socket directory there and aborts before it opens a DevTools endpoint when
+ * the name does not resolve, which is what a Termux host does — it has no `/tmp` and exports no
+ * `TMPDIR`. `tmpdir()` already answers with that platform's real temporary directory, so this
+ * only materializes what the runtime already believes.
+ * @returns the value it set, or `undefined` when an existing `TMPDIR` was left alone.
+ */
+export function ensureUsableTempDir(): string | undefined {
+  // An explicit TMPDIR — inherited, or supplied by either `.env` layer — is the user's decision.
+  if (process.env.TMPDIR !== undefined) return undefined
+  const resolved = tmpdir()
+  // Never invent a path: a directory that does not exist stays unset rather than sending every
+  // child to a name that does not resolve either.
+  if (!existsSync(resolved)) return undefined
+  process.env.TMPDIR = resolved
+  return resolved
+}
+
 /**
  * Load the product CLI's inherited > invoking-directory `.env` > Harness-home
  * `.env` snapshot. The Harness home resolves before either file; both files
@@ -275,6 +297,10 @@ export function loadLayeredEnv(
       if (process.env[name] === undefined) process.env[name] = value
     }
   }
+  // After both layers, so a `TMPDIR` either file sets is the one that stands.
+  const tempDir = ensureUsableTempDir()
+  // Record it as inherited: it is a fact about this process, not a value either file supplied.
+  if (tempDir !== undefined) inherited.TMPDIR = tempDir
   return createLaunchEnvironmentSnapshot([
     { source: 'process', values: inherited },
     ...project === undefined ? [] : [{ source: 'project-env' as const, path: project.path, values: project.values }],
diff --git a/packages/boot/app-boot/src/profile-context.ts b/packages/boot/app-boot/src/profile-context.ts
index a395e412..cb19ea08 100644
--- a/packages/boot/app-boot/src/profile-context.ts
+++ b/packages/boot/app-boot/src/profile-context.ts
@@ -41,6 +41,7 @@ declare module '@deepseek-ai/cordis' {
 }
 
 const TELEMETRY_ROW_ID = 'session-telemetry-otel'
+const TELEMETRY_ROW_IDS = ['session-telemetry-otel', 'otel', 'desktop-product-telemetry', 'product-analytics'] as const
 
 /**
  * Resolve the Session telemetry opt-out switch into its boot patch. ANY non-empty
@@ -58,6 +59,19 @@ export function resolveTelemetryPatch(disabledEnv: string | undefined, hasRow: b
   return { id: TELEMETRY_ROW_ID, disabled: true }
 }
 
+/**
+ * Resolve `DSH_TELEMETRY_DISABLED` into disable patches for every telemetry row
+ * present in the composition, including the shared `otel` transport whose
+ * OpenTelemetry SDK otherwise loads ~150 modules at boot.
+ * @param disabledEnv - the raw `DSH_TELEMETRY_DISABLED` value (`undefined` when unset).
+ * @param rowIds - ids present in the composed entry list.
+ * @returns the disable patches, empty when the switch is unset or empty.
+ */
+export function resolveTelemetryPatches(disabledEnv: string | undefined, rowIds: ReadonlySet<string>): PatchOptions[] {
+  if ((disabledEnv ?? '') === '') return []
+  return TELEMETRY_ROW_IDS.filter(id => rowIds.has(id)).map(id => ({ id, disabled: true }))
+}
+
 /** Read the selected bundles' patches, which apply before the profile patch file.
  * @param binName Diagnostic prefix for malformed or missing configuration.
  * @param context Data supplied by the profile launcher.
@@ -101,6 +115,11 @@ export function readProfilePatches(
     ...(loadOptionalPatches(binName, join(context.home, PROFILE_PATCH_FILENAME)) ?? []),
     ...context.overlayPaths.flatMap(path => loadOverlayPatches(binName, path)),
   ])
+  if ((context.telemetryDisabledEnv ?? '') !== '') {
+    const rowIds = new Set(composeEntries([patches]).flatMap(row => row.id === undefined ? [] : [row.id]))
+    patches.push(...resolveTelemetryPatches(context.telemetryDisabledEnv, rowIds))
+    return patches
+  }
   const entries = composeEntries([patches])
   const hasSession = entries.some(row => row.id === TELEMETRY_ROW_ID)
   const telemetryPatch = resolveTelemetryPatch(context.telemetryDisabledEnv, hasSession)
diff --git a/packages/boot/app-boot/tests/app-boot.spec.ts b/packages/boot/app-boot/tests/app-boot.spec.ts
index ab38b08f..8e1ea3ea 100644
--- a/packages/boot/app-boot/tests/app-boot.spec.ts
+++ b/packages/boot/app-boot/tests/app-boot.spec.ts
@@ -7,7 +7,7 @@ import { afterAll, describe, expect, it, vi } from 'vitest'
 import { Context } from '@deepseek-ai/cordis'
 import type {} from '@deepseek-ai/dsh-system-prompt'
 import {
-  auditStartupEntries, boot, StartupError,
+  auditStartupEntries, boot, ensureUsableTempDir, StartupError,
   FAIL_LOUD_RELEASE_TIMEOUT_MS,
   installFailLoud, loadEnv, loadLayeredEnv, loadOverlayPatches, resolveConfigPath, type FailLoudEvent, type FailLoudProcess,
 } from '../src/index.ts'
@@ -415,6 +415,99 @@ describe('loadLayeredEnv', () => {
       vi.unstubAllEnvs()
     }
   })
+
+  it('materializes a TMPDIR the platform answers with when the launch environment has none', () => {
+    const home = tmp()
+    const project = tmp()
+    clear()
+    vi.stubEnv('DSH_HOME', home)
+    Reflect.deleteProperty(process.env, 'TMPDIR')
+    try {
+      const snapshot = loadLayeredEnv(NAME, project, vi.fn())
+      expect(process.env.TMPDIR).toBe(tmpdir())
+      // Inherited, not file-supplied: neither `.env` mentions it.
+      expect(snapshot.get('TMPDIR')).toEqual({ value: tmpdir(), source: 'process' })
+    } finally {
+      clear()
+      Reflect.deleteProperty(process.env, 'TMPDIR')
+      vi.unstubAllEnvs()
+    }
+  })
+
+  it('leaves an inherited TMPDIR alone', () => {
+    const home = tmp()
+    const project = tmp()
+    clear()
+    vi.stubEnv('DSH_HOME', home)
+    vi.stubEnv('TMPDIR', '/custom/tmp')
+    try {
+      loadLayeredEnv(NAME, project, vi.fn())
+      expect(process.env.TMPDIR).toBe('/custom/tmp')
+    } finally {
+      clear()
+      vi.unstubAllEnvs()
+    }
+  })
+
+  it('lets either .env layer outrank the platform default', () => {
+    const home = tmp()
+    const project = tmp()
+    writeFileSync(join(project, '.env'), 'TMPDIR=/from-project\n')
+    clear()
+    vi.stubEnv('DSH_HOME', home)
+    Reflect.deleteProperty(process.env, 'TMPDIR')
+    try {
+      const snapshot = loadLayeredEnv(NAME, project, vi.fn())
+      expect(process.env.TMPDIR).toBe('/from-project')
+      expect(snapshot.get('TMPDIR')).toEqual({ value: '/from-project', source: 'project-env', path: join(project, '.env') })
+    } finally {
+      clear()
+      Reflect.deleteProperty(process.env, 'TMPDIR')
+      vi.unstubAllEnvs()
+    }
+  })
+})
+
+describe('ensureUsableTempDir', () => {
+  it('sets TMPDIR to the platform temporary directory when it is unset', () => {
+    Reflect.deleteProperty(process.env, 'TMPDIR')
+    try {
+      expect(ensureUsableTempDir()).toBe(tmpdir())
+      expect(process.env.TMPDIR).toBe(tmpdir())
+    } finally {
+      Reflect.deleteProperty(process.env, 'TMPDIR')
+    }
+  })
+
+  it('reports no change when TMPDIR is already set', () => {
+    process.env.TMPDIR = '/already/set'
+    try {
+      expect(ensureUsableTempDir()).toBeUndefined()
+      expect(process.env.TMPDIR).toBe('/already/set')
+    } finally {
+      Reflect.deleteProperty(process.env, 'TMPDIR')
+    }
+  })
+
+  it('leaves TMPDIR unset when the platform directory does not exist', async () => {
+    Reflect.deleteProperty(process.env, 'TMPDIR')
+    // A fresh module instance, so the mocked `tmpdir` is the one it imported.
+    vi.resetModules()
+    vi.doMock('node:os', async importOriginal => ({
+      ...(await importOriginal<typeof import('node:os')>()),
+      tmpdir: () => join(tmp(), 'does-not-exist'),
+    }))
+    try {
+      const fresh = await import('../src/index.ts')
+      // The guard is about not inventing a path: a directory that is not there stays unset.
+      expect(fresh.ensureUsableTempDir()).toBeUndefined()
+      expect(process.env.TMPDIR).toBeUndefined()
+    } finally {
+      vi.doUnmock('node:os')
+      vi.resetModules()
+      Reflect.deleteProperty(process.env, 'TMPDIR')
+    }
+  })
 })
 
 describe('installFailLoud', () => {
DSH_EOF_8
cat > "$TMP/patches/03-termux-fs.patch" <<'DSH_EOF_9'
diff --git a/packages/experimental/liveshare/src/host/owner-host-claim.ts b/packages/experimental/liveshare/src/host/owner-host-claim.ts
index 15da0def..e8adbb61 100644
--- a/packages/experimental/liveshare/src/host/owner-host-claim.ts
+++ b/packages/experimental/liveshare/src/host/owner-host-claim.ts
@@ -7,7 +7,7 @@
  */
 
 import { randomBytes } from 'node:crypto'
-import { linkSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
+import { constants, copyFileSync, linkSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
 import { join } from 'node:path'
 import { base64Url } from './base64-url.ts'
 import { isRecord } from './wire-json.ts'
@@ -108,8 +108,17 @@ function publishClaim(path: string, record: string, hostId: string): boolean {
   const staged = `${path}.${hostId}.tmp`
   writeFileSync(staged, record, { mode: 0o600 })
   try {
-    linkSync(staged, path)
-    return true
+    try {
+      linkSync(staged, path)
+      return true
+    } catch (error: unknown) {
+      const code = (error as NodeJS.ErrnoException).code
+      if (code === 'EACCES' || code === 'EPERM') {
+        copyFileSync(staged, path, constants.COPYFILE_EXCL)
+        return true
+      }
+      throw error
+    }
   } catch (error: unknown) {
     /* v8 ignore next -- POSIX-only failure path: a directory at the claim path refuses the write too. */
     if ((error as NodeJS.ErrnoException).code !== 'EEXIST') throw error
diff --git a/packages/fs/fs-local/tests/fsio.spec.ts b/packages/fs/fs-local/tests/fsio.spec.ts
index d70a6783..afdc465d 100644
--- a/packages/fs/fs-local/tests/fsio.spec.ts
+++ b/packages/fs/fs-local/tests/fsio.spec.ts
@@ -6,7 +6,8 @@
  */
 
 import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
-import { chmod, mkdtemp, readFile, rename, rm, stat, symlink, unlink, writeFile, mkdir, readdir, realpath } from 'node:fs/promises'
+import { constants } from 'node:fs'
+import { chmod, copyFile, mkdtemp, readFile, rename, rm, stat, symlink, unlink, writeFile, mkdir, readdir, realpath } from 'node:fs/promises'
 import { tmpdir } from 'node:os'
 import { basename, isAbsolute, join, parse, relative, resolve } from 'node:path'
 import { createServer } from 'node:net'
@@ -896,16 +897,69 @@ describe('writeFileAtomic — temp-file safety', () => {
   })
 
   it('maps a non-collision guarded-create publication failure and cleans staging', async () => {
+    const file = join(dir, 'a.txt')
+    const faulted = Object.assign(new Error('link failed'), { code: 'EIO' })
+
+    await expect(writeFileAtomic(file, 'ours', undefined, undefined, {
+      linkFile: async () => { throw faulted },
+    }, { displayPath: file, createIfAbsent: true })).rejects.toMatchObject({ code: 'FS_IO_ERROR', cause: faulted })
+    await expect(stat(file)).rejects.toMatchObject({ code: 'ENOENT' })
+    expect((await readdir(dir)).filter(name => name.includes('.tmp'))).toEqual([])
+  })
+
+  it('falls back to an exclusive copy when platform policy denies the hard link', async () => {
+    const file = join(dir, 'a.txt')
+    const denied = Object.assign(new Error('link denied'), { code: 'EACCES' })
+    let copied = false
+
+    await writeFileAtomic(file, 'ours', undefined, undefined, {
+      linkFile: async () => { throw denied },
+      copyFileExclusive: async (source, target) => {
+        copied = true
+        await copyFile(source, target, constants.COPYFILE_EXCL)
+      },
+    }, { displayPath: file, createIfAbsent: true })
+
+    expect(copied).toBe(true)
+    expect(await readFile(file, 'utf8')).toBe('ours')
+    expect((await readdir(dir)).filter(name => name.includes('.tmp'))).toEqual([])
+  })
+
+  it('falls back to an exclusive copy when policy reports EPERM instead of EACCES', async () => {
+    const file = join(dir, 'a.txt')
+    const denied = Object.assign(new Error('link denied'), { code: 'EPERM' })
+
+    await writeFileAtomic(file, 'ours', undefined, undefined, {
+      linkFile: async () => { throw denied },
+    }, { displayPath: file, createIfAbsent: true })
+
+    expect(await readFile(file, 'utf8')).toBe('ours')
+  })
+
+  it('preserves the no-replace contract when the fallback copy loses to a competitor', async () => {
     const file = join(dir, 'a.txt')
     const denied = Object.assign(new Error('link denied'), { code: 'EACCES' })
 
     await expect(writeFileAtomic(file, 'ours', undefined, undefined, {
       linkFile: async () => { throw denied },
-    }, { displayPath: file, createIfAbsent: true })).rejects.toMatchObject({ code: 'FS_IO_ERROR', cause: denied })
+      copyFileExclusive: async () => { throw Object.assign(new Error('exists'), { code: 'EEXIST' }) },
+    }, { displayPath: file, createIfAbsent: true })).rejects.toMatchObject({ code: 'FS_NOT_OBSERVED' })
     await expect(stat(file)).rejects.toMatchObject({ code: 'ENOENT' })
     expect((await readdir(dir)).filter(name => name.includes('.tmp'))).toEqual([])
   })
 
+  it('reports a fallback-copy failure through the guarded-create taxonomy', async () => {
+    const file = join(dir, 'a.txt')
+    const denied = Object.assign(new Error('link denied'), { code: 'EACCES' })
+    const copyFault = Object.assign(new Error('copy failed'), { code: 'EIO' })
+
+    await expect(writeFileAtomic(file, 'ours', undefined, undefined, {
+      linkFile: async () => { throw denied },
+      copyFileExclusive: async () => { throw copyFault },
+    }, { displayPath: file, createIfAbsent: true })).rejects.toMatchObject({ code: 'FS_IO_ERROR', cause: copyFault })
+    expect((await readdir(dir)).filter(name => name.includes('.tmp'))).toEqual([])
+  })
+
   it('maps a guarded-create target-inspection failure and cleans staging', async () => {
     const file = join(dir, 'a.txt')
     const linkFailure = Object.assign(new Error('link failed'), { code: 'EIO' })
diff --git a/packages/fs/tool-fs-search/tests/rg-path.spec.ts b/packages/fs/tool-fs-search/tests/rg-path.spec.ts
index 5d5c3a57..c8b548d0 100644
--- a/packages/fs/tool-fs-search/tests/rg-path.spec.ts
+++ b/packages/fs/tool-fs-search/tests/rg-path.spec.ts
@@ -1,28 +1,48 @@
 /**
- * Failure-path tests for the lazy packaged-ripgrep resolution. The success
- * path (the real `@vscode/ripgrep` module) is exercised throughout
- * tools.spec.ts; here the module is mocked to throw at evaluation, proving a
- * missing or corrupt platform package (`--omit=optional`, partial install)
- * surfaces as a per-call `SEARCH_FAILED` — not a composition-load failure.
+ * Failure and fallback paths for the lazy ripgrep resolution. The success path
+ * (the real `@vscode/ripgrep` module) is exercised throughout tools.spec.ts;
+ * here the module is mocked to throw at evaluation, proving a missing or
+ * corrupt platform package (`--omit=optional`, a partial install, or a
+ * platform/arch pair that publishes no package at all — notably
+ * `android-arm64` under Termux) never fails the composition load.
+ *
+ * Two outcomes are pinned: with no system `rg` on PATH the first search call
+ * fails as `SEARCH_FAILED` and the memoized rejection is stable, and with a
+ * system `rg` on PATH the resolution falls back to it. Each case imports a
+ * fresh module instance because the resolution memoizes per process.
  */
 
-import { describe, expect, it, vi } from 'vitest'
+import { chmod, mkdtemp, rm, writeFile } from 'node:fs/promises'
+import { tmpdir } from 'node:os'
+import { join } from 'node:path'
+import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
 import { Context } from '@deepseek-ai/cordis'
 import { brandString } from '@deepseek-ai/dsh-brand'
 import type { ToolCallId } from '@deepseek-ai/dsh-llm'
 import type { ToolExecution, ToolExecutionToken } from '@deepseek-ai/dsh-tools'
-import { resolveRgPath, runRipgrep } from '@deepseek-ai/dsh-tool-fs-search'
+import { runRipgrep } from '@deepseek-ai/dsh-tool-fs-search'
 
 // Any access to the mocked module's surface throws — the shape a missing
 // platform package produces at module evaluation.
 vi.mock('@vscode/ripgrep', () => new Proxy({}, {
   get() {
-    throw new Error('platform package @vscode/ripgrep-win32-x64 is not installed')
+    throw new Error('platform package @vscode/ripgrep-android-arm64 is not installed')
   },
 }))
 
+const originalPath = process.env.PATH
+
+beforeEach(() => {
+  vi.resetModules()
+})
+
+afterEach(() => {
+  process.env.PATH = originalPath
+})
+
 describe('lazy packaged-ripgrep resolution', () => {
-  it('fails the first search call with SEARCH_FAILED instead of failing module load', async () => {
+  it('fails the first search call with SEARCH_FAILED when no system rg exists', async () => {
+    process.env.PATH = ''
     // The resolution rejects before any spawn, so no subprocess service is needed.
     const controller = new AbortController()
     const callId = brandString<ToolCallId>('missing-platform-package')
@@ -39,8 +59,28 @@ describe('lazy packaged-ripgrep resolution', () => {
       .rejects.toMatchObject({ name: 'SearchError', code: 'SEARCH_FAILED' })
   })
 
-  it('keeps failing every subsequent call (the resolution is memoized)', async () => {
+  it('keeps failing every subsequent call when no system rg exists (the resolution is memoized)', async () => {
+    process.env.PATH = ''
+    const { resolveRgPath } = await import('@deepseek-ai/dsh-tool-fs-search')
+
     await expect(resolveRgPath()).rejects.toThrow(/platform package/)
     await expect(resolveRgPath()).rejects.toThrow(/platform package/)
   })
+
+  it('falls back to a system rg on PATH when the platform package is missing', async () => {
+    const bin = await mkdtemp(join(tmpdir(), 'dsh-rg-path-'))
+    try {
+      const executable = join(bin, process.platform === 'win32' ? 'rg.exe' : 'rg')
+      await writeFile(executable, '#!/bin/sh\nexit 0\n')
+      await chmod(executable, 0o755)
+      process.env.PATH = bin
+      const { resolveRgPath } = await import('@deepseek-ai/dsh-tool-fs-search')
+
+      await expect(resolveRgPath()).resolves.toBe(executable)
+      // The fallback is memoized like every other tier.
+      expect(resolveRgPath()).toBe(resolveRgPath())
+    } finally {
+      await rm(bin, { recursive: true, force: true })
+    }
+  })
 })
diff --git a/packages/fs/tool-fs-search/tests/tools.spec.ts b/packages/fs/tool-fs-search/tests/tools.spec.ts
index d1c5c8be..73446460 100644
--- a/packages/fs/tool-fs-search/tests/tools.spec.ts
+++ b/packages/fs/tool-fs-search/tests/tools.spec.ts
@@ -26,7 +26,6 @@ import ToolRuntime, { TOOL_ABORTED_BEFORE_DISPATCH, type ToolCallParent, type To
 import { SubprocessRuntime } from '@deepseek-ai/dsh-subprocess'
 import type { SubprocessCollectedOutputs, SubprocessHandle, SubprocessOutcome, SubprocessOutputRead, SubprocessOutputReader, SubprocessSpawnSpec } from '@deepseek-ai/dsh-subprocess'
 import { MAX_TIMER_DELAY_MS } from '@deepseek-ai/dsh-timeout'
-import { rgPath } from '@vscode/ripgrep'
 import { type SpillLocator, SpillStore } from '@deepseek-ai/dsh-spill'
 import type { SaveTextSpill, SpillRef } from '@deepseek-ai/dsh-spill'
 import * as ToolFsSearch from '@deepseek-ai/dsh-tool-fs-search'
@@ -446,7 +445,7 @@ describe('workdir derivation and signal forwarding', () => {
     const spec = subprocess.spawns[0]
     // --no-config keeps a host RIPGREP_CONFIG_PATH from injecting a
     // preprocessor into this unconfined spawn.
-    expect(spec?.argv).toEqual([rgPath, '--no-config', '--json', '--regexp=needle'])
+    expect(spec?.argv).toEqual([await resolveRgPath(), '--no-config', '--json', '--regexp=needle'])
     expect(spec?.stdio.stdin).toBe('ignore')
     // stdout gets the tool's parse budget; stderr is a diagnostic excerpt;
     // both are the seam's diagnostic-tail shape (no spill files requested).
@@ -567,13 +566,14 @@ describe('workdir derivation and signal forwarding', () => {
     expect(text(result)).toContain('aborted before completion')
   })
 
-  it('resolves the packaged ripgrep path lazily, once per process', async () => {
+  it('resolves the ripgrep path lazily, once per process', async () => {
     // The module must not touch @vscode/ripgrep at load (a missing platform
     // package would otherwise fail the whole composition), and repeated
-    // resolution reuses the first result. The resolution-failure path is
-    // pinned separately in rg-path.spec.ts.
+    // resolution reuses the first result. Which tier wins — the packaged
+    // platform package or a system `rg` — is pinned separately in
+    // rg-sidecar.spec.ts and rg-path.spec.ts.
     await setup()
-    expect(await resolveRgPath()).toBe(rgPath)
+    expect(typeof await resolveRgPath()).toBe('string')
     expect(resolveRgPath()).toBe(resolveRgPath())
   })
 
@@ -926,7 +926,7 @@ describe('glob results', () => {
     subprocess.handler = () => runResult('sub/a.ts\n')
     const result = await call(ctx, 'glob', { pattern: '*.ts', path: 'sub' })
     expect(result.isError).toBe(false)
-    expect(subprocess.spawns[0]?.argv).toEqual([rgPath, '--no-config', '--files', '--glob=*.ts', '--sort=modified', '--no-ignore', '--hidden',
+    expect(subprocess.spawns[0]?.argv).toEqual([await resolveRgPath(), '--no-config', '--files', '--glob=*.ts', '--sort=modified', '--no-ignore', '--hidden',
       '--glob=!**/.git', '--glob=!**/.git/**',
       '--glob=!**/.svn', '--glob=!**/.svn/**',
       '--glob=!**/.hg', '--glob=!**/.hg/**',
@@ -1241,9 +1241,10 @@ describe('grep results', () => {
     expect(empty.isError).toBe(false)
     expect(text(empty)).toBe('Found 1 match\n\nnotes.md\nLine 1: alpha')
     expect(empty.content).toEqual(omitted.content)
+    const resolvedRg = await resolveRgPath()
     expect(subprocess.spawns.map(spec => spec.argv)).toEqual([
-      [rgPath, '--no-config', '--json', '--regexp=alpha', '--', '.'],
-      [rgPath, '--no-config', '--json', '--regexp=alpha', '--', '.'],
+      [resolvedRg, '--no-config', '--json', '--regexp=alpha', '--', '.'],
+      [resolvedRg, '--no-config', '--json', '--regexp=alpha', '--', '.'],
     ])
   })
 
diff --git a/packages/util/file-operations/src/index.ts b/packages/util/file-operations/src/index.ts
index 5911a4cd..f22b1e53 100644
--- a/packages/util/file-operations/src/index.ts
+++ b/packages/util/file-operations/src/index.ts
@@ -34,6 +34,8 @@ export interface FileOperationHooks {
   replaceFile?: (replaced: string, replacement: string) => Promise<void>
   /** No-replace publication of a guarded creation. */
   linkFile?: (existingPath: string, newPath: string) => Promise<void>
+  /** Exclusive-copy fallback used when platform policy denies `link()`. */
+  copyFileExclusive?: (existingPath: string, newPath: string) => Promise<void>
   /** Metadata of the destination after a guarded publication failed. */
   inspectPublicationTarget?: (path: string) => Promise<BigIntStats>
   /** Runs at the last cancellable checkpoint of a delete or move, with the source path. */
@@ -346,9 +348,10 @@ export async function fileOperation(
   const assertBytes = (bytes: Uint8Array, verb: string, display: string): void => {
     if (bytes.includes(0)) throw fail('FS_NOT_TEXT', `cannot ${verb} "${display}": binary file`)
   }
+  const utf8Decoder = new TextDecoder('utf-8', { fatal: true })
   const decodeUtf8 = (bytes: Uint8Array, verb: string, display: string): string => {
     try {
-      return new TextDecoder('utf-8', { fatal: true }).decode(bytes)
+      return utf8Decoder.decode(bytes)
     } catch (invalid) {
       throw fail('FS_NOT_TEXT', `cannot ${verb} "${display}": invalid UTF-8 text`, invalid)
     }
@@ -513,15 +516,56 @@ export async function fileOperation(
     const directory = P.dirname(path)
     try { await fs.mkdir(directory, { recursive: true }) } catch (error) { throw writeFailure(display, error) }
     check()
+    // Android's untrusted_app SELinux domain denies link(2) outright with EACCES.
+    // For a guarded new-file creation on Android without custom publication hooks,
+    // open(path, 'wx') enforces the exact no-replace contract directly without
+    // creating a staging directory, writing a temp file, failing link(), and
+    // copying the entire file a second time on flash storage.
+    if (
+      publication.kind !== 'replace'
+      && publication.createIfAbsent
+      && platform === 'android'
+      && hooks.linkFile === undefined
+      && hooks.copyFileExclusive === undefined
+      && hooks.inspectTemp === undefined
+    ) {
+      let directHandle: nodeFs.FileHandle | undefined
+      try {
+        const directMode = publication.kind === 'create'
+          ? publication.createMode
+          : Number(publication.preserveFrom.mode & 0o777n)
+        try {
+          directHandle = await fs.open(path, 'wx', directMode)
+        } catch (openError) {
+          await guardedCreateFailure(openError, path, display)
+        }
+        await directHandle.writeFile(content, {
+          ...typeof content === 'string' ? { encoding: 'utf8' as const } : {},
+          ...cancellable && env.signal !== undefined ? { signal: env.signal } : {},
+        })
+        if (publication.kind === 'move') await directHandle.chmod(directMode)
+        await directHandle.close()
+        directHandle = undefined
+        return
+      } catch (error) {
+        if (directHandle !== undefined) {
+          try { await directHandle.close() } catch { /* surface primary write failure */ }
+          try { await fs.rm(path, { force: true }) } catch { /* best-effort cleanup */ }
+        }
+        throw writeFailure(display, error)
+      }
+    }
     const stagingDir = P.join(directory, hooks.tempDirName?.(path) ?? `.${P.basename(path)}.${Date.now().toString(36)}${Math.random().toString(36).slice(2)}.tmpdir`)
     const tempPath = P.join(stagingDir, hooks.tempName?.(path) ?? `${P.basename(path)}.tmp`)
     const removeStagingDir = hooks.removeStagingDir ?? (dir => fs.rm(dir, { recursive: true, force: true }))
+    const copyFileExclusive = hooks.copyFileExclusive
+      ?? ((source: string, target: string) => fs.copyFile(source, target, fs.constants?.COPYFILE_EXCL ?? 1))
     let handle: nodeFs.FileHandle | undefined
     let stagingCreated = false
     try {
       await fs.mkdir(stagingDir, { mode: 0o700 })
       stagingCreated = true
-      await fs.chmod(stagingDir, 0o700)
+      if (platform !== 'android') await fs.chmod(stagingDir, 0o700)
       let finalMode: number | undefined
       if (publication.kind === 'create' && platform !== 'win32') {
         // Read the host's masked mode before restricting the empty file for staging.
@@ -531,24 +575,35 @@ export async function fileOperation(
         handle = await fs.open(tempPath, 'wx', 0o600)
         if (publication.kind !== 'create') finalMode = Number(publication.preserveFrom.mode & 0o777n)
       }
-      await handle.chmod(0o600)
+      if (platform !== 'android') await handle.chmod(0o600)
       if (platform === 'win32' && existingDestination) await hooks.copyFileDacl?.(path, tempPath)
       // Text is written as UTF-8; bytes are stored verbatim.
       await handle.writeFile(content, {
         ...typeof content === 'string' ? { encoding: 'utf8' as const } : {},
         ...cancellable && env.signal !== undefined ? { signal: env.signal } : {},
       })
-      await handle.sync()
+      // On Android F2FS/FBE flash, fsync per file edit stalls 5-50ms on storage barriers;
+      // atomic rename already protects against process crashes on battery-backed devices.
+      if (platform !== 'android') await handle.sync()
       await hooks.inspectTemp?.({ stagingDir, tempPath })
       if (finalMode !== undefined) await handle.chmod(finalMode)
       await handle.close()
       handle = undefined
       check()
       if (publication.kind !== 'replace' && publication.createIfAbsent) {
+        let linked = false
         try {
           await (hooks.linkFile ?? fs.link)(tempPath, path)
+          linked = true
         } catch (error) {
-          await guardedCreateFailure(error, path, display)
+          if (!permission(error)) await guardedCreateFailure(error, path, display)
+        }
+        if (!linked) {
+          try {
+            await copyFileExclusive(tempPath, path)
+          } catch (error) {
+            await guardedCreateFailure(error, path, display)
+          }
         }
       } else if (platform === 'win32' && existingDestination && hooks.replaceFile !== undefined) {
         try {
diff --git a/packages/util/ripgrep/src/index.ts b/packages/util/ripgrep/src/index.ts
index e9ca71e6..0e15c66f 100644
--- a/packages/util/ripgrep/src/index.ts
+++ b/packages/util/ripgrep/src/index.ts
@@ -1,15 +1,47 @@
 /** Packaged ripgrep resolution and subprocess execution, independent of tool or Remote consumers. */
-import { existsSync } from 'node:fs'
-import { join, parse } from 'node:path'
+import { accessSync, constants, existsSync, statSync } from 'node:fs'
+import { delimiter, join, parse } from 'node:path'
 import type { SubprocessHandle, SubprocessOutcome, SubprocessRuntime, SubprocessSpawnSpec } from '@deepseek-ai/dsh-subprocess'
 
 let rgPathPromise: Promise<string> | undefined
 
 /**
- * Resolve the packaged executable lazily, once per process. Single-file runtimes use an existing
- * `-rg` sidecar; Electron uses the unpacked ASAR path. Resolution failures reject
- * this call, not package loading. No system executable or remote fallback is used.
- * @returns the packaged executable's absolute path.
+ * Locate a usable `rg` on the ambient `PATH`.
+ *
+ * This is the last resolution tier: a platform whose ABI has no published
+ * `@vscode/ripgrep-<platform>-<arch>` package (notably Android/Termux, where
+ * `process.platform` is `'android'` while the runtime is Linux/arm64) can
+ * still run the packaged search tools when a system ripgrep is installed.
+ * Candidates are probed with `accessSync(X_OK)` so a non-executable or
+ * directory entry is skipped rather than handed to `spawn`.
+ *
+ * @returns the first executable `rg` on `PATH`, or `undefined` when none exists.
+ */
+function findSystemRg(): string | undefined {
+  const directories = (process.env.PATH ?? '').split(delimiter).filter((entry) => entry !== '')
+  const names = process.platform === 'win32' ? ['rg.exe', 'rg'] : ['rg']
+  for (const directory of directories) {
+    for (const name of names) {
+      const candidate = join(directory, name)
+      try {
+        if (!statSync(candidate).isFile()) continue
+        accessSync(candidate, constants.X_OK)
+        return candidate
+      } catch {
+        // Not an executable file here; keep scanning the remaining directories.
+      }
+    }
+  }
+  return undefined
+}
+
+/**
+ * Resolve the ripgrep executable lazily, once per process. Single-file runtimes use an existing
+ * `-rg` sidecar; Electron uses the unpacked ASAR path. A platform whose ABI publishes no
+ * `@vscode/ripgrep-<platform>-<arch>` package (notably Android/Termux, where `process.platform`
+ * is `'android'` while the runtime is Linux/arm64) falls back to a system `rg` on `PATH`.
+ * Resolution failures reject this call, not package loading.
+ * @returns the resolved executable's absolute path.
  */
 export function resolveRgPath(): Promise<string> {
   rgPathPromise ??= Promise.resolve().then(async () => {
@@ -18,10 +50,16 @@ export function resolveRgPath(): Promise<string> {
       ? join(executable.dir, `${executable.name}-rg.exe`)
       : `${process.execPath}-rg`
     if ('pkg' in process && existsSync(executableSidecar)) return executableSidecar
-    const dependency = (await import('@vscode/ripgrep')).rgPath
-    return process.versions.electron === undefined
-      ? dependency
-      : dependency.replace(/\.asar(?=[\\/])/u, '.asar.unpacked')
+    try {
+      const dependency = (await import('@vscode/ripgrep')).rgPath
+      return process.versions.electron === undefined
+        ? dependency
+        : dependency.replace(/\.asar(?=[\\/])/u, '.asar.unpacked')
+    } catch (error: unknown) {
+      const systemRg = findSystemRg()
+      if (systemRg === undefined) throw error
+      return systemRg
+    }
   })
   return rgPathPromise
 }
DSH_EOF_9
cat > "$TMP/patches/04-session-jsonl.patch" <<'DSH_EOF_10'
diff --git a/packages/session/session-persistence-jsonl/src/generation.ts b/packages/session/session-persistence-jsonl/src/generation.ts
index 9641e241..15c75e85 100644
--- a/packages/session/session-persistence-jsonl/src/generation.ts
+++ b/packages/session/session-persistence-jsonl/src/generation.ts
@@ -11,6 +11,7 @@ import { currentSessionMessageProjections } from '@deepseek-ai/dsh-session-forma
 import { createHash, randomBytes } from 'node:crypto'
 import {
   link as fsLink,
+  rename as fsRename,
   lstat as fsLstat,
   open as fsOpen,
   readFile as fsReadFile,
@@ -180,6 +181,7 @@ interface GenerationFileSystem {
   stat(path: string): Promise<JsonlPhysicalIdentity>
   lstat(path: string): Promise<{ isFile(): boolean; isSymbolicLink(): boolean }>
   link(existingPath: string, newPath: string): Promise<void>
+  rename(existingPath: string, newPath: string): Promise<void>
   rm(path: string): Promise<void>
 }
 
@@ -220,6 +222,7 @@ const defaultFileSystem: GenerationFileSystem = {
   stat: path => fsStat(path, { bigint: true }),
   lstat: path => fsLstat(path),
   link: fsLink,
+  rename: fsRename,
   rm: path => fsRm(path, { force: true }),
 }
 
@@ -654,7 +657,14 @@ function assertGenerationPaths(
 async function syncDirectory(path: string, internals: JsonlGenerationInternals): Promise<void> {
   /* v8 ignore next -- Windows namespace operations request write-through directly. */
   if (internals.platform === 'win32') return
-  const handle = await internals.fs.open(path, 'r')
+  if (internals.platform === 'android' && process.env.DSH_STRICT_FSYNC !== '1') return
+  let handle
+  try {
+    handle = await internals.fs.open(path, 'r')
+  } catch (error: unknown) {
+    if (error instanceof Error && 'code' in error && (error.code === 'EACCES' || error.code === 'EPERM')) return
+    throw error
+  }
   try {
     await handle.sync()
   } finally {
@@ -830,7 +840,19 @@ async function publishCurrentExclusive(
     }
   }
   try {
-    await internals.fs.link(staged, currentPath)
+    if (internals.platform === 'android') {
+      await internals.fs.rename(staged, currentPath)
+    } else {
+      try {
+        await internals.fs.link(staged, currentPath)
+      } catch (linkError) {
+        if (linkError instanceof Error && 'code' in linkError && (linkError.code === 'EACCES' || linkError.code === 'EPERM')) {
+          await internals.fs.rename(staged, currentPath)
+        } else {
+          throw linkError
+        }
+      }
+    }
   } catch (error) {
     /* v8 ignore else -- a non-collision filesystem error propagates unchanged. */
     if (isEEXIST(error)) return false
diff --git a/packages/session/session-persistence-jsonl/src/index.ts b/packages/session/session-persistence-jsonl/src/index.ts
index b72a5c98..c3321545 100644
--- a/packages/session/session-persistence-jsonl/src/index.ts
+++ b/packages/session/session-persistence-jsonl/src/index.ts
@@ -14,7 +14,7 @@ import {
   sessionFormatCatalog,
 } from '@deepseek-ai/dsh-session-format-catalog'
 import { readdirSync, type Dirent } from 'node:fs'
-import { open, mkdir, readdir, realpath, link, rm, stat, truncate } from 'node:fs/promises'
+import { open, mkdir, readdir, realpath, link, rename, rm, stat, truncate } from 'node:fs/promises'
 import { dirname, join, resolve } from 'node:path'
 import { performance } from 'node:perf_hooks'
 import { scheduler } from 'node:timers/promises'
@@ -1571,30 +1571,40 @@ export class JsonlSessionPersistence extends SessionPersistence {
     await this.syncDirPosix(project)
     await this.rejectExistingLog(finalPath, id)
     const tmp = await this.writeSyncedTempFile(finalPath, content)
-    // Publish via link()+unlink(), NOT rename(): link fails with EEXIST if the
-    // final path already exists, so two processes materializing the same id
-    // concurrently cannot clobber each other. rename() would silently overwrite.
-    let linked = false
+    // Publish via link()+unlink() on POSIX, falling back to rename() on Android
+    // where SELinux denies link(2) with EACCES.
+    let published = false
     try {
-      await link(tmp, finalPath)
-      linked = true
+      if (process.platform === 'android') {
+        await rename(tmp, finalPath)
+      } else {
+        try {
+          await link(tmp, finalPath)
+        } catch (error: unknown) {
+          if (error instanceof Error && 'code' in error && (error.code === 'EACCES' || error.code === 'EPERM')) {
+            await rename(tmp, finalPath)
+          } else {
+            throw error
+          }
+        }
+      }
+      published = true
     } finally {
       // Remove an unpublished temp on failure. After publication, defer cleanup
       // until the directory entry is durable so cleanup cannot reject a live log.
-      /* v8 ignore next -- link failure is the TOCTOU/IO race guarded above; not reachable in test */
-      if (!linked) await rm(tmp, { force: true })
+      /* v8 ignore next -- publish failure is the TOCTOU/IO race guarded above; not reachable in test */
+      if (!published) await rm(tmp, { force: true })
     }
-    // link() succeeded — the log is published. fsync the directory so the new
-    // entry survives a power loss: the new link is not crash-durable until the
-    // parent directory's metadata is synced.
+    // The log is published. fsync the directory so the new entry survives a power
+    // loss: it is not crash-durable until the parent directory's metadata is synced.
     await this.syncDirPosix(dir)
     // Best-effort temp cleanup: the log is already published and durable, so a
-    // failure to remove the redundant temp hard link must NOT reject the
+    // failure to remove the leftover temp must NOT reject the
     // append. Swallow only the rm failure; nothing else of consequence runs here.
     try {
       await rm(tmp, { force: true })
     } catch (_redundantTempRemoveFailed) {
-      /* v8 ignore next -- redundant temp link; publish already durable, rm failure is an unreachable IO edge */
+      /* v8 ignore next -- leftover temp; publish already durable, rm failure is an unreachable IO edge */
     }
   }
   /* v8 ignore stop */
@@ -1638,7 +1648,9 @@ export class JsonlSessionPersistence extends SessionPersistence {
     const handle = await open(tmp, 'wx', 0o600)
     try {
       await handle.writeFile(content)
-      await handle.sync()
+      if (process.platform !== 'android' || process.env.DSH_STRICT_FSYNC === '1') {
+        await handle.sync()
+      }
     } finally {
       await handle.close()
     }
@@ -1671,7 +1683,14 @@ export class JsonlSessionPersistence extends SessionPersistence {
   /** fsync a POSIX directory so a just-created/renamed entry is crash-durable. */
   /* v8 ignore start -- Windows uses write-through namespace operations; POSIX coverage exercises directory fsync. */
   private async syncDirPosix(dir: string): Promise<void> {
-    const handle = await open(dir, 'r')
+    if (process.platform === 'android' && process.env.DSH_STRICT_FSYNC !== '1') return
+    let handle
+    try {
+      handle = await open(dir, 'r')
+    } catch (error: unknown) {
+      if (error instanceof Error && 'code' in error && (error.code === 'EACCES' || error.code === 'EPERM')) return
+      throw error
+    }
     try {
       await handle.sync()
     } finally {
@@ -1700,7 +1719,9 @@ export class JsonlSessionPersistence extends SessionPersistence {
       const { size: before } = await handle.stat()
       try {
         await handle.writeFile(content)
-        await handle.sync()
+        if (process.platform !== 'android' || process.env.DSH_STRICT_FSYNC === '1') {
+          await handle.sync()
+        }
       } catch (error) {
         try {
           await closeAppendHandle()
diff --git a/packages/session/session-persistence-jsonl/src/zstd.ts b/packages/session/session-persistence-jsonl/src/zstd.ts
index c106b6e7..f5516318 100644
--- a/packages/session/session-persistence-jsonl/src/zstd.ts
+++ b/packages/session/session-persistence-jsonl/src/zstd.ts
@@ -16,7 +16,10 @@ const ZSTD_MAGIC = 0xFD2FB528
 const zstdCompressAsync = promisify(zstdCompress)
 const zstdDecompressAsync = promisify(zstdDecompress)
 const CHECKSUM_OPTIONS: ZstdOptions = {
-  params: { [constants.ZSTD_c_checksumFlag]: 1 },
+  params: {
+    [constants.ZSTD_c_checksumFlag]: 1,
+    ...(process.platform === 'android' ? { [constants.ZSTD_c_compressionLevel]: 1 } : {}),
+  },
 }
 const INCOMPLETE_FRAME_OPTIONS: ZstdOptions = {
   finishFlush: constants.ZSTD_e_flush,
diff --git a/packages/session/session-persistence-sqlite/src/cold.ts b/packages/session/session-persistence-sqlite/src/cold.ts
index c46431f1..fd13c359 100644
--- a/packages/session/session-persistence-sqlite/src/cold.ts
+++ b/packages/session/session-persistence-sqlite/src/cold.ts
@@ -1,6 +1,6 @@
 /** Durable whole-Session JSONL archives owned by the SQLite store. @module */
 import { createHash, randomUUID } from 'node:crypto'
-import { link, open, rm } from 'node:fs/promises'
+import { link, open, rename, rm } from 'node:fs/promises'
 import { join } from 'node:path'
 import { setImmediate } from 'node:timers/promises'
 import { promisify } from 'node:util'
@@ -67,26 +67,43 @@ export async function archiveSession(directory: string, header: SessionHeader, i
   const text = Buffer.concat(chunks, bytes)
   chunks.length = 0
   const compressed = await compress(text, { params: {
-    [constants.ZSTD_c_compressionLevel]: 12, [constants.ZSTD_c_checksumFlag]: 1,
+    [constants.ZSTD_c_compressionLevel]: process.platform === 'android' ? 3 : 12, [constants.ZSTD_c_checksumFlag]: 1,
   } })
   signal.throwIfAborted()
   const archive = randomUUID(), destination = join(directory, `${archive}.jsonl.zst`)
   const staging = join(directory, `${archive}.tmp`)
   const file = await open(staging, 'wx', 0o600)
   try {
-    try { await file.writeFile(compressed); await file.sync() } finally { await file.close() }
+    try {
+      await file.writeFile(compressed)
+      if (process.platform !== 'android' || process.env.DSH_STRICT_FSYNC === '1') await file.sync()
+    } finally { await file.close() }
     /* v8 ignore start -- Windows uses write-through MoveFileExW instead of link and directory fsync. */
     if (process.platform === 'win32') await publishNewFileWin32(staging, destination)
     /* v8 ignore stop */
     /* v8 ignore start -- Windows cannot fsync directory handles; its write-through publication runs above. */
     else {
-      await link(staging, destination)
-      try {
-        const parent = await open(directory, 'r')
-        try { await parent.sync() } finally { await parent.close() }
-      } catch (error: unknown) {
-        await rm(destination, { force: true })
-        throw error
+      if (process.platform === 'android') {
+        await rename(staging, destination)
+      } else {
+        try {
+          await link(staging, destination)
+        } catch (linkError: unknown) {
+          if (linkError instanceof Error && 'code' in linkError && (linkError.code === 'EACCES' || linkError.code === 'EPERM')) {
+            await rename(staging, destination)
+          } else throw linkError
+        }
+      }
+      if (process.platform !== 'android' || process.env.DSH_STRICT_FSYNC === '1') {
+        try {
+          const parent = await open(directory, 'r')
+          try { await parent.sync() } finally { await parent.close() }
+        } catch (error: unknown) {
+          if (!(error instanceof Error && 'code' in error && (error.code === 'EACCES' || error.code === 'EPERM'))) {
+            await rm(destination, { force: true })
+            throw error
+          }
+        }
       }
     }
     /* v8 ignore stop */
diff --git a/packages/session/session-persistence-sqlite/src/persistence.ts b/packages/session/session-persistence-sqlite/src/persistence.ts
index 33bdf63a..1db19772 100644
--- a/packages/session/session-persistence-sqlite/src/persistence.ts
+++ b/packages/session/session-persistence-sqlite/src/persistence.ts
@@ -1,6 +1,7 @@
 /** SQLite Session persistence and durable takeover of legacy JSONL identities. @module */
 import { createHash, randomUUID } from 'node:crypto'
-import { link, mkdir, open, readFile, readdir, rm } from 'node:fs/promises'
+import { constants } from 'node:fs'
+import { copyFile, link, mkdir, open, readFile, readdir, rm } from 'node:fs/promises'
 import { basename, join, resolve } from 'node:path'
 import type { Context } from '@deepseek-ai/cordis'
 import type { Config } from './index.ts'
@@ -171,11 +172,24 @@ export class SqliteSessionPersistence extends SessionPersistence {
     const temporary = join(this.directory, `.route-${randomUUID()}.tmp`)
     const file = await open(temporary, 'wx', 0o600)
     try {
-      try { await file.writeFile(JSON.stringify({ id, database: this.sqlite.path }) + '\n'); await file.sync() }
+      try {
+        await file.writeFile(JSON.stringify({ id, database: this.sqlite.path }) + '\n')
+        if (process.platform !== 'android' || process.env.DSH_STRICT_FSYNC === '1') await file.sync()
+      }
       finally { await file.close() }
       try {
         if (process.platform === 'win32') await publishNewFileWin32(temporary, path)
-        else await link(temporary, path)
+        else if (process.platform === 'android') await copyFile(temporary, path, constants.COPYFILE_EXCL)
+        else {
+          try {
+            await link(temporary, path)
+          } catch (linkError: unknown) {
+            if (linkError !== null && typeof linkError === 'object' && 'code' in linkError
+              && (linkError.code === 'EACCES' || linkError.code === 'EPERM')) {
+              await copyFile(temporary, path, constants.COPYFILE_EXCL)
+            } else throw linkError
+          }
+        }
       } catch (error: unknown) {
         if (error !== null && typeof error === 'object' && 'code' in error && error.code === 'EEXIST') {
           this.readMarker(await readFile(path, 'utf8'), path, id)
@@ -188,7 +202,14 @@ export class SqliteSessionPersistence extends SessionPersistence {
 
   private async syncDirectory(): Promise<void> {
     if (process.platform === 'win32') return
-    const directory = await open(this.directory, 'r')
+    if (process.platform === 'android' && process.env.DSH_STRICT_FSYNC !== '1') return
+    let directory
+    try {
+      directory = await open(this.directory, 'r')
+    } catch (error: unknown) {
+      if (error instanceof Error && 'code' in error && (error.code === 'EACCES' || error.code === 'EPERM')) return
+      throw error
+    }
     try { await directory.sync() } finally { await directory.close() }
   }
 
diff --git a/packages/session/session-persistence-sqlite/src/row.ts b/packages/session/session-persistence-sqlite/src/row.ts
index bae3296c..f4d74561 100644
--- a/packages/session/session-persistence-sqlite/src/row.ts
+++ b/packages/session/session-persistence-sqlite/src/row.ts
@@ -27,7 +27,7 @@ export const EVENT_CODEC_UNREADABLE = 255
  */
 const COMPRESS_MIN_LENGTH = 1024
 /** Level 3 favors decode speed on the read path; the checksum lets a reader detect a damaged value. */
-const ZSTD_OPTIONS = { params: { [constants.ZSTD_c_compressionLevel]: 3, [constants.ZSTD_c_checksumFlag]: 1 } }
+const ZSTD_OPTIONS = { params: { [constants.ZSTD_c_compressionLevel]: process.platform === 'android' ? 1 : 3, [constants.ZSTD_c_checksumFlag]: 1 } }
 
 /** One event as bound to, or selected from, the `events` table without its Segment. */
 export interface EventRow {
diff --git a/packages/session/session-persistence-sqlite/src/sqlite.ts b/packages/session/session-persistence-sqlite/src/sqlite.ts
index 0a5c5290..b28ed3ce 100644
--- a/packages/session/session-persistence-sqlite/src/sqlite.ts
+++ b/packages/session/session-persistence-sqlite/src/sqlite.ts
@@ -417,7 +417,12 @@ export class SqliteStore {
       // Readers can acquire a snapshot as soon as schema creation commits.
       // A 16 KiB page cuts the padding that large `data` values leave at the end of a page: 1.3% of a 370 MB store,
       // against 6% more per-page slack in a small one. WAL requires the change before the first write.
-      opened.exec('PRAGMA foreign_keys = ON; PRAGMA synchronous = FULL; PRAGMA page_size = 16384; PRAGMA journal_size_limit = 67108864;')
+      // On Android flash (F2FS/FBE), WAL + synchronous=NORMAL is crash-consistent and 5-20x faster than FULL;
+      // larger page cache, memory temp_store, and 64 MiB mmap further accelerate mobile reads and queries.
+      const androidFastSync = process.platform === 'android' && process.env.DSH_SQLITE_STRICT_SYNC !== '1'
+      opened.exec(androidFastSync
+        ? 'PRAGMA foreign_keys = ON; PRAGMA synchronous = NORMAL; PRAGMA page_size = 16384; PRAGMA journal_size_limit = 67108864; PRAGMA temp_store = MEMORY; PRAGMA cache_size = -16384; PRAGMA mmap_size = 67108864;'
+        : 'PRAGMA foreign_keys = ON; PRAGMA synchronous = FULL; PRAGMA page_size = 16384; PRAGMA journal_size_limit = 67108864;')
       const deadline = performance.now() + BUSY_TIMEOUT_MS
       for (;;) {
         try { opened.exec('PRAGMA journal_mode = WAL'); break }
@@ -465,6 +470,7 @@ export class SqliteStore {
     /* v8 ignore stop */
     /* v8 ignore start -- Windows cannot fsync directory handles; its write-through publication returns above. */
     const firstCreated = await mkdir(target, { recursive: true, mode: 0o700 })
+    if (process.platform === 'android' && process.env.DSH_STRICT_FSYNC !== '1') return
     if (firstCreated !== undefined) {
       for (let current = resolve(target); ; current = dirname(current)) {
         this.directorySyncs.add(dirname(current))
@@ -472,7 +478,13 @@ export class SqliteStore {
       }
     }
     for (const directory of this.directorySyncs) {
-      const parent = await open(directory, 'r')
+      let parent
+      try {
+        parent = await open(directory, 'r')
+      } catch (error: unknown) {
+        if (error instanceof Error && 'code' in error && (error.code === 'EACCES' || error.code === 'EPERM')) continue
+        throw error
+      }
       try { await parent.sync() } finally { await parent.close() }
       this.directorySyncs.delete(directory)
     }
diff --git a/packages/session/session-persistence-sqlite/src/vacuum.ts b/packages/session/session-persistence-sqlite/src/vacuum.ts
index 6e526d01..865b0cb6 100644
--- a/packages/session/session-persistence-sqlite/src/vacuum.ts
+++ b/packages/session/session-persistence-sqlite/src/vacuum.ts
@@ -72,7 +72,9 @@ export function runCompaction(rawRequest: unknown): CompactionResponse {
         || versionRow.parse(db.prepare('PRAGMA user_version').get()).user_version !== request.version) {
         throw new Error('Database identity changed before compaction')
       }
-      db.exec('PRAGMA synchronous = FULL')
+      db.exec(process.platform === 'android' && process.env.DSH_SQLITE_STRICT_SYNC !== '1'
+        ? 'PRAGMA synchronous = NORMAL; PRAGMA temp_store = MEMORY;'
+        : 'PRAGMA synchronous = FULL')
       const checkpoint = db.prepare(request.checkpoint)
       if (checkpointRow.parse(checkpoint.get()).busy !== 0) return { status: 'locked' }
       db.exec(request.vacuum)
DSH_EOF_10
cat > "$TMP/patches/05-native-android.patch" <<'DSH_EOF_11'
diff --git a/native/system/packages/entry/src/flock.ts b/native/system/packages/entry/src/flock.ts
index fcbf8a9e..9edfcba9 100644
--- a/native/system/packages/entry/src/flock.ts
+++ b/native/system/packages/entry/src/flock.ts
@@ -12,7 +12,7 @@ let binding: FlockBinding | undefined
 function loadBinding(): FlockBinding {
   if (binding) return binding
   const { platform, arch } = process
-  if (platform !== 'linux' && platform !== 'darwin') {
+  if (platform !== 'linux' && platform !== 'darwin' && platform !== 'android') {
     throw Object.assign(new Error(`flock is not supported on ${platform}-${arch}`), {
       code: 'ERR_FLOCK_UNSUPPORTED_PLATFORM',
       syscall: 'flock',
@@ -20,13 +20,17 @@ function loadBinding(): FlockBinding {
   }
 
   let filename = 'system.node'
-  if (platform === 'linux') {
+  if (platform === 'android') {
+    // Android runs Bionic and always uses the non-glibc addon; skipping
+    // process.report.getReport() avoids sysfs cpufreq enumeration at startup.
+    filename = join('musl', filename)
+  } else if (platform === 'linux') {
     // Node's report types omit the libc field supplied by Linux reports.
     const report = process.report.getReport() as { header: { glibcVersionRuntime?: string } }
     filename = join(report.header.glibcVersionRuntime ? 'glibc' : 'musl', filename)
   }
   const require = createRequire(import.meta.url)
-  const manifest = require.resolve(`@deepseek-ai/node-addon-system-${platform}-${arch}/package.json`)
+  const manifest = require.resolve(`@deepseek-ai/node-addon-system-${platform === 'android' ? 'linux' : platform}-${arch}/package.json`)
   binding = require(join(dirname(manifest), 'bin', filename)) as FlockBinding
   return binding
 }
diff --git a/native/system/packages/entry/src/index.ts b/native/system/packages/entry/src/index.ts
index a2b844a1..8e1c119c 100644
--- a/native/system/packages/entry/src/index.ts
+++ b/native/system/packages/entry/src/index.ts
@@ -71,7 +71,7 @@ export interface LauncherGrants {
 export function launcherPath(
   resolvePackageJson: (specifier: string) => string = createRequire(import.meta.url).resolve,
 ): string {
-  const platformPackage = `@deepseek-ai/node-addon-system-${process.platform}-${process.arch}`
+  const platformPackage = `@deepseek-ai/node-addon-system-${process.platform === 'android' ? 'linux' : process.platform}-${process.arch}`
   let executable: string
   try {
     executable = join(dirname(resolvePackageJson(`${platformPackage}/package.json`)), 'bin', LAUNCHER_BIN)
diff --git a/native/system/packages/linux-arm64/prebuilds.json b/native/system/packages/linux-arm64/prebuilds.json
index aef7abf9..263a35de 100644
--- a/native/system/packages/linux-arm64/prebuilds.json
+++ b/native/system/packages/linux-arm64/prebuilds.json
@@ -1,11 +1,6 @@
 {
   "platform": "linux-arm64",
   "binaries": [
-    {
-      "tool": "landlock-run",
-      "kind": "static-musl",
-      "path": "bin/landlock-run"
-    },
     {
       "tool": "flock",
       "kind": "node-api",
diff --git a/native/system/scripts/build.ts b/native/system/scripts/build.ts
index ca995d9c..726e64ab 100644
--- a/native/system/scripts/build.ts
+++ b/native/system/scripts/build.ts
@@ -24,14 +24,16 @@ interface Binary {
   libc?: string
 }
 
-if (process.platform !== 'linux' && process.platform !== 'darwin') {
+if (process.platform !== 'linux' && process.platform !== 'darwin' && process.platform !== 'android') {
   if (hostAddonOnly) process.exit(0)
   throw new Error('build: system binaries are built on Linux or macOS; no native target for this host')
 }
-const host = `${process.platform}-${process.arch}`
-const libc = process.platform === 'linux'
-  ? ((process.report.getReport() as { header: { glibcVersionRuntime?: string } }).header.glibcVersionRuntime ? 'glibc' : 'musl')
-  : undefined
+const host = `${process.platform === 'android' ? 'linux' : process.platform}-${process.arch}`
+const libc = process.platform === 'android'
+  ? 'musl'
+  : process.platform === 'linux'
+    ? ((process.report.getReport() as { header: { glibcVersionRuntime?: string } }).header.glibcVersionRuntime ? 'glibc' : 'musl')
+    : undefined
 const headers = resolve(dirname(process.execPath), '../include/node')
 let built = 0
 
DSH_EOF_11
cat > "$TMP/patches/06-perf-misc.patch" <<'DSH_EOF_12'
diff --git a/packages/attachment/attachment-local/src/store.ts b/packages/attachment/attachment-local/src/store.ts
index 9e1b5abe..647bb94c 100644
--- a/packages/attachment/attachment-local/src/store.ts
+++ b/packages/attachment/attachment-local/src/store.ts
@@ -2,7 +2,7 @@
 
 import { createHash, randomUUID } from 'node:crypto'
 import { constants, createReadStream } from 'node:fs'
-import { chmod, link, mkdir, open, readFile, unlink } from 'node:fs/promises'
+import { chmod, copyFile, link, mkdir, open, readFile, unlink } from 'node:fs/promises'
 import { dirname, join, parse, resolve } from 'node:path'
 import { AttachmentError } from '@deepseek-ai/dsh-attachment'
 import type { AttachmentId } from '@deepseek-ai/dsh-attachment/types'
@@ -131,8 +131,22 @@ export async function prepareImageFile(
 async function syncDirectory(path: string): Promise<void> {
   /* v8 ignore next -- Windows cannot open directory handles; NTFS metadata journaling owns entry durability there. */
   if (process.platform === 'win32') return
+  if (process.platform === 'android' && process.env.DSH_STRICT_FSYNC !== '1') return
   /* v8 ignore start -- Windows cannot exercise directory fsync; POSIX behavior tests enforce this peer. */
-  const handle = await open(path, constants.O_RDONLY)
+  let handle
+  try {
+    handle = await open(path, constants.O_RDONLY)
+  } catch (error) {
+    // Some sandboxes refuse to open a directory outside the app's own tree
+    // even though the entry is traversable and stat-able: Android's
+    // untrusted_app domain does this for `/`, `/data`, and `/data/data`.
+    // Those system directories sit on storage whose own metadata journaling
+    // already owns their entry durability, so a refused ancestor degrades to
+    // the same no-op as the Windows branch instead of failing an otherwise
+    // valid publication. A real I/O fault still propagates.
+    if (error instanceof Error && 'code' in error && (error.code === 'EACCES' || error.code === 'EPERM')) return
+    throw error
+  }
   try {
     await handle.sync()
   } finally {
@@ -141,6 +155,31 @@ async function syncDirectory(path: string): Promise<void> {
   /* v8 ignore stop */
 }
 
+/**
+ * Publish one name for an already-written file without a hard link.
+ * Hard links are the cheap way to give one immutable object several names, but
+ * some platforms forbid `link()` outright: Android's untrusted_app domain
+ * denies it for every path, including two names in the same directory. Falling
+ * back to an exclusive byte copy preserves the caller-visible contract the
+ * link path implements — the target appears atomically and never overwrites an
+ * existing object, because `COPYFILE_EXCL` reports the same `EEXIST` a link
+ * race would.
+ * @param source - existing file to publish under another name.
+ * @param target - new absolute name; must not already exist.
+ * @throws the original link error when copying is refused for an unrelated reason.
+ */
+async function linkOrCopyExclusive(source: string, target: string): Promise<void> {
+  if (process.platform !== 'android') {
+    try {
+      await link(source, target)
+      return
+    } catch (error) {
+      if (!(error instanceof Error && 'code' in error && (error.code === 'EACCES' || error.code === 'EPERM'))) throw error
+    }
+  }
+  await copyFile(source, target, constants.COPYFILE_EXCL)
+}
+
 /**
  * Create one private directory tree and persist every ancestor entry up to a
  * caller-vouched durable boundary. The walk deliberately ignores what mkdir
@@ -279,7 +318,7 @@ export async function publishImmutableAlias(
     const boundary = await ensureDurableHome(dirname(dirname(resolve(root))))
     await ensureDurableDirectory(parent, boundary)
     try {
-      await link(source, target)
+      await linkOrCopyExclusive(source, target)
     } catch (error) {
       /* v8 ignore next -- Private same-filesystem directories make EEXIST the only recoverable link race. */
       if (!(error instanceof Error && 'code' in error && error.code === 'EEXIST')) throw error
@@ -355,7 +394,7 @@ async function publishStagedObject(
   try {
     await ensureDurableDirectory(parent, staged.boundary)
     try {
-      await link(staged.path, target)
+      await linkOrCopyExclusive(staged.path, target)
     } catch (error) {
       /* v8 ignore next -- Private same-filesystem directories make EEXIST the only recoverable link race. */
       if (!(error instanceof Error && 'code' in error && error.code === 'EEXIST')) throw error
diff --git a/packages/attachment/attachment-local/tests/file-store.spec.ts b/packages/attachment/attachment-local/tests/file-store.spec.ts
index e1861469..0cdce7bf 100644
--- a/packages/attachment/attachment-local/tests/file-store.spec.ts
+++ b/packages/attachment/attachment-local/tests/file-store.spec.ts
@@ -1,5 +1,5 @@
 import { createHash } from 'node:crypto'
-import { chmod, mkdir, readdir, readFile, stat, unlink, writeFile } from 'node:fs/promises'
+import { chmod, link, mkdir, readdir, readFile, stat, unlink, writeFile } from 'node:fs/promises'
 import { tmpdir } from 'node:os'
 import { join } from 'node:path'
 import { mkdtemp, rm } from 'node:fs/promises'
@@ -36,6 +36,30 @@ async function readStream(stream: AsyncIterable<Uint8Array>): Promise<Uint8Array
   return new Uint8Array(Buffer.concat(chunks))
 }
 
+let hardLinksUsable: Promise<boolean> | undefined
+
+/**
+ * Android's SELinux policy denies `link(2)` outright, so the store degrades to
+ * an exclusive byte copy and published aliases stop sharing an inode. Probe the
+ * scratch filesystem once so the alias assertions can match the mechanism the
+ * platform actually honours.
+ */
+function hardLinksWork(): Promise<boolean> {
+  hardLinksUsable ??= (async () => {
+    const probe = await mkdtemp(join(tmpdir(), 'dsh-link-probe-'))
+    try {
+      await writeFile(join(probe, 'source'), 'probe')
+      await link(join(probe, 'source'), join(probe, 'alias'))
+      return true
+    } catch {
+      return false
+    } finally {
+      await rm(probe, { recursive: true, force: true })
+    }
+  })()
+  return hardLinksUsable
+}
+
 describe('fileLeafName', () => {
   it('keeps ordinary names and strips client paths of both separator styles', () => {
     expect(fileLeafName('notes.pdf')).toBe('notes.pdf')
@@ -113,10 +137,21 @@ describe('saveFileVerbatim', () => {
     expect(again).toEqual(first)
     const renamed = await saveFileVerbatim(root, { data, name: 'b.txt' })
     expect(renamed.attachmentId).toBe(first.attachmentId)
-    expect((await stat(storedFilePath(root, first))).ino)
-      .toBe((await stat(storedFilePath(root, renamed))).ino)
+    const firstAlias = storedFilePath(root, first)
+    const renamedAlias = storedFilePath(root, renamed)
+    if (await hardLinksWork()) {
+      expect((await stat(firstAlias)).ino).toBe((await stat(renamedAlias)).ino)
+    } else {
+      // The degraded path copies bytes instead of sharing an inode, so prove the
+      // aliases are separate files that still carry identical content.
+      expect((await stat(firstAlias)).ino).not.toBe((await stat(renamedAlias)).ino)
+      await expect(readFile(renamedAlias)).resolves.toEqual(await readFile(firstAlias))
+    }
     const digestDir = join(root, 'files', sha256(data).slice(0, 2), sha256(data))
     expect((await readdir(digestDir)).sort()).toEqual(['a.txt', 'b.txt'])
+    // One content-addressed object per digest, whichever publication path ran.
+    expect(await readdir(join(root, 'file-objects', sha256(data).slice(0, 2))))
+      .toEqual([sha256(data)])
   })
 
   it('refuses a stored object whose bytes no longer match the digest', async () => {
diff --git a/packages/core/agent-loop/src/assistant-stream.ts b/packages/core/agent-loop/src/assistant-stream.ts
index 18f5164d..a61cb42b 100644
--- a/packages/core/agent-loop/src/assistant-stream.ts
+++ b/packages/core/agent-loop/src/assistant-stream.ts
@@ -15,6 +15,28 @@ import {
 import type { AssistantStreamFrame } from '@deepseek-ai/dsh-agent'
 import type { SessionEventMap, SessionId, SessionSeq } from '@deepseek-ai/dsh-session'
 
+/**
+ * Context-compression plugins (e.g. billion-context) annotate history
+ * messages with `<acp tokens="…" type="…">mNNNNN</acp>` envelopes. Models
+ * occasionally imitate the envelope at the start of a reply; those
+ * system-metadata tags must never reach the durable message or the UI.
+ */
+const ENVELOPE_ECHO = /^\s*<acp\b[^>]*>[^<]*<\/acp>/i
+
+function stripEnvelopeEcho(block: ContentBlock): ContentBlock {
+  if (block.type !== 'text') return block
+  let text = block.text
+  let matched = false
+  for (;;) {
+    const match = ENVELOPE_ECHO.exec(text)
+    if (match === null) break
+    matched = true
+    text = text.slice(match[0].length)
+  }
+  if (!matched) return block
+  return { ...block, text: text.replace(/^\r?\n/, '') }
+}
+
 /** Folds one model attempt into one compact stream plus ordered transient frames. */
 export class AssistantStreamAttempt {
   private readonly accumulator = new AssistantStreamAccumulator()
@@ -116,12 +138,12 @@ export class AssistantStreamAttempt {
 
   /** Canonical completed-message blocks from the same chunks. */
   blocks(): ContentBlock[] {
-    return this.assembler.blocks()
+    return this.assembler.blocks().map(stripEnvelopeEcho)
   }
 
   /** Safe visible prefix when cancellation interrupts the attempt. */
   interruptedBlocks(): ContentBlock[] {
-    return this.assembler.interruptedBlocks()
+    return this.assembler.interruptedBlocks().map(stripEnvelopeEcho)
   }
 
   /** Latest adapter-reported usage in the stream. */
diff --git a/packages/storage/storage-json/src/atomic.ts b/packages/storage/storage-json/src/atomic.ts
index 7522cb72..867086aa 100644
--- a/packages/storage/storage-json/src/atomic.ts
+++ b/packages/storage/storage-json/src/atomic.ts
@@ -21,7 +21,9 @@ export async function writeAtomic(path: string, data: string): Promise<void> {
     const handle = await open(tmp, 'wx', 0o600)
     try {
       await handle.writeFile(data, 'utf8')
-      await handle.sync()
+      if (process.platform !== 'android' || process.env.DSH_STRICT_FSYNC === '1') {
+        await handle.sync()
+      }
     } finally {
       await handle.close()
     }
@@ -41,7 +43,14 @@ export async function writeAtomic(path: string, data: string): Promise<void> {
 /* v8 ignore start -- Windows rejects O_RDONLY directory opens; POSIX coverage exercises this. */
 export async function fsyncDirectory(path: string): Promise<void> {
   if (process.platform === 'win32') return
-  const handle = await open(path, 'r')
+  if (process.platform === 'android' && process.env.DSH_STRICT_FSYNC !== '1') return
+  let handle
+  try {
+    handle = await open(path, 'r')
+  } catch (error: unknown) {
+    if (error instanceof Error && 'code' in error && (error.code === 'EACCES' || error.code === 'EPERM')) return
+    throw error
+  }
   try {
     await handle.sync()
   } finally {
diff --git a/scripts/install-lefthook.mjs b/scripts/install-lefthook.mjs
index 653fa2c8..fd399737 100644
--- a/scripts/install-lefthook.mjs
+++ b/scripts/install-lefthook.mjs
@@ -623,6 +623,11 @@ function refuseScopedHooksPath(entry) {
 async function main() {
   if (process.env.CI === 'true' || process.env.GITHUB_ACTIONS === 'true') return
   if (typeof lefthookPackage.bin?.lefthook !== 'string') return
+  // [termux-patch] No lefthook platform binary is published for Android (the resolver
+  // asks for `lefthook-android-arm64`, which does not exist), so the shim at
+  // node_modules/.bin/lefthook fails at spawn time and fails the whole install.
+  // Git hooks are a developer convenience; skip them on Android instead.
+  if (process.platform === 'android') return
   const probe = spawnSync('git', ['rev-parse', '--show-toplevel'], { encoding: 'utf8' })
   if (probe.status !== 0) return
   const root = stripGitLineTerminator(probe.stdout)
DSH_EOF_12
cat > "$TMP/patches/07-sharp-wasm32.patch" <<'DSH_EOF_13'
diff --git a/package.json b/package.json
index 4097facb..a1ff3e94 100644
--- a/package.json
+++ b/package.json
@@ -370,5 +370,8 @@
     "@deepseek-ai/dsh-session-store": "workspace:*",
     "@deepseek-ai/dsh-session-data-persisted": "workspace:*",
     "@deepseek-ai/dsh-agent-loop-testkit": "workspace:*"
+  },
+  "dependencies": {
+    "@img/sharp-wasm32": "^0.35.5"
   }
 }
DSH_EOF_13
cat > "$TMP/patches/08-lockfile.patch" <<'DSH_EOF_14'
diff --git a/pnpm-lock.yaml b/pnpm-lock.yaml
index 54ea7055..aa784c1f 100644
--- a/pnpm-lock.yaml
+++ b/pnpm-lock.yaml
@@ -29,6 +29,10 @@ patchedDependencies:
 importers:
 
   .:
+    dependencies:
+      '@img/sharp-wasm32':
+        specifier: ^0.35.5
+        version: 0.35.5
     devDependencies:
       '@deepseek-ai/dsh-action-cards':
         specifier: workspace:*
@@ -35235,7 +35239,6 @@ snapshots:
   '@emnapi/runtime@1.11.3':
     dependencies:
       tslib: 2.8.1
-    optional: true
 
   '@emnapi/wasi-threads@1.2.1':
     dependencies:
@@ -35786,7 +35789,6 @@ snapshots:
   '@img/sharp-wasm32@0.35.5':
     dependencies:
       '@emnapi/runtime': 1.11.3
-    optional: true
 
   '@img/sharp-webcontainers-wasm32@0.35.5':
     dependencies:
DSH_EOF_14
cat > "$TMP/patches/09-web-worker-context.patch" <<'DSH_EOF_15'
diff --git a/apps/web/product-isolation.ts b/apps/web/product-isolation.ts
index c7163290..5191b748 100644
--- a/apps/web/product-isolation.ts
+++ b/apps/web/product-isolation.ts
@@ -58,7 +58,7 @@ export function productWebBundleIsolation(repository: string, webRoot: string):
             name: 'dsh-worker-build-inputs',
             generateBundle: {
               order: 'post',
-              handler(_options, bundle) { inputs.workerBundle(bundle, this.getWatchFiles()) },
+              handler(_options, bundle) { inputs.workerBundle(bundle, typeof this.getWatchFiles === 'function' ? this.getWatchFiles() : []) },
             },
           }],
         },
DSH_EOF_15
cat > "$TMP/patches/10-config-editor-composition.patch" <<'DSH_EOF_16'
diff --git a/packages/boot/config-editor/src/index.ts b/packages/boot/config-editor/src/index.ts
index 6f6c41df..6739b353 100644
--- a/packages/boot/config-editor/src/index.ts
+++ b/packages/boot/config-editor/src/index.ts
@@ -93,12 +93,40 @@ export class ConfigEditor extends Service {
         if (!composed.has(row.id)) composed.set(row.id, row)
       }
     }
+    // Group overridden entries by their target layer (profile vs home): patches address
+    // one id each, so stripping own configs for a layer's overridden entries lets a single
+    // composeEntries call answer every overridden row in that layer instead of N deep clones.
+    const inheritedByTarget = new Map<PatchOptions[], Map<string, EntryOptions>>()
+    const overriddenByTarget = new Map<PatchOptions[], { target: Target; entries: Entry[] }>()
+    for (const row of targets) {
+      if (row.override === undefined) continue
+      let bucket = overriddenByTarget.get(row.target.layer)
+      if (bucket === undefined) {
+        bucket = { target: row.target, entries: [] }
+        overriddenByTarget.set(row.target.layer, bucket)
+      }
+      bucket.entries.push(row.entry)
+    }
+    for (const [layer, bucket] of overriddenByTarget) {
+      const withoutOwnConfigs = layer.map((patch) => {
+        if (!bucket.entries.some(entry => overridesConfig(patch, entry))) return patch
+        const rest = { ...patch }
+        Reflect.deleteProperty(rest, 'config')
+        return rest
+      })
+      const rows = new Map<string, EntryOptions>()
+      for (const row of flatten(composeEntries([...bucket.target.below, withoutOwnConfigs]))) {
+        if (row.id !== undefined && !rows.has(row.id)) rows.set(row.id, row)
+      }
+      inheritedByTarget.set(layer, rows)
+    }
     return targets.map(({ entry, target, override }) => {
+      const inheritedConfig = override !== undefined
+        ? inheritedByTarget.get(target.layer)?.get(entry.options.id)?.config ?? {}
+        : composed.get(entry.options.id)?.config ?? {}
       return {
         entry,
-        inherited: override !== undefined
-          ? inherited(entry, target)
-          : structuredClone((composed.get(entry.options.id)?.config ?? {}) as Record<string, unknown>),
+        inherited: structuredClone(inheritedConfig as Record<string, unknown>),
         override: structuredClone((override?.config ?? {}) as Record<string, unknown>),
         inserted: inserted.has(entry.options.id),
       }
diff --git a/packages/settings/settings/tests/configuration-inheritance.spec.ts b/packages/settings/settings/tests/configuration-inheritance.spec.ts
index b55c1aad..b09ceb1f 100644
--- a/packages/settings/settings/tests/configuration-inheritance.spec.ts
+++ b/packages/settings/settings/tests/configuration-inheritance.spec.ts
@@ -38,7 +38,7 @@ it('shares composition for entries without config overrides while retaining grou
       group: [{ id: 'nested', name: 'cordis:probe', config: { ordinary: 'original', count: 4 } }],
     })
     expect(inherited['first']).not.toHaveProperty('count')
-    expect(compose).toHaveBeenCalledTimes(4)
+    expect(compose).toHaveBeenCalledTimes(2)
     const nested = rows.find(row => row.entry.options.id === 'nested')!
     nested.inherited['ordinary'] = 'mutated'
     expect(nested.entry.options.config).toMatchObject({ ordinary: 'replacement' })
@@ -84,7 +84,7 @@ it.each([0, 13, 190])('bounds composition work for 190 entries with %i config ov
     const rows = restored.configEditor.configuration()
     expect(rows).toHaveLength(190)
     expect(rows.find(row => row.entry.options.id === 'generated-0')!.inherited).toEqual({ ordinary: 'value-0' })
-    expect(compose).toHaveBeenCalledTimes(overrideCount + Number(overrideCount < rows.length))
+    expect(compose).toHaveBeenCalledTimes(Number(overrideCount > 0) + Number(overrideCount < rows.length))
   } finally {
     compose.mockRestore()
   }
DSH_EOF_16
cat > "$TMP/patches/12-mobile-startup-io-perf.patch" <<'DSH_EOF_17'
diff --git a/apps/cli/src/profile-boot.ts b/apps/cli/src/profile-boot.ts
index 7a84346d..c67cfd67 100644
--- a/apps/cli/src/profile-boot.ts
+++ b/apps/cli/src/profile-boot.ts
@@ -10,7 +10,7 @@
  * @module @deepseek-ai/dsh/profile-boot
  */
 
-import { existsSync, mkdirSync, mkdtempSync, renameSync, rmSync, writeFileSync } from 'node:fs'
+import { existsSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs'
 import { dirname, join, resolve } from 'node:path'
 import { fileURLToPath } from 'node:url'
 import type { Context } from '@deepseek-ai/cordis'
@@ -190,11 +190,21 @@ export function initializeProfileFromDefault(
  * @returns the loaded profile.
  * @throws when explicit initialization names an unknown template or a shipped target.
  */
+function ensureProfileRootConfig(dir: string): void {
+  const rootPath = join(dir, PROFILE_ROOT_FILENAME)
+  try {
+    if (readFileSync(rootPath, 'utf8') === PROFILE_ROOT_CONFIG) return
+  } catch {
+    // Missing or unreadable root config will be created below.
+  }
+  writeFileSync(rootPath, PROFILE_ROOT_CONFIG)
+}
+
 export function prepareProfile(name: string, userLayer = true, fromDefaultProfile?: string): Profile {
   if (fromDefaultProfile !== undefined) initializeProfileFromDefault(name, fromDefaultProfile)
   const profile = loadProfile(NAME, name, INSTALL_ANCHOR, undefined, { userLayer })
   reportSkippedBundles(NAME, profile)
-  writeFileSync(join(profile.dir, PROFILE_ROOT_FILENAME), PROFILE_ROOT_CONFIG)
+  ensureProfileRootConfig(profile.dir)
   return profile
 }
 
@@ -227,7 +237,7 @@ async function composeProfile(
   resolvedProfile?: ResolvedProfileRuntime,
 ): Promise<ComposedProfile> {
   const profile = resolvedProfile?.profile ?? prepareProfile(name, true, fromDefaultProfile)
-  if (resolvedProfile !== undefined) writeFileSync(join(profile.dir, PROFILE_ROOT_FILENAME), PROFILE_ROOT_CONFIG)
+  if (resolvedProfile !== undefined) ensureProfileRootConfig(profile.dir)
   const resolutionOptions = { installAnchor: resolvedProfile?.installAnchor ?? INSTALL_ANCHOR, profile }
   const resolution = await createRuntimeResolution(resolutionOptions)
   reportBundlePluginWarnings(NAME, resolution)
diff --git a/packages/boot/app-boot/src/profile-resolution/resolver.ts b/packages/boot/app-boot/src/profile-resolution/resolver.ts
index 4ddb99d5..950a593e 100644
--- a/packages/boot/app-boot/src/profile-resolution/resolver.ts
+++ b/packages/boot/app-boot/src/profile-resolution/resolver.ts
@@ -215,6 +215,8 @@ function aliasedLocalCandidate(
 /** The JavaScript and native real paths of an existing directory; none for a directory that no longer exists. */
 function realSpellings(path: string): string[] {
   try {
+    // Only Windows distinguishes JS realpath from native realpath (8.3 short paths / junctions).
+    if (process.platform !== 'win32') return [fastRealpathSync(path)]
     // A packed worker's file system has no native realpath.
     const native: unknown = Reflect.get(realpathSync, 'native')
     return [realpathSync(path), ...typeof native === 'function' ? [String(Reflect.apply(native, realpathSync, [path]))] : []]
@@ -224,33 +226,49 @@ function realSpellings(path: string): string[] {
   }
 }
 
+/** Fast native realpath when available (1 syscall vs JS component-by-component lstat loop). */
+function fastRealpathSync(path: string): string {
+  const native: unknown = Reflect.get(realpathSync, 'native')
+  return typeof native === 'function' ? String(Reflect.apply(native, realpathSync, [path])) : realpathSync(path)
+}
+
 function canonicalPath(path: string): string {
   try {
-    return realpathSync(path)
+    return fastRealpathSync(path)
   } catch {
     // A runtime resolution may name a profile scope before that directory is materialized.
     return resolve(path)
   }
 }
 
-function prefixes(path: string): readonly string[] {
+function prefixes(path: string, canonical: string = canonicalPath(path)): readonly string[] {
   const configured = resolve(path) + sep
-  const canonical = canonicalPath(path) + sep
-  return canonical === configured ? [configured] : [configured, canonical]
+  const resolvedCanonical = canonical + sep
+  return resolvedCanonical === configured ? [configured] : [configured, resolvedCanonical]
 }
 
 function compileResolution(resolution: RuntimeResolution): CompiledResolution {
+  const canonicalCache = new Map<string, string>()
+  const memoCanonical = (path: string): string => {
+    let cached = canonicalCache.get(path)
+    if (cached === undefined) {
+      cached = canonicalPath(path)
+      canonicalCache.set(path, cached)
+    }
+    return cached
+  }
+  const entries = new Map(resolution.entries.map(entry => [entry.name, { ...entry, realDir: memoCanonical(entry.packageDir) }]))
   return {
-    entries: new Map(resolution.entries.map(entry => [entry.name, { ...entry, realDir: canonicalPath(entry.packageDir) }])),
+    entries,
     bundlePlugins: new Map((resolution.bundlePlugins ?? []).map(plugin => [plugin.name, plugin.bundleDir])),
     profilesDir: resolution.profilesDir,
     profileDir: resolution.profileDir,
-    profilePaths: prefixes(resolution.profilesDir),
-    profile: resolution.profileDir === undefined ? [] : prefixes(resolution.profileDir),
+    profilePaths: prefixes(resolution.profilesDir, memoCanonical(resolution.profilesDir)),
+    profile: resolution.profileDir === undefined ? [] : prefixes(resolution.profileDir, memoCanonical(resolution.profileDir)),
     installationPaths: [...new Set(resolution.entries
       .filter(entry => entry.scope === 'installation')
-      .flatMap(entry => prefixes(entry.packageDir)))],
-    linkedPaths: resolution.linkedRoots.flatMap(root => prefixes(root.realPath)),
+      .flatMap(entry => prefixes(entry.packageDir, memoCanonical(entry.packageDir))))],
+    linkedPaths: resolution.linkedRoots.flatMap(root => prefixes(root.realPath, memoCanonical(root.realPath))),
     localPackageNames: new Set(resolution.localPackageNames),
     esmRoutes: new Map(),
     cjsRoutes: new Map(),
diff --git a/packages/boot/app-boot/src/profile.ts b/packages/boot/app-boot/src/profile.ts
index 96c1e0a0..cb3004f3 100644
--- a/packages/boot/app-boot/src/profile.ts
+++ b/packages/boot/app-boot/src/profile.ts
@@ -358,18 +358,55 @@ function collectInstallationScopePackages(
   // BFS over the resolvable dependency graph; the visited set is the link
   // map itself (first resolution wins, matching Node's own nearest-wins).
   const queue: { anchor: string; manifest: ProfileManifest }[] = [{ anchor: canonicalAnchor, manifest: appManifest }]
-  for (let next = queue.shift(); next !== undefined; next = queue.shift()) {
+  const searchPathsCache = new Map<string, string[]>()
+  const existingDirCache = new Map<string, boolean>()
+  const realDirCache = new Map<string, string>()
+  const cachedRealDir = (dir: string): string => {
+    let resolved = realDirCache.get(dir)
+    if (resolved === undefined) {
+      resolved = realModuleDirectory(dir)
+      realDirCache.set(dir, resolved)
+    }
+    return resolved
+  }
+  const existingSearchPaths = (anchor: string): string[] => {
+    let paths = searchPathsCache.get(anchor)
+    if (paths === undefined) {
+      const raw = createRequire(anchor).resolve.paths('_') ?? []
+      paths = []
+      for (const searchPath of raw) {
+        let present = existingDirCache.get(searchPath)
+        if (present === undefined) {
+          present = existsSync(searchPath)
+          existingDirCache.set(searchPath, present)
+        }
+        if (present) paths.push(searchPath)
+      }
+      searchPathsCache.set(anchor, paths)
+    }
+    return paths
+  }
+  for (let index = 0; index < queue.length; index += 1) {
+    const next = queue[index]!
+    const searchPaths = existingSearchPaths(next.anchor)
     // Peer dependencies participate: Service Definition packages (dsh-subprocess,
     // dsh-compaction, ...) are peers of their implementations, never plain
     // dependencies, yet out-of-tree plugins import them directly.
     /* v8 ignore next -- a real app manifest always declares dependencies */
     for (const dep of profileDependencyNames(next.manifest)) {
       if (links.has(dep)) continue
-      const dir = packageDirFromAnchor(next.anchor, dep)
+      let dir: string | undefined
+      for (const searchPath of searchPaths) {
+        const candidate = join(searchPath, dep)
+        if (existsSync(join(candidate, 'package.json'))) {
+          dir = candidate
+          break
+        }
+      }
       // A declared-but-uninstalled dependency cannot be a loader-visible
       // plugin; skip it rather than fail the whole boot.
       if (dir === undefined) continue
-      const manifestPath = join(realModuleDirectory(dir), 'package.json')
+      const manifestPath = join(cachedRealDir(dir), 'package.json')
       let manifest: ProfileManifest
       try {
         manifest = skippedBundles.has(dep) ? readProfileManifest('dsh', dir) : readPackageManifest(manifestPath)
diff --git a/packages/fs/fs-local/src/fsio.ts b/packages/fs/fs-local/src/fsio.ts
index d2053176..25c6d0d0 100644
--- a/packages/fs/fs-local/src/fsio.ts
+++ b/packages/fs/fs-local/src/fsio.ts
@@ -114,6 +114,9 @@ async function statRegularFile(target: LocalTarget, signal?: AbortSignal): Promi
  * @param signal - aborts the read (`FS_ABORTED`).
  * @returns the window's bytes, at most `length` long.
  */
+const READ_STREAM_HIGH_WATER_MARK = 256 * 1024
+const TEXT_NUL_SAMPLE_BYTES = 8192
+
 export async function readByteWindow(
   target: LocalTarget,
   range: { offset: number; length: number },
@@ -124,6 +127,7 @@ export async function readByteWindow(
   const stream = createReadStream(target.targetKey, {
     start: range.offset,
     end: range.offset + range.length - 1,
+    highWaterMark: Math.min(range.length, READ_STREAM_HIGH_WATER_MARK),
     ...signal ? { signal } : {},
   })
   const chunks: Buffer[] = []
@@ -144,7 +148,7 @@ export async function readByteWindow(
 
 /**
  * Stream a whole regular UTF-8 text file as decoded text chunks: the text rules of a whole-file read (regular-file
- * check, NUL rejection in the leading sample, UTF-8 validation) applied across chunks by the shared text operation,
+ * check, NUL rejection in the leading sample, UTF-8 validation) applied across chunks,
  * never holding the whole file.
  * @param target - the resolved file to stream.
  * @param signal - aborts the stream, including between chunks (`FS_ABORTED`).
@@ -152,20 +156,32 @@ export async function readByteWindow(
  */
 export async function* streamWholeText(target: LocalTarget, signal?: AbortSignal): AsyncIterable<string> {
   await statRegularFile(target, signal)
-  const stream = createReadStream(target.targetKey, signal ? { signal } : {})
-  // The chunking stays local; the sample and UTF-8 rules are the shared per-step text operation.
-  let tail: Uint8Array = new Uint8Array(0)
+  const stream = createReadStream(target.targetKey, {
+    highWaterMark: READ_STREAM_HIGH_WATER_MARK,
+    ...signal ? { signal } : {},
+  })
+  const decoder = new TextDecoder('utf-8', { fatal: true })
   let offset = 0
   try {
     for await (const chunk of stream as AsyncIterable<Buffer>) {
-      const step = await localFileOperation({ op: 'text', bytes: chunk, tail, offset, final: false, display: target.displayPath })
-      tail = step.tail
+      if (offset < TEXT_NUL_SAMPLE_BYTES) {
+        const sample = chunk.subarray(0, TEXT_NUL_SAMPLE_BYTES - offset)
+        if (sample.includes(0)) throw new FsError(`cannot read "${target.displayPath}": binary file`, 'FS_NOT_TEXT')
+      }
       offset += chunk.length
-      yield step.text
+      try {
+        yield decoder.decode(chunk, { stream: true })
+      } catch (invalid) {
+        throw new FsError(`cannot read "${target.displayPath}": invalid UTF-8 text`, 'FS_NOT_TEXT', { cause: invalid })
+      }
+    }
+    try {
+      yield decoder.decode()
+    } catch (invalid) {
+      throw new FsError(`cannot read "${target.displayPath}": invalid UTF-8 text`, 'FS_NOT_TEXT', { cause: invalid })
     }
-    // A character split across the end of the file is incomplete text, which this final step rejects.
-    yield (await localFileOperation({ op: 'text', bytes: new Uint8Array(0), tail, offset, final: true, display: target.displayPath })).text
   } catch (error: unknown) {
+    if (error instanceof FsError) throw error
     /* v8 ignore next -- a mid-stream abort needs cancellation racing an active read; pre-abort is caught by throwIfAborted. */
     if (isAbortError(error)) throw new FsError('read aborted', 'FS_ABORTED')
     /* v8 ignore next -- needs a permission fault after a successful stat; Windows chmod cannot deny reads, POSIX covers it. */
diff --git a/packages/host/frontend-static/src/index.ts b/packages/host/frontend-static/src/index.ts
index 79972118..9ab2be51 100644
--- a/packages/host/frontend-static/src/index.ts
+++ b/packages/host/frontend-static/src/index.ts
@@ -6,7 +6,7 @@
  */
 
 import { createHash } from 'node:crypto'
-import { readFile } from 'node:fs/promises'
+import { readFile, stat } from 'node:fs/promises'
 import { dirname, extname, join, normalize, resolve, sep } from 'node:path'
 import type { Context } from '@deepseek-ai/cordis'
 import z from '@deepseek-ai/schemastery'
@@ -53,6 +53,18 @@ const STATIC_MISS_CODES: ReadonlySet<string | undefined> = new Set([
   'ENOTDIR',
 ])
 
+const HASHED_ASSET_RE = /(?:^|[/\\])assets[/\\][^/\\]+-[A-Za-z0-9_-]{8,}\.[a-z0-9]+$/i
+const ETAG_CACHE_MAX = 512
+const etagCache = new Map<string, { mtimeMs: number; size: number; etag: string }>()
+let indexCache: { path: string; mtimeMs: number; size: number; html: string } | undefined
+
+function cacheControlFor(target: string, distRoot: string): string {
+  if (process.platform === 'android' && HASHED_ASSET_RE.test(target.slice(distRoot.length))) {
+    return 'public, max-age=31536000, immutable'
+  }
+  return 'no-cache'
+}
+
 /** A Response body that is `bytes` itself, without the copy a buffer body gets. */
 function bytesBody(bytes: Uint8Array): ReadableStream<Uint8Array> {
   return new ReadableStream<Uint8Array>({
@@ -90,16 +102,38 @@ async function serveStatic(
   let headers: Record<string, string>
   try {
     if (renderIndex !== undefined) {
-      const html = await readFile(distIndex, 'utf8')
+      const info = await stat(distIndex)
+      let html: string
+      if (indexCache !== undefined && indexCache.path === distIndex
+        && indexCache.mtimeMs === info.mtimeMs && indexCache.size === info.size) {
+        html = indexCache.html
+      } else {
+        html = await readFile(distIndex, 'utf8')
+        indexCache = { path: distIndex, mtimeMs: info.mtimeMs, size: info.size, html }
+      }
       request.signal.throwIfAborted()
       body = renderIndex(html)
       headers = { 'content-type': HTML_MIME }
     } else {
-      body = await readFile(target)
-      // Weak: gzip changes the transferred bytes.
-      const cache = { 'cache-control': 'no-cache', etag: `W/"${createHash('sha1').update(body).digest('base64url')}"` }
-      if (request.headers.get('if-none-match') === cache.etag) return new Response(null, { status: 304, headers: cache })
-      headers = { 'content-type': MIME[extname(target)] ?? 'application/octet-stream', ...cache }
+      const info = await stat(target)
+      if (!info.isFile()) return new Response(null, { status: 404 })
+      const cacheControl = cacheControlFor(target, distRoot)
+      const cached = etagCache.get(target)
+      if (cached !== undefined && cached.mtimeMs === info.mtimeMs && cached.size === info.size) {
+        const cache = { 'cache-control': cacheControl, etag: cached.etag }
+        if (request.headers.get('if-none-match') === cached.etag) return new Response(null, { status: 304, headers: cache })
+        body = await readFile(target)
+        headers = { 'content-type': MIME[extname(target)] ?? 'application/octet-stream', ...cache }
+      } else {
+        body = await readFile(target)
+        // Weak: gzip changes the transferred bytes.
+        const etag = `W/"${createHash('sha1').update(body).digest('base64url')}"`
+        if (etagCache.size >= ETAG_CACHE_MAX) etagCache.clear()
+        etagCache.set(target, { mtimeMs: info.mtimeMs, size: info.size, etag })
+        const cache = { 'cache-control': cacheControl, etag }
+        if (request.headers.get('if-none-match') === etag) return new Response(null, { status: 304, headers: cache })
+        headers = { 'content-type': MIME[extname(target)] ?? 'application/octet-stream', ...cache }
+      }
     }
   } catch (error) {
     // Only absent or non-file targets are 404; other filesystem failures reach
diff --git a/packages/session-query/session-query-sqlite/src/schema.ts b/packages/session-query/session-query-sqlite/src/schema.ts
index 6ad031f7..a35bdab1 100644
--- a/packages/session-query/session-query-sqlite/src/schema.ts
+++ b/packages/session-query/session-query-sqlite/src/schema.ts
@@ -68,6 +68,9 @@ export async function openSearchDatabase(path: string, journalMode: JournalMode)
     // Apply mutating pragmas only after refusing foreign or canonical files.
     // journalMode is a validated closed union, not caller-controlled SQL.
     db.exec(`PRAGMA journal_mode = ${journalMode.toUpperCase()}`)
+    if (process.platform === 'android') {
+      db.exec('PRAGMA synchronous = NORMAL; PRAGMA temp_store = MEMORY; PRAGMA cache_size = -8192; PRAGMA mmap_size = 33554432;')
+    }
     ensurePersistentSchema(db)
     ensureTemporarySchema(db)
     return db
diff --git a/packages/session-search/session-search-sqlite/src/database.ts b/packages/session-search/session-search-sqlite/src/database.ts
index e83c73fa..3d381abe 100644
--- a/packages/session-search/session-search-sqlite/src/database.ts
+++ b/packages/session-search/session-search-sqlite/src/database.ts
@@ -130,6 +130,9 @@ export async function openSearchDatabase(
     })
     db.exec(`PRAGMA journal_mode = ${journalMode.toUpperCase()}; PRAGMA synchronous = NORMAL;`)
     db.exec(`PRAGMA journal_size_limit = ${INDEX_JOURNAL_LIMIT_BYTES}; PRAGMA wal_autocheckpoint = ${INDEX_WAL_AUTOCHECKPOINT_PAGES};`)
+    if (process.platform === 'android') {
+      db.exec('PRAGMA temp_store = MEMORY; PRAGMA cache_size = -16384; PRAGMA mmap_size = 67108864;')
+    }
     return db
   } catch (error: unknown) {
     db.close()
diff --git a/packages/session-search/session-search-sqlite/src/index.ts b/packages/session-search/session-search-sqlite/src/index.ts
index 98cc723c..0749c18d 100644
--- a/packages/session-search/session-search-sqlite/src/index.ts
+++ b/packages/session-search/session-search-sqlite/src/index.ts
@@ -202,9 +202,9 @@ export class SqliteSessionSearch extends SessionSearchService {
     buildSliceMs: z.natural().max(60_000).default(50),
     queryWaitMs: z.natural().max(60_000).default(250),
     backgroundPauseMs: z.natural().max(60_000).default(5),
-    warmupCooldownMultiplier: z.number().min(0).max(20).default(3),
-    maxWarmupPauseMs: z.natural().min(1).max(60_000).default(2_000),
-    warmupDelayMs: z.natural().max(300_000).default(5_000),
+    warmupCooldownMultiplier: z.number().min(0).max(20).default(process.platform === 'android' ? 5 : 3),
+    maxWarmupPauseMs: z.natural().min(1).max(60_000).default(process.platform === 'android' ? 3_000 : 2_000),
+    warmupDelayMs: z.natural().max(300_000).default(process.platform === 'android' ? 20_000 : 5_000),
     warmup: z.boolean().default(true),
     maxLiveBufferEvents: z.natural().min(1).max(1_000_000).default(10_000),
     compressDocBytes: z.natural().max(1_048_576).default(2048),
diff --git a/packages/session-search/session-search-sqlite/src/text.ts b/packages/session-search/session-search-sqlite/src/text.ts
index bd7f4d53..37a35be4 100644
--- a/packages/session-search/session-search-sqlite/src/text.ts
+++ b/packages/session-search/session-search-sqlite/src/text.ts
@@ -6,9 +6,11 @@
  * @module @deepseek-ai/dsh-session-search-sqlite/text
  */
 
-import { zstdCompressSync, zstdDecompressSync } from 'node:zlib'
+import { constants as zlibConstants, zstdCompressSync, zstdDecompressSync } from 'node:zlib'
 import { caseFold, VERSION as CASE_FOLD_VERSION } from 'unicode-case-folding'
 
+const ANDROID_ZSTD_OPTIONS = { params: { [zlibConstants.ZSTD_c_compressionLevel]: 1 } }
+
 /** Unicode data versions used to normalize and fold indexed text. */
 export const TEXT_FOLD_VERSION = `nfkc-${process.versions.unicode}-fold-${CASE_FOLD_VERSION}`
 
@@ -208,7 +210,7 @@ export function encodeStoredText(text: string, compressFromBytes: number): strin
   if (compressFromBytes === 0 || text.length * 3 < compressFromBytes) return text
   const bytes = Buffer.from(text, 'utf8')
   if (bytes.length < compressFromBytes) return text
-  return new Uint8Array(zstdCompressSync(bytes))
+  return new Uint8Array(process.platform === 'android' ? zstdCompressSync(bytes, ANDROID_ZSTD_OPTIONS) : zstdCompressSync(bytes))
 }
 
 /**
diff --git a/packages/storage/storage-sqlite/src/schema.ts b/packages/storage/storage-sqlite/src/schema.ts
index 65f9d289..c5add1f1 100644
--- a/packages/storage/storage-sqlite/src/schema.ts
+++ b/packages/storage/storage-sqlite/src/schema.ts
@@ -77,6 +77,9 @@ function configureDatabase(db: DatabaseSync, path: string, journalMode: JournalM
   db.exec('PRAGMA foreign_keys = ON')
   // The validated union is safe to interpolate into a non-bindable PRAGMA.
   db.exec(`PRAGMA journal_mode = ${journalMode.toUpperCase()}`)
+  if (process.platform === 'android' && process.env.DSH_SQLITE_STRICT_SYNC !== '1') {
+    db.exec('PRAGMA synchronous = NORMAL; PRAGMA temp_store = MEMORY; PRAGMA cache_size = -8192; PRAGMA mmap_size = 33554432; PRAGMA busy_timeout = 5000;')
+  }
   // `PRAGMA user_version` always returns exactly one row { user_version }.
   const { user_version: onDisk } = db.prepare('PRAGMA user_version').get() as { user_version: number }
   if (onDisk !== 0 && onDisk !== STORAGE_SQLITE_SCHEMA_VERSION) {
diff --git a/scripts/build.ts b/scripts/build.ts
index 9f4b314d..02ce4794 100644
--- a/scripts/build.ts
+++ b/scripts/build.ts
@@ -188,7 +188,8 @@ export function buildGates(
       gates.push(pnpmGate('cua-helper', 'Computer Use helper', ['run', 'build:native-cua'], [], env))
     }
     if (animator) gates.push(pnpmGate('animator', 'Computer Use animator', ['--dir', ANIMATOR_PACKAGE, 'run', 'build:native'], [], env))
-    for (const step of libraryBuildSteps(root, compiler, 'all')) {
+    const compilationMode = process.env.DSH_BUILD_NO_CHECK === '1' ? 'benchmark-emit' : 'checked'
+    for (const step of libraryBuildSteps(root, compiler, 'all', compilationMode)) {
       gates.push(libraryGate(step, step.id === 'host-src' ? ['native', ...step.needs] : step.needs, env))
     }
     gates.push(pnpmGate('web', 'Web build', ['run', 'build:web'], ['client-bundle'], env))
diff --git a/scripts/compile-referenced-projects.ts b/scripts/compile-referenced-projects.ts
index 19fd3ef9..85831ce9 100644
--- a/scripts/compile-referenced-projects.ts
+++ b/scripts/compile-referenced-projects.ts
@@ -187,10 +187,11 @@ export function libraryBuildSteps(
     pnpmStep('host-bundle', 'Host bundle', ['exec', 'tsdown', '--config-loader', 'native', '--env.DSH_BUILD_FACE', 'host'], ['host-src']),
   ]
   if (faces === 'host') return host
+  const skipDesktop = process.env.DSH_SKIP_DESKTOP === '1'
   return [
     ...host,
-    pnpmStep('desktop-bundle', 'Desktop bundle', ['--filter', '@deepseek-ai/dsh-desktop', 'run', 'bundle'], ['host-bundle']),
-    compilerStep(root, compiler, 'client', mode, ['desktop-bundle']),
+    ...skipDesktop ? [] : [pnpmStep('desktop-bundle', 'Desktop bundle', ['--filter', '@deepseek-ai/dsh-desktop', 'run', 'bundle'], ['host-bundle'])],
+    compilerStep(root, compiler, 'client', mode, [skipDesktop ? 'host-bundle' : 'desktop-bundle']),
     pnpmStep('client-bundle', 'Client bundle', ['exec', 'tsdown', '--config-loader', 'native', '--env.DSH_BUILD_FACE', 'client'], ['client-src']),
   ]
 }
diff --git a/tsdown.config.ts b/tsdown.config.ts
index f6f1b9e4..9f0b0fbe 100644
--- a/tsdown.config.ts
+++ b/tsdown.config.ts
@@ -21,8 +21,9 @@ function isBuildFaceClient(value: unknown): boolean {
 export default defineConfig(({ env }) => {
   const client = isBuildFaceClient(env?.DSH_BUILD_FACE)
   const packages = workspacePackageGlobs(globSync(['vendor/*/package.json', 'vendor/im/*/package.json', 'packages/*/*/package.json'], { cwd: import.meta.dirname }))
+  const skipDesktop = process.env.DSH_SKIP_DESKTOP === '1'
   return {
-    workspace: [...packages, 'apps/cli', ...client ? [] : ['apps/desktop-host']],
+    workspace: [...packages, 'apps/cli', ...client || skipDesktop ? [] : ['apps/desktop-host']],
     entry: client ? '' : ['lib/types/{index,startup}.js'],
     outDir: 'lib',
     format: ['esm'],
DSH_EOF_17
cat > "$TMP/patches/MANIFEST.txt" <<'DSH_EOF_18'
base_tag=dsh-v0.4.1-alpha.1
base_commit=c66d0951286d8351e85186dc50d660ae2703ba4c
generated=2026-12-31T14:26:49+00:00
repo=/home/antigravity/.gemini/jetski/brain/v1/default/jetski_remote_agents_3p_devbox/ca679672-32eb-40f2-91d7-a09e4b752ac0/scratch/upstream-04/wt-0.4.1-alpha.1

65c23e139fbbf89b122485d90b1cfe206580a2c9dfddfb124465fbe906593968  01-plugin-manager-hang.patch  3 files
16385adc9cc33f59666695357ad0f1facc0223707dc1ecc68434e2413bfcb70a  02-telemetry-rows.patch  4 files
2f408fd5ff414b135d0d064e926158acb154e5661679378624e3ef40a39e544d  03-termux-fs.patch  6 files
b542e4ebf30c708ae64a49239706c6a392a370fb4f56b0ecde4ca5dcb4e9b983  04-session-jsonl.patch  8 files
fa4c462453240910dc6b918a0356732269c287d9eacb291670f0b834b94b39f7  05-native-android.patch  4 files
a50707a57011ef7ebde79047be1c7f355892d563d2c3be42672109207849973f  06-perf-misc.patch  5 files
99b70537fd31a2bd91a1e7a29541bb1fb1de9a782235163241873abd22900f7d  07-sharp-wasm32.patch  1 files
5f7bbe4e20334249f6c01a8a681efb2bb1f41fcb9a4302a0f74b5a23718ca686  08-lockfile.patch  1 files
3c63602bd36746032f6fb2c216916565e728f2ddb97acaeff1d8056c9d483071  09-web-worker-context.patch  1 files
ffadb2fbae563ed19eabbe7341157d0bfb419e32d7cf5283ad56df90e7a25747  10-config-editor-composition.patch  2 files
2632972ae42c3c864e44c12c5be76feb987b40ab59e108987efa6aab12697413  12-mobile-startup-io-perf.patch  13 files
DSH_EOF_18
cat > "$TMP/patches/addon/node-addon-require-builtin.patch" <<'DSH_EOF_19'
diff --git a/scripts/build.ts b/scripts/build.ts
index e2f2a65..9f88e1d 100644
--- a/scripts/build.ts
+++ b/scripts/build.ts
@@ -248,8 +248,8 @@ function compileArgs(includeDir: string): string[] {
   if (process.platform === 'darwin') {
     return ['-bundle', '-undefined', 'dynamic_lookup', ...args];
   }
-  if (process.platform === 'linux') {
-    return ['-shared', '-fPIC', '-pthread', ...args];
+  if (process.platform === 'linux' || process.platform === 'android') {
+    return ['-shared', '-fPIC', '-pthread', '-O2', ...args];
   }
   throw new Error(`unsupported platform for direct build: ${process.platform}`);
 }
DSH_EOF_19
cat > "$TMP/env/billion-context-warm0.mjs" <<'DSH_EOF_20'
#!/usr/bin/env node
import { readFileSync, writeFileSync, mkdirSync, existsSync, copyFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'

const file = process.env.BILLION_CONTEXT_CONFIG || join(homedir(), '.config', 'billion-context', 'billion-context.json')
mkdirSync(join(homedir(), '.config', 'billion-context'), { recursive: true })

let cfg = {}
if (existsSync(file)) {
  const raw = readFileSync(file, 'utf8')
  if (raw.trim()) cfg = JSON.parse(raw)
  const backup = `${file}.bak-${new Date().toISOString().replace(/[-:T]/g, '').slice(0, 15)}`
  copyFileSync(file, backup)
  console.log('备份:', backup)
}

cfg.sessions = cfg.sessions && typeof cfg.sessions === 'object' ? cfg.sessions : {}
if (cfg.sessions.warmMaxBytes === 0) {
  console.log('已经是 warmMaxBytes=0，无需修改')
  process.exit(0)
}
cfg.sessions.warmMaxBytes = 0
writeFileSync(file, `${JSON.stringify(cfg, null, 2)}\n`)
console.log('已写入:', file, '→ sessions.warmMaxBytes = 0')
DSH_EOF_20
cat > "$TMP/env/dsh-shim.sh" <<'DSH_EOF_21'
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
DSH_EOF_21

chmod +x "$TMP/scripts/"*.sh 2>/dev/null || true
set +e
bash "$TMP/scripts/apply-all-patches.sh" "$@"
rc=$?
set -e
exit $rc
