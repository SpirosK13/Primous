# shellcheck shell=bash
# Gedeelde opzet voor tests/password.bats (issue #19).
#
# Iedere test draait in een afgeschermde omgeving onder $BATS_TEST_TMPDIR:
#   bin/      alleen de nep-chpasswd en een kleine set echte hulpprogramma's; het echte
#             chpasswd, passwd of usermod is dus nooit bereikbaar
#   root/     PRIMOUS_TEST_ROOT met fixtures voor /etc/passwd, /etc/shadow,
#             /etc/login.defs, PAM en /dev/tty
#   primous/  PRIMOUS_ROOT met de module (symlink) en een nep-lib/py/report.py
#   state/    gedrag en waarnemingen van de mock
# De gedeelde functies van #11 (log_*, report.py) zijn testdoubles onder tests/password/.
#
# SC2016: hashes als '$y$...' zijn bewust letterlijk. SC2154: $output zet bats via `run`.
# shellcheck disable=SC2016,SC2154

PW_SECRET='Kw4rtz-Vlinder!Zonneb100m'
PW_TODAY=20000

setup_password() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    BIN="$T/bin"
    ROOT_DIR="$T/root"
    STATE="$T/state"
    mkdir -p "$BIN" "$STATE" "$ROOT_DIR/etc/pam.d" "$ROOT_DIR/etc/security" "$ROOT_DIR/dev" \
        "$T/primous/lib/py" "$T/primous/modules"

    local tool
    for tool in bash env awk python3 cat tr grep head dirname sort; do
        ln -s "$(command -v "$tool")" "$BIN/$tool"
    done
    ln -s "$REPO/tests/mocks/password/chpasswd" "$BIN/chpasswd"
    ln -s "$REPO/modules/password.sh" "$T/primous/modules/password.sh"
    cp "$REPO/tests/password/report_stub.py" "$T/primous/lib/py/report.py"

    # Veiligheidsgrendel: binnen de sandbox moet chpasswd de mock zijn.
    [[ "$(PATH="$BIN" command -v chpasswd)" == "$BIN/chpasswd" ]]
    [[ -z "$(PATH="$BIN" command -v passwd || true)" ]]

    printf '%s\n' "$PW_TODAY" >"$STATE/today"
    : >"$T/calls.log"

    cat >"$ROOT_DIR/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/bash
daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin
svc:x:999:999:service:/var/lib/svc:/bin/bash
alice:x:1000:1000:Alice:/home/alice:/bin/bash
bob:x:1001:1001:Bob:/home/bob:/bin/bash
nologinuser:x:1002:1002::/home/nologinuser:/usr/sbin/nologin
EOF
    write_shadow_alice '$y$j9T$oud$hash' 19990 0 99999 7 '' ''
    printf 'UID_MIN 1000\nUID_MAX 60000\n' >"$ROOT_DIR/etc/login.defs"
    pam_hardened

    export PRIMOUS_TEST_ROOT="$ROOT_DIR"
    export PRIMOUS_ROOT="$T/primous"
    export PRIMOUS_TEST_TODAY="$PW_TODAY"
    export PRIMOUS_TEST_STUBS="$REPO/tests/password"
    export PRIMOUS_TEST_LOG="$T/primous.log"
    export PRIMOUS_TEST_REPORT_LOG="$T/report.log"
    export PRIMOUS_TEST_RC_LOG="$T/rc.log"
    export PRIMOUS_ORIG_USER=alice
    export PRIMOUS_ORIG_UID=1000
    export PRIMOUS_INTERACTIVE=0
    export PRIMOUS_ASSUME_YES=0
    export PRIMOUS_PASSWORD_CHANGE=0
    unset PRIMOUS_PASSWORD_FILE PRIMOUS_TEST_REPORT_RC PRIMOUS_TEST_NO_LOG_STUB
    : >"$PRIMOUS_TEST_LOG"
    : >"$PRIMOUS_TEST_REPORT_LOG"
    : >"$PRIMOUS_TEST_RC_LOG"
}

# Shadow-regel van alice: hash lastchg min max warn inactive expire. Andere accounts
# blijven gelijk, zodat tests kunnen aantonen dat ze ongewijzigd zijn.
write_shadow_alice() {
    {
        printf 'root:$y$j9T$root$hash:19000:0:99999:7:::\n'
        printf 'daemon:*:19000:0:99999:7:::\n'
        printf 'svc:$y$j9T$svc$hash:19000:0:99999:7:::\n'
        printf 'alice:%s:%s:%s:%s:%s:%s:%s:\n' "$@"
        printf 'bob:$y$j9T$bob$hash:19000:0:99999:7:::\n'
        printf 'nologinuser:$y$j9T$nl$hash:19000:0:99999:7:::\n'
    } >"$ROOT_DIR/etc/shadow"
}

# PAM zoals na de USG-fix (CIS 5.3.3.2.8 en 5.3.3.3.2): enforce_for_root actief.
pam_hardened() {
    printf '@include common-password\n' >"$ROOT_DIR/etc/pam.d/chpasswd"
    cat >"$ROOT_DIR/etc/pam.d/common-password" <<'EOF'
# Fixture: password-stack na usg fix
password	requisite	pam_pwquality.so retry=3
password	requisite	pam_pwhistory.so remember=24 enforce_for_root try_first_pass use_authtok
password	[success=1 default=ignore]	pam_unix.so obscure use_authtok try_first_pass yescrypt
password	requisite	pam_deny.so
password	required	pam_permit.so
EOF
    printf 'minlen = 14\nminclass = 4\nenforcing = 1\nenforce_for_root\n' \
        >"$ROOT_DIR/etc/security/pwquality.conf"
}

# Interactieve invoer: regels voor /dev/tty (nieuw, herhaling, ...).
tty_input() {
    printf '%s\n' "$@" >"$ROOT_DIR/dev/tty"
    export PRIMOUS_INTERACTIVE=1
}

# Beveiligd wachtwoordbestand onder een root-map met 0700.
make_password_file() {
    local dir="$T/secret"
    mkdir -p "$dir"
    chmod 0700 "$dir"
    printf '%s\n' "${1:-$PW_SECRET}" >"$dir/pw"
    chmod "${2:-0600}" "$dir/pw"
    export PRIMOUS_PASSWORD_FILE="$dir/pw"
}

run_mod() {
    run /usr/bin/env PATH="$BIN" "$BIN/bash" "$REPO/tests/password/driver.bash" "$@" </dev/null
}

shadow_line() { grep "^$1:" "$ROOT_DIR/etc/shadow"; }
chpasswd_called() { grep -q '^chpasswd' "$T/calls.log"; }

# In bats laat '! cmd' een test niet falen; deze helpers wel.
chpasswd_not_called() {
    if chpasswd_called; then
        echo "chpasswd onverwacht aangeroepen" >&2
        return 1
    fi
}
refute() {
    if "$@"; then
        echo "Onverwacht geslaagd: $*" >&2
        return 1
    fi
}

# Het testsecret mag nergens buiten de stdin van de mock voorkomen.
assert_secret_hidden() {
    local f
    for f in "$T/calls.log" "$PRIMOUS_TEST_LOG" "$PRIMOUS_TEST_REPORT_LOG" \
        "$STATE/chpasswd.env" "$STATE/chpasswd.parent_cmdline" "$STATE/chpasswd.self_cmdline" \
        "$ROOT_DIR/etc/shadow"; do
        if [[ -f "$f" ]] && grep -qF -- "$PW_SECRET" "$f"; then
            echo "Secret gevonden in $f" >&2
            return 1
        fi
    done
    if [[ "$output" == *"$PW_SECRET"* ]]; then
        echo "Secret gevonden in de uitvoer" >&2
        return 1
    fi
}

report_has() { grep -F -- "$1" "$PRIMOUS_TEST_REPORT_LOG" | grep -qF -- "$2"; }
