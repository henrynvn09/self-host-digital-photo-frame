#!/bin/bash
# name: 🏷️ Filename: Hidden
# order: 4
# description: Show or hide "<parent folder>/<file name>" under the photo location

# shellcheck source=../_lib.sh
source "$(dirname "$0")/../_lib.sh"

resp="$(mm_call POST /mediabackground/control/toggle-filename)"
printf '%s' "$resp" | json_eval '
  if (d.showFileName) {
    console.log("LABEL: 🏷️ Filename: Shown");
    console.log(d.fileLabel ? `🏷️ Showing ${d.fileLabel}` : "🏷️ Filename shown");
  } else {
    console.log("LABEL: 🏷️ Filename: Hidden");
    console.log("🏷️ Filename hidden");
  }
'
emit_sync_labels
