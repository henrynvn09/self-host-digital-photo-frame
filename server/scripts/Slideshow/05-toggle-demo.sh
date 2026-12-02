#!/bin/bash
# name: 🎬 Demo: Off
# order: 5
# description: Switch live between your real library and safe demo recording mode (50fps Rickroll + 2 stock photos)

# shellcheck source=../_lib.sh
source "$(dirname "$0")/../_lib.sh"

resp="$(mm_call POST /mediabackground/control/toggle-demo)"
printf '%s' "$resp" | json_eval '
  if (d.demoMode) {
    console.log("LABEL: 🎬 Demo: On");
    console.log("🎬 Demo Mode ON (Rickroll + 2 stock photos)");
  } else {
    console.log("LABEL: 🎬 Demo: Off");
    console.log("🖼️ Live Photo Library restored");
  }
'
emit_sync_labels
