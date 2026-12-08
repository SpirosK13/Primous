# shellcheck shell=bash
# Gedeelde opzet voor moduletests (issues #15 en #16).
#
# Iedere test krijgt een zandbak met:
#   $INST  kopie van de installatie (PRIMOUS_ROOT): de module, haar Python-helper
#          en een testdubbel voor lib/py/report.py (#11);
#   $TR    testdoelmap (PRIMOUS_TEST_ROOT) in plaats van /;
#   $BIN   PATH met alleen nep-commando's uit tests/mocks en een kleine set echte
#          hulpprogramma's. Echte systeemcommando's (locale-gen, hostnamectl, ...)
#          kunnen dus nooit worden aangeroepen.
#
# Modules weigeren PRIMOUS_TEST_ROOT bij uitvoering als root. Draait de testsuite als
# root (bijv. in een container), dan voert run_module de module uit als 'nobody'
# (setpriv) in een zandbak onder /tmp; in CI (gewone gebruiker) direct.

setup_module_sandbox() {
    local module="$1" helper="$2" tool mock name
    umask 022
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    if ((EUID == 0)); then
        SB="$(mktemp -d /tmp/primous-modtest.XXXXXX)"
        chmod 0755 "$SB"
        RUN_AS=(setpriv --reuid 65534 --regid 65534 --clear-groups --)
    else
        SB="$BATS_TEST_TMPDIR/sb"
        mkdir -p "$SB"
        RUN_AS=()
    fi
    INST="$SB/inst"
    TR="$SB/root"
    BIN="$SB/bin"
    mkdir -p "$INST/modules" "$INST/lib/py" "$INST/tests" "$TR" "$BIN" "$SB/state" "$SB/backup" "$SB/tmp"
    cp "$REPO/modules/$module.sh" "$INST/modules/"
    cp "$REPO/lib/py/$helper" "$INST/lib/py/"
    cp "$REPO/tests/fixtures/report_double.py" "$INST/lib/py/report.py"
    cp "$REPO/tests/module_doubles.bash" "$INST/tests/"
    for tool in bash python3 env grep date cat mkdir mv cp rm ln readlink dirname basename \
        chmod stat sort tr cut head tail sed touch wc mktemp; do
        ln -s "$(PATH=/usr/local/bin:/usr/bin:/bin command -v "$tool")" "$BIN/$tool"
    done
    for mock in "$REPO"/tests/mocks/*; do
        name="${mock##*/}"
        # getent-hosts heet getent alleen in de zandbak (zie de kop van die mock).
        [[ "$name" == getent-hosts ]] && name=getent
        cp "$mock" "$BIN/$name"
        chmod 0755 "$BIN/$name"
    done
    MOCK_LOG="$SB/calls.log"
    MOCK_STATE="$SB/state"
    REPORT_LOG="$SB/report.log"
    CONFIG_TSV="$SB/config.tsv"
    BACKUP_DIR="$SB/backup"
    : >"$MOCK_LOG"
    : >"$REPORT_LOG"
    : >"$CONFIG_TSV"
    MODULE_ID="$module"
    MODULE_ENV=()
    RUN_OPTS=()
}

# Na het vullen van $TR en de toestand: eigendom naar 'nobody' als we root zijn.
sandbox_ready() {
    if ((EUID == 0)); then
        chown -R 65534:65534 "$SB"
    fi
}

teardown_module_sandbox() {
    if [[ -n "${SB:-}" && "$SB" == /tmp/primous-modtest.* ]]; then
        rm -rf -- "$SB"
    fi
}

# Zet een configuratiewaarde voor de config_get-dubbel.
set_config() {
    local key="$1" value="$2" tmp="$CONFIG_TSV.tmp"
    grep -v -- "^$key"$'\t' "$CONFIG_TSV" >"$tmp" || true
    printf '%s\t%s\n' "$key" "$value" >>"$tmp"
    mv "$tmp" "$CONFIG_TSV"
}

# run_module FUNCTIE [ARG...]: laadt de dubbels en de module in een schone bash en
# roept de functie aan met set -euo pipefail. Extra omgeving via MODULE_ENV=(K=V ...).
run_module() {
    sandbox_ready
    # shellcheck disable=SC2016  # het script wordt bewust in de subshell geëxpandeerd
    run "${RUN_OPTS[@]}" "${RUN_AS[@]}" /usr/bin/env -i PATH="$BIN" HOME="$SB" TMPDIR="$SB/tmp" \
        PRIMOUS_ROOT="$INST" PRIMOUS_TEST_ROOT="$TR" MOCK_ROOT="$TR" PRIMOUS_RUN_ID="20261208T000000Z-0badc0de" \
        MOCK_LOG="$MOCK_LOG" MOCK_STATE="$MOCK_STATE" REPORT_LOG="$REPORT_LOG" \
        CONFIG_TSV="$CONFIG_TSV" BACKUP_DIR="$BACKUP_DIR" "${MODULE_ENV[@]}" \
        "$BIN/bash" -c 'set -euo pipefail; source "$1"; source "$2"; shift 2; "$@"' _ \
        "$INST/tests/module_doubles.bash" "$INST/modules/$MODULE_ID.sh" "$@"
}

# Was er een aanroep met dit voorvoegsel?
mod_called() { grep -qF -- "$1" "$MOCK_LOG"; }

mod_not_called() {
    if grep -qF -- "$1" "$MOCK_LOG"; then
        echo "Onverwacht aangeroepen: $1" >&2
        return 1
    fi
}

# Is er een rapportcontrole met deze ID en uitkomst (--ok/--fail)?
report_has() {
    local id="$1" outcome="$2"
    python3 -I -c '
import json, sys
ident, outcome, path = sys.argv[1:4]
for line in open(path, encoding="utf-8"):
    argv = json.loads(line)["argv"]
    if argv[:1] == ["check"] and "--id" in argv and argv[argv.index("--id") + 1] == ident and outcome in argv:
        sys.exit(0)
sys.exit(1)' "$id" "$outcome" "$REPORT_LOG"
}

# Hash van alle bestanden en symlinks onder $TR (voor hersteltests).
tree_state() {
    (
        cd "$TR" || exit 1
        find . \( -type f -o -type l \) -print0 | sort -z | while IFS= read -r -d '' f; do
            if [[ -L "$f" ]]; then
                printf 'L %s -> %s\n' "$f" "$(readlink -- "$f")"
            else
                printf 'F %s %s %s\n' "$f" "$(stat -c %a -- "$f")" "$(sha256sum <"$f" | cut -d' ' -f1)"
            fi
        done
    )
}
