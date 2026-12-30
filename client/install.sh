#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVICE_PATH="/etc/systemd/system/digitalframe.service"
REBOOT_SERVICE_PATH="/etc/systemd/system/digitalframe-reboot.service"
REBOOT_TIMER_PATH="/etc/systemd/system/digitalframe-reboot.timer"
JOURNAL_CONF="/etc/systemd/journald.conf.d/digitalframe.conf"
LOGROTATE_CONF="/etc/logrotate.d/digitalframe"
LOG_DIR="/var/log/digitalframe"
XORG_NO_GLAMOR_CONF="/etc/X11/xorg.conf.d/99-no-glamor.conf"
WATCHDOG_CONF="/etc/systemd/system.conf.d/digitalframe-watchdog.conf"
SYSCTL_CONF="/etc/sysctl.d/99-digitalframe.conf"
WIFI_CONF="/etc/NetworkManager/conf.d/99-digitalframe-wifi.conf"

if [[ "${1:-}" == "--uninstall" ]]; then
	sudo systemctl disable --now digitalframe.service 2>/dev/null || true
	sudo systemctl disable --now digitalframe-reboot.timer 2>/dev/null || true
	sudo rm -f "$SERVICE_PATH" "$REBOOT_SERVICE_PATH" "$REBOOT_TIMER_PATH" "$JOURNAL_CONF" "$LOGROTATE_CONF" "$XORG_NO_GLAMOR_CONF" "$WATCHDOG_CONF" "$SYSCTL_CONF" "$WIFI_CONF"
	sudo systemctl daemon-reload
	sudo systemctl daemon-reexec 2>/dev/null || true
	sudo sysctl --system >/dev/null 2>&1 || true
	sudo systemctl restart systemd-journald
	echo "Uninstalled digitalframe.service."
	exit 0
fi

echo "1/5 Installing WebKitGTK, X11 DPMS (xset), and GPIO packages..."
sudo apt-get update -qq
sudo apt-get install -y python3-gi gir1.2-webkit2-4.1 gir1.2-gtk-3.0 x11-xserver-utils python3-gpiozero python3-lgpio
sudo usermod -a -G gpio "${USER}" 2>/dev/null || true

echo "2/5 Ensuring config.conf exists..."
if [[ ! -f "${SCRIPT_DIR}/config.conf" ]]; then
	cp "${SCRIPT_DIR}/config.conf.sample" "${SCRIPT_DIR}/config.conf"
	echo "Created ${SCRIPT_DIR}/config.conf (edit SERVER_IP and schedule as needed)."
fi
chmod +x "${SCRIPT_DIR}/frame.sh" "${SCRIPT_DIR}/kiosk.py" "${SCRIPT_DIR}/pir.py" "${SCRIPT_DIR}/control.py" "${SCRIPT_DIR}/update-client.sh"

echo "3/6 Configuring persistent 64MB systemd-journald + rotated /var/log/digitalframe/frame.log..."
sudo mkdir -p /etc/systemd/journald.conf.d /var/log/journal "$LOG_DIR"
sudo chown "${USER}:${USER}" "$LOG_DIR"
sudo tee "$JOURNAL_CONF" >/dev/null <<'EOF'
[Journal]
Storage=persistent
SystemMaxUse=64M
SystemMaxFileSize=8M
MaxRetentionSec=14day
EOF
sudo systemd-tmpfiles --create --prefix /var/log/journal 2>/dev/null || true
sudo systemctl restart systemd-journald
sudo tee "$LOGROTATE_CONF" >/dev/null <<EOF
${LOG_DIR}/frame.log {
	weekly
	rotate 4
	maxsize 5M
	missingok
	notifempty
	compress
	delaycompress
	copytruncate
}
EOF

echo "4/6 Disabling Xorg glamor (prevents Mesa V3D heap leak) and unused CUPS services..."
sudo mkdir -p /etc/X11/xorg.conf.d
sudo cp "${SCRIPT_DIR}/xorg/99-no-glamor.conf" "$XORG_NO_GLAMOR_CONF"
sudo systemctl disable --now cups.service cups-browsed.service 2>/dev/null || true

echo "5/6 Enabling hardware watchdog (15s), low SD-card swappiness (10), and Wi-Fi keepalive..."
sudo mkdir -p /etc/systemd/system.conf.d
sudo tee "$WATCHDOG_CONF" >/dev/null <<'EOF'
[Manager]
RuntimeWatchdogSec=15s
RebootWatchdogSec=2min
EOF
sudo tee "$SYSCTL_CONF" >/dev/null <<'EOF'
vm.swappiness=10
EOF
sudo sysctl -p "$SYSCTL_CONF" >/dev/null 2>&1 || true
if [[ -d /etc/NetworkManager/conf.d ]]; then
	sudo tee "$WIFI_CONF" >/dev/null <<'EOF'
[connection]
wifi.powersave = 2
EOF
fi
sudo /usr/sbin/iw dev wlan0 set power_save off 2>/dev/null || true
sudo systemctl daemon-reexec

echo "6/6 Installing digitalframe.service and weekly Sunday 01:00 AM reboot timer..."
sed -e "s|__USER__|${USER}|g" -e "s|__CLIENT_DIR__|${SCRIPT_DIR}|g" \
	"${SCRIPT_DIR}/systemd/digitalframe.service" | sudo tee "$SERVICE_PATH" >/dev/null
sed -e "s|__CLIENT_DIR__|${SCRIPT_DIR}|g" \
	"${SCRIPT_DIR}/systemd/digitalframe-reboot.service" | sudo tee "$REBOOT_SERVICE_PATH" >/dev/null
sudo cp "${SCRIPT_DIR}/systemd/digitalframe-reboot.timer" "$REBOOT_TIMER_PATH"
sudo systemctl daemon-reload
sudo systemctl enable --now digitalframe.service
sudo systemctl enable --now digitalframe-reboot.timer

echo "Done! Check status with: sudo systemctl status digitalframe.service && systemctl list-timers digitalframe-reboot.timer"
