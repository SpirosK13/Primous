#!/usr/bin/env bash
# Testdouble voor chronyc -c (NTS-tests): uitvoer uit $MOCK_STATE/chronyc.<soort>.
# Met $MOCK_STATE/sync_after=N geeft de mock pas vanaf de N-de tracking-aanroep de
# gesynchroniseerde uitvoer; daarvoor "Not synchronised".
set -euo pipefail
printf 'chronyc %s\n' "$*" >>"$MOCK_LOG"
kind="${*: -1}"
if [[ "$kind" == tracking ]]; then
    count=$(($(cat "$MOCK_STATE/tracking_calls" 2>/dev/null || printf 0) + 1))
    printf '%s' "$count" >"$MOCK_STATE/tracking_calls"
    if [[ -e "$MOCK_STATE/sync_after" ]] && ((count < $(cat "$MOCK_STATE/sync_after"))); then
        printf '00000000,,0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,1.0,1.0,0.0,Not synchronised\n'
        exit 0
    fi
fi
cat "$MOCK_STATE/chronyc.$kind"
