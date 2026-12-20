#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
KEXT_SRC="$ROOT_DIR/ClevoFanProbe/build/ClevoFanProbe.kext"
# Dynamically detect the EFI partition on the macOS boot disk (disk0/disk1 can swap on reboot).
ROOT_STORE="$(diskutil info -plist / | plutil -extract APFSPhysicalStores.0.APFSPhysicalStore raw -o - - 2>/dev/null || true)"
if [[ -z "$ROOT_STORE" ]]; then
    ROOT_STORE="$(diskutil info / | awk -F: '/APFS Physical Store/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')"
fi
BOOT_DISK="$(echo "$ROOT_STORE" | sed -E 's/s[0-9]+$//')"
EFI_DEV=""
if [[ -n "$BOOT_DISK" ]]; then
    EFI_SLICE="$(diskutil list "$BOOT_DISK" | awk '$2=="EFI" {print $NF; exit}')"
    if [[ -n "$EFI_SLICE" ]]; then
        EFI_DEV="/dev/$EFI_SLICE"
    fi
fi
if [[ -z "$EFI_DEV" ]]; then
    echo "错误: 未能自动定位系统盘 EFI 分区 (ROOT_STORE=${ROOT_STORE:-unknown}, BOOT_DISK=${BOOT_DISK:-unknown})"
    exit 1
fi
EFI_NAME="$(basename "$EFI_DEV")"
MNT="/tmp/efi_${EFI_NAME}"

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
    umount "$MNT" 2>/dev/null || diskutil unmount "$EFI_DEV" >/dev/null 2>&1 || true
    rmdir "$MNT" 2>/dev/null || true
}
trap cleanup EXIT

echo "==> 挂载 $EFI_DEV 到 $MNT..."
mount -t msdos "$EFI_DEV" "$MNT"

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
