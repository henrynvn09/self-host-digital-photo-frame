#!/bin/bash
# Remediate permission-denied media in PHOTOS_PATH and enforce folder ACL inheritance on Synology DSM.
# Usage in DSM Web UI (no SSH required):
#   Control Panel > Task Scheduler > Create > Scheduled Task > User-defined script
#   User: root
#   Run command (targeted via /data/permission-denied.txt):
#     bash /volume1/docker/photoframe/fix-photo-permissions.sh
#   Run command (full library sweep):
#     bash /volume1/docker/photoframe/fix-photo-permissions.sh --all

set -euo pipefail

export PATH="/usr/syno/bin:/usr/local/bin:/var/packages/ContainerManager/target/usr/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

STACK_DIR="${STACK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
ENV_FILE="${ENV_FILE:-${STACK_DIR}/.env}"

read_env_var() {
	local key="$1"
	if [[ ! -f "${ENV_FILE}" ]]; then
		return 0
	fi
	grep -E "^${key}=" "${ENV_FILE}" | tail -n1 | cut -d= -f2- | sed -E "s/^[[:space:]]*[\"']?//; s/[\"']?[[:space:]]*$//" || true
}

PHOTOS_PATH="${PHOTOS_PATH:-$(read_env_var PHOTOS_PATH)}"
PHOTOS_PATH="${PHOTOS_PATH:-/volume1/photo}"
DATA_PATH="${DATA_PATH:-$(read_env_var DATA_PATH)}"
DATA_PATH="${DATA_PATH:-/volume1/docker/photoframe/data}"
API_KEY="${API_KEY:-$(read_env_var API_KEY)}"
REPORT_FILE="${REPORT_FILE:-${DATA_PATH}/permission-denied.txt}"

MODE="targeted"
if [[ "${1:-}" == "--all" ]]; then
	MODE="all"
elif [[ -n "${1:-}" ]]; then
	echo "Usage: $0 [--all]" >&2
	exit 1
fi

if [[ ! -d "${PHOTOS_PATH}" || -L "${PHOTOS_PATH}" ]]; then
	echo "ERROR: PHOTOS_PATH '${PHOTOS_PATH}' does not exist or is a symlink." >&2
	exit 1
fi

PHOTOS_ROOT="$(cd -P "${PHOTOS_PATH}" && pwd)"
case "${PHOTOS_ROOT}" in
	""|"/"|"/etc"|"/usr"|"/var"|"/bin"|"/sbin"|"/lib"|"/lib64"|"/root"|"/proc"|"/sys"|"/dev"|"/volume"[0-9])
		echo "ERROR: Refusing to modify unsafe root path '${PHOTOS_ROOT}'." >&2
		exit 1
		;;
esac

HAS_SYNOACL=0
if command -v synoacltool >/dev/null 2>&1; then
	HAS_SYNOACL=1
fi

enforce_dir_inherit() {
	local dir="$1"
	chmod a+rx "${dir}"
	if [[ "${HAS_SYNOACL}" -eq 1 && "${dir}" != "${PHOTOS_ROOT}" ]]; then
		synoacltool -enforce-inherit "${dir}" >/dev/null 2>&1 || true
	fi
}

has_symlink_ancestor() {
	local cur="$1"
	while [[ "${cur}" != "${PHOTOS_ROOT}" && "${cur}" != "/" && "${cur}" != "." ]]; do
		if [[ -L "${cur}" ]]; then
			return 0
		fi
		cur="$(dirname "${cur}")"
	done
	return 1
}

trigger_rescan() {
	if [[ "${SKIP_RESCAN:-0}" == "1" ]]; then
		return 0
	fi
	if command -v docker >/dev/null 2>&1 && docker inspect -f '{{.State.Running}}' photo-api 2>/dev/null | grep -q true; then
		echo "-> Triggering incremental photo-api rescan..."
		if [[ -n "${API_KEY}" ]]; then
			docker exec -e PHOTO_API_KEY="${API_KEY}" photo-api sh -c 'curl -fsS -X POST -H "x-api-key: ${PHOTO_API_KEY}" http://127.0.0.1:2283/api/admin/scan' && echo "" || true
		else
			docker exec photo-api curl -fsS -X POST http://127.0.0.1:2283/api/admin/scan && echo "" || true
		fi
	fi
}

if [[ "${MODE}" == "all" ]]; then
	echo "[$(date '+%Y-%m-%d %H:%M:%S')] Sweeping read permissions across ${PHOTOS_ROOT} (skipping @eaDir, #recycle, dotfiles, symlinks)..."
	find -P "${PHOTOS_ROOT}" \
		\( -name '@eaDir' -o -name '#recycle' -o -name '.*' \) -prune -o \
		-type d -exec chmod a+rx {} + -o \
		-type f -exec chmod a+r {} +
	if [[ "${HAS_SYNOACL}" -eq 1 ]]; then
		echo "-> Enforcing Synology ACL inheritance on library folders..."
		while IFS= read -r -d '' d; do
			[[ "${d}" == "${PHOTOS_ROOT}" ]] && continue
			synoacltool -enforce-inherit "${d}" >/dev/null 2>&1 || true
		done < <(find -P "${PHOTOS_ROOT}" \( -name '@eaDir' -o -name '#recycle' -o -name '.*' \) -prune -o -type d -print0)
	fi
	trigger_rescan
	echo "[$(date '+%Y-%m-%d %H:%M:%S')] Full library permission sweep complete."
	exit 0
fi

if [[ ! -f "${REPORT_FILE}" ]]; then
	echo "No report file at ${REPORT_FILE} — nothing to fix."
	exit 0
fi

FIXED_ITEMS=0
TOUCHED_DIRS_FILE="$(mktemp)"
trap 'rm -f "${TOUCHED_DIRS_FILE}"' EXIT

while IFS= read -r raw_line || [[ -n "${raw_line}" ]]; do
	line="${raw_line%$'\r'}"
	[[ -z "${line}" || "${line}" =~ ^[[:space:]]*# ]] && continue

	rel="${line%/}"
	if [[ -z "${rel}" || "${rel}" == /* || "${rel}" == ".." || "${rel}" == "../"* || "${rel}" == *"/../"* || "${rel}" == *"/.." ]]; then
		echo "WARN: Skipping unsafe relative path in report: ${line}" >&2
		continue
	fi
	case "/${rel}/" in
		*"/@eaDir/"*|*"/#recycle/"*|*"/."*)
			continue
			;;
	esac

	target="${PHOTOS_ROOT}/${rel}"
	if [[ -L "${target}" || ! -e "${target}" ]]; then
		continue
	fi
	if has_symlink_ancestor "${target}"; then
		echo "WARN: Skipping path under symlinked directory: ${rel}" >&2
		continue
	fi

	# Walk ancestor directories up to PHOTOS_ROOT so folder traverse + future ACL inheritance are repaired too.
	anc="$(dirname "${target}")"
	while [[ "${anc}" == "${PHOTOS_ROOT}"/* ]]; do
		echo "${anc}" >> "${TOUCHED_DIRS_FILE}"
		anc="$(dirname "${anc}")"
	done

	if [[ -d "${target}" ]]; then
		find -P "${target}" \
			\( -name '@eaDir' -o -name '#recycle' -o -name '.*' \) -prune -o \
			-type d -exec chmod a+rx {} + -o \
			-type f -exec chmod a+r {} +
		echo "${target}" >> "${TOUCHED_DIRS_FILE}"
		FIXED_ITEMS=$((FIXED_ITEMS + 1))
	elif [[ -f "${target}" ]]; then
		chmod a+r "${target}"
		if [[ "${HAS_SYNOACL}" -eq 1 ]]; then
			synoacltool -enforce-inherit "${target}" >/dev/null 2>&1 || true
		fi
		FIXED_ITEMS=$((FIXED_ITEMS + 1))
	fi
done < "${REPORT_FILE}"

if [[ "${FIXED_ITEMS}" -eq 0 ]]; then
	echo "No actionable permission-denied paths in ${REPORT_FILE} — nothing to fix."
	exit 0
fi

if [[ -s "${TOUCHED_DIRS_FILE}" ]]; then
	while IFS= read -r dir_path; do
		[[ -n "${dir_path}" && -d "${dir_path}" && ! -L "${dir_path}" ]] || continue
		enforce_dir_inherit "${dir_path}"
	done < <(LC_ALL=C sort -u "${TOUCHED_DIRS_FILE}")
fi

echo "[$(date '+%Y-%m-%d %H:%M:%S')] Repaired read permissions on ${FIXED_ITEMS} path(s) from ${REPORT_FILE}."
trigger_rescan
