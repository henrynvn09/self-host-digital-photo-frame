#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVICE_PATH="/etc/systemd/system/digitalframe.service"
JOURNAL_CONF="/etc/systemd/journald.conf.d/digitalframe.conf"
WATCHDOG_CONF="/etc/systemd/system.conf.d/digitalframe-watchdog.conf"
SYSCTL_CONF="/etc/sysctl.d/99-digitalframe.conf"
WIFI_CONF="/etc/NetworkManager/conf.d/99-digitalframe-wifi.conf"

if [[ "${1:-}" == "--uninstall" ]]; then
	sudo systemctl disable --now digitalframe.service 2>/dev/null || true
	sudo rm -f "$SERVICE_PATH" "$JOURNAL_CONF" "$WATCHDOG_CONF" "$SYSCTL_CONF" "$WIFI_CONF"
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

echo "3/5 Configuring 64MB systemd-journald cap..."
sudo mkdir -p /etc/systemd/journald.conf.d
sudo tee "$JOURNAL_CONF" >/dev/null <<'EOF'
[Journal]
SystemMaxUse=64M
SystemMaxFileSize=8M
MaxRetentionSec=3day
EOF
sudo systemctl restart systemd-journald

echo "4/5 Enabling hardware watchdog (15s) and low SD-card swappiness (10)..."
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

echo "5/5 Installing and starting digitalframe.service..."
sed -e "s|__USER__|${USER}|g" -e "s|__CLIENT_DIR__|${SCRIPT_DIR}|g" \
	"${SCRIPT_DIR}/systemd/digitalframe.service" | sudo tee "$SERVICE_PATH" >/dev/null
sudo systemctl daemon-reload
sudo systemctl enable --now digitalframe.service

echo "Done! Check status with: sudo systemctl status digitalframe.service"
