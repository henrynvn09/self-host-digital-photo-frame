#!/bin/bash
# name: 🔄 Reset to Auto Schedule
# order: 3
# description: Clear manual Monitor & PIR overrides and resume normal schedule

# shellcheck source=../_lib.sh
source "$(dirname "$0")/../_lib.sh"

resp="$(pi_call POST /control/reset)"
printf '%s' "$resp" | json_eval 'console.log(d.message || "🔄 Returned to automatic schedule")'
emit_sync_labels
