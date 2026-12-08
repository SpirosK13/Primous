# shellcheck shell=bash disable=SC2034 # variabelen worden gebruikt in tests/*.bats
# Gedeelde opzet voor de unittests van bootstrap.sh en de modules.
#
# Elke test draait in een afgeschermde omgeving: PATH bevat alleen de
# nep-commando's uit tests/mocks en een kleine set echte hulpprogramma's.
# Echte apt-get, dpkg, pro, usg, nft, systemctl en sudo kunnen dus nooit worden
# aangeroepen. Alle systeempaden wijzen via PRIMOUS_TEST_ROOT naar een testmap
# (zie lib/core.sh, testhaken).

setup_sandbox() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SCRIPT="$ROOT/bootstrap.sh"

    BIN="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$BIN"
    local tool mock
    for tool in bash sed cat tr mktemp rm realpath dirname python3 stat cp touch find date chmod \
        grep awk od cut getent flock mkdir paste sleep env cmp; do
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

    # Testmap met markeringsbestand; niet schrijfbaar voor groep of anderen.
    export PRIMOUS_TEST_ROOT="$BATS_TEST_TMPDIR/root"
    mkdir -p "$PRIMOUS_TEST_ROOT"/etc "$PRIMOUS_TEST_ROOT"/var/lib/usg "$PRIMOUS_TEST_ROOT"/var/run
    chmod 755 "$PRIMOUS_TEST_ROOT"
    touch "$PRIMOUS_TEST_ROOT/.primous-test-root"
    ETC="$PRIMOUS_TEST_ROOT/etc"
    OS_RELEASE="$ETC/os-release"
    REBOOT_REQUIRED="$PRIMOUS_TEST_ROOT/var/run/reboot-required"
    USG_DIR="$PRIMOUS_TEST_ROOT/var/lib/usg"
    RUN_DIR="$PRIMOUS_TEST_ROOT/run/primous"

    # Uitgangssituatie zoals USG die achterlaat: base chains met policy accept.
    printf 'flush ruleset\ntable inet filter {}\ninclude "/etc/inet-filter.rules"\n' >"$ETC/nftables.conf"
    cat >"$ETC/inet-filter.rules" <<'RULES'
table inet filter {
	chain input {
		type filter hook input priority filter; policy accept;
		iif "lo" accept
	}
}
RULES
    cp "$ETC/inet-filter.rules" "$MOCK_STATE/ruleset"
    unset PRIMOUS_TEST_TTY SUDO_UID SUDO_USER
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$OS_RELEASE"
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

# Tokenbestand met veilige rechten (600, eigenaar: de uitvoerende gebruiker).
make_token() {
    local file="$BATS_TEST_TMPDIR/token"
    (umask 077 && printf '%s\n' "$1" >"$file")
    chmod 600 "$file"
    echo "$file"
}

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

# Inhoud van de testmap (zonder de lockmap), voor 'geen systeemwijzigingen'.
root_digest() {
    (cd "$PRIMOUS_TEST_ROOT" && find . -path ./run -prune -o -type f -print0 | sort -z | xargs -0 -r sha256sum)
}

# Geen enkele wijzigende aanroep en de testmap is ongewijzigd t.o.v. $1 (root_digest).
assert_no_changes() {
    no_apt_calls
    not_called_prefix "pro attach"
    not_called_prefix "pro enable"
    not_called_prefix "usg "
    not_called_prefix "nft -f"
    [ "$(root_digest)" = "$1" ]
}

# Kopie van de runtimebestanden met het netwerkbeleid uit tests/fixtures/network als
# policy/network (#17, #18 en #21 leveren dat beleid nog niet). Zet SCRIPT op de kopie
# en installeert de passwd-fixture in de testmap.
repo_with_network_policy() {
    local repo="$BATS_TEST_TMPDIR/repo"
    mkdir -p "$repo"
    cp -R "$ROOT/bootstrap.sh" "$ROOT/lib" "$ROOT/modules" "$ROOT/policy" "$ROOT/files" "$repo/"
    mkdir -p "$repo/policy/network"
    cp "$ROOT"/tests/fixtures/network/policy/*.json "$repo/policy/network/"
    cp "$ROOT/tests/fixtures/network/passwd" "$ETC/passwd"
    SCRIPT="$repo/bootstrap.sh"
    NETWORK_POLICY="$repo/policy/network"
}

show_calls() {
    echo "--- aanroepen ---"
    cat "$MOCK_LOG"
}
