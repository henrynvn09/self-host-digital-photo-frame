#!/bin/bash
# name: ⬆️ Update & Restart Pi
# order: 5
# description: Pull latest git changes on Raspberry Pi and restart MagicMirror viewer

# shellcheck source=../_lib.sh
source "$(dirname "$0")/../_lib.sh"

resp="$(pi_call POST /control/update)"
printf '%s' "$resp" | json_eval 'console.log(d.message || "⬆️ Updating & restarting Pi...")'
