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
