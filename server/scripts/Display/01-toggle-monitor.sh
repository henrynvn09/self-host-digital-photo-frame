#!/bin/bash
# name: 🟢 Monitor: ON
# order: 1
# description: Toggle Raspberry Pi display power ON/OFF until next schedule boundary

# shellcheck source=../_lib.sh
source "$(dirname "$0")/../_lib.sh"

resp="$(pi_call POST /control/monitor/toggle)"
printf '%s' "$resp" | json_eval '
  const lbl = d.monitorOn ? "🟢 Monitor: ON (override)" : "⚫ Monitor: OFF (override)";
  console.log(`LABEL: ${lbl}`);
  console.log(d.message || lbl);
'
emit_sync_labels
