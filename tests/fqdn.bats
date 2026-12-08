#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031,SC2034
# SC2016: letterlijke $(...) zijn hier bedoeld als data; SC2030/SC2031: status en output
# van bats-run; SC2034: MODULE_ENV en RUN_OPTS worden door module_helper.bash gelezen.
# Tests voor modules/fqdn.sh en lib/py/fqdn.py (issue #16).
#
# Alles draait in een zandbak (tests/module_helper.bash): /etc/hosts en /etc/hostname
# staan onder een testdoelmap, hostnamectl/hostname/getent zijn nep-commando's en de
# interfaces van #10, #11 en #14 zijn testdubbels. Er wordt niets op de host gewijzigd.

bats_require_minimum_version 1.5.0
load module_helper

HOSTS_DEFAULT='127.0.0.1	localhost
127.0.1.1	oudhost

# The following lines are desirable for IPv6 capable hosts
::1     ip6-localhost ip6-loopback
ff02::1 ip6-allnodes
192.168.1.10	nas.thuis nas'

setup() {
    setup_module_sandbox fqdn fqdn.py
    mkdir -p "$TR/etc"
    printf '%s\n' "$HOSTS_DEFAULT" >"$TR/etc/hosts"
    printf 'oudhost\n' >"$TR/etc/hostname"
    printf '0123456789abcdef0123456789abcdef\n' >"$TR/etc/machine-id"
    printf 'oudhost\n' >"$MOCK_STATE/kernel_hostname"
    set_config fqdn ws01.example.org
}

teardown() {
    teardown_module_sandbox
}

fqdn_py() {
    python3 -I "$REPO/lib/py/fqdn.py" "$@"
}

# --- contract -----------------------------------------------------------------

@test "contract: alle verplichte functies bestaan; source heeft geen uitvoer" {
    run_module true
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    run_module declare -F mod_fqdn_describe mod_fqdn_requires mod_fqdn_preflight \
        mod_fqdn_plan mod_fqdn_apply mod_fqdn_validate
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 6 ]
    run_module mod_fqdn_describe
    [[ "$output" == *"#16"* ]]
    run_module mod_fqdn_requires
    [ "$output" = "cis_baseline" ]
    run_module mod_fqdn_managed_paths
    [ "$output" = "/etc/hostname
/etc/hosts" ]
}

# --- preflight en plan --------------------------------------------------------

@test "preflight en plan: overzicht zonder wijzigingen, inclusief verdwijnende naam" {
    before="$(tree_state)"
    run_module mod_fqdn_preflight
    [ "$status" -eq 0 ]
    run_module mod_fqdn_plan
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"127.0.1.1 ws01.example.org ws01"* ]]
    [[ "$output" == *"naam oudhost verdwijnt"* ]]
    [[ "$output" == *"hostname: ws01"* ]]
    [ "$(tree_state)" = "$before" ]
    mod_not_called "hostnamectl"
    mod_not_called "atomic_write"
}

# --- apply --------------------------------------------------------------------

@test "apply: /etc/hosts en hostname ingesteld; overige vermeldingen behouden" {
    run_module mod_fqdn_apply
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$TR/etc/hosts")" = '127.0.0.1	localhost
# Beheerd door Primous (issue #16): FQDN en hostname; wijzig via /etc/primous/bootstrap.json.
127.0.1.1	ws01.example.org ws01

# The following lines are desirable for IPv6 capable hosts
::1     ip6-localhost ip6-loopback
ff02::1 ip6-allnodes
192.168.1.10	nas.thuis nas' ]
    [ "$(cat "$TR/etc/hostname")" = "ws01" ]
    mod_called "hostnamectl set-hostname --static ws01"
    mod_not_called "--pretty"
    mod_not_called "--transient"
}

@test "apply: back-up vóór iedere wijziging; hosts vóór hostname" {
    run_module mod_fqdn_apply
    [ "$status" -eq 0 ]
    reg_hosts="$(grep -nF "backup_register fqdn $TR/etc/hosts" "$MOCK_LOG" | cut -d: -f1)"
    wr_hosts="$(grep -nF "atomic_write $TR/etc/hosts" "$MOCK_LOG" | cut -d: -f1)"
    reg_name="$(grep -nF "backup_register fqdn $TR/etc/hostname" "$MOCK_LOG" | cut -d: -f1)"
    set_name="$(grep -nF "hostnamectl set-hostname" "$MOCK_LOG" | cut -d: -f1)"
    [ "$reg_hosts" -lt "$wr_hosts" ]
    [ "$wr_hosts" -lt "$reg_name" ]
    [ "$reg_name" -lt "$set_name" ]
}

@test "acceptatie: hostname -f en lokale resolutie komen overeen; validate slaagt" {
    run_module mod_fqdn_apply
    [ "$status" -eq 0 ]
    run_module mod_fqdn_validate
    echo "$output"
    [ "$status" -eq 0 ]
    for id in etc_hostname hosts_entry kernel_hostname hostname_f local_resolution cloud_init_preserves_hostname; do
        report_has "$id" --ok
    done
    grep -q '"section"' "$REPORT_LOG"
    MODULE_ENV=()
    run_module hostname -f
    [ "$output" = "ws01.example.org" ]
    run_module getent hosts ws01
    [[ "$output" == "127.0.1.1"*"ws01.example.org ws01" ]]
}

@test "geen machine-ID-beheer en geen externe DNS" {
    before="$(sha256sum <"$TR/etc/machine-id")"
    run_module mod_fqdn_apply
    [ "$status" -eq 0 ]
    [ "$(sha256sum <"$TR/etc/machine-id")" = "$before" ]
    mod_not_called "machine-id"
    mod_not_called "nsupdate"
    mod_not_called "resolvectl"
}

@test "herhaalde run: hergebruikt de gewenste waarde en wijzigt niets" {
    run_module mod_fqdn_apply
    [ "$status" -eq 0 ]
    : >"$MOCK_LOG"
    before="$(tree_state)"
    run_module mod_fqdn_apply
    [ "$status" -eq 0 ]
    [ "$(tree_state)" = "$before" ]
    mod_not_called "atomic_write"
    mod_not_called "hostnamectl"
    mod_not_called "backup_register"
}

@test "zonder 127.0.1.1-regel: beheerde regel na 127.0.0.1 ingevoegd" {
    printf '127.0.0.1 localhost\n::1 ip6-localhost\n' >"$TR/etc/hosts"
    run_module mod_fqdn_apply
    [ "$status" -eq 0 ]
    [ "$(sed -n 1p "$TR/etc/hosts")" = "127.0.0.1 localhost" ]
    [ "$(sed -n 3p "$TR/etc/hosts")" = "127.0.1.1	ws01.example.org ws01" ]
    [ "$(sed -n 4p "$TR/etc/hosts")" = "::1 ip6-localhost" ]
}

@test "meerdere 127.0.1.1-regels: precies één beheerde regel blijft over" {
    printf '127.0.0.1 localhost\n127.0.1.1 a\n10.1.1.1 printer\n127.0.1.1 b c\n' >"$TR/etc/hosts"
    run_module mod_fqdn_apply
    [ "$status" -eq 0 ]
    [ "$(grep -c '^127.0.1.1' "$TR/etc/hosts")" -eq 1 ]
    grep -qxF '10.1.1.1 printer' "$TR/etc/hosts"
}

# --- drift --------------------------------------------------------------------

@test "drift: afwijkende actieve hostname en /etc/hosts gemeld en hersteld" {
    run_module mod_fqdn_apply
    [ "$status" -eq 0 ]
    printf 'anders\n' >"$MOCK_STATE/kernel_hostname"
    sed -i 's/^127.0.1.1.*/127.0.1.1\tanders/' "$TR/etc/hosts"
    run_module mod_fqdn_drift
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *$'drift\thosts_entry'* ]]
    [[ "$output" == *$'drift\tkernel_hostname'* ]]
    run_module mod_fqdn_apply
    [ "$status" -eq 0 ]
    run_module mod_fqdn_drift
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "drift: alleen de actieve hostname wijkt af; apply corrigeert via hostnamectl" {
    run_module mod_fqdn_apply
    [ "$status" -eq 0 ]
    printf 'anders\n' >"$MOCK_STATE/kernel_hostname"
    : >"$MOCK_LOG"
    run_module mod_fqdn_apply
    [ "$status" -eq 0 ]
    mod_called "hostnamectl set-hostname --static ws01"
    mod_not_called "atomic_write"
}

# --- negatieve tests ----------------------------------------------------------

@test "negatief: zonder FQDN (eerste uitvoering met --yes) stopt preflight zonder wijzigingen" {
    : >"$CONFIG_TSV"
    before="$(tree_state)"
    run_module mod_fqdn_preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"verplicht bij de eerste uitvoering"* ]]
    run_module mod_fqdn_apply
    [ "$status" -ne 0 ]
    [ "$(tree_state)" = "$before" ]
    mod_not_called "hostnamectl"
}

@test "negatief: ongeldige FQDN's worden geweigerd" {
    local bad
    for bad in ws01 WS01.example.org ws01.example.org. -ws.example.org ws-.example.org \
        ws_01.example.org ws01..example.org ws01.local localhost.example.org \
        ws01.localhost ws01.localdomain ws01.invalid ws01.123 'ws 01.example.org' \
        'ws01.example.org;reboot' 'ws01.example.org$(id)' "wś01.example.org" \
        "$(printf 'a%.0s' {1..64}).example.org" ab--c.example.org ''; do
        run fqdn_py validate --fqdn "$bad"
        if [ "$status" -ne 2 ]; then
            echo "niet geweigerd: '$bad'"
            return 1
        fi
    done
}

@test "positief: geldige FQDN's worden geaccepteerd" {
    local good
    for good in ws01.example.org a.b.c.example.nl xn--bcher-kva.example.de \
        "$(printf 'a%.0s' {1..63}).example.org" 1ws.example.org; do
        run fqdn_py validate --fqdn "$good"
        [ "$status" -eq 0 ]
    done
}

@test "negatief: ongeldige FQDN in de configuratie stopt de module zonder wijzigingen" {
    set_config fqdn 'ws01.local'
    before="$(tree_state)"
    run_module mod_fqdn_preflight
    [ "$status" -ne 0 ]
    run_module mod_fqdn_apply
    [ "$status" -ne 0 ]
    [ "$(tree_state)" = "$before" ]
}

@test "negatief: gewenste naam al gebruikt voor een ander adres: niets gewijzigd" {
    printf '127.0.0.1 localhost\n127.0.1.1 oudhost\n10.0.0.5 ws01.example.org\n' >"$TR/etc/hosts"
    before="$(tree_state)"
    run_module mod_fqdn_preflight
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"handmatig"* ]]
    run_module mod_fqdn_apply
    [ "$status" -ne 0 ]
    [ "$(tree_state)" = "$before" ]
    mod_not_called "hostnamectl"
}

@test "negatief: hostnaam als alias op 127.0.0.1 is een conflict (hostname -f zou localhost geven)" {
    printf '127.0.0.1 localhost ws01\n' >"$TR/etc/hosts"
    run_module mod_fqdn_preflight
    [ "$status" -ne 0 ]
}

@test "negatief: onleesbare of ongeldige /etc/hosts wordt niet overschreven" {
    printf '127.0.0.1 localhost\nniet-een-adres naam\n' >"$TR/etc/hosts"
    before="$(tree_state)"
    run_module mod_fqdn_apply
    [ "$status" -ne 0 ]
    [ "$(tree_state)" = "$before" ]
    rm "$TR/etc/hosts"
    run_module mod_fqdn_preflight
    [ "$status" -ne 0 ]
}

@test "fqdn.py verify: kandidaat die afwijkt van de weergave wordt geweigerd" {
    printf '127.0.1.1 ws01.example.org ws01\n' >"$SB/kandidaat"
    run fqdn_py verify --what hosts --fqdn ws01.example.org --root "$TR" "$SB/kandidaat"
    [ "$status" -eq 1 ]
    printf 'ws02\n' >"$SB/kandidaat"
    run fqdn_py verify --what hostname --fqdn ws01.example.org --root "$TR" "$SB/kandidaat"
    [ "$status" -eq 1 ]
}

# --- herstel ------------------------------------------------------------------

@test "herstel: backup_restore en post_restore geven bestanden en actieve hostname terug" {
    before="$(tree_state)"
    run_module mod_fqdn_apply
    [ "$status" -eq 0 ]
    [ "$(tree_state)" != "$before" ]
    run_module backup_restore fqdn
    [ "$status" -eq 0 ]
    [ "$(tree_state)" = "$before" ]
    run_module mod_fqdn_post_restore
    [ "$status" -eq 0 ]
    [ "$(cat "$MOCK_STATE/kernel_hostname")" = "oudhost" ]
    [ "$(tree_state)" = "$before" ]
}

@test "herstel: mislukte hostnamectl is kritiek; herstel geeft de uitgangssituatie" {
    before="$(tree_state)"
    touch "$MOCK_STATE/hostnamectl_fail"
    run_module mod_fqdn_apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"hostnamectl set-hostname mislukt"* ]]
    run_module backup_restore fqdn
    [ "$(tree_state)" = "$before" ]
}

@test "herstel: post_restore weigert een ongeldige herstelde hostname" {
    printf 'slecht;naam\n' >"$TR/etc/hostname"
    run_module mod_fqdn_post_restore
    [ "$status" -ne 0 ]
    mod_not_called "hostnamectl"
}

@test "herstel: mislukte back-upregistratie voorkomt iedere wijziging" {
    before="$(tree_state)"
    touch "$BACKUP_DIR/fail_register"
    run_module mod_fqdn_apply
    [ "$status" -ne 0 ]
    [ "$(tree_state)" = "$before" ]
    mod_not_called "hostnamectl"
}

# --- cloud-init ---------------------------------------------------------------

@test "cloud-init zonder preserve_hostname: waarschuwing, geen kritieke fout" {
    mkdir -p "$TR/etc/cloud/cloud.cfg.d"
    printf 'users: [default]\n' >"$TR/etc/cloud/cloud.cfg"
    run_module mod_fqdn_apply
    [ "$status" -eq 0 ]
    run_module mod_fqdn_validate
    [ "$status" -eq 0 ]
    report_has cloud_init_preserves_hostname --fail
    printf 'preserve_hostname: true\n' >"$TR/etc/cloud/cloud.cfg.d/99-primous-test.cfg"
    : >"$REPORT_LOG"
    run_module mod_fqdn_validate
    report_has cloud_init_preserves_hostname --ok
}

# --- ontbrekende integraties (fail closed) ----------------------------------

@test "integratie: zonder herstelinterface (#10) not_implemented en geen wijzigingen" {
    before="$(tree_state)"
    MODULE_ENV=(DOUBLE_NO_BACKUP=1)
    run_module mod_fqdn_apply
    [ "$status" -eq 1 ]
    [[ "$output" == *"not_implemented"* ]]
    [ "$(tree_state)" = "$before" ]
    mod_not_called "hostnamectl"
}

@test "integratie: zonder configuratie-interface (#14) faalt preflight met not_implemented" {
    MODULE_ENV=(DOUBLE_NO_CONFIG=1)
    run_module mod_fqdn_preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"not_implemented"* ]]
}

@test "integratie: zonder rapportinterface (#11) faalt validate met not_implemented" {
    rm "$INST/lib/py/report.py"
    run_module mod_fqdn_validate
    [ "$status" -ne 0 ]
    [[ "$output" == *"not_implemented"* ]]
}

@test "testhaak: PRIMOUS_TEST_ROOT wordt bij uitvoering als root geweigerd" {
    if ((EUID != 0)); then
        skip "alleen als root te testen"
    fi
    sandbox_ready
    # shellcheck disable=SC2016  # het script wordt bewust in de subshell geëxpandeerd
    run /usr/bin/env -i PATH="$BIN" PRIMOUS_ROOT="$INST" PRIMOUS_TEST_ROOT="$TR" \
        CONFIG_TSV="$CONFIG_TSV" MOCK_LOG="$MOCK_LOG" MOCK_STATE="$MOCK_STATE" \
        "$BIN/bash" -c 'set -euo pipefail; source "$1"; source "$2"; mod_fqdn_preflight' _ \
        "$INST/tests/module_doubles.bash" "$INST/modules/fqdn.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *"PRIMOUS_TEST_ROOT"* ]]
}

@test "orchestrator: core_path (#7) bepaalt de doelmap, niet PRIMOUS_TEST_ROOT" {
    MODULE_ENV=(PRIMOUS_TEST_ROOT=/bestaat/niet DOUBLE_CORE_ROOT="$TR")
    run_module mod_fqdn_apply
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$TR/etc/hostname")" = "ws01" ]
    grep -qxF "$(printf '127.0.1.1\tws01.example.org ws01')" "$TR/etc/hosts"
}

@test "technische uitvoer is locale- en tijdzone-onafhankelijk" {
    RUN_OPTS=(--separate-stderr)
    run_module mod_fqdn_plan
    plan_c="$output"
    run_module mod_fqdn_drift
    drift_c="$output"
    MODULE_ENV=(LANG=nl_NL.UTF-8 LC_ALL=tr_TR.UTF-8 TZ=Asia/Tokyo LANGUAGE=nl)
    run_module mod_fqdn_plan
    [ "$output" = "$plan_c" ]
    run_module mod_fqdn_drift
    [ "$output" = "$drift_c" ]
}
