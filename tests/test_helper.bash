# shellcheck shell=bash
# Gedeelde opzet voor de unittests van bootstrap.sh.
#
# Elke test draait in een afgeschermde omgeving: PATH bevat alleen de
# nep-commando's uit tests/mocks en een kleine set echte hulpprogramma's.
# Echte apt-get, pro, usg en sudo kunnen dus nooit worden aangeroepen.

setup_sandbox() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SCRIPT="$ROOT/bootstrap.sh"

    BIN="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$BIN"
    local tool mock
    for tool in bash sed cat tr mktemp rm realpath dirname python3 stat cp touch find date chmod grep awk; do
        ln -s "$(command -v "$tool")" "$BIN/$tool"
    done
    for mock in "$ROOT"/tests/mocks/*; do
        ln -s "$mock" "$BIN/$(basename "$mock")"
    done

    export MOCK_LOG="$BATS_TEST_TMPDIR/calls.log"
    export MOCK_STATE="$BATS_TEST_TMPDIR/state"
    mkdir -p "$MOCK_STATE" "$BATS_TEST_TMPDIR/tmp"
    : >"$MOCK_LOG"

    export TMPDIR="$BATS_TEST_TMPDIR/tmp"
    export PRIMOUS_TEST_NO_SUDO=1
    export PRIMOUS_TEST_OS_RELEASE="$BATS_TEST_TMPDIR/os-release"
    export PRIMOUS_TEST_REBOOT_REQUIRED="$BATS_TEST_TMPDIR/reboot-required"
    export PRIMOUS_TEST_USG_DIR="$BATS_TEST_TMPDIR/usg"
    mkdir -p "$PRIMOUS_TEST_USG_DIR"

    # Uitgangssituatie zoals USG die achterlaat: base chains met policy accept.
    export PRIMOUS_TEST_NFT_DIR="$BATS_TEST_TMPDIR/etc"
    mkdir -p "$PRIMOUS_TEST_NFT_DIR"
    printf 'flush ruleset\ntable inet filter {}\ninclude "/etc/inet-filter.rules"\n' >"$PRIMOUS_TEST_NFT_DIR/nftables.conf"
    cat >"$PRIMOUS_TEST_NFT_DIR/inet-filter.rules" <<'RULES'
table inet filter {
	chain input {
		type filter hook input priority filter; policy accept;
		iif "lo" accept
	}
}
RULES
    cp "$PRIMOUS_TEST_NFT_DIR/inet-filter.rules" "$MOCK_STATE/ruleset"
    unset PRIMOUS_TEST_TTY
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$PRIMOUS_TEST_OS_RELEASE"
}

# Draait bootstrap.sh zonder terminal (stdin = /dev/null).
run_bootstrap() {
    run /usr/bin/env PATH="$BIN" "$SCRIPT" "$@" </dev/null
}

# Draait bootstrap.sh alsof er een terminal is; $1 is de invoer.
run_bootstrap_tty() {
    local input="$1"
    shift
    run /usr/bin/env PATH="$BIN" PRIMOUS_TEST_TTY=1 "$SCRIPT" "$@" <<<"$input"
}

pro_attached() { touch "$MOCK_STATE/attached"; }
usg_enabled() { touch "$MOCK_STATE/usg_enabled"; }

# Was deze exacte aanroep gedaan?
called() { grep -qxF -- "$1" "$MOCK_LOG"; }

# Is er een aanroep die met dit voorvoegsel begint?
called_prefix() { grep -qF -- "$1" <(cut -c1-"${#1}" "$MOCK_LOG"); }

# Komt aanroep $1 vóór aanroep $2?
called_before() {
    local a b
    a="$(grep -nxF -- "$1" "$MOCK_LOG" | head -1 | cut -d: -f1)"
    b="$(grep -nxF -- "$2" "$MOCK_LOG" | head -1 | cut -d: -f1)"
    [[ -n "$a" && -n "$b" && "$a" -lt "$b" ]]
}

# Mag niet aangeroepen zijn (in bats faalt '! cmd' een test niet, dit wel).
not_called_prefix() {
    if called_prefix "$1"; then
        echo "Onverwacht aangeroepen: $1" >&2
        return 1
    fi
}

# Tekst mag niet in een bestand voorkomen.
not_in_file() {
    if grep -qF -- "$1" "$2"; then
        echo "Onverwacht gevonden in $2: $1" >&2
        return 1
    fi
}

no_apt_calls() { not_called_prefix "apt-get"; }

show_calls() {
    echo "--- aanroepen ---"
    cat "$MOCK_LOG"
}
