#!/usr/bin/env bash
# Testdouble voor systemctl (DNS-tests); gedrag via bestanden in $MOCK_STATE.
set -euo pipefail
printf 'systemctl %s\n' "$*" >>"$MOCK_LOG"
case "$*" in
    "is-enabled --quiet NetworkManager.service") [[ -e "$MOCK_STATE/nm_enabled" ]] ;;
    "is-active --quiet primous-dns-health.timer") [[ -e "$MOCK_STATE/timer_active" ]] ;;
    reload-or-restart* | reload*) [[ ! -e "$MOCK_STATE/fail_reload" ]] ;;
    *) exit 0 ;;
esac
