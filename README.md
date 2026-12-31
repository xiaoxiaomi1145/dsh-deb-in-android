# dsh-deb-builder

把 [deepseek-harness](https://github.com/deepseek-ai/deepseek-harness) 打成 Termux aarch64 可直接安装的 `.deb`，同时带上一整套本地补丁（Termux 兼容 + 卡死修复 + 手机端启动/文件读写优化 + Android 原生模块 + 构建提速与产物瘦身）。

## 目录

```
scripts/        构建、打包、产物裁剪与原生模块编译脚本
patches/        11 个 dsh 补丁（基线 dsh-v0.4.1-alpha.1，同时完整兼容 dsh-v0.4.0-rc.2）
patches/addon/  node-addon-require-builtin 的 Android 补丁
env/            Termux 环境补丁（shim / billion-context 配置）
dist/           打好的 .deb
```

## 针对手机端与构建的优化

- **启动速度与运行时流畅度**：
  - launcher 改用 `/usr/bin/sh` 直接执行编译后的 `apps/cli/lib/bin.js`（跳过 `tsx` 转译与不必要的 `cd`），默认启用 `NODE_COMPILE_CACHE`、`--max-semi-space-size=16`（降低 ARM64 新生代 Scavenge GC 停顿）、`DSH_TELEMETRY_DISABLED=1`、`NARB_DISABLE_NATIVE_CACHE=1`、`NARB_DISABLE_OPTIONAL_PACKAGE=1`、`UV_THREADPOOL_SIZE=8`
  - `app-boot` 禁用全部 4 个遥测行（`session-telemetry-otel`、`otel`、`desktop-product-telemetry`、`product-analytics`），避免启动加载 ~150 个 OpenTelemetry SDK 模块；同时兜底 Termux `TMPDIR`
  - `native/system` 的 `flock` 在 Android 上直接选择 `musl/system.node`，跳过 `process.report.getReport()` 对多核 CPU sysfs cpufreq 的扫描卡顿
  - `app-boot` 启动依赖扫描缓存每目录的 `node_modules` 搜索路径、`resolver` 改用 `realpathSync.native` 并去重，消除数万次冗余 `lstat`/`stat` 系统调用
  - `profile-boot` 避免每次启动无条件覆写 `cordis.yml`
  - `frontend-static` 静态资源新增基于 `stat(mtimeMs, size)` 的 ETag 与 `index.html` 缓存（304 响应零读盘、零 SHA-1），并在 Android 上对 Vite 内容哈希静态资源（`/assets/*-<hash>.*`）返回 `Cache-Control: public, max-age=31536000, immutable`
  - `session-search-sqlite` 在 Android 上将后台冷启动预热索引延迟从 5s 调至 20s 并增大冷却退避，避免打开 Web UI 与首轮对话时抢占大核和闪存 I/O
- **文件读写与 SQLite / Zstd 速度**：
  - `file-operations` 在 Android 上对 `createIfAbsent` 直接走 `open('wx')`，省去建临时目录 → 写临时文件 → `link()` 失败 → 二次整文件拷贝；复用 `TextDecoder`；普通原子写跳过每文件 `fsync` 写屏障（保留原子 `rename`）
  - 全量 SQLite 后端（`session-persistence-sqlite` + `vacuum`、`session-search-sqlite`、`storage-sqlite`、`session-query-sqlite`）在 Android 上统一启用 `WAL` + `synchronous=NORMAL` + `temp_store=MEMORY` + `cache_size` + `mmap_size`（如需严格 fsync 可设 `DSH_SQLITE_STRICT_SYNC=1` / `DSH_STRICT_FSYNC=1`）
  - SQLite 事件行（`row.ts`）、全文搜索索引文本（`text.ts`）、冷归档（`cold.ts`）及 JSONL 帧（`zstd.ts`）在 Android 上改用快速 Zstd 级别（level 1 / 3），显著降低同步压缩对主线程 CPU 的占用
  - `session-persistence-jsonl`、`storage-json`、`attachment-local` 跳过 Android 上多余的目录/文件 `fsync` 并兜底 `link(2)` `EACCES`/`EPERM`
  - `fs-local` 流式读改用 256 KiB `highWaterMark` 与复用流式 `TextDecoder`
- **构建速度**：
  - 默认开启 `DSH_BUILD_NO_CHECK=1`（`tsc -b --noCheck` 仅发射产物，跳过已由上游 CI 校验的全量类型检查）与 `DSH_SKIP_DESKTOP=1`（跳过 Electron 桌面端打包）
  - 跳过仅 Windows 使用的 `koffi` C++ 编译
  - 原生模块（`node-pty`、`node-addon-require-builtin`、`sharp`）并行编译并带本地/CI 缓存；`build.yml` 接入 `actions/cache@v4` 缓存 pnpm store、apt 包与原生 `.node`
  - 根据 CPU 核数与可用内存自动调节 `DSH_GATE_CONCURRENCY` 与 V8 堆上限，不再写死单线程；Docker 构建默认跳过全量 `pkg upgrade`
- **构建产物占用**：
  - 新增 `scripts/prune-deb-payload.mjs`，从 `apps/cli`（`@deepseek-ai/dsh`）精确遍历运行时依赖闭包，自动剔除全部未达工作区包与 `devDependencies`（`typescript`/`typescript7`/`tsrs`/`vite`/`vitest`/`esbuild`/`rolldown`/`tsdown`/`playwright`/`electron`/`@types/*` 等）
  - 剔除 `src/`、`tests/`、`*.map`、`*.d.ts`、`*.tsbuildinfo`、`koffi` 跨平台二进制、非 `android-arm64` 预编译包及 C++ `obj.target` 中间件，并对 `.node` 执行 `strip --strip-unneeded`
  - `dpkg-deb` 自动启用多线程压缩（`--threads-max=0`），打包完成后清理 staging 目录

## 手动构建

```bash
cd ~/deepseek-harness
pnpm install --frozen-lockfile
DSH_REPO=~/deepseek-harness bash ~/dsh-deb-builder/scripts/build-addon.sh
DSH_REPO=~/deepseek-harness bash ~/dsh-deb-builder/scripts/sharp-setup.sh build
REPO=~/deepseek-harness bash ~/dsh-deb-builder/scripts/build-all.sh
```

只重打包（原生模块和构建产物都已就位）：

```bash
REPO=~/deepseek-harness bash scripts/build-all.sh --skip-install --only=deb
```

产物在 `dist/dsh_<版本>_aarch64.deb`：

```bash
apt install -y ./dist/dsh_0.4.1-alpha.1_aarch64.deb
```

`LAUNCHER_MODE=B` 装成 `dsh-bundle`，不覆盖系统里的 `dsh`。

## 补丁

```bash
bash scripts/apply-all-patches.sh --check
bash scripts/apply-all-patches.sh --repo ~/deepseek-harness
```

单文件版：`bash dsh-all-patches.sh --repo ~/deepseek-harness`。

## 自动构建

`.github/workflows/build.yml`：

- 每天 04:23 和 16:23（UTC）自动追踪上游最近两个活跃版本线（如 `0.4.0` 与 `0.4.1`）的最新 release
- 任一活跃版本线上游有新 tag 且本仓库尚无同名 release 时自动构建，否则跳过；`-alpha` / `-beta` 自动标记为 Pre-release
- `BUILD_MODE=docker` 在 `ubuntu-24.04-arm` 上用 `termux/termux-docker:aarch64` 构建，并缓存 pnpm/apt/原生模块
- 默认走自托管 Termux runner（标签可通过 `RUNNER_LABELS` 配置）
- 手动触发：Actions → dsh-deb → Run workflow，可填 `tag`（如 `dsh-v0.4.0-rc.2` 或 `dsh-v0.4.1-alpha.1`）指定目标版本，`force` 填 `yes` 强制重建已有版本。
