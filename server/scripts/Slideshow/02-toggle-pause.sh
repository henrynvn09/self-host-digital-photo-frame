#!/bin/bash
# name: ▶️ Slideshow: Playing
# order: 2
# description: Pause or resume automatic photo transitions

# shellcheck source=../_lib.sh
source "$(dirname "$0")/../_lib.sh"

resp="$(mm_call POST /mediabackground/control/toggle-pause)"
printf '%s' "$resp" | json_eval '
  if (d.paused) {
    console.log("LABEL: ⏸️ Slideshow: Paused");
    const autoTxt = d.pauseAutoResumeMinutes > 0
      ? `auto-resumes in ${d.pauseAutoResumeMinutes}m`
      : "paused until resumed";
    console.log(`⏸️ Paused on ${d.index} of ${d.total} (${autoTxt})`);
  } else {
    console.log("LABEL: ▶️ Slideshow: Playing");
    console.log(`▶️ Resumed (${d.index} of ${d.total})`);
  }
'
emit_sync_labels
