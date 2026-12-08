# shellcheck shell=bash
# Testdouble (alleen voor tests/password.bats) voor de logfuncties uit lib/log.sh (#11).
# Schrijft naar $PRIMOUS_TEST_LOG; log_secret_register bewaart de waarde nergens en
# noteert alleen dát er een secret is geregistreerd.

_stub_log() {
    printf '%s %s\n' "$1" "$2" >>"$PRIMOUS_TEST_LOG"
    printf '%s %s\n' "$1" "$2" >&2
}
log_info() { _stub_log INFO "$*"; }
log_warn() { _stub_log WARN "$*"; }
log_error() { _stub_log ERROR "$*"; }
log_secret_register() {
    local value=""
    IFS= read -r -d '' value || true
    if [[ -n "$value" ]]; then
        printf 'SECRET_REGISTERED\n' >>"$PRIMOUS_TEST_LOG"
    fi
    value=""
}
