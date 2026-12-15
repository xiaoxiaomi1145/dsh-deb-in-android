#!/data/data/com.termux/files/usr/bin/bash
set -uo pipefail
DEB="${1:?deb path}"
SHIM_BACKUP="${2:?shim backup path}"
SHIM=/data/data/com.termux/files/usr/bin/dsh
PAYLOAD=/data/data/com.termux/files/usr/lib/dsh

echo "===== 1) apt install ./deb ====="
out=$(apt install -y "$DEB" 2>&1); rc=$?
echo "apt_rc=$rc"; echo "$out" | tail -8

echo "===== 2) dpkg 状态与文件 ====="
dpkg -l dsh 2>/dev/null | tail -2
ls -la "$SHIM" 2>&1 | head -2
head -5 "$SHIM" 2>/dev/null
du -sh "$PAYLOAD" 2>/dev/null
ls "$PAYLOAD" 2>/dev/null | head -8
echo "-- 编译产物与原生模块检查 --"
echo "bin.js:          $(ls "$PAYLOAD/apps/cli/lib/bin.js" 2>/dev/null)"
echo "require_builtin: $(find "$PAYLOAD/node_modules" -name 'require_builtin.node' 2>/dev/null | head -1)"
echo "sharp .node:     $(find "$PAYLOAD/node_modules" -name 'sharp-android-arm64-*.node' 2>/dev/null | head -1)"
echo "flock .node:     $(find "$PAYLOAD/native" -name 'system.node' 2>/dev/null | head -1)"

echo "===== 3) 运行验证（deb 版 dsh） ====="
cd /data/data/com.termux/files/home
timeout 60 dsh --version 2>&1 | tail -5; echo "version_rc=$?"
timeout 60 dsh --help 2>&1 | head -10; echo "help_rc=$?"
timeout 120 dsh plugin --profile web list --depth 0 2>&1 | tail -12; echo "plugin_list_rc=$?"

echo "===== 4) 卸载 ====="
out=$(apt remove -y dsh 2>&1); rc=$?
echo "remove_rc=$rc"; echo "$out" | tail -6

echo "===== 5) 还原原 shim ====="
if [ "$SHIM_BACKUP" != "/dev/null" ] && [ -f "$SHIM_BACKUP" ]; then
  cp -a "$SHIM_BACKUP" "$SHIM"
  echo "restored_sha=$(sha256sum "$SHIM" | cut -c1-16)"
  ls -la "$SHIM"
fi

echo "===== 6) 残留检查 ====="
ls -d "$PAYLOAD" 2>&1 | head -2
dpkg -l dsh 2>/dev/null | tail -1
echo "DONE"
