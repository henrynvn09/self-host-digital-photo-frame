#!/bin/bash
# Pull latest git changes on the Raspberry Pi and restart digitalframe.service
# (restarts the WebKitGTK MagicMirror viewer, PIR sensor, and control hook).
# Preserves client/config.conf. Can be run directly in SSH or triggered remotely via /control/update.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SERVICE_PATH="/etc/systemd/system/digitalframe.service"

if command -v stat >/dev/null 2>&1; then
	OWNER_USER="$(stat -c '%U' "${SCRIPT_DIR}" 2>/dev/null || stat -f '%Su' "${SCRIPT_DIR}" 2>/dev/null || id -un)"
else
	OWNER_USER="${SUDO_USER:-$(id -un)}"
fi

echo "[$(date '+%Y-%m-%d %H:%M:%S')] Updating Raspberry Pi client in ${REPO_DIR}..."

if [[ "$(id -u)" -eq 0 && "${OWNER_USER}" != "root" ]]; then
	sudo -u "${OWNER_USER}" git -c safe.directory="${REPO_DIR}" -C "${REPO_DIR}" pull --ff-only
else
	git -c safe.directory="${REPO_DIR}" -C "${REPO_DIR}" pull --ff-only
fi

LATEST_COMMIT="$(git -c safe.directory="${REPO_DIR}" -C "${REPO_DIR}" log -1 --oneline)"
echo "-> Latest commit: ${LATEST_COMMIT}"

chmod +x \
	"${SCRIPT_DIR}/frame.sh" \
	"${SCRIPT_DIR}/kiosk.py" \
	"${SCRIPT_DIR}/pir.py" \
	"${SCRIPT_DIR}/control.py" \
	"${SCRIPT_DIR}/update-client.sh" 2>/dev/null || true

if [[ -f "${SCRIPT_DIR}/systemd/digitalframe.service" && -f "${SERVICE_PATH}" ]]; then
	sed -e "s|__USER__|${OWNER_USER}|g" -e "s|__CLIENT_DIR__|${SCRIPT_DIR}|g" \
		"${SCRIPT_DIR}/systemd/digitalframe.service" | sudo tee "${SERVICE_PATH}" >/dev/null
	if [[ -f "${SCRIPT_DIR}/systemd/digitalframe-reboot.service" && -f "/etc/systemd/system/digitalframe-reboot.service" ]]; then
		sed -e "s|__CLIENT_DIR__|${SCRIPT_DIR}|g" \
			"${SCRIPT_DIR}/systemd/digitalframe-reboot.service" | sudo tee "/etc/systemd/system/digitalframe-reboot.service" >/dev/null
	fi
	if [[ -f "${SCRIPT_DIR}/systemd/digitalframe-reboot.timer" && -f "/etc/systemd/system/digitalframe-reboot.timer" ]]; then
		sudo cp "${SCRIPT_DIR}/systemd/digitalframe-reboot.timer" "/etc/systemd/system/digitalframe-reboot.timer"
	fi
	sudo systemctl daemon-reload
fi

echo "-> Restarting digitalframe.service..."
sudo systemctl restart digitalframe.service
echo "-> digitalframe.service: $(systemctl is-active digitalframe.service) (${LATEST_COMMIT})"
