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
RECYCLE_COOLDOWN_SEC="${RECYCLE_COOLDOWN_SEC:-300}"
THRASH_WINDOW_SEC="${THRASH_WINDOW_SEC:-900}"
THRASH_MAX_RECYCLES="${THRASH_MAX_RECYCLES:-3}"
XORG_BLOAT_MB="${XORG_BLOAT_MB:-200}"
PERSISTENT_LOG_FILE="${PERSISTENT_LOG_FILE:-/var/log/digitalframe/frame.log}"
AUTO_REBOOT_STATE_FILE="${AUTO_REBOOT_STATE_FILE:-/var/log/digitalframe/last-auto-reboot}"
CONTROL_PORT="${CONTROL_PORT:-8037}"
API_KEY="${API_KEY:-}"
DEBUG="${DEBUG:-false}"
TARGET_URL=""
OVERRIDE_FILE="/tmp/photoframe-override-${UID}.env"
DAEMON_PID_FILE="/tmp/photoframe-daemon-${UID}.pid"
MONITOR_OVERRIDE="auto"
PIR_OVERRIDE="auto"

log() {
	local line="[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] $*"
	echo "$line"
	if [[ -n "${PERSISTENT_LOG_FILE:-}" && -d "$(dirname "$PERSISTENT_LOG_FILE")" && -w "$(dirname "$PERSISTENT_LOG_FILE")" ]]; then
		echo "$line" >> "$PERSISTENT_LOG_FILE" 2>/dev/null || true
	fi
}
debug_log() {
	if [[ "$DEBUG" == "true" || "$DEBUG" == "TRUE" ]]; then
		local line="[$(date '+%Y-%m-%d %H:%M:%S')] [DEBUG] $*"
		echo "$line"
		if [[ -n "${PERSISTENT_LOG_FILE:-}" && -d "$(dirname "$PERSISTENT_LOG_FILE")" && -w "$(dirname "$PERSISTENT_LOG_FILE")" ]]; then
			echo "$line" >> "$PERSISTENT_LOG_FILE" 2>/dev/null || true
		fi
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

swap_used_mb() {
	if [[ -r /proc/meminfo ]]; then
		awk '/^SwapTotal:/{t=$2} /^SwapFree:/{f=$2} END{if (t>0) print int((t-f)/1024); else print 0}' /proc/meminfo
	else
		echo 0
	fi
}

proc_rss_mb() {
	local pattern="$1"
	ps -eo rss=,comm=,args= 2>/dev/null | awk -v pat="$pattern" 'tolower($0) ~ pat {sum += $1} END {print int(sum / 1024)}'
}

health_snapshot() {
	local avail swap xorg_rss webkit_rss up_str
	avail=$(avail_mem_mb)
	swap=$(swap_used_mb)
	xorg_rss=$(proc_rss_mb '/xorg( |$)|^xorg ')
	webkit_rss=$(proc_rss_mb 'webkit|kiosk\.py')
	up_str=$(uptime -p 2>/dev/null || uptime | sed 's/^[^,]*up *//; s/, *[0-9]* user.*//')
	printf 'avail=%sMiB swap_used=%sMiB xorg_rss=%sMiB webkit_rss=%sMiB uptime="%s"' "$avail" "$swap" "$xorg_rss" "$webkit_rss" "$up_str"
}

log_health() {
	local reason="${1:-Health check}"
	log "HEALTH [${reason}]: $(health_snapshot)"
}

RECYCLE_TIMESTAMPS=()
LAST_RECYCLE_TS=0

maybe_auto_reboot_on_thrash() {
	local now="$1"
	local xorg_rss="$2"
	local post_avail="$3"

	local last_reboot=0
	if [[ -r "$AUTO_REBOOT_STATE_FILE" ]]; then
		last_reboot=$(cat "$AUTO_REBOOT_STATE_FILE" 2>/dev/null || echo 0)
		[[ "$last_reboot" =~ ^[0-9]+$ ]] || last_reboot=0
	fi

	if (( now - last_reboot < 86400 )); then
		log "ALERT: Watchdog thrash detected (${#RECYCLE_TIMESTAMPS[@]} recycles in ${THRASH_WINDOW_SEC}s, xorg_rss=${xorg_rss}MiB, avail=${post_avail}MiB) — auto-reboot cooldown (<24h) active, skipping reboot"
		return 1
	fi

	log "ALERT: Watchdog thrash detected (${#RECYCLE_TIMESTAMPS[@]} recycles in ${THRASH_WINDOW_SEC}s, xorg_rss=${xorg_rss}MiB, avail=${post_avail}MiB) — triggering clean recovery reboot (max once/24h)"
	printf '%s\n' "$now" > "$AUTO_REBOOT_STATE_FILE" 2>/dev/null || true
	sync 2>/dev/null || true
	if sudo -n /usr/bin/systemctl reboot 2>/dev/null || sudo -n /sbin/reboot 2>/dev/null; then
		exit 0
	fi
	log "WARNING: Auto-reboot command failed (check passwordless sudo for systemctl reboot)"
	return 1
}

recycle_browser() {
	local avail_before="$1"
	local now
	now=$(date +%s)

	if (( LAST_RECYCLE_TS > 0 && now - LAST_RECYCLE_TS < RECYCLE_COOLDOWN_SEC )); then
		debug_log "Low RAM (${avail_before} MiB < ${MIN_AVAILABLE_MB} MiB) but recycle cooldown active ($((RECYCLE_COOLDOWN_SEC - (now - LAST_RECYCLE_TS)))s remaining)"
		return 0
	fi

	log "WARNING: Low available RAM (${avail_before} MiB < ${MIN_AVAILABLE_MB} MiB) — recycling WebKitGTK kiosk ($(health_snapshot))"
	[[ -n "$KIOSK_PID" ]] && kill "$KIOSK_PID" 2>/dev/null || true
	sleep 1
	pkill -9 -f "${SCRIPT_DIR}/kiosk.py" 2>/dev/null || true
	pkill -9 -x WebKitWebProces 2>/dev/null || true
	pkill -9 -x WebKitNetworkPr 2>/dev/null || true
	"$0" browser &
	KIOSK_PID=$!

	local post_avail xorg_rss
	post_avail=$(avail_mem_mb)
	xorg_rss=$(proc_rss_mb '/xorg( |$)|^xorg ')
	LAST_RECYCLE_TS=$now

	local kept=()
	local ts
	for ts in "${RECYCLE_TIMESTAMPS[@]:-}"; do
		[[ -n "$ts" ]] && (( now - ts <= THRASH_WINDOW_SEC )) && kept+=("$ts")
	done
	kept+=("$now")
	RECYCLE_TIMESTAMPS=("${kept[@]}")

	log "Recycled kiosk (new PID=${KIOSK_PID}, available=${post_avail} MiB, xorg_rss=${xorg_rss} MiB, recycles_in_window=${#RECYCLE_TIMESTAMPS[@]})"

	if (( ${#RECYCLE_TIMESTAMPS[@]} >= THRASH_MAX_RECYCLES )) && { (( xorg_rss >= XORG_BLOAT_MB )) || (( post_avail < MIN_AVAILABLE_MB + 40 )); }; then
		maybe_auto_reboot_on_thrash "$now" "$xorg_rss" "$post_avail" || true
	fi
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
	log "Frame ON (kiosk PID=${KIOSK_PID}, pir PID=${PIR_PID:-disabled}, $(health_snapshot))"
}

stop_children() {
	[[ -n "$PIR_PID" ]] && kill "$PIR_PID" 2>/dev/null || true
	[[ -n "$KIOSK_PID" ]] && kill "$KIOSK_PID" 2>/dev/null || true
	pkill -f "${SCRIPT_DIR}/kiosk.py" 2>/dev/null || true
	pkill -f "${SCRIPT_DIR}/pir.py" 2>/dev/null || true
	KIOSK_PID=""
	PIR_PID=""
	display_power off
	log "Frame OFF ($(health_snapshot))"
}

run_daemon() {
	echo "$$" > "$DAEMON_PID_FILE"
	trap '[[ -n "$SLEEP_PID" ]] && kill "$SLEEP_PID" 2>/dev/null || true' USR1
	trap '[[ -n "$SLEEP_PID" ]] && kill "$SLEEP_PID" 2>/dev/null || true; stop_control_server; stop_children; rm -f "$DAEMON_PID_FILE"; exit 0' INT TERM
	local active=false
	local prev_sched="init"
	local last_reload=$SECONDS
	local last_health_log=$SECONDS
	log "Schedule daemon started (Mon-Fri ${MONDAY_FRIDAY}, Sat-Sun/Holidays ${SATURDAY_SUNDAY}, US_HOLIDAYS=${US_HOLIDAYS}, server ${TARGET_URL})"
	log_health "Daemon startup"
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

		if (( SECONDS - last_health_log >= 3600 )); then
			log_health "Hourly heartbeat (active=${active})"
			last_health_log=$SECONDS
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
	daemon)     run_daemon ;;
	browser)    display_power on; launch_browser ;;
	pir-test)   PIR_DEBUG=true exec python3 "${SCRIPT_DIR}/pir.py" --test ;;
	check)      check_server "${2:-5}" "${3:-3}" ;;
	on)         display_power on ;;
	off)        stop_children ;;
	log-health) log_health "${2:-Manual check}" ;;
	*)          echo "Usage: $0 {daemon|browser|pir-test|check|on|off|log-health}" >&2; exit 1 ;;
esac
