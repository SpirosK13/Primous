#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2153 # scripts in enkele quotes krijgen hun waarden later; ROOT komt uit test_helper
# Tests voor de driftorkestratie van #12 (lib/drift.sh, lib/py/drift.py en de haken in
# bootstrap.sh). Integraal: een kopie van de repository waarin het testdubbel
# tests/fixtures/drift/module.sh als geïntegreerde module in de keten staat. Alle
# systeemcommando's zijn nep (tests/mocks); alle paden liggen in de testmap.

load test_helper

setup() {
    setup_sandbox
    REPO="$BATS_TEST_TMPDIR/repo"
    mkdir -p "$REPO"
    cp -r "$ROOT/bootstrap.sh" "$ROOT/lib" "$ROOT/modules" "$ROOT/files" "$ROOT/policy" "$REPO/"
    SCRIPT="$REPO/bootstrap.sh"
    STATE="$PRIMOUS_TEST_ROOT/var/lib/primous"
    NETD="$ETC/primous/network.d"
    pro_attached
}

teardown() {
    if [[ -z "${BATS_TEST_COMPLETED:-}" ]]; then
        show_calls
    fi
}

# install_fixture ID: zet het testdubbel als module ID in de keten van de kopie.
install_fixture() {
    sed "s/fxmod/$1/g" "$ROOT/tests/fixtures/drift/module.sh" >"$REPO/modules/$1.sh"
    MANAGED="$ETC/primous-fixture/$1.conf"
    sed -i -E "s/^( *\"$1 +)gepland( +#[0-9]+ +)full\"/\1module \2full\"/" "$SCRIPT"
    grep -qE "^ *\"$1 +module " "$SCRIPT"
}

# Deploymentuitbreiding van #9 (beheerd door een deployscript, nooit door Primous).
make_deploy() {
    mkdir -p "$NETD"
    printf '%s\n' "$2" >"$NETD/deploy_$1.json"
}

last_run_id() { sed -n 's/^Uitvoering \([^,]*\),.*/\1/p' <<<"$output"; }

drift_json() { cat "$STATE/runs/$1/drift.json"; }

json_get() {
    python3 -I -c 'import json, sys
doc = json.load(open(sys.argv[1]))
for key in sys.argv[2:]:
    if key.startswith("module="):
        doc = next(m for m in doc if m["module"] == key[7:])
    else:
        doc = doc[int(key)] if isinstance(doc, list) else doc[key]
print(doc if not isinstance(doc, (dict, list)) else json.dumps(doc, sort_keys=True))' "$@"
}

calls_of() { grep -cxF -- "$1" "$MOCK_LOG" || true; }

# --- Herhaalde volledige run en beheerde drift -----------------------------------

@test "eerste run corrigeert, tweede run herschrijft niets en levert dezelfde configuratie" {
    install_fixture fqdn
    make_deploy web '{"geldig": true}'
    deploy_before="$(sha256sum <"$NETD/deploy_web.json")"

    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"Drift (fqdn): 1 afwijking(en)"* ]]
    [[ "$output" == *"managed_file: /etc/primous-fixture/fqdn.conf ontbreekt"* ]]
    [ "$(calls_of 'apply fqdn')" -eq 1 ]
    run1="$(last_run_id)"
    [ "$(json_get "$STATE/runs/$run1/drift.json" modules module=fqdn action)" = corrected ]
    [ "$(json_get "$STATE/runs/$run1/drift.json" modules module=fqdn after)" = none ]
    [ ! -e "$STATE/drift/in-progress" ]
    cp "$MANAGED" "$BATS_TEST_TMPDIR/na-run1"
    inode1="$(stat -c '%i %Y' "$MANAGED")"

    sleep 1
    : >"$MOCK_LOG"
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"Drift (fqdn): geen afwijkingen; correctie overgeslagen."* ]]
    [ "$(calls_of 'apply fqdn')" -eq 0 ]
    [ "$(stat -c '%i %Y' "$MANAGED")" = "$inode1" ]
    cmp "$BATS_TEST_TMPDIR/na-run1" "$MANAGED"
    [ "$(grep -c '^beheerd=1$' "$MANAGED")" -eq 1 ]
    run2="$(last_run_id)"
    [ "$(json_get "$STATE/runs/$run2/drift.json" modules module=fqdn action)" = skipped ]
    [ "$(sha256sum <"$NETD/deploy_web.json")" = "$deploy_before" ]
}

@test "geïntroduceerde beheerde drift wordt gecorrigeerd; geldige deploymentuitbreiding blijft" {
    install_fixture fqdn
    make_deploy web '{"geldig": true}'
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    deploy_before="$(stat -c '%i %Y %a' "$NETD/deploy_web.json") $(sha256sum <"$NETD/deploy_web.json")"

    printf 'beheerd=1\nwaarde=handmatig\nextra=regel\n' >"$MANAGED"
    : >"$MOCK_LOG"
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"wijkt af van de gewenste toestand"* ]]
    [[ "$output" == *"Drift: gecorrigeerd: fqdn"* ]]
    [ "$(cat "$MANAGED")" = "$(printf 'beheerd=1\nwaarde=gewenst')" ]
    [ "$(stat -c '%i %Y %a' "$NETD/deploy_web.json") $(sha256sum <"$NETD/deploy_web.json")" = "$deploy_before" ]
    run_id="$(last_run_id)"
    [ "$(json_get "$STATE/runs/$run_id/drift.json" modules module=fqdn findings 0 check)" = managed_file ]
    [ "$(json_get "$STATE/runs/$run_id/drift.json" report_integration)" = not_implemented ]
}

@test "overzicht vóór de bevestiging toont de drift; afwijzing wijzigt niets" {
    install_fixture fqdn
    before="$(root_digest)"
    run_bootstrap_tty n
    [ "$status" -eq 0 ]
    [[ "$output" == *"Drift (fqdn): 1 afwijking(en) worden gecorrigeerd binnen de beheerde scope"* ]]
    [ "$(calls_of 'apply fqdn')" -eq 0 ]
    assert_no_changes "$before"
}

@test "modules zonder driftinterface draaien ongewijzigd en worden zo gerapporteerd" {
    install_fixture fqdn
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"zonder driftinterface: preflight pro packages usg cis firewall cis_audit reboot"* ]]
    called "usg fix cis_level1_workstation"
}

# --- Onverenigbare regels en beheerde scope -----------------------------------------

@test "onverenigbare deploymentregel: geweigerd in de preflight, niets gewijzigd, niet verwijderd" {
    install_fixture fqdn
    make_deploy oud '{"regel": "onverenigbaar"}'
    before="$(root_digest)"
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"onverenigbare regels"* ]]
    [[ "$output" == *"deploy_rule: deploy_oud.json is onverenigbaar"* ]]
    [ -f "$NETD/deploy_oud.json" ]
    assert_no_changes "$before"
}

@test "apply die een deploymentuitbreiding wijzigt: kritiek, exitcode 1" {
    install_fixture fqdn
    make_deploy web '{"geldig": true}'
    touch "$MOCK_STATE/apply_touch_deploy"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"behouden deploymentuitbreiding is gewijzigd"* ]]
    not_called_prefix "usg audit"
}

@test "apply buiten de beheerde scope (registraties van #10): kritiek, exitcode 1" {
    install_fixture fqdn
    touch "$MOCK_STATE/apply_outside"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"/etc/buiten-scope.conf is gewijzigd maar valt buiten de beheerde scope"* ]]
}

@test "zonder scopecontrole van #10: correctie faalt fail closed (not_implemented)" {
    install_fixture fqdn
    touch "$MOCK_STATE/no_backup_registry"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"backup_registered_paths van #10 ontbreekt; not_implemented"* ]]
}

@test "correctie die de gewenste toestand niet bereikt: kritiek" {
    install_fixture fqdn
    touch "$MOCK_STATE/apply_noop"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"na de correctie is de gewenste toestand niet bereikt"* ]]
}

@test "beheerd pad binnen de behouden uitbreidingen: contractfout in de preflight" {
    install_fixture fqdn
    sed -i 's|^mod_fqdn_managed_paths.*|mod_fqdn_managed_paths() { echo /etc/primous/network.d/deploy_x.json; }|' \
        "$REPO/modules/fqdn.sh"
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"valt onder de behouden uitbreidingen"* ]]
    [ "$(calls_of 'apply fqdn')" -eq 0 ]
}

# --- Niet te bepalen drift (fail closed) ----------------------------------------------

@test "drift niet te bepalen: overzicht meldt het, de module faalt zonder correctie" {
    install_fixture fqdn
    touch "$MOCK_STATE/drift_unknown"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"Drift (fqdn): nu niet te bepalen"* ]]
    [[ "$output" == *"Drift (fqdn): de toestand is niet te bepalen; er is niets gecorrigeerd."* ]]
    [ "$(calls_of 'apply fqdn')" -eq 0 ]
}

@test "ongeldige driftregel en een mislukte opdracht in drift gelden als niet te bepalen" {
    install_fixture fqdn
    touch "$MOCK_STATE/drift_badline"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"ongeldige driftregel"* ]]
    [ "$(calls_of 'apply fqdn')" -eq 0 ]

    rm -f "$MOCK_STATE/drift_badline"
    touch "$MOCK_STATE/drift_errexit"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"niet te bepalen"* ]]
    [ "$(calls_of 'apply fqdn')" -eq 0 ]
}

# --- Herstart na een gedeeltelijke of mislukte uitvoering -------------------------------

@test "herstart na een mislukte run: herkend, gecorrigeerd en markering opgeruimd" {
    install_fixture fqdn
    touch "$MOCK_STATE/apply_fail"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    failed_run="$(last_run_id)"
    grep -qx "run_id=$failed_run" "$STATE/drift/in-progress"
    [ "$(grep -c "^M	fqdn	" "$STATE/runs/$failed_run/drift.tsv")" -eq 0 ]
    grep -q "^F	fqdn	drift	managed_file	" "$STATE/runs/$failed_run/drift.tsv"

    rm -f "$MOCK_STATE/apply_fail"
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"Herstart: uitvoering $failed_run (full"*"niet volledig afgerond (herstelstatus volgens #10: none)"* ]]
    [ "$(cat "$MANAGED")" = "$(printf 'beheerd=1\nwaarde=gewenst')" ]
    [ ! -e "$STATE/drift/in-progress" ]
    run_id="$(last_run_id)"
    [ "$(json_get "$STATE/runs/$run_id/drift.json" previous_run run_id)" = "$failed_run" ]
}

@test "herstart na onvolledig herstel (#10): volledige run gaat door met expliciete melding" {
    install_fixture fqdn
    touch "$MOCK_STATE/apply_fail"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    rm -f "$MOCK_STATE/apply_fail"
    echo restore_failed >"$MOCK_STATE/backup_status"
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"Herstel van uitvoering"*"was onvolledig"*"handmatig worden hersteld"* ]]
    run_id="$(last_run_id)"
    [ "$(json_get "$STATE/runs/$run_id/drift.json" previous_run recovery)" = restore_failed ]
}

@test "herstart na onvolledig herstel (#10): --module weigert met uitleg, niets gewijzigd" {
    install_fixture fqdn
    touch "$MOCK_STATE/apply_fail"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    rm -f "$MOCK_STATE/apply_fail"
    echo restore_failed >"$MOCK_STATE/backup_status"
    before="$(root_digest)"
    : >"$MOCK_LOG"
    run_bootstrap --module fqdn --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"alleen een volledige uitvoering een consistente toestand herstellen"* ]]
    assert_no_changes "$before"
    [ "$(calls_of 'apply fqdn')" -eq 0 ]
}

@test "ongeldige markering van een eerdere run: als onvolledig behandeld, geen fout" {
    install_fixture fqdn
    mkdir -p "$STATE/drift"
    chmod 700 "$STATE" "$STATE/drift"
    printf 'run_id=$(id)\n' >"$STATE/drift/in-progress"
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"markering van een eerdere uitvoering is ongeldig"* ]]
    [ ! -e "$STATE/drift/in-progress" ]
}

@test "alleen-lezen uitvoering (--module preflight) laat geen markering of rapport achter" {
    install_fixture fqdn
    run_bootstrap --module preflight
    [ "$status" -eq 0 ]
    [ ! -e "$STATE" ]
}

# --- Locking, credentials, ketenvolgorde en geen permanente dienst --------------------

@test "lock bezet: geen driftcontrole en geen correctie (exitcode 4)" {
    install_fixture fqdn
    mkdir -p "$RUN_DIR"
    chmod 700 "$RUN_DIR"
    flock -x "$RUN_DIR/primous.lock" sleep 30 3>&- &
    holder=$!
    for _ in $(seq 50); do
        flock -n "$RUN_DIR/primous.lock" true || break
        sleep 0.1
    done
    run_bootstrap --yes
    kill "$holder"
    [ "$status" -eq 4 ]
    [ "$(calls_of 'drift fqdn')" -eq 0 ]
    [ "$(calls_of 'apply fqdn')" -eq 0 ]
}

@test "credentialmodule met driftinterface wordt geweigerd (geen rotatie als driftcorrectie)" {
    install_fixture password
    before="$(root_digest)"
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"Module password mag geen driftinterface hebben"* ]]
    assert_no_changes "$before"
    [ "$(calls_of 'apply password')" -eq 0 ]
}

@test "driftbewuste module vóór de USG-fix wordt geweigerd (B10)" {
    install_fixture backup
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"cis (USG-fix) staat na de driftbewuste module backup"* ]]
    not_called_prefix "usg "
}

@test "onvolledige driftinterface wordt in de preflight geweigerd" {
    install_fixture fqdn
    sed -i '/^mod_fqdn_managed_paths/d' "$REPO/modules/fqdn.sh"
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"onvolledige driftinterface"* ]]
}

@test "geen permanente driftdienst: geen systemd-units of timers" {
    install_fixture fqdn
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    not_called_prefix "systemctl enable"
    not_called_prefix "systemd-run"
    [ -z "$(find "$PRIMOUS_TEST_ROOT" -name '*.timer' -o -name '*.service' -o -name '*primous-drift*')" ]
    run grep -nE 'systemctl|systemd-run|crontab|\.timer' "$ROOT/lib/drift.sh" "$ROOT/lib/py/drift.py"
    [ "$status" -eq 1 ]
}

# --- Bibliotheek los getest --------------------------------------------------------------

# lib_run SCRIPT: draait bash met core.sh, lock.sh en drift.sh geladen, in de testcontext.
lib_run() {
    # shellcheck disable=SC2016 # het script krijgt de waarden via de omgeving
    run /usr/bin/env PATH="$BIN" bash -c 'set -euo pipefail; shopt -s inherit_errexit
        . "$1/lib/core.sh"; . "$1/lib/lock.sh"; . "$1/lib/drift.sh"
        core_test_context_init
        PRIMOUS_ROOT="$1" PRIMOUS_RUN_ID=20261208T000000Z-0000abcd PRIMOUS_MODE=full
        PRIMOUS_STATE_DIR="$(core_path /var/lib/primous)" PRIMOUS_RUN_DIR="$(core_path /run/primous)"
        export PRIMOUS_RUN_ID PRIMOUS_MODE
        eval "$2"' _ "$ROOT" "$1"
}

@test "lib: drift_run_module zonder de lock van #7 wordt geweigerd" {
    lib_run 'mod_x_apply() { echo apply >>"$MOCK_LOG"; }; mod_x_validate() { :; }; drift_run_module x'
    [ "$status" -eq 1 ]
    [[ "$output" == *"houdt de lock 'primous' niet"* ]]
    [ ! -s "$MOCK_LOG" ]
}

@test "lib: exitcode en regels moeten overeenkomen; onbekende exitcode is niet te bepalen" {
    lib_run 'mod_x_drift() { return 1; }; mod_x_managed_paths() { :; }
        _drift_collect x; echo "rc=$_DRIFT_RC"
        mod_x_drift() { printf "drift\tc\td\n"; return 0; }; _drift_collect x; echo "rc=$_DRIFT_RC"
        mod_x_drift() { return 7; }; _drift_collect x; echo "rc=$_DRIFT_RC"
        mod_x_drift() { printf "drift\tc\td\n"; return 1; }; _drift_collect x; echo "rc=$_DRIFT_RC n=${#_DRIFT_FINDINGS[@]}"
        mod_x_drift() { printf "drift\tC-1\td\n"; return 1; }; _drift_collect x; echo "rc=$_DRIFT_RC"'
    [ "$status" -eq 0 ]
    [ "$(grep -c '^rc=2$' <<<"$output")" -eq 4 ]
    [[ "$output" == *"rc=1 n=1"* ]]
}

@test "lib: errexit geldt in drift ook als de aanroeper conditioneel is" {
    lib_run 'mod_x_drift() { false; return 0; }; mod_x_managed_paths() { :; }
        _drift_collect x; echo "direct rc=$_DRIFT_RC"
        mod_x_drift() { return 0; }
        if _drift_collect x; then echo "conditioneel rc=$_DRIFT_RC"; fi'
    [ "$status" -eq 0 ]
    [[ "$output" == *"direct rc=2"* ]]
    [[ "$output" == *"conditioneel rc=2"* ]]
    [[ "$output" == *"conditionele context (errexit werkt niet)"* ]]
}

@test "lib: ongeldige beheerde paden worden geweigerd" {
    for bad in 'etc/relatief' '/etc/../shadow' '/etc/a b' '/etc/*.conf' '/etc/./x'; do
        lib_run "mod_x_managed_paths() { printf '%s\n' '$bad'; }; _drift_managed x"
        [ "$status" -ne 0 ]
        [[ "$output" == *"ongeldig pad"* ]]
    done
    lib_run "mod_x_managed_paths() { printf '/etc/hosts\n/etc/hostname\n'; }; _drift_managed x; echo \"\${_DRIFT_PATHS[*]}\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"/etc/hosts /etc/hostname"* ]]
}

@test "lib: drift_capable herkent geen, volledige, onvolledige en verboden interfaces" {
    lib_run 'mod_a_apply() { :; }; rc=0; drift_capable a || rc=$?; echo "a=$rc"
        mod_b_drift() { :; }; mod_b_managed_paths() { :; }; rc=0; drift_capable b || rc=$?; echo "b=$rc"
        mod_c_drift() { :; }; rc=0; drift_capable c || rc=$?; echo "c=$rc"
        mod_luks_drift() { :; }; rc=0; drift_capable luks || rc=$?; echo "luks=$rc"
        rc=0; drift_capable password || rc=$?; echo "password=$rc"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"a=1"* && "$output" == *"b=0"* && "$output" == *"c=2"* ]]
    [[ "$output" == *"luks=2"* && "$output" == *"password=1"* ]]
}

@test "drift.py: markering strikt, render weigert ongeldige registraties" {
    dir="$BATS_TEST_TMPDIR/st"
    mkdir -m 700 "$dir"
    py="$ROOT/lib/py/drift.py"
    run python3 -I "$py" marker-write "$dir/m" 'x;id' full
    [ "$status" -eq 1 ]
    run python3 -I "$py" marker-write "$dir/m" 20261208T000000Z-0000abcd full
    [ "$status" -eq 0 ]
    [ "$(stat -c '%a' "$dir/m")" = 600 ]
    run python3 -I "$py" marker-read "$dir/m"
    [[ "$output" == 20261208T000000Z-0000abcd$'\t'full$'\t'* ]]
    run python3 -I "$py" marker-clear "$dir/m" 20261208T000000Z-0000ffff
    [ "$status" -eq 1 ]
    [ -f "$dir/m" ]
    ln -s "$dir/m" "$dir/link"
    run python3 -I "$py" marker-read "$dir/link"
    [ "$status" -eq 1 ]
    printf 'M\tx\tnone\tskipped\tnone\nF\tx\tdrift\tc\tregel\x01\n' >"$dir/r"
    run env PRIMOUS_RUN_ID=20261208T000000Z-0000abcd PRIMOUS_MODE=full python3 -I "$py" render "$dir/r" "$dir/out.json"
    [ "$status" -eq 1 ]
    [ ! -e "$dir/out.json" ]
    printf 'M\tx\tnone\tverwijderd\tnone\n' >"$dir/r"
    run env PRIMOUS_RUN_ID=20261208T000000Z-0000abcd PRIMOUS_MODE=full python3 -I "$py" render "$dir/r" "$dir/out.json"
    [ "$status" -eq 1 ]
    chmod 755 "$dir"
    printf 'M\tx\tnone\tskipped\tnone\n' >"$dir/r"
    run env PRIMOUS_RUN_ID=20261208T000000Z-0000abcd PRIMOUS_MODE=full python3 -I "$py" render "$dir/r" "$dir/out.json"
    [ "$status" -eq 1 ]
    [[ "$output" == *"toegankelijk voor groep of anderen"* ]]
}

@test "drift.py: momentopname ziet wijzigingen, toevoegingen en symlinks in behouden paden" {
    py="$ROOT/lib/py/drift.py"
    root="$BATS_TEST_TMPDIR/sn"
    mkdir -p "$root/etc/primous/network.d"
    printf '{}\n' >"$root/etc/primous/network.d/deploy_a.json"
    a="$(python3 -I "$py" snapshot "$root" '/etc/primous/network.d/deploy_*.json')"
    [ "$(wc -l <<<"$a")" -eq 1 ]
    printf '{} \n' >"$root/etc/primous/network.d/deploy_a.json"
    b="$(python3 -I "$py" snapshot "$root" '/etc/primous/network.d/deploy_*.json')"
    [ "$a" != "$b" ]
    ln -s /etc/passwd "$root/etc/primous/network.d/deploy_b.json"
    c="$(python3 -I "$py" snapshot "$root" '/etc/primous/network.d/deploy_*.json')"
    [[ "$c" == *"deploy_b.json"$'\t'symlink* ]]
    run python3 -I "$py" snapshot "$root" '/etc/../x*'
    [ "$status" -eq 1 ]
}
