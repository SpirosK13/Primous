#!/usr/bin/env bats
# Unittests voor modules/password.sh (issue #19). Alle systeemcommando's en gedeelde
# functies zijn testdoubles (tests/mocks/password/, tests/password/); er wordt nooit een
# echt wachtwoord gewijzigd. De PAM-afdwinging zelf wordt in een VM getest (#25, zie
# docs/TESTING.md).
#
# SC2016: hashes als '$y$...' zijn bewust letterlijk. SC2030/SC2031: iedere test draait
# in een eigen subshell; exports gelden bewust alleen binnen die test.
# shellcheck disable=SC2016,SC2030,SC2031

load password/helper

setup() { setup_password; }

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
            declare -F "mod_password_$f" >/dev/null || { echo "ontbreekt: $f"; exit 1; }
        done' _ "$REPO/modules/password.sh"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    chpasswd_not_called
}

@test "describe en requires volgen het contract" {
    run_mod describe
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 1 ]
    run_mod requires
    [ "$status" -eq 0 ]
    [ "$output" = "cis" ]
}

# --- Geldig wachtwoord: behouden --------------------------------------------------

@test "geldig wachtwoord zonder verzoek blijft behouden (geen rotatie)" {
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod preflight plan apply validate
    [ "$status" -eq 0 ]
    chpasswd_not_called
    [[ "$output" == *"ongewijzigd (geldig wachtwoord blijft behouden)"* ]]
    grep -q '^apply=0$' "$PRIMOUS_TEST_RC_LOG"
    grep -q '^validate=0$' "$PRIMOUS_TEST_RC_LOG"
    shadow_line alice | grep -qF ':$y$j9T$oud$hash:19990:'
    report_has '"status"' '"--ok"'
    refute grep -qF '"change"' "$PRIMOUS_TEST_REPORT_LOG"
}

@test "tweede run met een geldig wachtwoord wijzigt opnieuw niets" {
    write_shadow_alice '$y$j9T$nieuw$hash' "$PW_TODAY" 0 365 7 45 ''
    run_mod apply validate
    [ "$status" -eq 0 ]
    chpasswd_not_called
}

# --- Expliciet verzoek -----------------------------------------------------------

@test "op verzoek: interactief verborgen met bevestiging via chpasswd en PAM" {
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod preflight plan apply validate
    [ "$status" -eq 0 ]
    grep -q '^apply=0$' "$PRIMOUS_TEST_RC_LOG"
    # chpasswd zonder opties (dus via PAM), precies één keer, één regel op stdin.
    [ "$(cat "$T/calls.log")" = "chpasswd" ]
    [ "$(cat "$STATE/chpasswd.stdin")" = "alice:$PW_SECRET" ]
    shadow_line alice | grep -qF ':$y$j9T$testdouble$hash:20000:'
    grep -q '^SECRET_REGISTERED$' "$PRIMOUS_TEST_LOG"
    report_has '"change"' '"--ok"'
    report_has '"pam_enforce_for_root"' '"critical"'
    [[ "$output" == *"verborgen invoer met bevestiging"* ]]
    assert_secret_hidden
}

@test "omgeving van chpasswd is minimaal en bevat geen secret" {
    export PRIMOUS_PASSWORD_CHANGE=1
    export SOME_OTHER_VAR=lek
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -eq 0 ]
    refute grep -q 'SOME_OTHER_VAR' "$STATE/chpasswd.env"
    refute grep -q 'PRIMOUS_' "$STATE/chpasswd.env"
    grep -qx 'LC_ALL=C' "$STATE/chpasswd.env"
    assert_secret_hidden
}

@test "andere accounts (root, bob, systeemaccounts) blijven ongewijzigd" {
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    grep -v '^alice:' "$ROOT_DIR/etc/shadow" >"$T/others.before"
    run_mod apply
    [ "$status" -eq 0 ]
    grep -v '^alice:' "$ROOT_DIR/etc/shadow" >"$T/others.after"
    cmp "$T/others.before" "$T/others.after"
    [ "$(grep -c . "$STATE/chpasswd.stdin")" -eq 1 ]
}

@test "bevestiging wijkt af: drie pogingen, daarna stoppen zonder wijziging" {
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "anders1" "$PW_SECRET" "anders2" "$PW_SECRET" "anders3"
    run_mod apply
    [ "$status" -ne 0 ]
    chpasswd_not_called
    [[ "$output" == *"wachtwoorden komen niet overeen (poging 3 van 3)"* ]]
    shadow_line alice | grep -qF ':$y$j9T$oud$hash:19990:'
    assert_secret_hidden
}

@test "lege invoer wordt geweigerd; tweede poging slaagt" {
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "" "" "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -eq 0 ]
    [[ "$output" == *"leeg wachtwoord (poging 1 van 3)"* ]]
    [ "$(cat "$STATE/chpasswd.stdin")" = "alice:$PW_SECRET" ]
}

@test "verzoek zonder terminal en zonder wachtwoordbestand: preflight en apply stoppen" {
    export PRIMOUS_PASSWORD_CHANGE=1
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"geen veilige invoer"* ]]
    run_mod apply validate
    [ "$status" -ne 0 ]
    grep -q '^apply=1$' "$PRIMOUS_TEST_RC_LOG"
    report_has '"change"' '"--fail"'
    chpasswd_not_called
}

@test "--yes met terminal vraagt nooit interactief; zonder bestand stoppen" {
    export PRIMOUS_PASSWORD_CHANGE=1 PRIMOUS_ASSUME_YES=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" != *"Nieuw wachtwoord voor"* ]]
    chpasswd_not_called
}

# --- Verlopen wachtwoord ------------------------------------------------------------

@test "verplichte wijziging (lastchg 0) zonder verzoek: interactief wijzigen" {
    write_shadow_alice '$y$j9T$oud$hash' 0 0 99999 7 '' ''
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod plan apply validate
    [ "$status" -eq 0 ]
    [[ "$output" == *"wijzigen omdat het verlopen is"* ]]
    shadow_line alice | grep -qF ':20000:'
    report_has '"change"' '"--ok"'
}

@test "verlopen door maximale leeftijd wordt herkend en gewijzigd" {
    write_shadow_alice '$y$j9T$oud$hash' 19600 0 365 7 45 ''
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod preflight apply
    [ "$status" -eq 0 ]
    [[ "$output" == *"expired (verlopen (400 dagen oud, maximum 365))"* ]]
    chpasswd_called
}

@test "verlopen en inactiviteitsperiode voorbij wordt als inactive herkend" {
    write_shadow_alice '$y$j9T$oud$hash' 19500 0 365 7 45 ''
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"inactive"* ]]
}

@test "verlopen zonder veilige invoer: preflight stopt, apply stopt fail-closed" {
    write_shadow_alice '$y$j9T$oud$hash' 0 0 99999 7 '' ''
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"verplicht"* ]]
    run_mod apply validate
    [ "$status" -ne 0 ]
    grep -q '^apply=1$' "$PRIMOUS_TEST_RC_LOG"
    report_has '"status"' '"--fail"'
    chpasswd_not_called
}

@test "precies op de maximale leeftijd is nog geldig (pam_unix: strikt groter)" {
    write_shadow_alice '$y$j9T$oud$hash' 19635 0 365 7 45 ''
    run_mod apply
    [ "$status" -eq 0 ]
    chpasswd_not_called
}

# --- USG-wachtwoordveroudering ----------------------------------------------------

@test "USG-veroudering: oud wachtwoord zonder maximum geeft waarschuwing, geen besluit" {
    write_shadow_alice '$y$j9T$oud$hash' 19600 0 99999 7 '' ''
    run_mod preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"na de USG-veroudering (max 365) is het direct verlopen"* ]]
    [[ "$output" == *"Zonder veilige invoer stopt de module na de hardening"* ]]
    chpasswd_not_called
}

@test "USG-veroudering: ouder dan 410 dagen meldt blokkade door inactiviteit" {
    write_shadow_alice '$y$j9T$oud$hash' 19500 0 99999 7 '' ''
    run_mod preflight
    [ "$status" -eq 0 ]
    [[ "$output" == *"verlopen en wachtwoordlogin geblokkeerd"* ]]
}

# --- Gebruiker identificeren -------------------------------------------------------

@test "root als oorspronkelijke gebruiker wordt op verzoek geweigerd" {
    export PRIMOUS_ORIG_USER=root PRIMOUS_ORIG_UID=0 PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"root wordt nooit gewijzigd"* ]]
    run_mod apply
    [ "$status" -ne 0 ]
    chpasswd_not_called
}

@test "root zonder verzoek: overslaan met waarschuwing, geen fout" {
    export PRIMOUS_ORIG_USER=root PRIMOUS_ORIG_UID=0
    run_mod preflight apply validate
    [ "$status" -eq 0 ]
    [[ "$output" == *"Wachtwoordstatus niet bepaald"* ]]
    report_has '"user"' '"warning"'
    chpasswd_not_called
}

@test "systeemaccount (UID onder UID_MIN) wordt geweigerd" {
    export PRIMOUS_ORIG_USER=svc PRIMOUS_ORIG_UID=999 PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"systeemaccount"* ]]
    chpasswd_not_called
}

@test "account zonder loginshell wordt geweigerd" {
    export PRIMOUS_ORIG_USER=nologinuser PRIMOUS_ORIG_UID=1002 PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"geen loginshell"* ]]
    chpasswd_not_called
}

@test "ontbrekende runtimecontext wordt op verzoek geweigerd" {
    unset PRIMOUS_ORIG_USER PRIMOUS_ORIG_UID
    export PRIMOUS_PASSWORD_CHANGE=1
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"oorspronkelijke gebruiker onbekend"* ]]
}

@test "niet-lokale gebruiker (niet in /etc/passwd) wordt geweigerd" {
    export PRIMOUS_ORIG_USER=ldapuser PRIMOUS_ORIG_UID=5000 PRIMOUS_PASSWORD_CHANGE=1
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"geen lokale gebruiker"* ]]
}

@test "naam en UID die niet bij elkaar horen worden geweigerd" {
    export PRIMOUS_ORIG_USER=alice PRIMOUS_ORIG_UID=1001 PRIMOUS_PASSWORD_CHANGE=1
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"horen niet bij elkaar"* ]]
}

@test "dubbele naam in /etc/passwd is ambigu en wordt geweigerd" {
    printf 'alice:x:1003:1003::/home/alice2:/bin/bash\n' >>"$ROOT_DIR/etc/passwd"
    export PRIMOUS_PASSWORD_CHANGE=1
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"niet eenduidig"* ]]
}

@test "gedeelde UID in /etc/passwd is ambigu en wordt geweigerd" {
    printf 'alias:x:1000:1000::/home/alice:/bin/bash\n' >>"$ROOT_DIR/etc/passwd"
    export PRIMOUS_PASSWORD_CHANGE=1
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"niet eenduidig"* ]]
}

@test "ongeldige gebruikersnaam wordt geweigerd zonder awk-interpretatie" {
    export PRIMOUS_ORIG_USER='alice\nroot' PRIMOUS_PASSWORD_CHANGE=1
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"ongeldige gebruikersnaam"* ]]
}

@test "vergrendeld account wordt op verzoek niet ontgrendeld" {
    write_shadow_alice '!$y$j9T$oud$hash' 19990 0 99999 7 '' ''
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"locked"* ]]
    run_mod apply
    [ "$status" -ne 0 ]
    chpasswd_not_called
}

@test "verlopen account (veld 8) wordt niet gewijzigd" {
    write_shadow_alice '$y$j9T$oud$hash' 19990 0 99999 7 '' 19999
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"account_expired"* ]]
    chpasswd_not_called
}

# --- PAM-beleid ---------------------------------------------------------------

@test "PAM zonder enforce_for_root voor pwquality: fail closed, geen wijziging" {
    printf 'minlen = 14\nenforcing = 1\n' >"$ROOT_DIR/etc/security/pwquality.conf"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply validate
    [ "$status" -ne 0 ]
    grep -q '^apply=1$' "$PRIMOUS_TEST_RC_LOG"
    [[ "$output" == *"enforce_for_root ontbreekt voor pam_pwquality"* ]]
    report_has '"pam_enforce_for_root"' '"--fail"'
    chpasswd_not_called
}

@test "enforce_for_root als moduleargument van pam_pwquality telt ook" {
    printf 'minlen = 14\n' >"$ROOT_DIR/etc/security/pwquality.conf"
    sed -i 's/pam_pwquality.so retry=3/pam_pwquality.so retry=3 enforce_for_root/' \
        "$ROOT_DIR/etc/pam.d/common-password"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -eq 0 ]
    chpasswd_called
}

@test "uitgecommentarieerde enforce_for_root telt niet" {
    printf 'minlen = 14\n# enforce_for_root\n' >"$ROOT_DIR/etc/security/pwquality.conf"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -ne 0 ]
    chpasswd_not_called
}

@test "enforce_for_root in pwquality.conf.d telt" {
    printf 'minlen = 14\n' >"$ROOT_DIR/etc/security/pwquality.conf"
    mkdir -p "$ROOT_DIR/etc/security/pwquality.conf.d"
    printf 'enforce_for_root\n' >"$ROOT_DIR/etc/security/pwquality.conf.d/50-cis.conf"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -eq 0 ]
}

@test "pwquality enforcing=0 (alleen waarschuwen) wordt geweigerd" {
    printf 'enforce_for_root\nenforcing = 0\n' >"$ROOT_DIR/etc/security/pwquality.conf"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"enforcing=0"* ]]
    chpasswd_not_called
}

@test "pam_pwhistory zonder enforce_for_root wordt geweigerd" {
    sed -i 's/ enforce_for_root//' "$ROOT_DIR/etc/pam.d/common-password"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"enforce_for_root ontbreekt voor pam_pwhistory"* ]]
    chpasswd_not_called
}

@test "pwhistory.conf met enforce_for_root telt" {
    sed -i 's/ enforce_for_root//' "$ROOT_DIR/etc/pam.d/common-password"
    printf 'remember = 24\nenforce_for_root\n' >"$ROOT_DIR/etc/security/pwhistory.conf"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -eq 0 ]
}

@test "pam_pwquality met control optional wordt geweigerd" {
    sed -i 's/requisite\tpam_pwquality/optional\tpam_pwquality/' "$ROOT_DIR/etc/pam.d/common-password"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"niet verplicht (control 'optional')"* ]]
    chpasswd_not_called
}

@test "chpasswd-stack zonder pam_pwquality wordt geweigerd" {
    printf 'password required pam_unix.so\n' >"$ROOT_DIR/etc/pam.d/chpasswd"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"pam_pwquality staat niet in de password-stack"* ]]
    chpasswd_not_called
}

@test "ontbrekende /etc/pam.d/chpasswd wordt geweigerd" {
    mv "$ROOT_DIR/etc/pam.d/chpasswd" "$T/chpasswd.weg"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -ne 0 ]
    chpasswd_not_called
}

@test "PAM-afwijzing (beleid geschonden): stoppen, shadow ongewijzigd, gefilterde melding" {
    touch "$STATE/chpasswd.policy"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "Kort1!" "Kort1!"
    run_mod apply validate
    [ "$status" -ne 0 ]
    grep -q '^apply=1$' "$PRIMOUS_TEST_RC_LOG"
    [[ "$output" == *"PAM weigerde de wijziging (exitcode 1)"* ]]
    [[ "$output" == *"shorter than 14 characters"* ]]
    shadow_line alice | grep -qF ':$y$j9T$oud$hash:19990:'
    report_has '"change"' '"--fail"'
    refute grep -qF 'Kort1!' "$PRIMOUS_TEST_LOG"
}

@test "PAM-melding die de invoer herhaalt wordt gemaskeerd" {
    touch "$STATE/chpasswd.echo_input"
    printf '1\n' >"$STATE/chpasswd.rc"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"BAD PASSWORD: [verborgen]"* ]]
    assert_secret_hidden
}

@test "chpasswd meldt succes maar shadow is niet bijgewerkt: fout" {
    touch "$STATE/chpasswd.noupdate"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply validate
    [ "$status" -ne 0 ]
    grep -q '^apply=1$' "$PRIMOUS_TEST_RC_LOG"
    [[ "$output" == *"niet bijgewerkt"* ]]
    report_has '"change"' '"--fail"'
}

# --- Beveiligd wachtwoordbestand -----------------------------------------------------

@test "wachtwoordbestand 0600 root: wijziging via stdin, secret nergens zichtbaar" {
    export PRIMOUS_PASSWORD_CHANGE=1 PRIMOUS_ASSUME_YES=1
    make_password_file
    run_mod preflight plan apply validate
    [ "$status" -eq 0 ]
    [ "$(cat "$STATE/chpasswd.stdin")" = "alice:$PW_SECRET" ]
    [[ "$output" == *"uit beveiligd wachtwoordbestand"* ]]
    grep -q '^SECRET_REGISTERED$' "$PRIMOUS_TEST_LOG"
    assert_secret_hidden
    # Primous verwijdert het bestand van de gebruiker niet (beslispunt).
    [ -f "$PRIMOUS_PASSWORD_FILE" ]
}

@test "wachtwoordbestand 0400 wordt geaccepteerd" {
    export PRIMOUS_PASSWORD_CHANGE=1
    make_password_file "$PW_SECRET" 0400
    run_mod apply
    [ "$status" -eq 0 ]
}

@test "wachtwoordbestand met dubbele punt in het wachtwoord" {
    export PRIMOUS_PASSWORD_CHANGE=1
    make_password_file 'met:dubbele:punt-Abc123!'
    run_mod apply
    [ "$status" -eq 0 ]
    [ "$(cat "$STATE/chpasswd.stdin")" = "alice:met:dubbele:punt-Abc123!" ]
}

@test "wachtwoordbestand met verkeerde rechten wordt geweigerd" {
    local mode
    export PRIMOUS_PASSWORD_CHANGE=1
    for mode in 0644 0640 0604 0700; do
        make_password_file "$PW_SECRET" "$mode"
        run_mod preflight
        [ "$status" -ne 0 ]
        [[ "$output" == *"rechten zijn niet 0600 of 0400"* ]]
    done
    run_mod apply
    [ "$status" -ne 0 ]
    chpasswd_not_called
}

@test "wachtwoordbestand van een andere eigenaar wordt geweigerd" {
    export PRIMOUS_PASSWORD_CHANGE=1
    make_password_file
    if [[ $EUID -eq 0 ]]; then
        chown 65534 "$PRIMOUS_PASSWORD_FILE"
    else
        # Zonder root kan de test geen bestand van een ander maken; een bestaand
        # systeembestand van root heeft dezelfde eigenschap (de inhoud wordt niet gelezen).
        export PRIMOUS_PASSWORD_FILE=/etc/passwd
        [[ "$(stat -c %u /etc/passwd)" == 0 ]]
    fi
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"eigenaar is niet root"* ]]
    chpasswd_not_called
}

@test "symlink als wachtwoordbestand wordt geweigerd" {
    export PRIMOUS_PASSWORD_CHANGE=1
    make_password_file
    ln -s "$PRIMOUS_PASSWORD_FILE" "$T/secret/link"
    export PRIMOUS_PASSWORD_FILE="$T/secret/link"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"symlink"* ]]
    chpasswd_not_called
}

@test "wachtwoordbestand met meerdere harde links wordt geweigerd" {
    export PRIMOUS_PASSWORD_CHANGE=1
    make_password_file
    ln "$PRIMOUS_PASSWORD_FILE" "$T/secret/hardlink"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"harde links"* ]]
}

@test "map in plaats van wachtwoordbestand wordt geweigerd" {
    export PRIMOUS_PASSWORD_CHANGE=1
    make_password_file
    mv "$PRIMOUS_PASSWORD_FILE" "$T/pw.weg"
    mkdir -m 0600 "$PRIMOUS_PASSWORD_FILE"
    run_mod apply
    [ "$status" -ne 0 ]
    chpasswd_not_called
}

@test "wachtwoordbestand in een voor iedereen schrijfbare map wordt geweigerd" {
    export PRIMOUS_PASSWORD_CHANGE=1
    make_password_file
    chmod 0777 "$T/secret"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"schrijfbaar voor groep of anderen"* ]]
}

@test "relatief pad naar het wachtwoordbestand wordt geweigerd" {
    export PRIMOUS_PASSWORD_CHANGE=1 PRIMOUS_PASSWORD_FILE=secret/pw
    run_mod preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"niet absoluut"* ]]
}

@test "ongeldige inhoud van het wachtwoordbestand wordt geweigerd zonder de inhoud te tonen" {
    export PRIMOUS_PASSWORD_CHANGE=1
    make_password_file
    printf '%s\n%s\n' "$PW_SECRET" "tweede-regel" >"$PRIMOUS_PASSWORD_FILE"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"meer dan één regel"* ]]
    assert_secret_hidden

    : >"$PRIMOUS_PASSWORD_FILE"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"leeg"* ]]

    printf 'abc\0def\n' >"$PRIMOUS_PASSWORD_FILE"
    run_mod apply
    [ "$status" -ne 0 ]

    head -c 600 /dev/zero | tr '\0' 'a' >"$PRIMOUS_PASSWORD_FILE"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"langer dan 512 bytes"* ]]

    printf '\xff\xfe-ongeldig\n' >"$PRIMOUS_PASSWORD_FILE"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"UTF-8"* ]]
    chpasswd_not_called
}

@test "wachtwoordbestand zonder verzoek en geldig wachtwoord: niet gebruikt, niets gewijzigd" {
    make_password_file
    run_mod apply
    [ "$status" -eq 0 ]
    chpasswd_not_called
    refute grep -q SECRET_REGISTERED "$PRIMOUS_TEST_LOG"
}

@test "verlopen wachtwoord met --yes en wachtwoordbestand: automatisch gewijzigd" {
    write_shadow_alice '$y$j9T$oud$hash' 0 0 99999 7 '' ''
    export PRIMOUS_ASSUME_YES=1
    make_password_file
    run_mod preflight apply validate
    [ "$status" -eq 0 ]
    [ "$(cat "$STATE/chpasswd.stdin")" = "alice:$PW_SECRET" ]
    assert_secret_hidden
}

# --- Rapport -------------------------------------------------------------------

@test "validate faalt als het rapport niet kan worden bijgewerkt (fail closed)" {
    export PRIMOUS_TEST_REPORT_RC=1
    run_mod validate
    [ "$status" -ne 0 ]
}

@test "validate na herstart (nieuw proces, zonder verzoek) rapporteert alleen status" {
    write_shadow_alice '$y$j9T$nieuw$hash' "$PW_TODAY" 0 365 7 45 ''
    run_mod validate
    [ "$status" -eq 0 ]
    refute grep -qF '"change"' "$PRIMOUS_TEST_REPORT_LOG"
    report_has '"aging"' 'maximum 365, inactief 45'
    report_has '"pam_enforce_for_root"' '"warning"'
}

@test "rapport bevat alleen status, geen hashes of secrets" {
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply validate
    [ "$status" -eq 0 ]
    refute grep -qF '$y$' "$PRIMOUS_TEST_REPORT_LOG"
    refute grep -qF '$y$' "$PRIMOUS_TEST_LOG"
    assert_secret_hidden
}

@test "map van het wachtwoordbestand van een andere eigenaar wordt geweigerd" {
    [[ $EUID -eq 0 ]] || skip "vereist root om een map van een andere eigenaar te maken"
    export PRIMOUS_PASSWORD_CHANGE=1
    make_password_file
    chown 65534 "$T/secret"
    run_mod apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"bovenliggende map is niet van root"* ]]
    chpasswd_not_called
}

# --- Zonder lib/log.sh en report.py (#11) ----------------------------------------

@test "zonder lib/log.sh en report.py: loggen via terugval, uitkomst ongewijzigd" {
    export PRIMOUS_TEST_NO_LOG_STUB=1
    mv "$T/primous/lib/py/report.py" "$T/report.weg"
    export PRIMOUS_PASSWORD_CHANGE=1
    tty_input "$PW_SECRET" "$PW_SECRET"
    run_mod apply validate
    [ "$status" -eq 0 ]
    [[ "$output" == *"Controle password.change (critical): ok"* ]]
    [ ! -s "$PRIMOUS_TEST_REPORT_LOG" ]
    assert_secret_hidden

    write_shadow_alice '$y$j9T$oud$hash' 0 0 99999 7 '' ''
    export PRIMOUS_PASSWORD_CHANGE=0 PRIMOUS_INTERACTIVE=0
    run_mod validate
    [ "$status" -ne 0 ]
    [[ "$output" == *"Controle password.status (critical): mislukt"* ]]
}
