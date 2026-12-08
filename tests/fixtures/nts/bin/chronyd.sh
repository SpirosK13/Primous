#!/usr/bin/env bash
# Testdouble voor chronyd --version (NTS-tests); "ontbreekt" via $MOCK_STATE/no_chrony.
set -euo pipefail
printf 'chronyd %s\n' "$*" >>"$MOCK_LOG"
if [[ -e "$MOCK_STATE/no_chrony" ]]; then
    exit 127
fi
printf 'chronyd (chrony) version 4.5 (+NTS)\n'
