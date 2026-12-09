#!/usr/bin/env bats
# Unittests voor scripts/ci-check-sshd.sh. sudo en sshd zijn nep: de nep-sshd
# gedraagt zich als 'sshd -t' (ontbrekende privilege-separation-map, geldige
# of ongeldige configuratie).

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SCRIPT="$ROOT/scripts/ci-check-sshd.sh"
    BIN="$BATS_TEST_TMPDIR/bin"
    STATE="$BATS_TEST_TMPDIR/state"
    RUNDIR="$BATS_TEST_TMPDIR/run/sshd"
    mkdir -p "$BIN" "$STATE" "$BATS_TEST_TMPDIR/run"
    local tool
    for tool in bash mkdir rmdir cat; do
        ln -s "$(command -v "$tool")" "$BIN/$tool"
    done
    cat >"$BIN/sudo" <<'MOCK'
#!/bin/bash
exec "$@"
MOCK
    # Nep-sshd: -t vereist de map; $STATE/invalid maakt de configuratie
    # ongeldig; een -f-bestand met "Ongeldig" ook.
    cat >"$BIN/sshd" <<'MOCK'
#!/bin/bash
echo "sshd $*" >>"$STATE/calls"
[[ -d "$PRIMOUS_TEST_SSHD_RUNDIR" ]] && echo "map aanwezig tijdens sshd -t" >>"$STATE/calls"
if [[ ! -d "$PRIMOUS_TEST_SSHD_RUNDIR" ]]; then
    echo "Missing privilege separation directory: /run/sshd" >&2
    exit 255
fi
if [[ "${2:-}" == -f && -f "${3:-}" ]] && grep -q Ongeldig "$3"; then
    echo "$3: line 1: Bad configuration option: Ongeldig" >&2
    exit 255
fi
[[ -e "$STATE/invalid" ]] && { echo "ongeldige configuratie" >&2; exit 255; }
exit 0
MOCK
    chmod +x "$BIN/sudo" "$BIN/sshd"
    ln -s "$(command -v grep)" "$BIN/grep"
    export STATE
}

run_check() {
    run /usr/bin/env PATH="$BIN" STATE="$STATE" PRIMOUS_TEST_SSHD_RUNDIR="$RUNDIR" "$SCRIPT" "$@"
}

@test "geldige configuratie, map aanwezig: geslaagd en map blijft staan" {
    mkdir "$RUNDIR"
    run_check
    [ "$status" -eq 0 ]
    [[ "$output" == *"sshd-configuratie geldig"* ]]
    [ -d "$RUNDIR" ]
}

@test "map ontbreekt (runtimevoorwaarde): tijdelijk aangemaakt, gevalideerd en weer verwijderd" {
    run_check
    [ "$status" -eq 0 ]
    [[ "$output" == *"Runtimevoorwaarde"* ]]
    [[ "$output" == *"sshd-configuratie geldig"* ]]
    grep -q "map aanwezig tijdens sshd -t" "$STATE/calls"
    [ ! -e "$RUNDIR" ]
}

@test "ongeldige configuratie: fout, niet stil genegeerd" {
    touch "$STATE/invalid"
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::De sshd-configuratie is ongeldig (sshd -t gaf code 255)"* ]]
    [ ! -e "$RUNDIR" ]
}

@test "ongeldige configuratie bij aanwezige map: fout en map blijft staan" {
    mkdir "$RUNDIR"
    touch "$STATE/invalid"
    run_check
    [ "$status" -eq 1 ]
    [ -d "$RUNDIR" ]
}

@test "--config geeft het bestand door aan sshd -t -f" {
    printf 'Ongeldig ja\n' >"$BATS_TEST_TMPDIR/bad_config"
    run_check --config "$BATS_TEST_TMPDIR/bad_config"
    [ "$status" -eq 1 ]
    grep -qx "sshd -t -f $BATS_TEST_TMPDIR/bad_config" "$STATE/calls"
}

@test "map kan niet worden aangemaakt: fout, geen validatie" {
    RUNDIR="$BATS_TEST_TMPDIR/bestaat-niet/sshd"
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"Kan $RUNDIR niet aanmaken"* ]]
    [ ! -e "$STATE/calls" ]
}

@test "sshd niet geïnstalleerd: melding en geslaagd" {
    rm "$BIN/sshd"
    run_check
    [ "$status" -eq 0 ]
    [[ "$output" == *"sshd is niet geïnstalleerd"* ]]
}

@test "onbekende argumenten: gebruiksmelding en exitcode 2" {
    run_check --onbekend
    [ "$status" -eq 2 ]
}
