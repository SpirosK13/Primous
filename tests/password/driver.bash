#!/usr/bin/env bash
# Testdriver (alleen voor tests/password.bats): laadt de logstub en modules/password.sh
# zoals de orchestrator dat zou doen en roept de opgegeven modulefuncties aan.
#
# Eén functie: rechtstreeks onder `set -e` (exitcode = die van de functie).
# Meerdere functies: na elkaar in hetzelfde proces; iedere exitcode komt in
# $PRIMOUS_TEST_RC_LOG en de exitcode van de driver is die van de laatste.
set -euo pipefail

if [[ -z "${PRIMOUS_TEST_NO_LOG_STUB:-}" ]]; then
    # shellcheck source=tests/password/log_stub.bash
    source "$PRIMOUS_TEST_STUBS/log_stub.bash"
fi
# shellcheck source=modules/password.sh
source "$PRIMOUS_ROOT/modules/password.sh"

if [[ $# -eq 1 ]]; then
    "mod_password_$1"
    exit 0
fi
rc=0
for fn in "$@"; do
    if "mod_password_$fn"; then rc=0; else rc=$?; fi
    printf '%s=%s\n' "$fn" "$rc" >>"$PRIMOUS_TEST_RC_LOG"
done
exit "$rc"
