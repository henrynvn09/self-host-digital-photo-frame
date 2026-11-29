#!/bin/bash
# Shared helpers for built-in Photo Frame shortcut scripts.
# Files starting with "_" are ignored by the HTTP Shortcuts exporter.

set -euo pipefail

MM_URL="${MM_LOCAL_URL:-http://127.0.0.1:8080}"
PI_PORT="${PI_PORT:-8037}"

mm_call() {
	local method="$1"
	local endpoint="$2"
	curl -fsS --max-time 8 -X "${method}" -H "x-api-key: ${API_KEY}" "${MM_URL}${endpoint}"
}

pi_call() {
	local method="$1"
	local endpoint="$2"
	if [[ -z "${PI_HOST:-}" ]]; then
		echo "PI_HOST is not set in server/.env" >&2
		return 1
	fi
	curl -fsS --max-time 6 -X "${method}" -H "x-api-key: ${API_KEY}" "http://${PI_HOST}:${PI_PORT}${endpoint}"
}

json_eval() {
	local script="$1"
	node -e "const d = JSON.parse(require('fs').readFileSync(0, 'utf8')); ${script}"
}

# Emits SYNC:<shortcut_id>=<label> lines so tapping any button refreshes all toggle labels on the phone.
emit_sync_labels() {
	if mm_json="$(mm_call GET /mediabackground/control/status 2>/dev/null)"; then
		if [[ -n "${SC_ID_SLIDESHOW_TOGGLE_PAUSE:-}" ]]; then
			pause_lbl="$(printf '%s' "$mm_json" | json_eval 'console.log(d.paused ? "⏸️ Slideshow: Paused" : "▶️ Slideshow: Playing")')"
			echo "SYNC:${SC_ID_SLIDESHOW_TOGGLE_PAUSE}=${pause_lbl}"
		fi
	fi

	if [[ -n "${PI_HOST:-}" ]] && pi_json="$(pi_call GET /control/status 2>/dev/null)"; then
		if [[ -n "${SC_ID_DISPLAY_TOGGLE_MONITOR:-}" ]]; then
			mon_lbl="$(printf '%s' "$pi_json" | json_eval 'console.log(d.monitorOn ? "🟢 Monitor: ON" + (d.monitorOverride !== "auto" ? " (override)" : "") : "⚫ Monitor: OFF" + (d.monitorOverride !== "auto" ? " (override)" : ""))')"
			echo "SYNC:${SC_ID_DISPLAY_TOGGLE_MONITOR}=${mon_lbl}"
		fi
		if [[ -n "${SC_ID_DISPLAY_TOGGLE_PIR:-}" ]]; then
			pir_lbl="$(printf '%s' "$pi_json" | json_eval 'console.log(d.pirEnabled ? "🟢 PIR: ON" + (d.pirOverride !== "auto" ? " (override)" : "") : "⚪ PIR: OFF" + (d.pirOverride !== "auto" ? " (override)" : ""))')"
			echo "SYNC:${SC_ID_DISPLAY_TOGGLE_PIR}=${pir_lbl}"
		fi
	fi
}
