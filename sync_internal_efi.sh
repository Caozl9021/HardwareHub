#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
KEXT_SRC="$ROOT_DIR/ClevoFanProbe/build/ClevoFanProbe.kext"
MNT="/tmp/efi_disk0s1"

if [[ $EUID -ne 0 ]]; then
    echo "请使用 sudo 运行: sudo $0"
    exit 1
fi

if [[ ! -d "$KEXT_SRC" ]]; then
    echo "错误: 未找到 $KEXT_SRC"
    exit 1
fi

mkdir -p "$MNT"
cleanup() {
    umount "$MNT" 2>/dev/null || diskutil unmount disk0s1 >/dev/null 2>&1 || true
    rmdir "$MNT" 2>/dev/null || true
}
trap cleanup EXIT

echo "==> 挂载 disk0s1 到 $MNT..."
mount -t msdos /dev/disk0s1 "$MNT"

OC_DIR="$MNT/EFI/OC"
CFG="$OC_DIR/config.plist"
if [[ ! -f "$CFG" ]]; then
    echo "错误: 未找到 $CFG"
    exit 1
fi

BAK="$OC_DIR/config.plist.before_fandrive.$(date +%Y%m%d-%H%M%S).bak"
echo "==> 备份原 config.plist -> $(basename "$BAK")"
cp "$CFG" "$BAK"

echo "==> 复制 ClevoFanProbe.kext 到 $OC_DIR/Kexts/..."
rm -rf "$OC_DIR/Kexts/ClevoFanProbe.kext"
cp -R "$KEXT_SRC" "$OC_DIR/Kexts/ClevoFanProbe.kext"

echo "==> 更新 $CFG (Kernel -> Add)..."
python3 - "$CFG" <<'PY'
import plistlib, sys
p = sys.argv[1]
with open(p, "rb") as f:
    cfg = plistlib.load(f)
adds = cfg.setdefault("Kernel", {}).setdefault("Add", [])
adds = [e for e in adds if e.get("BundlePath") != "ClevoFanProbe.kext"]
adds.append({
    "Arch": "x86_64",
    "BundlePath": "ClevoFanProbe.kext",
    "Comment": "Clevo Fan Probe & Control",
    "Enabled": True,
    "ExecutablePath": "Contents/MacOS/ClevoFanProbe",
    "MaxKernel": "",
    "MinKernel": "",
    "PlistPath": "Contents/Info.plist",
})
cfg["Kernel"]["Add"] = adds
with open(p, "wb") as f:
    plistlib.dump(cfg, f)
print("Kernel.Add total:", len(adds))
PY

plutil -lint "$CFG"
echo "同步完成！现在可以安全拔出 U 盘并用内置硬盘 EFI 启动。"
