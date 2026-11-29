#!/bin/bash
# name: 📡 Sync Status
# order: 4
# run_on_app_start: true
# description: Refresh live button status labels from NAS and Raspberry Pi

# shellcheck source=../_lib.sh
source "$(dirname "$0")/../_lib.sh"

emit_sync_labels
