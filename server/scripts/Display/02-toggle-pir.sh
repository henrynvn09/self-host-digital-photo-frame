#!/bin/bash
# name: 🟢 PIR: ON
# order: 2
# description: Enable or disable PIR motion sleep sensor until next schedule boundary

# shellcheck source=../_lib.sh
source "$(dirname "$0")/../_lib.sh"

resp="$(pi_call POST /control/pir/toggle)"
printf '%s' "$resp" | json_eval '
  const lbl = d.pirEnabled ? "🟢 PIR: ON (override)" : "⚪ PIR: OFF (override)";
  console.log(`LABEL: ${lbl}`);
  console.log(d.message || lbl);
'
emit_sync_labels
