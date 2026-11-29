#!/bin/bash
# name: ⏮️ Previous Photo
# order: 1
# description: Jump back to the previous slide

# shellcheck source=../_lib.sh
source "$(dirname "$0")/../_lib.sh"

resp="$(mm_call POST /mediabackground/control/prev)"
printf '%s' "$resp" | json_eval '
  const pos = d.total > 0 ? `${d.index} of ${d.total}` : "No slides";
  const loc = d.location ? ` — ${d.location}` : "";
  console.log(`⏮️ ${pos}${loc}`);
'
emit_sync_labels
