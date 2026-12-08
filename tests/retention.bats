#!/usr/bin/env bats
# Tests voor het bewaarbeleid (issue #11): files/retention/primous-log-retention.py en de
# systemd-timer. Draait in een tijdelijke testmap via PRIMOUS_TEST_ROOT.

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    RET="$ROOT/files/retention/primous-log-retention.py"
    export PRIMOUS_TEST_ROOT="$BATS_TEST_TMPDIR/root"
    unset PRIMOUS_RUN_ID
    LOGDIR="$PRIMOUS_TEST_ROOT/var/log/primous"
    RUNS="$PRIMOUS_TEST_ROOT/var/lib/primous/runs"
    mkdir -p "$LOGDIR" "$RUNS"
    chmod 700 "$LOGDIR" "$PRIMOUS_TEST_ROOT/var/lib/primous" "$RUNS"
    OLD=20260801T000000Z-aaaaaaaa
    YOUNG=20261001T000000Z-bbbbbbbb
}

retention() { python3 -I "$RET" "$@"; }

# Maakt log, rapport en werkmap van een uitvoering met een gegeven leeftijd.
make_run() {
    local id="$1" age="$2"
    printf 'log\n' >"$LOGDIR/$id.log"
    printf '{}\n' >"$LOGDIR/$id.json"
    mkdir -m 700 "$RUNS/$id"
    printf '{}\n' >"$RUNS/$id/report.json"
    printf '{}\n' >"$RUNS/$id/clock.json"
    : >"$RUNS/$id/.lock"
    chmod 600 "$LOGDIR/$id".* "$RUNS/$id"/*.json "$RUNS/$id/.lock"
    touch -d "$age" "$LOGDIR/$id".* "$RUNS/$id"/* "$RUNS/$id/.lock" "$RUNS/$id"
}

@test "standaard bewaartermijn is 90 dagen: ouder verwijderd, jonger behouden" {
    make_run "$OLD" "91 days ago"
    make_run "$YOUNG" "89 days ago"
    printf 'eigen\n' >"$LOGDIR/notities.txt"
    touch -d "400 days ago" "$LOGDIR/notities.txt"
    run retention
    [ "$status" -eq 0 ]
    [ ! -e "$LOGDIR/$OLD.log" ]
    [ ! -e "$LOGDIR/$OLD.json" ]
    [ ! -e "$RUNS/$OLD" ]
    [ -e "$LOGDIR/$YOUNG.log" ]
    [ -e "$LOGDIR/$YOUNG.json" ]
    [ -e "$RUNS/$YOUNG/report.json" ]
    [ -e "$LOGDIR/notities.txt" ]
    [[ "$output" == *"verwijderd: $LOGDIR/$OLD.log"* ]]
}

@test "--days past de termijn aan; ongeldige waarde geeft 2" {
    make_run "$YOUNG" "10 days ago"
    run retention --days 7
    [ "$status" -eq 0 ]
    [ ! -e "$LOGDIR/$YOUNG.log" ]
    run retention --days 0
    [ "$status" -eq 2 ]
    run retention --days abc
    [ "$status" -eq 2 ]
}

@test "--dry-run verwijdert niets" {
    make_run "$OLD" "200 days ago"
    run retention --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"zou verwijderen: $LOGDIR/$OLD.log"* ]]
    [ -e "$LOGDIR/$OLD.log" ]
    [ -e "$RUNS/$OLD/report.json" ]
}

@test "de lopende uitvoering wordt nooit verwijderd" {
    make_run "$OLD" "200 days ago"
    run env PRIMOUS_RUN_ID="$OLD" python3 -I "$RET"
    [ "$status" -eq 0 ]
    [ -e "$LOGDIR/$OLD.log" ]
    [ -e "$RUNS/$OLD" ]
    run retention --keep "$OLD"
    [ -e "$LOGDIR/$OLD.log" ]
}

@test "wijzigingstijd in de toekomst (klokprobleem) wordt overgeslagen en gemeld" {
    make_run "$OLD" "now + 30 days"
    run retention --days 1
    [ "$status" -eq 0 ]
    [ -e "$LOGDIR/$OLD.log" ]
    [[ "$output" == *"toekomst"* ]]
}

@test "symlinks worden nooit gevolgd of verwijderd" {
    printf 'doel\n' >"$BATS_TEST_TMPDIR/doel"
    ln -s "$BATS_TEST_TMPDIR/doel" "$LOGDIR/$OLD.log"
    touch -h -d "200 days ago" "$LOGDIR/$OLD.log"
    run retention
    [ "$status" -eq 0 ]
    [ -L "$LOGDIR/$OLD.log" ]
    [ -e "$BATS_TEST_TMPDIR/doel" ]
}

@test "logmap met te ruime rechten: geweigerd, niets verwijderd" {
    make_run "$OLD" "200 days ago"
    chmod 755 "$LOGDIR"
    run retention
    [ "$status" -eq 1 ]
    [[ "$output" == *"onveilige eigenaar of rechten"* ]]
    [ -e "$LOGDIR/$OLD.log" ]
}

@test "werkmap met onbekende inhoud blijft staan" {
    make_run "$OLD" "200 days ago"
    printf 'x\n' >"$RUNS/$OLD/onbekend"
    touch -d "200 days ago" "$RUNS/$OLD/onbekend" "$RUNS/$OLD"
    run retention
    [ "$status" -eq 0 ]
    [ -e "$RUNS/$OLD/report.json" ]
    [[ "$output" == *"onbekende inhoud"* ]]
}

@test "ontbrekende mappen: niets te doen" {
    rm -rf "${PRIMOUS_TEST_ROOT:?}/var"
    run retention
    [ "$status" -eq 0 ]
}

@test "eindrapport en log van report.py en log.sh volgen het opruimpatroon" {
    export PRIMOUS_RUN_ID=20260101T000000Z-cccccccc
    rm -rf "${PRIMOUS_TEST_ROOT:?}/var"
    run bash -c "source '$ROOT/lib/log.sh'; log_init"
    [ "$status" -eq 0 ]
    python3 -I "$ROOT/lib/py/report.py" init --version 0.3.0 --mode full
    python3 -I "$ROOT/lib/py/report.py" finalize || true
    find "$PRIMOUS_TEST_ROOT/var" -exec touch -h -d "100 days ago" {} +
    run retention --keep ""
    [ "$status" -eq 0 ]
    [ -z "$(ls -A "$LOGDIR")" ]
    [ -z "$(ls -A "$RUNS")" ]
}

@test "systemd-timer en -dienst: dagelijks, persistent, afgeschermd" {
    local unit="$ROOT/files/systemd/primous-log-retention.service"
    local timer="$ROOT/files/systemd/primous-log-retention.timer"
    grep -qx 'OnCalendar=daily' "$timer"
    grep -qx 'Persistent=true' "$timer"
    grep -qx 'ExecStart=/usr/bin/python3 -I /usr/local/sbin/primous-log-retention' "$unit"
    grep -qx 'PrivateNetwork=yes' "$unit"
    grep -qx 'ProtectSystem=strict' "$unit"
    grep -qx 'NoNewPrivileges=yes' "$unit"
    grep -qx 'ReadWritePaths=/var/log/primous -/var/lib/primous/runs' "$unit"
    grep -q '^DEFAULT_DAYS = 90$' "$RET"
    if ! command -v systemd-analyze >/dev/null; then
        skip "systemd-analyze niet beschikbaar"
    fi
    mkdir -p "$BATS_TEST_TMPDIR/units"
    sed "s#/usr/local/sbin/primous-log-retention#$RET#" "$unit" >"$BATS_TEST_TMPDIR/units/primous-log-retention.service"
    cp "$timer" "$BATS_TEST_TMPDIR/units/"
    run systemd-analyze verify "$BATS_TEST_TMPDIR/units/primous-log-retention.service" "$BATS_TEST_TMPDIR/units/primous-log-retention.timer"
    [ "$status" -eq 0 ]
}
