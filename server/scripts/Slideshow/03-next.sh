#!/bin/bash
# name: ⏭️ Next Photo
# order: 3
# description: Jump forward to the next slide

# shellcheck source=../_lib.sh
source "$(dirname "$0")/../_lib.sh"

resp="$(mm_call POST /mediabackground/control/next)"
printf '%s' "$resp" | json_eval '
  const pos = d.total > 0 ? `${d.index} of ${d.total}` : "No slides";
  const loc = d.location ? ` — ${d.location}` : "";
  console.log(`⏭️ ${pos}${loc}`);
'
emit_sync_labels
