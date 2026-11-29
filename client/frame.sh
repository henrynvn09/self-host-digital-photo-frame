#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/config.conf"

SERVER_IP="${SERVER_IP:-192.168.4.45}"
SERVER_PORT="${SERVER_PORT:-8036}"
MONDAY_FRIDAY="${MONDAY_FRIDAY:-16:00-20:45}"
SATURDAY_SUNDAY="${SATURDAY_SUNDAY:-08:00-20:45}"
US_HOLIDAYS="${US_HOLIDAYS:-true}"
MIN_AVAILABLE_MB="${MIN_AVAILABLE_MB:-180}"
CONTROL_PORT="${CONTROL_PORT:-8037}"
API_KEY="${API_KEY:-}"
DEBUG="${DEBUG:-false}"
TARGET_URL=""
OVERRIDE_FILE="/tmp/photoframe-override-${UID}.env"
DAEMON_PID_FILE="/tmp/photoframe-daemon-${UID}.pid"
MONITOR_OVERRIDE="auto"
PIR_OVERRIDE="auto"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] $*"; }
debug_log() {
	if [[ "$DEBUG" == "true" || "$DEBUG" == "TRUE" ]]; then
		echo "[$(date '+%Y-%m-%d %H:%M:%S')] [DEBUG] $*"
	fi
}

load_config() {
	if [[ -f "$CONFIG_FILE" ]]; then
		# shellcheck disable=SC1090
		source "$CONFIG_FILE"
	fi
	TARGET_URL="http://${SERVER_IP}:${SERVER_PORT}"
	debug_log "Loaded config from ${CONFIG_FILE}: SERVER=${TARGET_URL}, MON_FRI=${MONDAY_FRIDAY}, SAT_SUN=${SATURDAY_SUNDAY}, US_HOLIDAYS=${US_HOLIDAYS}, MIN_AVAILABLE_MB=${MIN_AVAILABLE_MB}, DEBUG=${DEBUG}"
}

probe_url() {
	if command -v curl >/dev/null 2>&1; then
		curl -fsS --max-time 2 "${TARGET_URL}" >/dev/null 2>&1
	elif command -v nc >/dev/null 2>&1; then
		nc -z -w 2 "${SERVER_IP}" "${SERVER_PORT}" >/dev/null 2>&1
	else
		timeout 2 bash -c "echo > /dev/tcp/${SERVER_IP}/${SERVER_PORT}" 2>/dev/null
	fi
}

check_server() {
	local max_attempts="${1:-5}"
	local delay="${2:-3}"
	for i in $(seq 1 "$max_attempts"); do
		log "Checking server ${TARGET_URL} (attempt ${i}/${max_attempts})..."
		if probe_url; then
			log "Server ${TARGET_URL} is reachable."
			return 0
		fi
		if [[ $i -lt $max_attempts ]]; then
			sleep "$delay"
		fi
	done
	log "WARNING: Server ${TARGET_URL} unreachable after ${max_attempts} attempts."
	return 1
}

load_config
export DISPLAY="${DISPLAY:-:0}"
KIOSK_PID=""
PIR_PID=""
CONTROL_PID=""
SLEEP_PID=""

load_overrides() {
	MONITOR_OVERRIDE="auto"
	PIR_OVERRIDE="auto"
	if [[ -f "$OVERRIDE_FILE" ]]; then
		while IFS='=' read -r k v; do
			case "$k" in
				MONITOR_OVERRIDE) [[ "$v" == "on" || "$v" == "off" || "$v" == "auto" ]] && MONITOR_OVERRIDE="$v" ;;
				PIR_OVERRIDE)     [[ "$v" == "on" || "$v" == "off" || "$v" == "auto" ]] && PIR_OVERRIDE="$v" ;;
			esac
		done < "$OVERRIDE_FILE"
	fi
}

clear_overrides() {
	if [[ "$MONITOR_OVERRIDE" != "auto" || "$PIR_OVERRIDE" != "auto" ]]; then
		log "Schedule boundary reached — resetting manual overrides (monitor=${MONITOR_OVERRIDE}, pir=${PIR_OVERRIDE}) back to auto"
	fi
	MONITOR_OVERRIDE="auto"
	PIR_OVERRIDE="auto"
	printf 'MONITOR_OVERRIDE=auto\nPIR_OVERRIDE=auto\n' > "$OVERRIDE_FILE" 2>/dev/null || true
}

display_power() {
	local mode="$1"
	if command -v xset >/dev/null 2>&1; then
		if [[ "$mode" == "on" ]]; then
			xset -display "$DISPLAY" dpms force on 2>/dev/null || true
			xset -display "$DISPLAY" s off -dpms s noblank 2>/dev/null || true
		else
			xset -display "$DISPLAY" dpms force off 2>/dev/null || true
		fi
	fi
	if command -v /usr/bin/vcgencmd >/dev/null 2>&1; then
		if [[ "$mode" == "on" ]]; then
			/usr/bin/vcgencmd display_power 1 >/dev/null 2>&1 || true
		else
			/usr/bin/vcgencmd display_power 0 >/dev/null 2>&1 || true
		fi
	fi
}

launch_browser() {
	if ! python3 -c 'import gi; gi.require_version("Gtk", "3.0"); gi.require_version("WebKit2", "4.1")' 2>/dev/null && \
	   ! python3 -c 'import gi; gi.require_version("Gtk", "3.0"); gi.require_version("WebKit2", "4.0")' 2>/dev/null; then
		log "ERROR: WebKitGTK (gir1.2-webkit2-4.1) is not installed or failed to import. Run ./install.sh first."
		exit 1
	fi
	log "Starting WebKitGTK kiosk -> ${TARGET_URL}"
	exec python3 "${SCRIPT_DIR}/kiosk.py" "${TARGET_URL}"
}

# Returns 0 if the date (default: today) is a US federal holiday (actual or observed weekday).
is_us_holiday() {
	local m=$((10#${1:-$(date +%m)}))
	local d=$((10#${2:-$(date +%d)}))
	local dow=$((10#${3:-$(date +%u)})) # 1=Mon .. 7=Sun

	# Fixed-date holidays (including Friday/Monday observed dates)
	case "${m}-${d}" in
		1-1|6-19|7-4|11-11|12-25) return 0 ;;
	esac
	if [[ $dow -eq 5 ]]; then
		case "${m}-${d}" in
			12-31|6-18|7-3|11-10|12-24) return 0 ;;
		esac
	elif [[ $dow -eq 1 ]]; then
		case "${m}-${d}" in
			1-2|6-20|7-5|11-12|12-26) return 0 ;;
		esac
	fi

	# Floating holidays (MLK, Presidents, Memorial, Labor, Columbus, Thanksgiving)
	if [[ $dow -eq 1 ]]; then
		[[ $m -eq 1 && $d -ge 15 && $d -le 21 ]] && return 0  # MLK Day (3rd Mon Jan)
		[[ $m -eq 2 && $d -ge 15 && $d -le 21 ]] && return 0  # Presidents' Day (3rd Mon Feb)
		[[ $m -eq 5 && $d -ge 25 && $d -le 31 ]] && return 0  # Memorial Day (last Mon May)
		[[ $m -eq 9 && $d -ge 1  && $d -le 7  ]] && return 0  # Labor Day (1st Mon Sep)
		[[ $m -eq 10 && $d -ge 8 && $d -le 14 ]] && return 0  # Columbus Day (2nd Mon Oct)
	elif [[ $dow -eq 4 ]]; then
		[[ $m -eq 11 && $d -ge 22 && $d -le 28 ]] && return 0 # Thanksgiving (4th Thu Nov)
	fi

	return 1
}

in_schedule() {
	local range="$MONDAY_FRIDAY"
	local day_num
	day_num=$(date +%u)
	if [[ $day_num -ge 6 ]] || { [[ "$US_HOLIDAYS" == "true" || "$US_HOLIDAYS" == "TRUE" ]] && is_us_holiday; }; then
		range="$SATURDAY_SUNDAY"
	fi
	local on_str="${range%%-*}" off_str="${range##*-}"
	local now_min=$((10#$(date +%H) * 60 + 10#$(date +%M)))
	local on_min=$((10#${on_str%%:*} * 60 + 10#${on_str##*:}))
	local off_min=$((10#${off_str%%:*} * 60 + 10#${off_str##*:}))
	debug_log "Schedule check: day=${day_num}, range=${range}, now_min=${now_min}, window=[${on_min}, ${off_min})"
	[[ $now_min -ge $on_min && $now_min -lt $off_min ]]
}

avail_mem_mb() {
	if [[ -r /proc/meminfo ]]; then
		awk '/^MemAvailable:/ {print int($2 / 1024); found=1; exit} END {if (!found) print 9999}' /proc/meminfo
	else
		echo 9999
	fi
}

recycle_browser() {
	log "WARNING: Low available RAM ($1 MiB < ${MIN_AVAILABLE_MB} MiB) — recycling WebKitGTK kiosk to prevent swap freeze..."
	[[ -n "$KIOSK_PID" ]] && kill "$KIOSK_PID" 2>/dev/null || true
	sleep 1
	pkill -9 -f "${SCRIPT_DIR}/kiosk.py" 2>/dev/null || true
	pkill -9 -x WebKitWebProces 2>/dev/null || true
	pkill -9 -x WebKitNetworkPr 2>/dev/null || true
	"$0" browser &
	KIOSK_PID=$!
	log "Recycled kiosk (new PID=${KIOSK_PID}, available=$(avail_mem_mb) MiB)"
}

start_pir() {
	if [[ -z "$PIR_PID" ]] || ! kill -0 "$PIR_PID" 2>/dev/null; then
		python3 "${SCRIPT_DIR}/pir.py" &
		PIR_PID=$!
		log "PIR sensor ON (PID=${PIR_PID})"
	fi
}

stop_pir() {
	if [[ -n "$PIR_PID" ]] && kill -0 "$PIR_PID" 2>/dev/null; then
		kill "$PIR_PID" 2>/dev/null || true
		log "PIR sensor OFF (manual override)"
	fi
	pkill -f "${SCRIPT_DIR}/pir.py" 2>/dev/null || true
	PIR_PID=""
}

ensure_control_server() {
	if [[ -z "${API_KEY:-}" ]]; then
		return
	fi
	if [[ -z "$CONTROL_PID" ]] || ! kill -0 "$CONTROL_PID" 2>/dev/null; then
		python3 "${SCRIPT_DIR}/control.py" &
		CONTROL_PID=$!
	fi
}

stop_control_server() {
	[[ -n "$CONTROL_PID" ]] && kill "$CONTROL_PID" 2>/dev/null || true
	pkill -f "${SCRIPT_DIR}/control.py" 2>/dev/null || true
	CONTROL_PID=""
}

start_children() {
	local with_pir="${1:-true}"
	check_server 3 2 || true
	display_power on
	"$0" browser &
	KIOSK_PID=$!
	if [[ "$with_pir" == "true" ]]; then
		python3 "${SCRIPT_DIR}/pir.py" &
		PIR_PID=$!
	fi
	log "Frame ON (kiosk PID=${KIOSK_PID}, pir PID=${PIR_PID:-disabled})"
}

stop_children() {
	[[ -n "$PIR_PID" ]] && kill "$PIR_PID" 2>/dev/null || true
	[[ -n "$KIOSK_PID" ]] && kill "$KIOSK_PID" 2>/dev/null || true
	pkill -f "${SCRIPT_DIR}/kiosk.py" 2>/dev/null || true
	pkill -f "${SCRIPT_DIR}/pir.py" 2>/dev/null || true
	KIOSK_PID=""
	PIR_PID=""
	display_power off
	log "Frame OFF"
}

run_daemon() {
	echo "$$" > "$DAEMON_PID_FILE"
	trap '[[ -n "$SLEEP_PID" ]] && kill "$SLEEP_PID" 2>/dev/null || true' USR1
	trap '[[ -n "$SLEEP_PID" ]] && kill "$SLEEP_PID" 2>/dev/null || true; stop_control_server; stop_children; rm -f "$DAEMON_PID_FILE"; exit 0' INT TERM
	local active=false
	local prev_sched="init"
	local last_reload=$SECONDS
	log "Schedule daemon started (Mon-Fri ${MONDAY_FRIDAY}, Sat-Sun/Holidays ${SATURDAY_SUNDAY}, US_HOLIDAYS=${US_HOLIDAYS}, server ${TARGET_URL})"
	display_power off
	ensure_control_server
	while true; do
		if (( SECONDS - last_reload >= 3600 )); then
			local prev_url="$TARGET_URL"
			local prev_key="${API_KEY:-}"
			load_config
			last_reload=$SECONDS
			if [[ "${API_KEY:-}" != "$prev_key" ]]; then
				stop_control_server
				ensure_control_server
			fi
			if [[ "$active" == "true" && "$TARGET_URL" != "$prev_url" ]]; then
				[[ -n "$KIOSK_PID" ]] && kill "$KIOSK_PID" 2>/dev/null || true
				pkill -f "${SCRIPT_DIR}/kiosk.py" 2>/dev/null || true
			fi
		fi

		ensure_control_server
		load_overrides

		local sched_now=false
		if in_schedule; then
			sched_now=true
		fi
		if [[ "$prev_sched" == "init" ]]; then
			prev_sched="$sched_now"
		elif [[ "$sched_now" != "$prev_sched" ]]; then
			clear_overrides
			prev_sched="$sched_now"
		fi

		local want_active="$sched_now"
		[[ "$MONITOR_OVERRIDE" == "on" ]] && want_active=true
		[[ "$MONITOR_OVERRIDE" == "off" ]] && want_active=false

		local want_pir=true
		[[ "$PIR_OVERRIDE" == "off" ]] && want_pir=false

		if [[ "$want_active" == "true" ]]; then
			if [[ "$active" == "false" ]]; then
				start_children "$want_pir"
				active=true
			else
				local avail_mb
				avail_mb=$(avail_mem_mb)
				if (( MIN_AVAILABLE_MB > 0 && avail_mb < MIN_AVAILABLE_MB )); then
					recycle_browser "$avail_mb"
				else
					[[ -n "$KIOSK_PID" ]] && ! kill -0 "$KIOSK_PID" 2>/dev/null && { "$0" browser & KIOSK_PID=$!; }
				fi
				if [[ "$want_pir" == "true" ]]; then
					start_pir
				else
					stop_pir
					display_power on
				fi
			fi
		elif [[ "$active" == "true" ]]; then
			stop_children
			active=false
		fi

		sleep 30 &
		SLEEP_PID=$!
		wait "$SLEEP_PID" 2>/dev/null || true
		SLEEP_PID=""
	done
}

case "${1:-daemon}" in
	daemon)   run_daemon ;;
	browser)  display_power on; launch_browser ;;
	pir-test) PIR_DEBUG=true exec python3 "${SCRIPT_DIR}/pir.py" --test ;;
	check)    check_server "${2:-5}" "${3:-3}" ;;
	on)       display_power on ;;
	off)      stop_children ;;
	*)        echo "Usage: $0 {daemon|browser|pir-test|check|on|off}" >&2; exit 1 ;;
esac
