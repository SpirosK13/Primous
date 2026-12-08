#!/usr/bin/env bash
# Testdouble voor systemctl (NTS-tests); gedrag via bestanden in $MOCK_STATE.
set -euo pipefail
printf 'systemctl %s\n' "$*" >>"$MOCK_LOG"
case "$*" in
    "is-active --quiet systemd-timesyncd.service") [[ -e "$MOCK_STATE/timesyncd_active" ]] ;;
    "is-active --quiet chrony.service") [[ ! -e "$MOCK_STATE/chrony_inactive" ]] ;;
    "restart chrony.service") [[ ! -e "$MOCK_STATE/fail_restart" ]] ;;
    *) exit 0 ;;
esac
