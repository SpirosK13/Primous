#!/usr/bin/env bash
# Testdouble voor de DoT-probe (DNS-tests): $MOCK_STATE/up bevat de bereikbare providers.
set -euo pipefail
printf 'probe %s\n' "$1" >>"$MOCK_LOG"
if grep -qx -- "$1" "$MOCK_STATE/up" 2>/dev/null; then
    printf '{"addresses": [], "ok": true, "provider": "%s"}\n' "$1"
else
    printf '{"addresses": [], "ok": false, "provider": "%s"}\n' "$1"
fi
