#!/bin/bash
# name: 📡 Sync Status
# order: 4
# run_on_app_start: true
# description: Refresh live button status labels from NAS and Raspberry Pi

# shellcheck source=../_lib.sh
source "$(dirname "$0")/../_lib.sh"

emit_sync_labels

if health_json="$(mm_call GET /mediabackground/control/library-health 2>/dev/null)"; then
	printf '%s' "$health_json" | json_eval '
		const perm = Number(d.permissionDeniedCount || 0);
		const corrupt = Number(d.corruptCount || 0);
		if (perm > 0) {
			console.log(`⚠️ ${perm} permission-denied file${perm === 1 ? "" : "s"} (tap Library Health)`);
		} else if (corrupt > 0) {
			console.log(`⚠️ ${corrupt} corrupt media file${corrupt === 1 ? "" : "s"} (tap Library Health)`);
		}
	'
fi
