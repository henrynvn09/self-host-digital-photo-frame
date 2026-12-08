#!/bin/bash
# name: 🩺 Library Health
# order: 6
# description: Check for permission-denied or corrupt media files in the NAS photo library

# shellcheck source=../_lib.sh
source "$(dirname "$0")/../_lib.sh"

resp="$(mm_call GET /mediabackground/control/library-health)"
printf '%s' "$resp" | json_eval '
	const perm = Number(d.permissionDeniedCount || 0);
	const corrupt = Number(d.corruptCount || 0);
	if (perm === 0 && corrupt === 0) {
		console.log("✅ Library healthy (0 unreadable files)");
	} else {
		const parts = [];
		if (perm > 0) {
			const folders = (d.permissionDeniedFolders || [])
				.slice(0, 3)
				.map((f) => `${f.folder}: ${f.count}`)
				.join(", ");
			parts.push(`🔒 ${perm} permission-denied${folders ? ` (${folders})` : ""} — see /data/permission-denied.txt`);
		}
		if (corrupt > 0) {
			parts.push(`⚠️ ${corrupt} corrupt — see /data/corrupt-media.txt`);
		}
		console.log(parts.join(" • "));
	}
'
emit_sync_labels
