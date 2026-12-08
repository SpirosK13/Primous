#!/usr/bin/env bash
# Testdouble voor sleep (NTS-tests): wacht niet, legt alleen vast.
set -euo pipefail
printf 'sleep %s\n' "$*" >>"$MOCK_LOG"
