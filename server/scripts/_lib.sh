#!/bin/bash
# Shared helpers for built-in Photo Frame shortcut scripts.
# Files starting with "_" are ignored by the HTTP Shortcuts exporter.

set -euo pipefail

MM_URL="${MM_LOCAL_URL:-http://127.0.0.1:8080}"
PI_PORT="${PI_PORT:-8037}"

http_call() {
	local method="$1"
	local url="$2"
	local timeout_ms="${3:-8000}"
	if command -v curl >/dev/null 2>&1; then
		local max_sec=$(( (timeout_ms + 999) / 1000 ))
		curl -fsS --max-time "${max_sec}" -X "${method}" -H "x-api-key: ${API_KEY}" "${url}"
	else
		node -e '
			const [method, url, key, tMs] = process.argv.slice(1);
			fetch(url, {
				method,
				headers: { "x-api-key": key },
				signal: AbortSignal.timeout(Number(tMs))
			}).then(async (res) => {
				const txt = await res.text();
				if (!res.ok) {
					process.stderr.write(txt || `HTTP ${res.status}\n`);
					process.exit(1);
				}
				process.stdout.write(txt);
			}).catch((err) => {
				process.stderr.write((err && err.message) || String(err));
				process.exit(1);
			});
		' "${method}" "${url}" "${API_KEY}" "${timeout_ms}"
	fi
}

mm_call() {
	local method="$1"
	local endpoint="$2"
	local err_file
	err_file="$(mktemp)"
	if http_call "${method}" "${MM_URL}${endpoint}" 8000 2>"${err_file}"; then
		rm -f "${err_file}"
		return 0
	fi
	local detail
	detail="$(tr '\n' ' ' < "${err_file}" | sed 's/[[:space:]]\+/ /g; s/^ //; s/ $//')"
	rm -f "${err_file}"
	echo "MagicMirror server error (${endpoint}): ${detail:-unreachable}" >&2
	return 1
}

pi_call() {
	local method="$1"
	local endpoint="$2"
	if [[ -z "${PI_HOST:-}" ]]; then
		echo "PI_HOST is not set in server/.env" >&2
		return 1
	fi
	local err_file
	err_file="$(mktemp)"
	if http_call "${method}" "http://${PI_HOST}:${PI_PORT}${endpoint}" 4000 2>"${err_file}"; then
		rm -f "${err_file}"
		return 0
	fi
	local detail
	detail="$(tr '\n' ' ' < "${err_file}" | sed 's/[[:space:]]\+/ /g; s/^ //; s/ $//')"
	rm -f "${err_file}"
	if [[ "${detail}" == *"401"* || "${detail}" == *"Invalid API key"* ]]; then
		echo "Pi rejected API_KEY at ${PI_HOST}:${PI_PORT} (check client/config.conf)" >&2
	elif [[ "${detail}" == *"429"* ]]; then
		echo "Pi rate limit active at ${PI_HOST}:${PI_PORT} — wait a moment" >&2
	else
		echo "Raspberry Pi unreachable at ${PI_HOST}:${PI_PORT} (offline or powered off)" >&2
	fi
	return 1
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
		if [[ -n "${SC_ID_SLIDESHOW_TOGGLE_FILENAME:-}" ]]; then
			file_lbl="$(printf '%s' "$mm_json" | json_eval 'console.log(d.showFileName ? "🏷️ Filename: Shown" : "🏷️ Filename: Hidden")')"
			echo "SYNC:${SC_ID_SLIDESHOW_TOGGLE_FILENAME}=${file_lbl}"
		fi
		if [[ -n "${SC_ID_SLIDESHOW_TOGGLE_DEMO:-}" ]]; then
			demo_lbl="$(printf '%s' "$mm_json" | json_eval 'console.log(d.demoMode ? "🎬 Demo: On" : "🎬 Demo: Off")')"
			echo "SYNC:${SC_ID_SLIDESHOW_TOGGLE_DEMO}=${demo_lbl}"
		fi
	fi

	if [[ -n "${PI_HOST:-}" ]]; then
		if pi_json="$(pi_call GET /control/status 2>/dev/null)"; then
			if [[ -n "${SC_ID_DISPLAY_TOGGLE_MONITOR:-}" ]]; then
				mon_lbl="$(printf '%s' "$pi_json" | json_eval 'console.log(d.monitorOn ? "🟢 Monitor: ON" + (d.monitorOverride !== "auto" ? " (override)" : "") : "⚫ Monitor: OFF" + (d.monitorOverride !== "auto" ? " (override)" : ""))')"
				echo "SYNC:${SC_ID_DISPLAY_TOGGLE_MONITOR}=${mon_lbl}"
			fi
			if [[ -n "${SC_ID_DISPLAY_TOGGLE_PIR:-}" ]]; then
				pir_lbl="$(printf '%s' "$pi_json" | json_eval 'console.log(d.pirEnabled ? "🟢 PIR: ON" + (d.pirOverride !== "auto" ? " (override)" : "") : "⚪ PIR: OFF" + (d.pirOverride !== "auto" ? " (override)" : ""))')"
				echo "SYNC:${SC_ID_DISPLAY_TOGGLE_PIR}=${pir_lbl}"
			fi
		else
			if [[ -n "${SC_ID_DISPLAY_TOGGLE_MONITOR:-}" ]]; then
				echo "SYNC:${SC_ID_DISPLAY_TOGGLE_MONITOR}=⚠️ Monitor: Pi Offline"
			fi
			if [[ -n "${SC_ID_DISPLAY_TOGGLE_PIR:-}" ]]; then
				echo "SYNC:${SC_ID_DISPLAY_TOGGLE_PIR}=⚠️ PIR: Pi Offline"
			fi
		fi
	fi
}
