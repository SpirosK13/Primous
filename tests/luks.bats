#!/usr/bin/env bats
# Unittests voor modules/luks.sh (issue #20). cryptsetup, lsblk en findmnt zijn
# testdoubles (tests/mocks/luks/) op een gesimuleerd volume; er wordt nooit een echt
# blokapparaat of echte LUKS-header aangeraakt. Herstart en echte ontgrendeling worden in
# een VM getest (#25, zie docs/TESTING.md).
#
# SC2016: bewust letterlijke scripttekst. SC2030/SC2031: iedere test draait in een eigen
# subshell; exports gelden bewust alleen
# binnen die test.
# shellcheck disable=SC2016,SC2030,SC2031

load luks/helper

setup() { setup_luks; }

teardown() {
    if [[ -z "${BATS_TEST_COMPLETED:-}" ]]; then
        echo "--- aanroepen ---"
        cat "$T/calls.log"
        echo "--- log ---"
        cat "$PRIMOUS_TEST_LOG"
        echo "--- rapport ---"
        cat "$PRIMOUS_TEST_REPORT_LOG"
    fi
}

# --- Modulecontract ------------------------------------------------------------

@test "source definieert alleen functies en heeft geen uitvoer" {
    run /usr/bin/env PATH="$BIN" "$BIN/bash" -c '
        vars() { compgen -v | grep -vxE "before|after|_|BASH_.*|FUNCNAME|PIPESTATUS" | sort; }
        before="$(vars)"
        source "$1"
        after="$(vars)"
        [[ "$before" == "$after" ]] || { echo "nieuwe variabelen"; exit 1; }
        for f in describe requires preflight plan apply validate; do
            declare -F "mod_luks_$f" >/dev/null || { echo "ontbreekt: $f"; exit 1; }
        done' _ "$REPO/modules/luks.sh"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -s "$T/calls.log" ]
}

@test "describe en requires volgen het contract" {
    run_mod describe
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 1 ]
    run_mod requires
    [ "$output" = "cis" ]
}

# --- Geen verzoek / --yes ---------------------------------------------------------

@test "zonder verzoek blijft LUKS ongemoeid (geen cryptsetup-aanroep)" {
    export PRIMOUS_LUKS_CHANGE=0
    run_mod preflight plan apply validate
    [ "$status" -eq 0 ]
    [ ! -s "$T/calls.log" ]
    [[ "$output" == *"LUKS: ongemoeid (geen verzoek)"* ]]
    grep -qF '"niet gevraagd; LUKS ongemoeid"' "$PRIMOUS_TEST_REPORT_LOG"
}

@test "--yes zonder verzoek laat LUKS ongemoeid" {
    export PRIMOUS_LUKS_CHANGE=0 PRIMOUS_ASSUME_YES=1
    run_mod preflight apply
    [ "$status" -eq 0 ]
    [ ! -s "$T/calls.log" ]
}

@test "verzoek met --yes (automatisch) wordt geweigerd" {
    export PRIMOUS_ASSUME_YES=1
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"uitsluitend interactief"* ]]
    run_mod apply validate
    [ "$status" -ne 0 ]
    no_writes
}

@test "verzoek zonder terminal wordt geweigerd" {
    export PRIMOUS_INTERACTIVE=0
    run_mod preflight
    [ "$status" -ne 0 ]
    run_mod apply
    [ "$status" -ne 0 ]
    no_writes
}

# --- Geslaagde wijziging ----------------------------------------------------------

@test "LUKS2, cryptsetup 2.7: back-up, toevoegen, verifiëren, alleen oud slot verwijderen" {
    run_mod preflight plan apply validate
    [ "$status" -eq 0 ]
    grep -q '^apply=0$' "$PRIMOUS_TEST_RC_LOG"
    # Recovery-slot 1 behouden, nieuw slot 2, oud slot 0 weg.
    [ "$(active_slots)" = "1 2" ]
    slot_is 1 "$LK_REC"
    slot_is 2 "$LK_NEW"
    [ "$(cat "$S/gen/1")" = "0" ]
    # Volgorde: headerback-up vóór toevoegen, verificatie van slot 2 vóór verwijderen.
    local backup add verify kill
    backup="$(call_line luksHeaderBackup)"
    add="$(call_line 'luksAddKey --key-slot 0 --new-key-slot 2 --key-file /dev/fd/3 --new-keyfile /dev/fd/4')"
    verify="$(grep -nF 'open --test-passphrase --key-slot 2' "$T/calls.log" | tail -n 2 | head -n 1 | cut -d: -f1)"
    kill="$(call_line "luksKillSlot --key-file /dev/fd/3 $LK_DEV 0")"
    [ -n "$backup" ] && [ -n "$add" ] && [ -n "$verify" ] && [ -n "$kill" ]
    [ "$backup" -lt "$add" ] && [ "$add" -lt "$verify" ] && [ "$verify" -lt "$kill" ]
    refute called 'luksKillSlot --key-file /dev/fd/3 /dev/nvme0n1p3 1'
    grep -qF '"nieuw keyslot 2 actief, oud keyslot 0 verwijderd"' "$PRIMOUS_TEST_REPORT_LOG"
    [ "$(grep -c '^SECRET_REGISTERED$' "$PRIMOUS_TEST_LOG")" -eq 2 ]
    assert_secrets_hidden
}

@test "headerback-up: root-only map 0700, bestand 0400, UUID gecontroleerd, waarschuwing" {
    run_mod apply
    [ "$status" -eq 0 ]
    local dir="$PRIMOUS_STATE_DIR/luks-header"
    local file="$dir/luks-header-$LK_UUID-$PRIMOUS_RUN_ID.img"
    [ "$(stat -c %a "$dir")" = "700" ]
    [ "$(stat -c %a "$file")" = "400" ]
    [ "$(head -n 1 "$file")" = "NEP-LUKS-HEADER $LK_UUID" ]
    [[ "$output" == *"blijft met de OUDE passphrase bruikbaar"* ]]
    # Buiten de generieke back-ups van #10.
    [[ "$file" != *"/backups/"* ]]
}

@test "cryptsetup 2.4 (Ubuntu 22.04): luksAddKey zonder --new-key-slot" {
    printf '2.4.3\n' >"$S/version"
    run_mod apply validate
    [ "$status" -eq 0 ]
    called "luksAddKey --key-slot 2 --key-file /dev/fd/3 $LK_DEV /dev/fd/4"
    refute called '--new-key-slot'
    [ "$(active_slots)" = "1 2" ]
    slot_is 2 "$LK_NEW"
    assert_secrets_hidden
}

@test "cryptsetup 2.6: nieuwe syntaxis (vóór de keyslot-fix van 2.7)" {
    printf '2.6.1\n' >"$S/version"
    run_mod apply
    [ "$status" -eq 0 ]
    called '--new-key-slot 2'
    [ "$(active_slots)" = "1 2" ]
}

@test "oude passphrase in slot 1: alleen slot 1 wordt verwijderd" {
    set_slot 0 "$LK_REC"
    set_slot 1 "$LK_OLD"
    run_mod apply
    [ "$status" -eq 0 ]
    [ "$(active_slots)" = "0 2" ]
    slot_is 0 "$LK_REC"
}

@test "LUKS1 (tekstuele luksDump) wordt ondersteund" {
    printf 'LUKS1\n' >"$S/type"
    printf '2.4.3\n' >"$S/version"
    run_mod apply validate
    [ "$status" -eq 0 ]
    called "luksDump $LK_DEV"
    refute called '--dump-json-metadata'
    [ "$(active_slots)" = "1 2" ]
}

@test "LUKS direct onder / (zonder LVM) wordt herkend" {
    cp "$REPO/tests/luks/fixtures/lsblk-direct-luks.json" "$S/lsblk/dm_crypt-0.json"
    printf '/dev/mapper/dm_crypt-0[/@]\n' >"$S/findmnt_root"
    printf '/dev/vda3\n' >"$S/dev"
    run_mod apply
    [ "$status" -eq 0 ]
    called 'luksKillSlot --key-file /dev/fd/3 /dev/vda3 0'
}

@test "verkeerde oude passphrase en daarna de juiste: wijziging slaagt" {
    tty_input "fout-1" "$LK_OLD" "$LK_NEW" "$LK_NEW"
    run_mod apply
    [ "$status" -eq 0 ]
    [[ "$output" == *"past op geen enkel keyslot (poging 1 van 3)"* ]]
}

# --- Oude passphrase / ambiguïteit -------------------------------------------------

@test "drie keer een verkeerde oude passphrase: stoppen zonder schrijfactie" {
    tty_input "fout-1" "fout-2" "fout-3" "$LK_NEW" "$LK_NEW"
    run_mod apply validate
    [ "$status" -ne 0 ]
    grep -q '^apply=1$' "$PRIMOUS_TEST_RC_LOG"
    no_writes
    [ "$(active_slots)" = "0 1" ]
    grep -qF '"--fail"' "$PRIMOUS_TEST_REPORT_LOG"
}

@test "dezelfde passphrase in twee slots is ambigu: stoppen" {
    set_slot 1 "$LK_OLD"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"past op meerdere keyslots (0 1)"* ]]
    no_writes
}

@test "onverwachte cryptsetup-fout bij het testen: stoppen" {
    touch "$S/fail_test_1"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"onverwachte fout bij het testen van keyslot 1"* ]]
    no_writes
}

# --- Nieuwe passphrase --------------------------------------------------------------

@test "nieuwe passphrases komen niet overeen: stoppen zonder schrijfactie" {
    tty_input "$LK_OLD" "$LK_NEW" "anders"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"komen niet overeen"* ]]
    no_writes
}

@test "nieuwe passphrase met niet-ASCII-tekens wordt geweigerd (toetsenbordrisico)" {
    tty_input "$LK_OLD" "wachtwoord-é-ß" "wachtwoord-é-ß"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"afdrukbare ASCII"* ]]
    no_writes
}

@test "lege nieuwe passphrase wordt geweigerd" {
    tty_input "$LK_OLD" "" ""
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"lege passphrase"* ]]
    no_writes
}

@test "nieuwe passphrase gelijk aan de oude wordt geweigerd" {
    tty_input "$LK_OLD" "$LK_OLD" "$LK_OLD"
    run_mod apply
    [ "$status" -ne 0 ]
    no_writes
}

@test "nieuwe passphrase die al een ander slot opent (recovery) wordt geweigerd" {
    tty_input "$LK_OLD" "$LK_REC" "$LK_REC"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"opent al een bestaand keyslot"* ]]
    no_writes
}

# --- Vrije slots, tokens en identificatie -------------------------------------------

@test "LUKS1 met 8 actieve slots: geen vrij slot, stoppen in preflight" {
    printf 'LUKS1\n' >"$S/type"
    local i
    for i in 2 3 4 5 6 7; do set_slot "$i" "extra-$i"; done
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"geen vrij keyslot"* ]]
    run_mod apply
    [ "$status" -ne 0 ]
    no_writes
}

@test "LUKS2 met 32 actieve slots: stoppen" {
    local i
    for i in $(seq 2 31); do set_slot "$i" "extra-$i"; done
    printf '999999999\n' >"$S/keyslots_size"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"geen vrij keyslot"* ]]
}

@test "LUKS2 met een vol keyslotgebied: stoppen" {
    printf '516096\n' >"$S/keyslots_size"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"te weinig ruimte"* ]]
}

@test "LUKS2-token (systemd-tpm2) wordt geweigerd" {
    printf '{"0": {"type": "systemd-tpm2", "keyslots": ["1"]}}\n' >"$S/tokens"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"LUKS2-tokens (systemd-tpm2)"* ]]
    run_mod apply
    [ "$status" -ne 0 ]
    no_writes
}

@test "crypttab met tpm2-device wordt geweigerd" {
    printf 'dm_crypt-0 UUID=%s none luks,tpm2-device=auto\n' "$LK_UUID" >"$ROOT_DIR/etc/crypttab"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"tpm2-device"* ]]
}

@test "crypttab met keyscript wordt geweigerd" {
    printf 'dm_crypt-0 UUID=%s none luks,keyscript=decrypt_keyctl\n' "$LK_UUID" >"$ROOT_DIR/etc/crypttab"
    run_mod preflight
    [ "$status" -ne 0 ]
}

@test "crypttab met een andere UUID wordt geweigerd" {
    printf 'dm_crypt-0 UUID=99999999-2222-4333-8444-555555555555 none luks\n' >"$ROOT_DIR/etc/crypttab"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"verwijst niet naar de LUKS-UUID"* ]]
}

@test "crypttab zonder regel of met dubbele regel voor de UUID wordt geweigerd" {
    printf '# leeg\n' >"$ROOT_DIR/etc/crypttab"
    run_mod preflight
    [ "$status" -ne 0 ]
    printf 'dm_crypt-0 UUID=%s none luks\nanders /dev/disk/by-uuid/%s none luks\n' "$LK_UUID" "$LK_UUID" \
        >"$ROOT_DIR/etc/crypttab"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"meerdere regels"* ]]
}

@test "vertakte opslag onder / (twee PV's) is ambigu en wordt geweigerd" {
    cp "$REPO/tests/luks/fixtures/lsblk-two-pvs.json" "$S/lsblk/ubuntu--vg-ubuntu--lv.json"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"vertakt"* ]]
    run_mod apply
    [ "$status" -ne 0 ]
    no_writes
}

@test "onversleutelde root wordt geweigerd" {
    cp "$REPO/tests/luks/fixtures/lsblk-unencrypted.json" "$S/lsblk/ubuntu--vg-ubuntu--lv.json"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"niet op een versleuteld volume"* ]]
}

@test "meerdere dm-crypt-lagen worden geweigerd" {
    cp "$REPO/tests/luks/fixtures/lsblk-double-crypt.json" "$S/lsblk/ubuntu--vg-ubuntu--lv.json"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"meerdere dm-crypt-lagen"* ]]
}

@test "/boot op het versleutelde volume (geen aparte /boot) wordt geweigerd" {
    mv "$S/findmnt_boot" "$T/findmnt_boot.weg"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"/boot is geen aparte"* ]]
}

@test "versleutelde /boot wordt geweigerd" {
    cp "$REPO/tests/luks/fixtures/lsblk-lvm-on-luks.json" "$S/lsblk/nvme0n1p2.json"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"/boot is versleuteld"* ]]
}

@test "cryptsetup status noemt een ander apparaat: geweigerd" {
    printf '/dev/sdb1\n' >"$S/status_dev"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"ander onderliggend apparaat"* ]]
}

@test "losse LUKS-header (isLuks faalt op het apparaat): geweigerd" {
    touch "$S/detached_header"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"losse header"* ]]
}

@test "LUKS-UUID van cryptsetup wijkt af van lsblk: geweigerd" {
    printf '99999999-2222-4333-8444-555555555555\n' >"$S/uuid_reported"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"verschillen"* ]]
}

@test "te oude of onbekende cryptsetup-versie wordt geweigerd" {
    printf '2.3.7\n' >"$S/version"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"minimaal 2.4"* ]]
}

# --- Toetsenbord (#15) ---------------------------------------------------------------

@test "zonder toetsenbordcontrole van #15: geweigerd als not_implemented" {
    export PRIMOUS_TEST_KEYBOARD=absent
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"(#15) is nog niet beschikbaar (not_implemented)"* ]]
    run_mod apply
    [ "$status" -ne 0 ]
    no_writes
}

@test "toetsenbordindeling van initramfs wijkt af: geweigerd" {
    export PRIMOUS_TEST_KEYBOARD=fail
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"komt niet overeen"* ]]
}

# --- Headerback-up ------------------------------------------------------------------

@test "headerback-up mislukt: stoppen vóór iedere wijziging" {
    touch "$S/fail_luksHeaderBackup"
    run_mod apply
    [ "$status" -ne 0 ]
    refute called luksAddKey
    [ "$(active_slots)" = "0 1" ]
}

@test "onbruikbare headerback-up: stoppen vóór iedere wijziging" {
    touch "$S/backup_garbage"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"headerback-up is niet bruikbaar"* ]]
    refute called luksAddKey
}

@test "opgegeven back-upmap met te ruime rechten of als symlink wordt geweigerd" {
    mkdir -m 0755 "$T/extern"
    export PRIMOUS_LUKS_BACKUP_DIR="$T/extern"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"rechten 0700"* ]]
    chmod 0700 "$T/extern"
    ln -s "$T/extern" "$T/link"
    export PRIMOUS_LUKS_BACKUP_DIR="$T/link"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"symlink"* ]]
}

@test "opgegeven externe back-upmap (0700) wordt gebruikt" {
    mkdir -m 0700 "$T/extern"
    export PRIMOUS_LUKS_BACKUP_DIR="$T/extern"
    run_mod apply
    [ "$status" -eq 0 ]
    [ -f "$T/extern/luks-header-$LK_UUID-$PRIMOUS_RUN_ID.img" ]
    [ ! -e "$PRIMOUS_STATE_DIR/luks-header" ]
}

@test "niet-bestaande opgegeven back-upmap wordt geweigerd" {
    export PRIMOUS_LUKS_BACKUP_DIR="$T/bestaat-niet"
    run_mod preflight
    [ "$status" -ne 0 ]
}

@test "bestaande headerback-up wordt niet overschreven" {
    mkdir -m 0700 "$PRIMOUS_STATE_DIR/luks-header"
    printf 'oud\n' >"$PRIMOUS_STATE_DIR/luks-header/luks-header-$LK_UUID-$PRIMOUS_RUN_ID.img"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"bestaat al"* ]]
    refute called luksAddKey
}

# --- Foutinjectie tijdens de wijziging ----------------------------------------------

@test "toevoegen mislukt: oud slot ongewijzigd, niets verwijderd" {
    touch "$S/fail_luksAddKey"
    run_mod apply validate
    [ "$status" -ne 0 ]
    grep -q '^apply=1$' "$PRIMOUS_TEST_RC_LOG"
    refute called luksKillSlot
    [ "$(active_slots)" = "0 1" ]
    slot_is 0 "$LK_OLD"
}

@test "verificatie van het nieuwe slot mislukt: oud slot blijft, geen automatische terugdraai" {
    touch "$S/addkey_corrupt"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"NIET verwijderd"* ]]
    [[ "$output" == *"niets automatisch teruggedraaid"* ]]
    refute called luksKillSlot
    slot_is 0 "$LK_OLD"
    slot_is 1 "$LK_REC"
    # Het (onbruikbare) nieuwe slot wordt niet automatisch verwijderd.
    [ "$(active_slots)" = "0 1 2" ]
}

@test "een ander slot verandert onverwacht bij het toevoegen: niet verwijderen" {
    touch "$S/addkey_mutate"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"onverwacht gewijzigd"* ]]
    refute called luksKillSlot
    slot_is 0 "$LK_OLD"
}

@test "verwijderen van het oude slot mislukt: beide passphrases werken nog, fout gemeld" {
    touch "$S/fail_luksKillSlot"
    run_mod apply validate
    [ "$status" -ne 0 ]
    grep -q '^apply=1$' "$PRIMOUS_TEST_RC_LOG"
    [ "$(active_slots)" = "0 1 2" ]
    slot_is 0 "$LK_OLD"
    slot_is 2 "$LK_NEW"
    grep -qF '"gevraagde LUKS-wijziging niet (volledig) uitgevoerd"' "$PRIMOUS_TEST_REPORT_LOG"
}

# --- Rapport en terugval ---------------------------------------------------------------

@test "validate faalt als het rapport niet kan worden bijgewerkt" {
    export PRIMOUS_TEST_REPORT_RC=1 PRIMOUS_LUKS_CHANGE=0
    run_mod validate
    [ "$status" -ne 0 ]
}

@test "zonder lib/log.sh en report.py: terugval, geen secrets" {
    export PRIMOUS_TEST_NO_LOG_STUB=1
    mv "$T/primous/lib/py/report.py" "$T/report.weg"
    run_mod apply validate
    [ "$status" -eq 0 ]
    [[ "$output" == *"Controle luks.change (critical): ok"* ]]
    assert_secrets_hidden
}

@test "secrets nooit in argv, omgeving, log, rapport, uitvoer of headerback-up" {
    run_mod preflight plan apply validate
    [ "$status" -eq 0 ]
    assert_secrets_hidden
    # Passphrases gaan alleen via stdin (--key-file -) of /dev/fd/N.
    refute grep -E -- '--key-file [^-/]' "$T/calls.log"
}
