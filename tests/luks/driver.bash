#!/usr/bin/env bash
# Testdriver (alleen voor tests/luks.bats): laadt de testdoubles en modules/luks.sh zoals
# de orchestrator dat zou doen en roept de opgegeven modulefuncties aan.
#
# Eén functie: rechtstreeks onder `set -e` (exitcode = die van de functie).
# Meerdere functies: na elkaar in hetzelfde proces; iedere exitcode komt in
# $PRIMOUS_TEST_RC_LOG en de exitcode van de driver is die van de laatste.
set -euo pipefail

if [[ -z "${PRIMOUS_TEST_NO_LOG_STUB:-}" ]]; then
    # shellcheck source=tests/luks/log_stub.bash
    source "$PRIMOUS_TEST_STUBS/log_stub.bash"
fi
# shellcheck source=tests/luks/keyboard_stub.bash
source "$PRIMOUS_TEST_STUBS/keyboard_stub.bash"
# shellcheck source=modules/luks.sh
source "$PRIMOUS_ROOT/modules/luks.sh"

if [[ $# -eq 1 ]]; then
    "mod_luks_$1"
    exit 0
fi
rc=0
for fn in "$@"; do
    if "mod_luks_$fn"; then rc=0; else rc=$?; fi
    printf '%s=%s\n' "$fn" "$rc" >>"$PRIMOUS_TEST_RC_LOG"
done
exit "$rc"
