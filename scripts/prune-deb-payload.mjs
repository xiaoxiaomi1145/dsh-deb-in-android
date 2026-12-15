#!/usr/bin/env node
/**
 * Prune a staged dsh monorepo payload down to the exact production runtime
 * closure reachable from apps/cli (@deepseek-ai/dsh), plus Android-specific
 * runtime packages, while stripping build-only/foreign-platform artifacts.
 *
 * Usage: node scripts/prune-deb-payload.mjs <staging-dsh-root>
 */

import { spawnSync } from 'node:child_process'
import {
  existsSync,
  lstatSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  readlinkSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
} from 'node:fs'
import { basename, dirname, join, relative, resolve, sep } from 'node:path'

const root = resolve(process.argv[2] ?? '')
if (!root || !existsSync(join(root, 'apps/cli/package.json'))) {
  console.error('prune-deb-payload: invalid staging root:', root)
  process.exit(2)
}

const omitSharpWasm = process.env.DSH_OMIT_SHARP_WASM === '1'
const keepSource = process.env.DSH_KEEP_SOURCE === '1'
const pnpmDir = join(root, 'node_modules', '.pnpm')

function readJson(file) {
  try {
    return JSON.parse(readFileSync(file, 'utf8'))
  } catch {
    return null
  }
}

function safeRealpath(target) {
  try {
    return realpathSync.native ? realpathSync.native(target) : realpathSync(target)
  } catch {
    return null
  }
}

function listWorkspacePackageDirs() {
  const dirs = []
  const scan1 = (base) => {
    const abs = join(root, base)
    if (!existsSync(abs)) return
    for (const entry of readdirSync(abs, { withFileTypes: true })) {
      if (!entry.isDirectory()) continue
      const candidate = join(abs, entry.name)
      if (existsSync(join(candidate, 'package.json'))) dirs.push(candidate)
    }
  }
  const scan2 = (base) => {
    const abs = join(root, base)
    if (!existsSync(abs)) return
    for (const group of readdirSync(abs, { withFileTypes: true })) {
      if (!group.isDirectory()) continue
      scan1(join(base, group.name))
    }
  }
  scan1('apps')
  scan1('vendor')
  scan1('vendor/im')
  scan2('packages')
  // Note: native/system itself is a private workspace wrapper whose children under
  // native/system/packages/* are the actual runtime packages (@deepseek-ai/node-addon-system*).
  // Only enumerate leaf packages so pruning never deletes the container directory.
  scan1('native/system/packages')
  return dirs
}

function isUnder(target, parent) {
  const prefix = parent.endsWith(sep) ? parent : parent + sep
  return target === parent || target.startsWith(prefix)
}

function pnpmStoreEntryOf(realDir) {
  if (!isUnder(realDir, pnpmDir)) return null
  const rel = relative(pnpmDir, realDir)
  const first = rel.split(sep)[0]
  return first ? join(pnpmDir, first) : null
}

function depNamesOf(pkg) {
  const names = new Set()
  for (const field of ['dependencies', 'optionalDependencies', 'peerDependencies']) {
    const map = pkg?.[field]
    if (map && typeof map === 'object') {
      for (const name of Object.keys(map)) names.add(name)
    }
  }
  return names
}

/** Resolve a package name from `pkgDir` by walking ancestor `node_modules` directories. */
function resolveDepDir(pkgDir, depName) {
  const parts = depName.split('/')
  let cur = pkgDir
  while (true) {
    const candidate = join(cur, 'node_modules', ...parts)
    if (existsSync(join(candidate, 'package.json'))) {
      return safeRealpath(candidate) ?? candidate
    }
    if (cur === root) break
    const parent = dirname(cur)
    if (parent === cur) break
    cur = parent
  }
  return null
}

// 1. Discover all workspace packages.
const allWorkspaceDirs = listWorkspacePackageDirs()
const workspaceRealToDir = new Map()
for (const dir of allWorkspaceDirs) {
  const real = safeRealpath(dir) ?? dir
  workspaceRealToDir.set(real, dir)
}

// 2. BFS from apps/cli (+ explicit Android runtime packages) to collect reachable packages.
const visitedDirs = new Set()
const keptWorkspaceDirs = new Set()
const keptPnpmEntries = new Set()
const queue = []

const enqueueDir = (dir) => {
  const real = safeRealpath(dir)
  if (!real || visitedDirs.has(real)) return
  if (!existsSync(join(real, 'package.json'))) return
  visitedDirs.add(real)
  queue.push(real)
  if (workspaceRealToDir.has(real)) keptWorkspaceDirs.add(real)
  const pnpmEntry = pnpmStoreEntryOf(real)
  if (pnpmEntry) keptPnpmEntries.add(pnpmEntry)
}

enqueueDir(join(root, 'apps/cli'))
// Always keep our Android native flock entry & linux-arm64 addon packages.
enqueueDir(join(root, 'native/system/packages/entry'))
enqueueDir(join(root, 'native/system/packages/linux-arm64'))

// Explicitly retain sharp wasm32 fallback (declared on root package.json) unless omitted.
if (!omitSharpWasm) {
  for (const extra of ['@img/sharp-wasm32', '@emnapi/runtime']) {
    const resolved = resolveDepDir(root, extra)
    if (resolved) enqueueDir(resolved)
  }
}

for (let i = 0; i < queue.length; i += 1) {
  const dir = queue[i]
  const pkg = readJson(join(dir, 'package.json'))
  if (!pkg) continue
  for (const dep of depNamesOf(pkg)) {
    const resolved = resolveDepDir(dir, dep)
    if (resolved) enqueueDir(resolved)
  }
}

// Also retain pnpm's special internal directory if present (e.g. node_modules/.pnpm/node_modules).
const pnpmHoisted = join(pnpmDir, 'node_modules')
if (existsSync(pnpmHoisted)) keptPnpmEntries.add(pnpmHoisted)

// 3. Remove unreachable workspace packages (never deleting any ancestor of a kept package).
let removedWorkspace = 0
for (const [real, dir] of workspaceRealToDir) {
  if (keptWorkspaceDirs.has(real)) continue
  let isAncestorOfKept = false
  for (const kept of keptWorkspaceDirs) {
    if (isUnder(kept, real)) {
      isAncestorOfKept = true
      break
    }
  }
  if (isAncestorOfKept) continue
  rmSync(dir, { recursive: true, force: true })
  removedWorkspace += 1
}

// 4. Remove unreachable .pnpm entries (devDependencies, build tools, test frameworks, etc.).
let removedPnpm = 0
if (existsSync(pnpmDir)) {
  for (const entry of readdirSync(pnpmDir)) {
    if (entry === 'lock.yaml') continue
    const full = join(pnpmDir, entry)
    if (keptPnpmEntries.has(full)) continue
    rmSync(full, { recursive: true, force: true })
    removedPnpm += 1
  }
}

// 5. Remove foreign-platform packages & build-only files inside kept .pnpm entries.
const FOREIGN_PLATFORM_RE = /-(?:win32|darwin|freebsd|openbsd|sunos|aix|linux-x64|linux-ia32|linux-s390x|linux-ppc64|linux-riscv64|linux-arm-)/i
let removedForeign = 0
if (existsSync(pnpmDir)) {
  for (const entry of readdirSync(pnpmDir)) {
    if (entry === 'node_modules' || entry === 'lock.yaml') continue
    const full = join(pnpmDir, entry)
    // Remove foreign platform optional packages (including libreoffice-kit-* and @koromix/koffi-*).
    if (
      entry.startsWith('@koromix+koffi-')
      || entry.startsWith('@deepseek-ai+libreoffice-kit-')
      || (FOREIGN_PLATFORM_RE.test(entry) && !entry.includes('android'))
    ) {
      rmSync(full, { recursive: true, force: true })
      removedForeign += 1
      continue
    }
    // Trim Windows-only koffi native prebuilds & C++ sources (koffi is only imported on win32).
    if (entry.startsWith('koffi@')) {
      const kdir = join(full, 'node_modules', 'koffi')
      for (const sub of ['build', 'src', 'lib/native', 'doc', 'vendor']) {
        rmSync(join(kdir, sub), { recursive: true, force: true })
      }
    }
    // Trim node-pty Windows ConPTY sources, foreign prebuilds, and compiler object dirs.
    if (entry.startsWith('node-pty@')) {
      const pdir = join(full, 'node_modules', 'node-pty')
      for (const sub of ['third_party/conpty', 'deps', 'src', 'build/Release/obj.target', 'build/Release/.deps']) {
        rmSync(join(pdir, sub), { recursive: true, force: true })
      }
      const prebuilds = join(pdir, 'prebuilds')
      if (existsSync(prebuilds)) {
        for (const plat of readdirSync(prebuilds)) {
          if (plat !== 'android-arm64') rmSync(join(prebuilds, plat), { recursive: true, force: true })
        }
      }
    }
    // Trim sharp C++ sources & compiler object dirs (keep compiled Release/*.node!).
    if (entry.startsWith('sharp@')) {
      const sdir = join(full, 'node_modules', 'sharp')
      for (const sub of ['src/build/Release/obj.target', 'src/build/Release/.deps', 'node_modules/node-addon-api']) {
        rmSync(join(sdir, sub), { recursive: true, force: true })
      }
      const ssrc = join(sdir, 'src')
      if (existsSync(ssrc)) {
        for (const item of readdirSync(ssrc)) {
          if (item === 'build') continue
          rmSync(join(ssrc, item), { recursive: true, force: true })
        }
      }
    }
    // Trim @mixmark-io/domino tests & tooling.
    if (entry.startsWith('@mixmark-io+domino@')) {
      const ddir = join(full, 'node_modules', '@mixmark-io', 'domino')
      rmSync(join(ddir, 'test'), { recursive: true, force: true })
      rmSync(join(ddir, '.yarn'), { recursive: true, force: true })
    }
  }
}

// 6. Trim workspace packages: remove src/ (when lib/ or dist/ exists), tests, maps, d.ts, tsbuildinfo, preview.
let removedFiles = 0
const STRIP_FILE_RE = /\.(?:[cm]?[jt]s|css)\.map$|\.d\.[cm]?ts$|\.tsbuildinfo$|\.(?:spec|test)\.[cm]?[jt]sx?$|^tsdown\.config\.[cm]?[jt]s$|^tsconfig(?:\.[^.]+)?\.json$/i
const STRIP_DIR_NAMES = new Set(['tests', '__tests__', '__mocks__', '.turbo', '.cache'])

function walkAndStrip(dir, isWorkspaceRoot) {
  let entries
  try {
    entries = readdirSync(dir, { withFileTypes: true })
  } catch {
    return
  }
  const hasCompiledOutput = isWorkspaceRoot && (existsSync(join(dir, 'lib')) || existsSync(join(dir, 'dist')))
  for (const entry of entries) {
    const full = join(dir, entry.name)
    if (entry.isSymbolicLink()) {
      // Remove dangling symlinks left after pruning.
      if (!existsSync(full)) {
        rmSync(full, { force: true })
        removedFiles += 1
      }
      continue
    }
    if (entry.isDirectory()) {
      if (entry.name === 'node_modules') {
        walkAndStrip(full, false)
        continue
      }
      if (STRIP_DIR_NAMES.has(entry.name)) {
        rmSync(full, { recursive: true, force: true })
        removedFiles += 1
        continue
      }
      if (isWorkspaceRoot && !keepSource && hasCompiledOutput && entry.name === 'src') {
        rmSync(full, { recursive: true, force: true })
        removedFiles += 1
        continue
      }
      walkAndStrip(full, false)
      continue
    }
    if (entry.isFile()) {
      if (STRIP_FILE_RE.test(entry.name) || (isWorkspaceRoot && /^README(?:\.[^.]+)?\.(?:md|yaml)$/i.test(entry.name))) {
        rmSync(full, { force: true })
        removedFiles += 1
      }
    }
  }
}

for (const dir of keptWorkspaceDirs) {
  if (existsSync(dir)) walkAndStrip(dir, true)
}

// Strip apps/web/dist/preview* (webworker preview VFS image not used by Termux CLI).
rmSync(join(root, 'apps/web/dist/preview'), { recursive: true, force: true })
rmSync(join(root, 'apps/web/dist/preview.html'), { force: true })

// Strip root build scripts/configs not used at runtime.
for (const rootTrash of ['scripts', 'benchmarks', 'website', 'python', 'docs', 'snapshots', 'patches', '.agents', '.github', '.pnpm-store', 'pnpm-lock.yaml']) {
  rmSync(join(root, rootTrash), { recursive: true, force: true })
}
for (const entry of readdirSync(root, { withFileTypes: true })) {
  if (entry.isFile() && /^(?:vitest\.|tsconfig\.|tsdown\.|oxlint|lefthook|README)/i.test(entry.name)) {
    rmSync(join(root, entry.name), { force: true })
  }
}

// Strip .d.ts, .map, .tsbuildinfo, tests, docs, and dangling symlinks inside node_modules.
function stripNodeModules(dir) {
  let entries
  try {
    entries = readdirSync(dir, { withFileTypes: true })
  } catch {
    return
  }
  for (const entry of entries) {
    const full = join(dir, entry.name)
    if (entry.isSymbolicLink()) {
      if (!existsSync(full)) {
        rmSync(full, { force: true })
        removedFiles += 1
      }
      continue
    }
    if (entry.isDirectory()) {
      if (entry.name === '.cache' || entry.name === '__tests__' || entry.name === 'tests') {
        rmSync(full, { recursive: true, force: true })
        removedFiles += 1
        continue
      }
      stripNodeModules(full)
      continue
    }
    if (entry.isFile()) {
      if (STRIP_FILE_RE.test(entry.name)) {
        rmSync(full, { force: true })
        removedFiles += 1
      }
    }
  }
}

if (existsSync(join(root, 'node_modules'))) {
  stripNodeModules(join(root, 'node_modules'))
}

// 7. Strip ELF debug symbols from compiled .node native addons when `strip` is available.
const hasStrip = spawnSync('strip', ['--version'], { stdio: 'ignore' }).status === 0
let strippedNodes = 0
if (hasStrip) {
  const findAndStrip = (dir) => {
    let entries
    try { entries = readdirSync(dir, { withFileTypes: true }) } catch { return }
    for (const entry of entries) {
      const full = join(dir, entry.name)
      if (entry.isSymbolicLink()) continue
      if (entry.isDirectory()) findAndStrip(full)
      else if (entry.isFile() && entry.name.endsWith('.node')) {
        const res = spawnSync('strip', ['--strip-unneeded', full], { stdio: 'ignore' })
        if (res.status === 0) strippedNodes += 1
      }
    }
  }
  findAndStrip(join(root, 'node_modules'))
  if (existsSync(join(root, 'native'))) findAndStrip(join(root, 'native'))
}

// Clean up any empty parent directories under packages/.
const cleanEmptyDirs = (dir) => {
  let entries
  try { entries = readdirSync(dir, { withFileTypes: true }) } catch { return }
  for (const entry of entries) {
    if (entry.isDirectory() && !entry.isSymbolicLink()) {
      const full = join(dir, entry.name)
      cleanEmptyDirs(full)
      try {
        if (readdirSync(full).length === 0) rmSync(full, { recursive: true, force: true })
      } catch { /* ignore */ }
    }
  }
}
if (existsSync(join(root, 'packages'))) cleanEmptyDirs(join(root, 'packages'))

// Remove broken root-level symlinks in node_modules (and scoped @* dirs) pointing to removed packages.
const cleanBrokenLinksInNodeModules = (nmDir) => {
  if (!existsSync(nmDir)) return
  for (const entry of readdirSync(nmDir, { withFileTypes: true })) {
    const full = join(nmDir, entry.name)
    if (entry.name.startsWith('@') && entry.isDirectory() && !entry.isSymbolicLink()) {
      cleanBrokenLinksInNodeModules(full)
      try { if (readdirSync(full).length === 0) rmSync(full, { recursive: true, force: true }) } catch { /* ignore */ }
    } else if (entry.isSymbolicLink()) {
      try {
        statSync(full)
      } catch {
        rmSync(full, { force: true })
      }
    }
  }
}
cleanBrokenLinksInNodeModules(join(root, 'node_modules'))
if (existsSync(pnpmHoisted)) cleanBrokenLinksInNodeModules(pnpmHoisted)

// Check root node_modules/.bin broken links too.
const rootBin = join(root, 'node_modules', '.bin')
if (existsSync(rootBin)) {
  for (const entry of readdirSync(rootBin)) {
    const full = join(rootBin, entry)
    try {
      const st = lstatSync(full)
      if (st.isSymbolicLink()) {
        const target = resolve(rootBin, readlinkSync(full))
        if (!existsSync(target)) rmSync(full, { force: true })
      }
    } catch { /* ignore */ }
  }
}

// Clean up non-runtime build/test files directly inside native/system without touching native/system/packages.
const nativeSystemDir = join(root, 'native/system')
if (existsSync(nativeSystemDir)) {
  for (const trash of ['docs', 'scripts', 'test', 'node_modules', 'tsconfig.json', 'tsconfig.base.json', 'AGENTS.md', 'README.md', 'README.zh.md', 'README.i18n.yaml']) {
    rmSync(join(nativeSystemDir, trash), { recursive: true, force: true })
  }
}

// Ensure @deepseek-ai/node-addon-system-linux-arm64 is resolvable from native/system/packages/entry
// even if pnpm omitted optionalDependencies whose package.json declares "os": ["linux"] on Android.
const nativeEntryDir = join(root, 'native/system/packages/entry')
const nativeLinuxArm64Dir = join(root, 'native/system/packages/linux-arm64')
if (existsSync(join(nativeEntryDir, 'package.json')) && existsSync(join(nativeLinuxArm64Dir, 'package.json'))) {
  const scopeDir = join(nativeEntryDir, 'node_modules', '@deepseek-ai')
  const linkPath = join(scopeDir, 'node-addon-system-linux-arm64')
  if (!existsSync(join(linkPath, 'package.json'))) {
    mkdirSync(scopeDir, { recursive: true })
    rmSync(linkPath, { recursive: true, force: true })
    symlinkSync('../../../linux-arm64', linkPath)
  }
}

// Also remove broken .claude/skills dangling symlink if present.
const claudeSkillsLink = join(root, '.claude', 'skills')
try {
  if (lstatSync(claudeSkillsLink).isSymbolicLink() && !existsSync(claudeSkillsLink)) {
    rmSync(claudeSkillsLink, { force: true })
  }
} catch { /* ignore */ }

// 8. Post-prune integrity check: verify all kept workspace runtime dependencies & critical Android natives exist.
const missingDeps = new Map()
for (const dir of keptWorkspaceDirs) {
  const pkg = readJson(join(dir, 'package.json'))
  if (!pkg) continue
  for (const dep of Object.keys(pkg.dependencies ?? {})) {
    if (!resolveDepDir(dir, dep)) {
      if (!missingDeps.has(dep)) missingDeps.set(dep, [])
      missingDeps.get(dep).push(relative(root, dir))
    }
  }
}
const requiredFiles = [
  'apps/cli/lib/bin.js',
  'native/system/packages/entry/package.json',
  'native/system/packages/entry/lib/flock.js',
  'native/system/packages/entry/lib/index.js',
  'native/system/packages/linux-arm64/package.json',
  'native/system/packages/linux-arm64/bin/musl/system.node',
]
const missingFiles = requiredFiles.filter((rel) => !existsSync(join(root, rel)))

console.log(
  `[prune] kept workspace=${keptWorkspaceDirs.size} (removed ${removedWorkspace}), `
  + `kept .pnpm=${keptPnpmEntries.size} (removed ${removedPnpm}, foreign=${removedForeign}), `
  + `stripped files/dirs=${removedFiles}, stripped .node=${strippedNodes}`
)

if (missingDeps.size > 0 || missingFiles.length > 0) {
  if (missingFiles.length > 0) {
    console.error('[prune] FATAL: missing required runtime files:')
    for (const f of missingFiles) console.error('  -', f)
  }
  if (missingDeps.size > 0) {
    console.error('[prune] FATAL: unresolved workspace runtime dependencies after pruning:')
    for (const [dep, users] of [...missingDeps.entries()].sort()) {
      console.error(`  - ${dep} (required by: ${users.slice(0, 5).join(', ')}${users.length > 5 ? ` +${users.length - 5}` : ''})`)
    }
  }
  process.exit(1)
}
