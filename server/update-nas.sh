#!/bin/bash
# One-click Synology DSM Task Scheduler update script for Digital Photo Frame.
# Usage in DSM Web UI:
#   Control Panel > Task Scheduler > Create > Scheduled Task > User-defined script
#   User: root | Uncheck "Enabled" (run on demand via "Run" button)

set -euo pipefail

trap 'rc=$?; echo "[$(date "+%Y-%m-%d %H:%M:%S")] ERROR: update-nas.sh failed at line ${LINENO} (exit ${rc})" >&2; exit ${rc}' ERR

# Synology Task Scheduler uses a minimal PATH; include Container Manager & Git paths.
export PATH="/usr/local/bin:/var/packages/ContainerManager/target/usr/bin:/var/packages/Git/target/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

STACK_DIR="${STACK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
REPO_DIR="${REPO_DIR:-${STACK_DIR}/self-host-digital-photo-frame}"
PROJECT_NAME="${COMPOSE_PROJECT_NAME:-$(basename "${STACK_DIR}" | tr '[:upper:]' '[:lower:]')}"

cd "${STACK_DIR}"
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Updating photoframe stack in ${STACK_DIR}"

SYNC_LOG=""
if [[ -d "${REPO_DIR}/.git" ]]; then
	chmod -R u+rwX "${REPO_DIR}/.git" 2>/dev/null || true
	echo "-> Pulling latest git commits in ${REPO_DIR}..."
	git -c safe.directory="${REPO_DIR}" -C "${REPO_DIR}" pull --ff-only
	echo "-> Latest commit: $(git -c safe.directory="${REPO_DIR}" -C "${REPO_DIR}" log -1 --oneline)"

	echo "-> Syncing changed server/ files by checksum (preserving .env, config.js, data/, and custom scripts)..."
	# -rlpc compares file checksums without churning mtimes/owners on unchanged files, keeping Docker BuildKit cache intact.
	SYNC_LOG="$(rsync -rlpc --itemize-changes \
		--exclude='.env' \
		--exclude='magicmirror/config/config.js' \
		--exclude='data/' \
		--exclude='test-photos/' \
		--exclude='self-host-digital-photo-frame/' \
		"${REPO_DIR}/server/" "${STACK_DIR}/")"
	if [[ -n "${SYNC_LOG}" ]]; then
		echo "${SYNC_LOG}"
	else
		echo "   (no server file changes)"
	fi
elif git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
	BEFORE_SHA="$(git rev-parse HEAD)"
	echo "-> Pulling latest git commits..."
	git pull --ff-only
	AFTER_SHA="$(git rev-parse HEAD)"
	echo "-> Latest commit: $(git log -1 --oneline)"
	if [[ "${BEFORE_SHA}" != "${AFTER_SHA}" ]]; then
		SYNC_LOG="$(git diff --name-only "${BEFORE_SHA}" "${AFTER_SHA}")"
	fi
else
	echo "ERROR: No git repository found at ${REPO_DIR} or ${STACK_DIR}" >&2
	exit 1
fi

# Upgrade legacy 30 fps defaults and OOM-prone 1024MB/2-worker cache defaults in preserved .env / config.js automatically.
if [[ -f "${STACK_DIR}/.env" ]] && grep -qE '^VIDEO_FPS=30[[:space:]]*$' "${STACK_DIR}/.env"; then
	sed -i.bak 's/^VIDEO_FPS=30[[:space:]]*$/VIDEO_FPS=50/' "${STACK_DIR}/.env" && rm -f "${STACK_DIR}/.env.bak"
	echo "-> Upgraded VIDEO_FPS=30 -> VIDEO_FPS=50 in .env"
fi
if [[ -f "${STACK_DIR}/.env" ]] && grep -qE '^CACHE_MAX_MB=1024[[:space:]]*$' "${STACK_DIR}/.env"; then
	sed -i.bak 's/^CACHE_MAX_MB=1024[[:space:]]*$/CACHE_MAX_MB=512/' "${STACK_DIR}/.env" && rm -f "${STACK_DIR}/.env.bak"
	echo "-> Tuned CACHE_MAX_MB=1024 -> CACHE_MAX_MB=512 in .env (prevents 2GB cgroup OOM restarts)"
fi
if [[ -f "${STACK_DIR}/.env" ]] && grep -qE '^MAX_CONCURRENT_DECODES=2[[:space:]]*$' "${STACK_DIR}/.env"; then
	sed -i.bak 's/^MAX_CONCURRENT_DECODES=2[[:space:]]*$/MAX_CONCURRENT_DECODES=1/' "${STACK_DIR}/.env" && rm -f "${STACK_DIR}/.env.bak"
	echo "-> Tuned MAX_CONCURRENT_DECODES=2 -> MAX_CONCURRENT_DECODES=1 in .env"
fi
if [[ -f "${STACK_DIR}/magicmirror/config/config.js" ]] && grep -qE 'videoFps:[[:space:]]*30([[:space:]]*,|$)' "${STACK_DIR}/magicmirror/config/config.js"; then
	sed -i.bak -E 's/(videoFps:[[:space:]]*)30([[:space:]]*,|$)/\150\2/' "${STACK_DIR}/magicmirror/config/config.js" && rm -f "${STACK_DIR}/magicmirror/config/config.js.bak"
	echo "-> Upgraded videoFps: 30 -> 50 in magicmirror/config/config.js"
fi

# Keep user-editable folders (config & scripts) accessible in DSM File Station without touching build contexts.
if [[ -f "${STACK_DIR}/.env" ]]; then
	PUID_VAL="$(grep -E '^PUID=' "${STACK_DIR}/.env" | tail -n1 | cut -d= -f2 | tr -d '[:space:]"'\''' || true)"
	PGID_VAL="$(grep -E '^PGID=' "${STACK_DIR}/.env" | tail -n1 | cut -d= -f2 | tr -d '[:space:]"'\''' || true)"
	if [[ "${PUID_VAL:-}" =~ ^[0-9]+$ && "${PGID_VAL:-}" =~ ^[0-9]+$ ]]; then
		chown -R "${PUID_VAL}:${PGID_VAL}" "${STACK_DIR}/magicmirror/config" "${STACK_DIR}/scripts" "${STACK_DIR}/update-nas.sh" "${STACK_DIR}/fix-photo-permissions.sh" "${REPO_DIR}" 2>/dev/null || true
	fi
fi
chmod +x "${STACK_DIR}"/scripts/*.sh "${STACK_DIR}"/scripts/*/*.sh "${STACK_DIR}/update-nas.sh" "${STACK_DIR}/fix-photo-permissions.sh" 2>/dev/null || true

# Only rebuild images whose build inputs actually changed (or if the image doesn't exist yet).
SERVICES_TO_BUILD=()
if ! docker image inspect "${PROJECT_NAME}-photo-api" >/dev/null 2>&1 || echo "${SYNC_LOG}" | grep -q "photo-api/"; then
	SERVICES_TO_BUILD+=("photo-api")
fi
if ! docker image inspect "${PROJECT_NAME}-magicmirror" >/dev/null 2>&1 || echo "${SYNC_LOG}" | grep -qE "magicmirror/(Dockerfile|modules/)"; then
	SERVICES_TO_BUILD+=("magicmirror")
fi

if [[ ${#SERVICES_TO_BUILD[@]} -gt 0 ]]; then
	echo "-> Building changed Docker image(s): ${SERVICES_TO_BUILD[*]}..."
	docker compose -p "${PROJECT_NAME}" build "${SERVICES_TO_BUILD[@]}"
else
	echo "-> No Dockerfile/source changes — skipping image rebuild!"
fi

# Remove any container holding the fixed container_name under a different Compose project (e.g. from DSM UI).
for cname in photo-api magicmirror; do
	if docker inspect "${cname}" >/dev/null 2>&1; then
		existing_proj="$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project" }}' "${cname}" 2>/dev/null || true)"
		if [[ "${existing_proj}" != "${PROJECT_NAME}" ]]; then
			echo "-> Replacing ${cname} from previous project '${existing_proj:-none}'..."
			docker rm -f "${cname}"
		fi
	fi
done

echo "-> Starting Docker Compose services (project: ${PROJECT_NAME})..."
docker compose -p "${PROJECT_NAME}" up -d --remove-orphans

echo "-> Current container status:"
docker compose -p "${PROJECT_NAME}" ps

# Self-heal any flagged permission-denied media paths recorded by photo-api.
if [[ -f "${STACK_DIR}/fix-photo-permissions.sh" ]]; then
	DATA_DIR_VAL="$(grep -E '^DATA_PATH=' "${STACK_DIR}/.env" 2>/dev/null | tail -n1 | cut -d= -f2- | sed -E "s/^[[:space:]]*[\"']?//; s/[\"']?[[:space:]]*$//" || true)"
	DATA_DIR_VAL="${DATA_DIR_VAL:-/volume1/docker/photoframe/data}"
	if [[ -f "${DATA_DIR_VAL}/permission-denied.txt" ]] && grep -qvE '^[[:space:]]*(#|$)' "${DATA_DIR_VAL}/permission-denied.txt"; then
		echo "-> Repairing flagged paths in ${DATA_DIR_VAL}/permission-denied.txt..."
		bash "${STACK_DIR}/fix-photo-permissions.sh" || echo "WARN: fix-photo-permissions.sh reported an error" >&2
	fi
fi

echo "[$(date '+%Y-%m-%d %H:%M:%S')] Update complete!"
