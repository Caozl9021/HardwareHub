#!/bin/bash
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "请使用 sudo 运行: sudo $0"
    exit 1
fi

echo "==> 停止并移除 LaunchDaemon..."
launchctl bootout system/com.hardwarehub.daemon 2>/dev/null || true
rm -f /Library/LaunchDaemons/com.hardwarehub.daemon.plist
rm -f /usr/local/bin/hardwarehubd /usr/local/bin/hardwarehub
rm -f /var/run/hardwarehub.sock

echo "==> 移除 /Applications/Hardware Hub.app..."
killall HardwareHub 2>/dev/null || true
rm -rf "/Applications/Hardware Hub.app"

REAL_USER="${SUDO_USER:-$USER}"
if [[ -n "$REAL_USER" && "$REAL_USER" != "root" ]]; then
    USER_HOME="$(eval echo "~$REAL_USER")"
    rm -f "$USER_HOME/Library/LaunchAgents/com.hardwarehub.app.plist"
fi

echo "已卸载完成，EC 自动温控已恢复。"
