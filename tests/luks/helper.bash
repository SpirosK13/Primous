# shellcheck shell=bash
# Gedeelde opzet voor tests/luks.bats (issue #20).
#
# Iedere test draait in een afgeschermde omgeving onder $BATS_TEST_TMPDIR:
#   bin/      alleen nep-cryptsetup, nep-lsblk en nep-findmnt (tests/mocks/luks/) en een
#             kleine set echte hulpprogramma's; echte blokapparaten zijn onbereikbaar
#   root/     PRIMOUS_TEST_ROOT met /etc/crypttab, /dev/tty en de statusmap
#   primous/  PRIMOUS_ROOT met de module (symlink) en een nep-lib/py/report.py
#   state/    gedrag en waarnemingen van de mocks (state/luks/)
# De gedeelde functies van #11 en de toetsenbordcontrole van #15 zijn testdoubles onder
# tests/luks/.
#
# SC2154: $output zet bats via `run`.
# shellcheck disable=SC2154

LK_OLD='oud-Wachtwoord-2024'
LK_NEW='Nieuw-Passphrase-2026!'
LK_REC='herstel-sleutel-1234'
LK_UUID='0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0'
LK_DEV='/dev/nvme0n1p3'

setup_luks() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    BIN="$T/bin"
    ROOT_DIR="$T/root"
    S="$T/state/luks"
    mkdir -p "$BIN" "$S/slots" "$S/gen" "$S/lsblk" "$ROOT_DIR/etc" "$ROOT_DIR/dev" \
        "$ROOT_DIR/var/lib/primous" "$T/primous/lib/py" "$T/primous/modules"

    local tool mock
    for tool in bash env awk python3 cat head grep dirname sort mkdir stat chmod mv ls; do
        ln -s "$(command -v "$tool")" "$BIN/$tool"
    done
    for mock in cryptsetup lsblk findmnt; do
        ln -s "$REPO/tests/mocks/luks/$mock" "$BIN/$mock"
    done
    ln -s "$REPO/modules/luks.sh" "$T/primous/modules/luks.sh"
    cp "$REPO/tests/luks/report_stub.py" "$T/primous/lib/py/report.py"

    # Veiligheidsgrendel: binnen de sandbox moeten dit de mocks zijn.
    for mock in cryptsetup lsblk findmnt; do
        [[ "$(PATH="$BIN" command -v "$mock")" == "$BIN/$mock" ]]
    done
    [[ -z "$(PATH="$BIN" command -v systemd-cryptenroll || true)" ]]

    : >"$T/calls.log"
    : >"$T/state/cryptsetup.env"
    printf '2.7.0\n' >"$S/version"
    printf 'LUKS2\n' >"$S/type"
    printf '%s\n' "$LK_DEV" >"$S/dev"
    printf '%s\n' "$LK_UUID" >"$S/uuid"
    printf 'dm_crypt-0\n' >"$S/map"
    printf '16744448\n' >"$S/keyslots_size"
    printf '258048\n' >"$S/area_size"
    printf '{}\n' >"$S/tokens"
    set_slot 0 "$LK_OLD"
    set_slot 1 "$LK_REC"
    printf '/dev/mapper/ubuntu--vg-ubuntu--lv\n' >"$S/findmnt_root"
    printf '/dev/nvme0n1p2\n' >"$S/findmnt_boot"
    cp "$REPO/tests/luks/fixtures/lsblk-lvm-on-luks.json" "$S/lsblk/ubuntu--vg-ubuntu--lv.json"
    cp "$REPO/tests/luks/fixtures/lsblk-boot.json" "$S/lsblk/nvme0n1p2.json"
    printf '# <target name> <source device> <key file> <options>\ndm_crypt-0 UUID=%s none luks,discard\n' \
        "$LK_UUID" >"$ROOT_DIR/etc/crypttab"

    export PRIMOUS_TEST_ROOT="$ROOT_DIR"
    export PRIMOUS_ROOT="$T/primous"
    export PRIMOUS_STATE_DIR="$ROOT_DIR/var/lib/primous"
    export PRIMOUS_RUN_ID="20261208T120000Z-0a1b2c3d"
    export PRIMOUS_TEST_STUBS="$REPO/tests/luks"
    export PRIMOUS_TEST_LOG="$T/primous.log"
    export PRIMOUS_TEST_REPORT_LOG="$T/report.log"
    export PRIMOUS_TEST_RC_LOG="$T/rc.log"
    export PRIMOUS_INTERACTIVE=1
    export PRIMOUS_ASSUME_YES=0
    export PRIMOUS_LUKS_CHANGE=1
    unset PRIMOUS_LUKS_BACKUP_DIR PRIMOUS_TEST_REPORT_RC PRIMOUS_TEST_NO_LOG_STUB PRIMOUS_TEST_KEYBOARD
    : >"$PRIMOUS_TEST_LOG"
    : >"$PRIMOUS_TEST_REPORT_LOG"
    : >"$PRIMOUS_TEST_RC_LOG"
    tty_input "$LK_OLD" "$LK_NEW" "$LK_NEW"
}

set_slot() {
    printf '%s' "$2" >"$S/slots/$1"
    printf '0\n' >"$S/gen/$1"
}

# Invoer voor /dev/tty: huidige, nieuwe en herhaalde passphrase (of meer regels).
tty_input() {
    printf '%s\n' "$@" >"$ROOT_DIR/dev/tty"
}

run_mod() {
    run /usr/bin/env PATH="$BIN" "$BIN/bash" "$REPO/tests/luks/driver.bash" "$@" </dev/null
}

called() { grep -qF -- "$1" "$T/calls.log"; }
no_writes() {
    local action
    for action in luksAddKey luksKillSlot luksHeaderBackup luksRemoveKey luksChangeKey; do
        if grep -q "^cryptsetup.* $action" "$T/calls.log"; then
            echo "Onverwacht: $action" >&2
            return 1
        fi
    done
}
refute() {
    if "$@"; then
        echo "Onverwacht geslaagd: $*" >&2
        return 1
    fi
}
active_slots() {
    local f out=()
    for f in "$S"/slots/*; do
        [[ -e "$f" ]] && out+=("${f##*/}")
    done
    echo "${out[*]}"
}
slot_is() { [[ -f "$S/slots/$1" && "$(cat "$S/slots/$1")" == "$2" ]]; }

# Positie van de eerste aanroep die $1 bevat.
call_line() { grep -nF -- "$1" "$T/calls.log" | head -n 1 | cut -d: -f1; }

# Geen enkele testpassphrase buiten de staat van de mock.
assert_secrets_hidden() {
    local secret f
    for secret in "$LK_OLD" "$LK_NEW" "$LK_REC"; do
        for f in "$T/calls.log" "$T/state/cryptsetup.env" "$PRIMOUS_TEST_LOG" "$PRIMOUS_TEST_REPORT_LOG"; do
            if grep -qF -- "$secret" "$f"; then
                echo "Secret gevonden in $f" >&2
                return 1
            fi
        done
        if [[ "$output" == *"$secret"* ]]; then
            echo "Secret gevonden in de uitvoer" >&2
            return 1
        fi
        if grep -rqF -- "$secret" "$PRIMOUS_STATE_DIR"; then
            echo "Secret gevonden in de statusmap (headerback-up)" >&2
            return 1
        fi
    done
}
