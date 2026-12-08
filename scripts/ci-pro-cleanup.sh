#!/usr/bin/env bash
# Opruimen na de CIS-integratietest (workflow "Integratie CIS (Ubuntu Pro)").
#
#   scripts/ci-pro-cleanup.sh TOKENBESTAND
#
# 1. Verwijdert het tokenbestand, ook als de rest mislukt.
# 2. Leest de Ubuntu Pro-status: "ja" (gekoppeld), "nee" (niet gekoppeld) of
#    "onbekend". Een mislukte of onleesbare statuscontrole geldt nooit als
#    "niet gekoppeld".
# 3. Bij "ja" of "onbekend" volgt altijd een ontkoppelpoging, waarna de status
#    opnieuw wordt gelezen.
#
# Exitcode 0 alleen als het tokenbestand weg is en de machine aantoonbaar niet
# (meer) gekoppeld is; anders 1 (cleanup-fout).
set -uo pipefail

if [[ $# -ne 1 || -z "$1" ]]; then
    echo "Gebruik: $0 TOKENBESTAND" >&2
    exit 2
fi
token_file="$1"

pro_attached() {
    local json
    if ! json="$(sudo pro status --format json 2>/dev/null)"; then
        echo onbekend
        return
    fi
    printf '%s' "$json" | python3 -c '
import json, sys
try:
    value = json.load(sys.stdin).get("attached")
except Exception:
    value = None
print("ja" if value is True else "nee" if value is False else "onbekend")
' 2>/dev/null || echo onbekend
}

fail=0

rm -f -- "$token_file"
if [[ -e "$token_file" ]]; then
    echo "::error::Het tokenbestand kon niet worden verwijderd."
    fail=1
else
    echo "Tokenbestand verwijderd."
fi

status="$(pro_attached)"
echo "Ubuntu Pro-status: $status"
if [[ "$status" != nee ]]; then
    rc=0
    sudo pro detach --assume-yes || rc=$?
    status="$(pro_attached)"
    echo "Ubuntu Pro-status na ontkoppelen: $status (pro detach gaf code $rc)"
fi

if [[ "$status" == nee ]]; then
    echo "De machine is aantoonbaar niet aan Ubuntu Pro gekoppeld."
else
    echo "::error::Ontkoppelen niet bevestigd (status: $status). Verwijder de machine op https://ubuntu.com/pro/dashboard."
    fail=1
fi

exit "$fail"
