#!/usr/bin/env bash
# Testdouble voor networkctl (DNS-tests).
set -euo pipefail
printf 'networkctl %s\n' "$*" >>"$MOCK_LOG"
