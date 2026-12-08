#!/usr/bin/env bats
# shellcheck disable=SC2016 # bash-fragmenten worden bewust pas in de subshell geëxpandeerd
# Tests voor lib/log.sh (issue #11): rechten, unieke run-ID's, regelformaat, UTC en
# locale-onafhankelijkheid, secretredactie (ook via subprocessen) en foutgevallen.
# Alles draait in een tijdelijke testmap via PRIMOUS_TEST_ROOT; er wordt niets buiten
# BATS_TEST_TMPDIR geschreven.

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    LIB="$ROOT/lib/log.sh"
    export PRIMOUS_TEST_ROOT="$BATS_TEST_TMPDIR/root"
    mkdir -p "$PRIMOUS_TEST_ROOT"
    export PRIMOUS_RUN_ID="20261208T075927Z-0123abcd"
    LOGDIR="$PRIMOUS_TEST_ROOT/var/log/primous"
    LOGFILE="$LOGDIR/$PRIMOUS_RUN_ID.log"
    unset PRIMOUS_LOG_DIR NO_COLOR
    # Testsecret: nep, uitsluitend voor deze tests.
    SECRET='Tst-Geheim-9f3c1a77e2b4'
    export SECRET
}

# Mag niet gevonden worden ('! grep' laat een bats-test niet falen).
not_grep() {
    if grep "$@"; then
        echo "Onverwacht gevonden: $*" >&2
        return 1
    fi
}

# Voert een stuk bash uit met de bibliotheek geladen (set -euo pipefail).
run_log() {
    run bash -c "set -euo pipefail; source '$LIB'; $1"
}

line_re='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z (INFO|WARN|ERROR) \[[a-z0-9_]+\] '

@test "source heeft geen bijwerkingen" {
    run bash -c "set -euo pipefail; source '$LIB'; source '$LIB'"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -e "$PRIMOUS_TEST_ROOT/var" ]
}

@test "run-ID heeft het afgesproken formaat en is uniek" {
    run bash -c "source '$LIB'; for i in \$(seq 1 300); do log_new_run_id; done"
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 300 ]
    for l in "${lines[@]}"; do
        [[ "$l" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$ ]]
    done
    [ "$(printf '%s\n' "${lines[@]}" | sort -u | wc -l)" -eq 300 ]
}

@test "log_init maakt map 0700 en bestand 0600 met het afgesproken regelformaat" {
    run_log 'log_init; log_info "hallo"; log_warn "let op"; log_error "fout"; log_path'
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$LOGDIR")" = 700 ]
    [ "$(stat -c %a "$LOGFILE")" = 600 ]
    [ "$(stat -c %u "$LOGFILE")" = "$(id -u)" ]
    [[ "$output" == *"$LOGFILE"* ]]
    grep -Eq "${line_re}hallo$" "$LOGFILE"
    grep -Eq '^[^ ]+ WARN \[primous\] let op$' "$LOGFILE"
    grep -Eq '^[^ ]+ ERROR \[primous\] fout$' "$LOGFILE"
    while IFS= read -r l; do
        [[ "$l" =~ $line_re ]]
    done <"$LOGFILE"
}

@test "terminal: INFO naar stdout, WARN/ERROR naar stderr, geen kleur zonder terminal" {
    run bash -c "source '$LIB'; log_init; { log_info info-x; log_warn warn-x; log_error error-x; } 2>/dev/null"
    [ "$status" -eq 0 ]
    [ "$output" = "info-x" ]
    run bash -c "source '$LIB'; log_init; { log_info info-x; log_warn warn-x; log_error error-x; } 2>&1 >/dev/null"
    [[ "$output" == *"Waarschuwing: warn-x"* ]]
    [[ "$output" == *"Fout: error-x"* ]]
    [[ "$output" != *"info-x"* ]]
    [[ "$output" != *$'\033'* ]]
}

@test "te ruime rechten van de logmap worden hersteld naar 0700" {
    mkdir -p "$LOGDIR"
    chmod 0755 "$LOGDIR"
    run_log 'log_init'
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$LOGDIR")" = 700 ]
    [[ "$output" == *"hersteld naar 0700"* ]]
}

@test "symlink als logmap wordt geweigerd" {
    mkdir -p "$PRIMOUS_TEST_ROOT/var/log" "$BATS_TEST_TMPDIR/elders"
    ln -s "$BATS_TEST_TMPDIR/elders" "$LOGDIR"
    run_log 'log_init'
    [ "$status" -eq 1 ]
    [ -z "$(ls -A "$BATS_TEST_TMPDIR/elders")" ]
}

@test "ontbrekend of ongeldig run-ID wordt geweigerd" {
    run bash -c "unset PRIMOUS_RUN_ID; source '$LIB'; log_init"
    [ "$status" -eq 2 ]
    run bash -c "export PRIMOUS_RUN_ID='../../etc/x'; source '$LIB'; log_init"
    [ "$status" -eq 2 ]
    [ ! -e "$LOGDIR" ]
}

@test "hetzelfde run-ID twee keer geeft een fout (geen overschrijven)" {
    run_log 'log_init; log_info eerste'
    [ "$status" -eq 0 ]
    run_log 'log_init; log_info tweede'
    [ "$status" -eq 1 ]
    grep -q eerste "$LOGFILE"
    not_grep -q tweede "$LOGFILE"
}

@test "afwijkende PRIMOUS_LOG_DIR wordt geweigerd" {
    run bash -c "export PRIMOUS_LOG_DIR=/tmp/elders; source '$LIB'; log_init"
    [ "$status" -eq 2 ]
}

@test "zonder testmap vereist log_init root" {
    if [ "$(id -u)" -eq 0 ]; then
        skip "test vereist een gewone gebruiker"
    fi
    run bash -c "unset PRIMOUS_TEST_ROOT; source '$LIB'; log_init"
    [ "$status" -eq 1 ]
    [[ "$output" == *"rootrechten vereist"* ]]
}

@test "tijdstempels zijn UTC ongeacht TZ en locale" {
    before="$(date -u +%s)"
    run env TZ=Asia/Tokyo LANG=nl_NL.UTF-8 LC_ALL=nl_NL.UTF-8 LC_TIME=nl_NL.UTF-8 \
        bash -c "source '$LIB'; log_init; log_info tijd" 2>/dev/null
    [ "$status" -eq 0 ]
    after="$(date -u +%s)"
    ts="$(grep ' tijd$' "$LOGFILE" | cut -d' ' -f1)"
    [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
    epoch="$(date -u -d "$ts" +%s)"
    [ "$epoch" -ge $((before - 1)) ]
    [ "$epoch" -le $((after + 1)) ]
    # Ook het run-ID is UTC.
    run env TZ=Pacific/Kiritimati bash -c "source '$LIB'; log_new_run_id"
    [[ "${output:0:8}" == "$(date -u +%Y%m%d)" || "${output:0:8}" == "$(date -u -d '-5 sec' +%Y%m%d)" ]]
}

@test "geregistreerde secret wordt gemaskeerd in bestand en terminal" {
    run_log 'log_init; log_secret_register < <(printf "%s\n" "$SECRET"); log_info "waarde=$SECRET einde"; log_error "x${SECRET}y"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"waarde=[VERBORGEN] einde"* ]]
    [[ "$output" != *"$SECRET"* ]]
    grep -q 'waarde=\[VERBORGEN\] einde' "$LOGFILE"
    not_grep -rqF "$SECRET" "$PRIMOUS_TEST_ROOT"
}

@test "redactie werkt op subprocess-uitvoer (stdout en stderr) en behoudt de exitcode" {
    run_log 'log_init; log_secret_register < <(printf "%s" "$SECRET")
        rc=0
        log_run bash -c "echo uit \"\$1\"; echo fout \"\$1\" >&2; exit 7" _ "$SECRET" || rc=$?
        echo "rc=$rc"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=7"* ]]
    [[ "$output" == *"uit [VERBORGEN]"* ]]
    [[ "$output" == *"fout [VERBORGEN]"* ]]
    [[ "$output" != *"$SECRET"* ]]
    grep -q '| uit \[VERBORGEN\]' "$LOGFILE"
    grep -q '| fout \[VERBORGEN\]' "$LOGFILE"
    grep -q 'WARN \[primous\] Exitcode 7: bash' "$LOGFILE"
    not_grep -rqF "$SECRET" "$PRIMOUS_TEST_ROOT"
}

@test "log_run: geslaagd commando geeft 0, stdin blijft beschikbaar" {
    run_log 'log_init; printf "invoer\n" | log_run cat; echo "rc=$?"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"invoer"* ]]
    [[ "$output" == *"rc=0"* ]]
    grep -q '| invoer' "$LOGFILE"
}

@test "log_run: errexit blijft gelden binnen een aangeroepen functie" {
    run_log 'log_init
        f() { false; echo NIET-BEREIKT; }
        log_run f; echo NA-LOG-RUN'
    [ "$status" -eq 1 ]
    [[ "$output" != *"NIET-BEREIKT"* ]]
    [[ "$output" != *"NA-LOG-RUN"* ]]
    grep -q 'WARN \[primous\] Exitcode 1: f' "$LOGFILE"
}

@test "log_run zonder commando geeft 2" {
    run_log 'log_init; log_run'
    [ "$status" -eq 2 ]
}

@test "meerregelige secret wordt ook per regel en als geheel gemaskeerd" {
    run_log 'log_init
        log_secret_register < <(printf "regel-een-AAAA1111\nregel-twee-BBBB2222\n")
        log_info "$(printf "begin\nregel-een-AAAA1111\nregel-twee-BBBB2222\neinde")"
        log_run printf "%s\n" "x regel-twee-BBBB2222 y"'
    [ "$status" -eq 0 ]
    [[ "$output" != *"AAAA1111"* ]]
    [[ "$output" != *"BBBB2222"* ]]
    not_grep -q 'AAAA1111\|BBBB2222' "$LOGFILE"
    grep -q 'x \[VERBORGEN\] y' "$LOGFILE"
}

@test "gedeeltelijke voorkomens (afgebroken over regels, ingekort) worden gemaskeerd" {
    run_log 'log_init; log_secret_register < <(printf "%s" "$SECRET")
        log_run printf "%s\n%s\n%s\n" "begin ${SECRET:0:12}" "${SECRET:12} rest" "kort ${SECRET:0:10}..."'
    [ "$status" -eq 0 ]
    not_grep -qF "${SECRET:0:10}" "$LOGFILE"
    not_grep -qF "${SECRET:12}" "$LOGFILE"
    grep -q '| begin \[VERBORGEN\]$' "$LOGFILE"
    grep -q '| \[VERBORGEN\] rest$' "$LOGFILE"
    [[ "$output" != *"${SECRET:0:10}"* ]]
}

@test "secret die een andere secret bevat wordt volledig gemaskeerd" {
    run_log 'log_init
        log_secret_register < <(printf "abcdefgh")
        log_secret_register < <(printf "XYabcdefghZW-langer")
        log_info "a XYabcdefghZW-langer b"'
    [ "$status" -eq 0 ]
    grep -q 'a \[VERBORGEN\] b$' "$LOGFILE"
}

@test "log_secret_register in een pijplijn wordt geweigerd" {
    run_log 'log_init; rc=0; printf "%s" "$SECRET" | log_secret_register || rc=$?; echo "rc=$rc"; log_info "$SECRET"'
    [[ "$output" == *"rc=2"* ]]
}

@test "log_secret_register weigert een lege waarde" {
    run_log 'log_init; log_secret_register </dev/null'
    [ "$status" -eq 2 ]
}

@test "secret komt niet in de omgeving of argumenten van subprocessen" {
    run_log 'log_init; log_secret_register < <(printf "%s" "$SECRET"); unset SECRET
        log_run env'
    [ "$status" -eq 0 ]
    [[ "$output" != *"[VERBORGEN]"* ]]
}

@test "xtrace van de aanroeper lekt de secret niet via de bibliotheek" {
    run_log 'log_init; log_secret_register < <(printf "%s" "$SECRET"); unset SECRET; set -x; log_info test; log_run true'
    [ "$status" -eq 0 ]
    [[ "$output" != *"Tst-Geheim"* ]]
}

@test "stuurtekens uit subprocessen worden onschadelijk gemaakt" {
    run_log 'log_init; log_run printf "a\033[31mb\001c\r\n"; log_info "$(printf "x\033]0;titel\007y")"'
    [ "$status" -eq 0 ]
    not_grep -q $'\033' "$LOGFILE"
    not_grep -q $'\001' "$LOGFILE"
    not_grep -q $'\r' "$LOGFILE"
    grep -q '| a?\[31mb?c$' "$LOGFILE"
    [[ "$output" != *$'\033'* ]]
}

@test "een meerregelig bericht levert per regel een volledige logregel op (geen injectie)" {
    run_log 'log_init; log_info "$(printf "een\n2026-01-01T00:00:00Z ERROR [x] nep")"'
    [ "$status" -eq 0 ]
    grep -Eq '^[^ ]+ INFO \[primous\] 2026-01-01T00:00:00Z ERROR \[x\] nep$' "$LOGFILE"
}

@test "stappen: context, status en niveau" {
    run_log 'log_init; log_step_start dns "DNS instellen"; log_info binnen
        log_step_end dns ok; log_step_start fqdn; log_step_end fqdn warning "afwijking"
        log_step_start nts; log_step_end nts failed "geen bron"
        log_step_start luks; log_step_end luks not_implemented; log_info buiten'
    [ "$status" -eq 0 ]
    [[ "$output" == *"==> DNS instellen"* ]]
    grep -Eq 'INFO \[dns\] binnen$' "$LOGFILE"
    grep -Eq 'INFO \[dns\] Stap dns: ok \([0-9]+ s\)$' "$LOGFILE"
    grep -Eq 'WARN \[fqdn\] Stap fqdn: warning \([0-9]+ s\) — afwijking$' "$LOGFILE"
    grep -Eq 'ERROR \[nts\] Stap nts: failed' "$LOGFILE"
    grep -Eq 'ERROR \[luks\] Stap luks: not_implemented' "$LOGFILE"
    grep -Eq 'INFO \[primous\] buiten$' "$LOGFILE"
}

@test "ongeldige stap-ID of status geeft 2" {
    run_log 'log_init; log_step_start "Ongeldig ID"'
    [ "$status" -eq 2 ]
    run_log 'log_step_end dns geslaagd'
    [ "$status" -eq 2 ]
}

@test "logging zonder log_init gaat alleen naar de terminal" {
    run_log 'log_info vooraf'
    [ "$status" -eq 0 ]
    [ "$output" = vooraf ]
    [ ! -e "$LOGDIR" ]
}
