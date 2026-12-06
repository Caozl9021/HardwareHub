#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"

if [[ $EUID -ne 0 ]]; then
    echo "请使用 sudo 运行: sudo $0"
    exit 1
fi

REAL_USER="${SUDO_USER:-$USER}"

echo "==> 清理旧版 FanDrive 残留（如有）..."
launchctl bootout system/com.fandrive.daemon 2>/dev/null || true
rm -f /Library/LaunchDaemons/com.fandrive.daemon.plist
rm -f /usr/local/bin/fandrived /usr/local/bin/fandrive /var/run/fandrive.sock
killall FanDrive 2>/dev/null || true
rm -rf /Applications/FanDrive.app
if [[ -n "$REAL_USER" && "$REAL_USER" != "root" ]]; then
    USER_HOME="$(eval echo "~$REAL_USER")"
    rm -f "$USER_HOME/Library/LaunchAgents/com.fandrive.app.plist"
fi

echo "==> 构建 hardwarehubd、hardwarehub 与 Hardware Hub.app..."
make -C "$ROOT_DIR/daemon" clean all
make -C "$ROOT_DIR/cli" clean all
make -C "$ROOT_DIR/app" clean all

echo "==> 安装后台服务 /usr/local/bin/hardwarehubd..."
mkdir -p /usr/local/bin
cp "$ROOT_DIR/daemon/build/hardwarehubd" /usr/local/bin/hardwarehubd
cp "$ROOT_DIR/cli/build/hardwarehub" /usr/local/bin/hardwarehub
chmod 755 /usr/local/bin/hardwarehubd /usr/local/bin/hardwarehub

echo "==> 配置开机自启 LaunchDaemon..."
launchctl bootout system/com.hardwarehub.daemon 2>/dev/null || true
sleep 1
cp "$ROOT_DIR/daemon/com.hardwarehub.daemon.plist" /Library/LaunchDaemons/com.hardwarehub.daemon.plist
chown root:wheel /Library/LaunchDaemons/com.hardwarehub.daemon.plist
chmod 644 /Library/LaunchDaemons/com.hardwarehub.daemon.plist
plutil -lint /Library/LaunchDaemons/com.hardwarehub.daemon.plist
launchctl enable system/com.hardwarehub.daemon 2>/dev/null || true
if ! launchctl bootstrap system /Library/LaunchDaemons/com.hardwarehub.daemon.plist 2>/dev/null; then
    sleep 1
    launchctl bootstrap system /Library/LaunchDaemons/com.hardwarehub.daemon.plist 2>/dev/null || true
fi
launchctl kickstart -k system/com.hardwarehub.daemon

echo "==> 安装 /Applications/Hardware Hub.app..."
killall HardwareHub 2>/dev/null || true
rm -rf "/Applications/Hardware Hub.app"
cp -R "$ROOT_DIR/app/build/Hardware Hub.app" "/Applications/Hardware Hub.app"

echo "==> 启动 Hardware Hub.app..."
if [[ -n "$REAL_USER" && "$REAL_USER" != "root" ]]; then
    sudo -u "$REAL_USER" open "/Applications/Hardware Hub.app"
fi

echo "安装完成！可以在顶部菜单栏与 /Applications/Hardware Hub.app 中使用。"
