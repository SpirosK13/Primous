#!/usr/bin/env bats
# Unittests voor bootstrap.sh (orchestrator) en de modules. Alle systeemcommando's
# zijn nep (tests/mocks); alle systeempaden liggen in de testmap (PRIMOUS_TEST_ROOT).

load test_helper

OPTS="-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold"
APT_UPDATE="apt-get update"
APT_UPGRADE="apt-get $OPTS upgrade"
APT_DIST="apt-get $OPTS dist-upgrade"
APT_AUTOREMOVE="apt-get -y autoremove --purge"
APT_USG="apt-get $OPTS install usg"
USG_FIX="usg fix cis_level1_workstation"
USG_AUDIT="usg audit cis_level1_workstation"
# Auditaanroepen met een uniek resultaatpad per uitvoering en fase (ERE).
AUDIT_RE='^usg audit cis_level1_workstation --results-file .*/var/lib/primous/cis/[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}/'
BASELINE_RE="${AUDIT_RE}baseline/results.xml --html-file "
FINAL_RE="${AUDIT_RE}final/results.xml --html-file "
DIAG_RE="${AUDIT_RE}diagnostic/results.xml --html-file "
NFT_LOAD_RE="^nft -f "

setup() { setup_sandbox; }
teardown() {
    if [[ -z "${BATS_TEST_COMPLETED:-}" ]]; then
        show_calls
    fi
}

# --- Opties -----------------------------------------------------------------

@test "--help toont de opties en voert niets uit, ook zonder testcontext" {
    run /usr/bin/env -u PRIMOUS_TEST_ROOT PATH="$BIN" "$SCRIPT" --help </dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"--module ID"* ]]
    [[ "$output" == *"--list-modules"* ]]
    [[ "$output" == *"--skip-cis"* ]]
    [[ "$output" == *"--pro-token-file FILE"* ]]
    [[ "$output" == *"Pro-koppeling, updates en"* ]]
    [[ "$output" == *"Exitcodes"* ]]
    [[ "$output" != *"tailoring"* ]]
    [[ "$output" == *"-h, --help"* ]]
    [ ! -s "$MOCK_LOG" ]
}

@test "--version zonder git en zonder VERSION-bestand toont 'onbekend'" {
    # De sandbox heeft geen git in PATH en de repository geen VERSION-bestand;
    # de overige versiescenario's staan in tests/release.bats.
    run /usr/bin/env -u PRIMOUS_TEST_ROOT PATH="$BIN" "$SCRIPT" --version </dev/null
    [ "$status" -eq 0 ]
    [ "$output" = "onbekend" ]
    [ ! -s "$MOCK_LOG" ]
}

@test "--list-modules toont de keten zonder root en zonder aanroepen" {
    run /usr/bin/env -u PRIMOUS_TEST_ROOT PATH="$BIN" "$SCRIPT" --list-modules </dev/null
    [ "$status" -eq 0 ]
    for id in config preflight backup netprep pro packages usg cis cis_baseline firewall cis_audit reboot password luks validation report; do
        [[ "$output" == *"$id "* ]]
    done
    [[ "$output" == *"not_implemented"* ]]
    [ ! -s "$MOCK_LOG" ]
}

@test "onbekende optie geeft exitcode 2" {
    run_bootstrap --bestaat-niet
    [ "$status" -eq 2 ]
    [[ "$output" == *"Onbekende optie: --bestaat-niet"* ]]
    [ ! -s "$MOCK_LOG" ]
}

@test "--tailoring bestaat niet meer: onbekende optie" {
    touch "$BATS_TEST_TMPDIR/tailor.xml"
    run_bootstrap --yes --tailoring "$BATS_TEST_TMPDIR/tailor.xml"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Onbekende optie: --tailoring"* ]]
    [ ! -s "$MOCK_LOG" ]
}

@test "--pro-token-file zonder argument geeft exitcode 2" {
    run_bootstrap --pro-token-file
    [ "$status" -eq 2 ]
}

@test "--module: ontbrekend, onbekend of gepland ID geeft exitcode 2 zonder aanroepen" {
    run_bootstrap --module
    [ "$status" -eq 2 ]
    run_bootstrap --module bestaat_niet
    [ "$status" -eq 2 ]
    [[ "$output" == *"Onbekende module 'bestaat_niet'"* ]]
    run_bootstrap --module netprep
    [ "$status" -eq 2 ]
    [[ "$output" == *"nog niet geïmplementeerd (gepland in #18)"* ]]
    [ ! -s "$MOCK_LOG" ]
}

@test "--module, --audit-only en --skip-cis zijn niet combineerbaar" {
    run_bootstrap --module packages --audit-only
    [ "$status" -eq 2 ]
    run_bootstrap --skip-cis --audit-only
    [ "$status" -eq 2 ]
    run_bootstrap --skip-cis --module packages
    [ "$status" -eq 2 ]
    [ ! -s "$MOCK_LOG" ]
}

@test "--pro-token-file zonder de module pro geeft exitcode 2" {
    token="$(make_token TOKEN)"
    run_bootstrap --module packages --pro-token-file "$token" --yes
    [ "$status" -eq 2 ]
    [ ! -s "$MOCK_LOG" ]
}

# --- Ondersteunde Ubuntu-versies (centrale lijst, B1) ----------------------------

@test "Ubuntu 24.04 wordt ondersteund: volledige run slaagt" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    called "$USG_FIX"
}

@test "Ubuntu 22.04 wordt ondersteund" {
    printf 'ID=ubuntu\nVERSION_ID="22.04"\n' >"$OS_RELEASE"
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [ -n "$(call_line "$FINAL_RE")" ]
}

@test "Ubuntu 20.04 is uitgesloten: exitcode 3 vóór iedere wijziging" {
    printf 'ID=ubuntu\nVERSION_ID="20.04"\n' >"$OS_RELEASE"
    before="$(root_digest)"
    token="$(make_token TOKEN)"
    run_bootstrap --yes --pro-token-file "$token"
    [ "$status" -eq 3 ]
    [[ "$output" == *"Ubuntu 20.04 wordt niet ondersteund: uitgesloten wegens technische beperkingen (B1)"* ]]
    [[ "$output" == *"niets gewijzigd"* ]]
    not_called_prefix "pro"
    assert_no_changes "$before"
}

@test "kandidaat-versie 26.04 wordt geweigerd: exitcode 3 vóór iedere wijziging" {
    printf 'ID=ubuntu\nVERSION_ID="26.04"\n' >"$OS_RELEASE"
    pro_attached
    before="$(root_digest)"
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"kandidaat-versie die nog niet is geverifieerd"* ]]
    [[ "$output" == *"ondersteund: 22.04 24.04"* ]]
    assert_no_changes "$before"
}

@test "onbekende versie 25.10 wordt geweigerd: exitcode 3, geen koppeling of updates" {
    printf 'ID=ubuntu\nVERSION_ID="25.10"\n' >"$OS_RELEASE"
    before="$(root_digest)"
    token="$(make_token TOKEN)"
    run_bootstrap --yes --pro-token-file "$token"
    [ "$status" -eq 3 ]
    [[ "$output" == *"Ubuntu 25.10 wordt niet ondersteund (ondersteund: 22.04 24.04)"* ]]
    not_called_prefix "pro"
    assert_no_changes "$before"
}

@test "Ubuntu zonder VERSION_ID wordt geweigerd" {
    printf 'ID=ubuntu\n' >"$OS_RELEASE"
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"Ubuntu onbekend wordt niet ondersteund"* ]]
    no_apt_calls
}

@test "geen Ubuntu: exitcode 3 vóór de updates" {
    printf 'ID=debian\nVERSION_ID="12"\n' >"$OS_RELEASE"
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"alleen beschikbaar voor Ubuntu (gevonden: debian)"* ]]
    no_apt_calls
}

@test "os-release wordt als data gelezen, nooit uitgevoerd" {
    # shellcheck disable=SC2016 # bewust letterlijk: mag nooit worden uitgevoerd
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n$(touch %s/uitgevoerd)\n' "$BATS_TEST_TMPDIR" >"$OS_RELEASE"
    run_bootstrap --module preflight
    [ "$status" -eq 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/uitgevoerd" ]
}

@test "niet-ondersteunde versie geldt ook voor --module packages en --skip-cis" {
    printf 'ID=ubuntu\nVERSION_ID="20.04"\n' >"$OS_RELEASE"
    run_bootstrap --module packages --yes
    [ "$status" -eq 3 ]
    no_apt_calls
    run_bootstrap --skip-cis --yes
    [ "$status" -eq 3 ]
    no_apt_calls
}

@test "ongeldig versiebeleid: exitcode 3, niets gewijzigd" {
    cp -r "$ROOT" "$BATS_TEST_TMPDIR/kopie"
    printf '{"schema_version": 1, "supported": ["24.04"], "supported": ["20.04"], "candidates": [], "excluded": {}}\n' \
        >"$BATS_TEST_TMPDIR/kopie/policy/ubuntu-support.json"
    pro_attached
    run /usr/bin/env PATH="$BIN" "$BATS_TEST_TMPDIR/kopie/bootstrap.sh" --yes </dev/null
    [ "$status" -eq 3 ]
    [[ "$output" == *"dubbele sleutel 'supported'"* ]]
    no_apt_calls
}

# --- Overige preflight: controles vóór iedere wijziging ----------------------------

@test "pro ontbreekt: exitcode 3 vóór de updates" {
    rm "$BIN/pro"
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"'pro' ontbreekt"* ]]
    no_apt_calls
}

@test "niet gekoppeld en geen terminal: exitcode 3 vóór de updates" {
    before="$(root_digest)"
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"niet aan Ubuntu Pro gekoppeld"* ]]
    [[ "$output" == *"--pro-token-file"* ]]
    assert_no_changes "$before"
}

@test "onvoldoende vrije schijfruimte: exitcode 3 vóór de updates" {
    pro_attached
    echo 1048576 >"$MOCK_STATE/df_avail_kib" # 1 GiB
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"Onvoldoende vrije schijfruimte op /: 1024 MiB vrij, minimaal 2048 MiB nodig"* ]]
    no_apt_calls
}

@test "grenswaarde schijfruimte komt uit policy/preflight.json en is voorlopig" {
    run python3 -I "$ROOT/lib/py/policy.py" disk-limits "$ROOT/policy/preflight.json"
    [ "$status" -eq 0 ]
    [[ "$output" == *$'/var\t4096'* ]]
    grep -q '"provisional": true' "$ROOT/policy/preflight.json"
}

@test "inconsistente pakketstatus (dpkg --audit): exitcode 3 vóór de updates" {
    pro_attached
    echo "pakket x is half geïnstalleerd" >"$MOCK_STATE/dpkg_audit"
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"niet consistent"* ]]
    no_apt_calls
}

@test "geen terminal en geen --yes: exitcode 2 na de preflight, niets gewijzigd" {
    pro_attached
    before="$(root_digest)"
    run_bootstrap
    [ "$status" -eq 2 ]
    [[ "$output" == *"Bevestiging vereist"* ]]
    [[ "$output" == *"Preflight geslaagd"* ]]
    assert_no_changes "$before"
}

# --- Bevestiging -------------------------------------------------------------------

@test "afwijzing ('n'): stopt zonder enige wijziging, exitcode 0" {
    pro_attached
    before="$(root_digest)"
    run_bootstrap_tty $'n'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Afgewezen; er is niets gewijzigd."* ]]
    assert_no_changes "$before"
}

@test "afwijzing zonder antwoord (lege invoer): stopt zonder wijzigingen" {
    pro_attached
    before="$(root_digest)"
    run_bootstrap_tty ''
    [ "$status" -eq 0 ]
    [[ "$output" == *"Afgewezen"* ]]
    assert_no_changes "$before"
}

@test "afwijzing bij niet-gekoppeld systeem: geen koppeling" {
    before="$(root_digest)"
    run_bootstrap_tty $'n\n1'
    [ "$status" -eq 0 ]
    assert_no_changes "$before"
}

@test "overzicht toont de beoogde wijzigingen en de niet-geïmplementeerde fasen vóór de bevestiging" {
    pro_attached
    run_bootstrap_tty $'j'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Overzicht van de beoogde wijzigingen"* ]]
    [[ "$output" == *"wijzigt systeembrede instellingen"* ]]
    [[ "$output" == *"Ubuntu Pro: bestaande koppeling hergebruiken"* ]]
    [[ "$output" == *"netprep (#18)"* ]]
    overview="${output%%==> Pakketlijsten*}"
    [[ "$overview" == *"Overzicht van de beoogde wijzigingen"* ]]
}

@test "--yes: geen vraag, controles blijven actief" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"Bevestiging overgeslagen (--yes)"* ]]
    called "dpkg --audit"
    called_prefix "pro status"
}

# --- Koppelen met Ubuntu Pro ------------------------------------------------

@test "--pro-token-file: koppelt via attach-config met rechten 600" {
    token="$(make_token '  GEHEIM-TOKEN-123 ')"
    run_bootstrap --pro-token-file "$token" --yes
    [ "$status" -eq 0 ]
    called_prefix "pro attach --attach-config $RUN_DIR/"
    [ "$(cat "$MOCK_STATE/attach_config")" = "token: 'GEHEIM-TOKEN-123'" ]
    [ "$(cat "$MOCK_STATE/attach_config_mode")" = "600" ]
}

@test "--pro-token-file: token nooit in argumenten, omgeving van subprocessen of uitvoer" {
    token="$(make_token GEHEIM-TOKEN-123)"
    run_bootstrap --pro-token-file "$token" --yes
    [ "$status" -eq 0 ]
    not_in_file "GEHEIM-TOKEN-123" "$MOCK_LOG"
    not_in_file "GEHEIM-TOKEN-123" "$MOCK_STATE/attach_env"
    [[ "$output" != *"GEHEIM-TOKEN-123"* ]]
}

@test "--pro-token-file: tijdelijk configbestand wordt opgeruimd" {
    token="$(make_token GEHEIM-TOKEN-123)"
    run_bootstrap --pro-token-file "$token" --yes
    [ "$status" -eq 0 ]
    [ -z "$(ls -A "$TMPDIR")" ]
    [ "$(ls -A "$RUN_DIR")" = "primous.lock" ]
}

@test "--pro-token-file: te ruime rechten worden in de preflight geweigerd" {
    token="$(make_token TOKEN)"
    chmod 644 "$token"
    before="$(root_digest)"
    run_bootstrap --pro-token-file "$token" --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"rechten 644"* ]]
    assert_no_changes "$before"
}

@test "--pro-token-file: symlink of ontbrekend bestand wordt geweigerd" {
    token="$(make_token TOKEN)"
    ln -s "$token" "$BATS_TEST_TMPDIR/link"
    run_bootstrap --pro-token-file "$BATS_TEST_TMPDIR/link" --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"is een symlink"* ]]
    run_bootstrap --pro-token-file "$BATS_TEST_TMPDIR/bestaat-niet" --yes
    [ "$status" -eq 3 ]
    not_called_prefix "pro attach"
    no_apt_calls
}

@test "--pro-token-file: token met ongeldige tekens wordt geweigerd" {
    token="$(make_token "abc'def")"
    run_bootstrap --pro-token-file "$token" --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"ongeldig formaat"* ]]
    [[ "$output" != *"abc'def"* ]]
    not_called_prefix "pro attach"
    no_apt_calls
}

@test "tokenbestand: pro attach meldt succes maar koppelt niet: stopt" {
    touch "$MOCK_STATE/attach_noop"
    token="$(make_token TOKEN)"
    run_bootstrap --pro-token-file "$token" --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"Koppelen met Ubuntu Pro is niet gelukt"* ]]
    no_apt_calls
}

@test "koppelen met tokenbestand mislukt: exitcode 1 vóór de updates, opgeruimd" {
    touch "$MOCK_STATE/attach_fails"
    token="$(make_token FOUT-TOKEN)"
    run_bootstrap --pro-token-file "$token" --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"Koppelen met Ubuntu Pro is niet gelukt"* ]]
    [[ "$output" == *"Stap 'pro' is mislukt"* ]]
    no_apt_calls
    [ -z "$(ls -A "$TMPDIR")" ]
    [ "$(ls -A "$RUN_DIR")" = "primous.lock" ]
}

@test "al gekoppeld: bestaande koppeling hergebruikt, geen pro attach" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    not_called_prefix "pro attach"
    [[ "$output" == *"Ubuntu Pro: gekoppeld"* ]]
}

@test "interactief: koppelen via de browser mislukt: stopt vóór de updates" {
    touch "$MOCK_STATE/attach_fails"
    run_bootstrap_tty $'j\n1'
    [ "$status" -eq 1 ]
    [[ "$output" == *"Koppelen met Ubuntu Pro is niet gelukt"* ]]
    no_apt_calls
}

@test "interactief: leeg token wordt geweigerd" {
    run_bootstrap_tty $'j\n2\n'
    [ "$status" -eq 1 ]
    [[ "$output" == *"Leeg Ubuntu Pro-token"* ]]
    no_apt_calls
}

@test "interactief keuze 1: koppelen via de browser (pro attach zonder token)" {
    run_bootstrap_tty $'j\n1'
    [ "$status" -eq 0 ]
    called "pro attach"
    called "$USG_FIX"
}

@test "interactief keuze 2: token invoeren, niet zichtbaar in uitvoer of aanroepen" {
    run_bootstrap_tty $'j\n2\nGETYPT-TOKEN'
    [ "$status" -eq 0 ]
    [ "$(cat "$MOCK_STATE/attach_config")" = "token: 'GETYPT-TOKEN'" ]
    [[ "$output" != *"GETYPT-TOKEN"* ]]
    not_in_file "GETYPT-TOKEN" "$MOCK_LOG"
    not_in_file "GETYPT-TOKEN" "$MOCK_STATE/attach_env"
    called "$USG_FIX"
}

@test "interactief keuze 3: stoppen zonder updates (geen stilzwijgende terugval)" {
    run_bootstrap_tty $'j\n3'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Gestopt."* ]]
    no_apt_calls
    not_called_prefix "usg"
}

# --- Pakketroute -------------------------------------------------------------

@test "volledige pakketroute in de juiste volgorde, na Pro en vóór USG" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    called_before "$APT_UPDATE" "$APT_UPGRADE"
    called_before "$APT_UPGRADE" "$APT_DIST"
    called_before "$APT_DIST" "$APT_AUTOREMOVE"
    called_before "pro status --format json" "$APT_UPDATE"
    called_before "$APT_AUTOREMOVE" "pro enable usg --assume-yes"
}

@test "--module packages: alleen de apt-route, geen pro of usg, geen volledige bootstrap" {
    run_bootstrap --module packages --yes
    [ "$status" -eq 0 ]
    called_before "$APT_UPDATE" "$APT_UPGRADE"
    called_before "$APT_UPGRADE" "$APT_DIST"
    called_before "$APT_DIST" "$APT_AUTOREMOVE"
    not_called_prefix "pro"
    not_called_prefix "usg"
    [[ "$output" == *"Gedeeltelijke uitvoering (--module packages)"* ]]
    [[ "$output" != *"herstart"* ]]
}

@test "--skip-cis is verouderd en gelijk aan --module packages" {
    run_bootstrap --skip-cis --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"--skip-cis is verouderd"* ]]
    called "$APT_AUTOREMOVE"
    not_called_prefix "pro"
    not_called_prefix "usg"
    [[ "$output" == *"geen volledige bootstrap"* ]]
}

@test "--module packages zonder terminal en zonder --yes: exitcode 2, niets gewijzigd" {
    run_bootstrap --module packages
    [ "$status" -eq 2 ]
    no_apt_calls
}

@test "herstartmelding als reboot-required bestaat (ook bij --module)" {
    touch "$REBOOT_REQUIRED"
    run_bootstrap --module packages --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"herstart is nodig"* ]]
}

@test "apt-stap mislukt: exitcode 1, geen verdere stappen" {
    pro_attached
    echo dist-upgrade >"$MOCK_STATE/apt_fail"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"Stap 'packages' is mislukt"* ]]
    not_called_prefix "$APT_AUTOREMOVE"
    not_called_prefix "usg"
}

# --- --module: precies één module -------------------------------------------------

@test "--module preflight: alleen lezen, geen bevestiging nodig" {
    run_bootstrap --module preflight
    [ "$status" -eq 0 ]
    [ "$(stat -c '%a' "$RUN_DIR")" = "700" ]
    no_apt_calls
    not_called_prefix "pro"
    [[ "$output" == *"geen volledige bootstrap"* ]]
}

@test "--module usg: vereiste pro niet in orde: exitcode 3 zonder wijzigingen" {
    before="$(root_digest)"
    run_bootstrap --module usg --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"vereiste module pro"* ]]
    assert_no_changes "$before"
}

@test "--module usg: voert alleen usg uit, geen updates en geen hardening" {
    pro_attached
    run_bootstrap --module usg --yes
    [ "$status" -eq 0 ]
    called "pro enable usg --assume-yes"
    called "$APT_USG"
    not_called_prefix "$APT_UPDATE"
    not_called_prefix "usg fix"
    not_called_prefix "usg audit"
    [[ "$output" == *"Gedeeltelijke uitvoering (--module usg)"* ]]
}

@test "--module cis_audit: vereist usg (transitief ook pro en preflight)" {
    pro_attached
    run_bootstrap --module cis_audit --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"vereiste module usg"* ]]
    not_called_prefix "usg"
    usg_enabled
    run_bootstrap --module cis_audit --yes
    [ "$status" -eq 0 ]
    [ -n "$(call_line "$DIAG_RE")" ]
    [ -z "$(call_line "$BASELINE_RE")" ]
    not_called_prefix "usg fix"
}

@test "--module firewall: alleen de firewall" {
    run_bootstrap --module firewall --yes
    [ "$status" -eq 0 ]
    called "nft -f $ETC/nftables.conf"
    no_apt_calls
    not_called_prefix "usg"
    not_called_prefix "pro"
}

# --- Volledige keten -------------------------------------------------------------

@test "volledige run: niet-geïmplementeerde fasen worden gemeld, nooit als gevalideerd" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"not_implemented (gepland): config (#14) backup (#10) netprep (#18)"* ]]
    [[ "$output" == *"geldt niet als gevalideerde bootstrap"* ]]
    [[ "$output" == *"Geslaagd: preflight pro packages usg cis cis_baseline firewall cis_audit reboot"* ]]
    [[ "$output" != *"validated"* ]]
}

@test "--yes: usg inschakelen, installeren, fix, baseline, firewall en eindaudit in ketenvolgorde" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    called_before "$APT_AUTOREMOVE" "pro enable usg --assume-yes"
    called_before "pro enable usg --assume-yes" "$APT_USG"
    called_before "$APT_USG" "$USG_FIX"
    called_before_re "^$USG_FIX\$" "$BASELINE_RE"
    called_before_re "$BASELINE_RE" "$NFT_LOAD_RE"
    called_before_re "$NFT_LOAD_RE" "$FINAL_RE"
    [ "$(grep -c '^usg fix' "$MOCK_LOG")" -eq 1 ]
    [ "$(grep -c '^usg audit' "$MOCK_LOG")" -eq 2 ]
    [[ "$output" == *"herstart is nodig"* ]]
}

@test "usg al ingeschakeld: geen pro enable" {
    pro_attached
    usg_enabled
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    not_called_prefix "pro enable"
    called "$USG_FIX"
}

@test "--audit-only: diagnostisch, geen usg fix, geen firewall, geen herstartmelding" {
    pro_attached
    run_bootstrap --audit-only --yes
    [ "$status" -eq 0 ]
    called "$APT_DIST"
    called "$APT_USG"
    not_called_prefix "usg fix"
    not_called_prefix "nft "
    [ -n "$(call_line "$DIAG_RE")" ]
    [ -z "$(call_line "$BASELINE_RE")" ]
    [ -z "$(call_line "$FINAL_RE")" ]
    [[ "$output" != *"herstart"* ]]
    [[ "$output" == *"Diagnostische modus (--audit-only): dit is geen volledige bootstrap"* ]]
}

@test "--audit-only vraagt ook om één bevestiging" {
    pro_attached
    run_bootstrap --audit-only
    [ "$status" -eq 2 ]
    no_apt_calls
}

@test "usg krijgt altijd het vaste profiel, zonder tailoringbestand" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    called "$USG_FIX"
    [ "$(grep -c "^$USG_AUDIT --results-file " "$MOCK_LOG")" -eq 2 ]
    run grep -cE -- "--tailoring-file| -t " "$MOCK_LOG"
    [ "$output" = "0" ]
}

@test "USG-default-tailoring aanwezig: waarschuwing, profiel blijft expliciet, geen tailoring" {
    pro_attached
    mkdir -p "$ETC/usg"
    touch "$ETC/usg/default-tailoring.xml"
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"USG-default-tailoring"* ]]
    called "$USG_FIX"
    run grep -cE -- "--tailoring-file| -t " "$MOCK_LOG"
    [ "$output" = "0" ]
}

@test "usg fix mislukt: exitcode 1, geen firewall en geen audit" {
    pro_attached
    touch "$MOCK_STATE/fix_fails"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"usg fix gaf exitcode 3"* ]]
    [[ "$output" == *"Stap 'cis' is mislukt"* ]]
    not_called_prefix "usg audit"
    not_called_prefix "nft -f"
    [[ "$output" != *"Klaar"* ]]
}

@test "sudo wordt nooit aangeroepen in de tests" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    not_called_prefix "sudo"
}

# --- CIS-audit (#8) ------------------------------------------------------------------
# De uitkomst komt uit het XCCDF-resultaatbestand, nooit uit de exitcode van usg. De
# mock schrijft het rapport met tests/fixtures/cis/render_results.py; afwijkingen per
# audit via $MOCK_STATE/render_args(.N), één argument per regel.

# render_args [N] ARG...: extra argumenten voor de N-de audit (zonder N: elke audit).
render_args() {
    local file="$MOCK_STATE/render_args"
    if [[ "$1" =~ ^[0-9]+$ ]]; then
        file="$file.$1"
        shift
    fi
    printf '%s\n' "$@" >>"$file"
}

# Map met de auditrapporten van de (enige) uitvoering in deze test.
cis_dir() { find "$PRIMOUS_TEST_ROOT/var/lib/primous/cis" -mindepth 1 -maxdepth 1 -type d; }

@test "CIS: volledige run bewaart baseline, eindaudit, vergelijking en sectie afzonderlijk en root-only" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    dir="$(cis_dir)"
    [[ "$(basename "$dir")" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$ ]]
    for f in baseline/results.xml baseline/summary.json final/results.xml final/summary.json \
        compare-baseline-final.json section.json; do
        [ -f "$dir/$f" ]
        [ "$(stat -c '%a' "$dir/$f")" = "600" ]
    done
    for d in "$PRIMOUS_TEST_ROOT/var/lib/primous/cis" "$dir" "$dir/baseline" "$dir/final"; do
        [ "$(stat -c '%a' "$d")" = "700" ]
    done
    grep -q '"phase": "baseline"' "$dir/baseline/summary.json"
    grep -q '"phase": "final"' "$dir/final/summary.json"
    grep -q "\"run_id\": \"$(basename "$dir")\"" "$dir/final/summary.json"
    grep -q '"report_integration": "not_implemented"' "$dir/section.json"
    [[ "$output" == *"Uitslag (baseline): 7 geslaagd, 0 niet geslaagd, 1 niet van toepassing, 0 niet beoordeeld"* ]]
    [[ "$output" == *"Vergelijking baseline -> final: 0 onbedoelde regressies"* ]]
    [[ "$output" == *"not_implemented, #11"* ]]
    [[ "$output" != *"Niet alle CIS-regels"* ]]
}

@test "CIS: geldige audit met afwijkingen: waarschuwing, exitcode 0, bestaande afwijking" {
    pro_attached
    render_args --set grub2_password=fail
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"Uitslag (final): 6 geslaagd, 1 niet geslaagd"* ]]
    [[ "$output" == *"Niet alle CIS-regels zijn geslaagd (1 afwijkingen)"* ]]
    [[ "$output" == *"0 onbedoelde regressies, 0 verbeteringen, 1 bestaande afwijkingen"* ]]
    [[ "$output" == *"Klaar"* ]]
}

@test "CIS: onbedoelde regressie tussen baseline en eindaudit wordt expliciet gemeld" {
    pro_attached
    render_args 2 --set sysctl_kernel_randomize_va_space=fail
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 onbedoelde regressies"* ]]
    [[ "$output" == *"Onbedoelde CIS-regressies (baseline -> final)"* ]]
    [[ "$output" == *"sysctl_kernel_randomize_va_space (pass->fail)"* ]]
    grep -q '"sysctl_kernel_randomize_va_space"' "$(cis_dir)/section.json"
}

@test "CIS: regressie op een voorgestelde (niet goedgekeurde) bewuste afwijking blijft een regressie" {
    pro_attached
    render_args 2 --set service_chronyd_disabled=fail
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"service_chronyd_disabled (pass->fail) — voorgestelde bewuste afwijking, nog niet goedgekeurd"* ]]
}

@test "CIS: verbetering tussen baseline en eindaudit" {
    pro_attached
    render_args 1 --set grub2_password=fail
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 onbedoelde regressies, 1 verbeteringen"* ]]
}

@test "CIS: niet-beoordeelde regel (notchecked) is onzekerheid: waarschuwing, exitcode 0" {
    pro_attached
    render_args --set sshd_limit_user_access=notchecked
    run_bootstrap --audit-only --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 niet beoordeeld"* ]]
    [[ "$output" == *"niet beoordeeld (notchecked, error of unknown)"* ]]
}

@test "CIS: regel met uitslag 'error' maakt de audit onvolledig: exitcode 1" {
    pro_attached
    render_args --set grub2_password=error
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"1 regel(s) met uitslag error/unknown (toegestaan: 0); audit onvolledig"* ]]
    [[ "$output" != *"Klaar"* ]]
}

@test "CIS: uitsluitend niet-beoordeelde regels worden afgewezen" {
    pro_attached
    render_args --all notchecked
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"uitsluitend niet-beoordeelde of niet-toepasselijke regels"* ]]
}

@test "CIS: rapport zonder geselecteerde regels wordt afgewezen" {
    pro_attached
    render_args --all notselected
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"bevat geen geselecteerde CIS-regels"* ]]
}

@test "CIS: usg audit met exitcode 1 telt niet, ook niet met een rapport" {
    pro_attached
    touch "$MOCK_STATE/audit_error_report"
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"usg audit (fase diagnostic) gaf exitcode 1"* ]]
}

@test "CIS: audit kon niet worden uitgevoerd: fatale fout" {
    pro_attached
    touch "$MOCK_STATE/audit_error"
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"gaf exitcode 1"* ]]
    [[ "$output" != *"Klaar"* ]]
}

@test "CIS: exitcode 0 maar geen rapport, of alleen HTML: fatale fout" {
    pro_attached
    touch "$MOCK_STATE/audit_no_report"
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"resultaatbestand"*"ontbreekt"* ]]
    rm "$MOCK_STATE/audit_no_report"
    touch "$MOCK_STATE/audit_html_only"
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"resultaatbestand"*"ontbreekt"* ]]
}

@test "CIS: leeg of afgebroken rapport: fatale fout" {
    pro_attached
    touch "$MOCK_STATE/audit_empty_report"
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"resultaatbestand is leeg"* ]]
    rm "$MOCK_STATE/audit_empty_report"
    render_args --truncate 3000
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"onleesbaar of onvolledig XML"* ]]
}

@test "CIS: oud rapport (gestart vóór deze fase) wordt afgewezen" {
    pro_attached
    render_args --start 2020-01-01T00:00:00+00:00 --end 2020-01-01T00:05:00+00:00
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"gestart vóór deze auditfase"* ]]
}

@test "CIS: verkeerd profiel, tailoringprofiel of tailoring in het rapport wordt afgewezen" {
    pro_attached
    render_args --profile xccdf_org.ssgproject.content_profile_cis_level2_workstation
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"verwacht 'xccdf_org.ssgproject.content_profile_cis_level1_workstation'"* ]]
    rm "$MOCK_STATE/render_args"
    render_args --profile xccdf_org.ssgproject.content_profile_cis_level1_workstation_customized
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"tailoringprofiel"* ]]
    rm "$MOCK_STATE/render_args"
    render_args --tailoring
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"Primous gebruikt geen tailoring"* ]]
}

@test "CIS: rapport van een ander systeem wordt afgewezen" {
    pro_attached
    render_args --host ander-systeem
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"hoort niet bij dit systeem"* ]]
}

@test "CIS: structuurfouten (DOCTYPE, twee TestResults, regel zonder uitslag) worden afgewezen" {
    pro_attached
    render_args --doctype
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"DOCTYPE of ENTITY"* ]]
    rm "$MOCK_STATE/render_args"
    render_args --two-testresults
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"precies één TestResult"* ]]
    rm "$MOCK_STATE/render_args"
    render_args --drop grub2_password
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"zonder uitslag (afgebroken audit)"* ]]
}

@test "CIS: rapport met te ruime rechten of als symlink wordt afgewezen" {
    pro_attached
    touch "$MOCK_STATE/audit_world_readable"
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"leesbaar of schrijfbaar voor groep of anderen"* ]]
    rm "$MOCK_STATE/audit_world_readable"
    touch "$MOCK_STATE/audit_symlink"
    run_bootstrap --audit-only --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"geen gewoon bestand (of is een symlink)"* ]]
}

@test "CIS: onvolledige baseline geldt als mislukte hardening: stopt vóór de firewall" {
    pro_attached
    render_args 1 --truncate 3000
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"Stap 'cis_baseline' is mislukt"* ]]
    not_called_prefix "nft -f"
    [ -z "$(call_line "$FINAL_RE")" ]
    [ "$(grep -c '^usg fix' "$MOCK_LOG")" -eq 1 ]
    grep -q '"complete": false' "$(cis_dir)/baseline/summary.json"
}

@test "CIS: andere regelset in de eindaudit: niet vergelijkbaar, exitcode 1" {
    pro_attached
    render_args 2 --set kernel_module_cramfs_disabled=notselected
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"niet vergelijkbaar: andere regelset (1 verdwenen, 0 nieuw)"* ]]
}

@test "CIS: twee opeenvolgende volledige runs: elk één fix vóór de configuratie, geen fix achteraf" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    sleep 1
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [ "$(grep -c '^usg fix' "$MOCK_LOG")" -eq 2 ]
    [ "$(find "$PRIMOUS_TEST_ROOT/var/lib/primous/cis" -mindepth 1 -maxdepth 1 -type d | wc -l)" -eq 2 ]
    # Per run: fix, baseline, firewall, eindaudit; nooit een fix na de firewall.
    run awk '/^usg fix/ { s = s "F" } /^usg audit/ { s = s "A" } /^nft -f / { s = s "N" } END { print s }' "$MOCK_LOG"
    [ "$output" = "FANAFANA" ]
}

# --- Firewall: standaard weigeren ----------------------------------------------

@test "firewall: na usg fix en vóór usg audit geladen" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    NFT_LOAD="nft -f $ETC/nftables.conf"
    called "$NFT_LOAD"
    called_before "$USG_FIX" "$NFT_LOAD"
    called_before_re "$BASELINE_RE" "$NFT_LOAD_RE"
    called_before_re "$NFT_LOAD_RE" "$FINAL_RE"
    [[ "$output" == *"Firewall: standaard weigeren actief"* ]]
}

@test "firewall: syntax wordt gecontroleerd vóór er iets verandert" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    called_prefix "nft -c -f "
    called_before "$(grep '^nft -c -f ' "$MOCK_LOG" | head -1)" "nft -f $ETC/nftables.conf"
}

@test "firewall: geïnstalleerde bestanden zijn juist en voldoen aan de CIS-controles" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    cmp "$ROOT/files/nftables/inet-filter.rules" "$ETC/inet-filter.rules"
    [ "$(stat -c '%a' "$ETC/inet-filter.rules")" = "600" ]
    grep -qx 'flush ruleset' "$ETC/nftables.conf"
    grep -qx "include \"$ETC/inet-filter.rules\"" "$ETC/nftables.conf"
    "$ROOT/tests/check-nft-cis.sh" "$MOCK_STATE/ruleset"
}

@test "firewall: regelbestand in de repo voldoet aan de CIS-controles" {
    run "$ROOT/tests/check-nft-cis.sh" "$ROOT/files/nftables/inet-filter.rules"
    [ "$status" -eq 0 ]
}

@test "firewall: CIS-controle vangt een ontbrekende policy drop" {
    sed 's/hook output priority filter; policy drop;/hook output priority filter; policy accept;/' \
        "$ROOT/files/nftables/inet-filter.rules" >"$BATS_TEST_TMPDIR/zwak.rules"
    run "$ROOT/tests/check-nft-cis.sh" "$BATS_TEST_TMPDIR/zwak.rules"
    [ "$status" -eq 1 ]
    [[ "$output" == *"nftables_ensure_default_deny_policy (output)"* ]]
}

@test "firewall: oude bestanden worden als back-up bewaard" {
    pro_attached
    cp "$ETC/inet-filter.rules" "$BATS_TEST_TMPDIR/oud.rules"
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    backup="$(ls "$ETC"/inet-filter.rules.primous-bak-*)"
    cmp "$BATS_TEST_TMPDIR/oud.rules" "$backup"
    ls "$ETC"/nftables.conf.primous-bak-*
}

@test "firewall: twee keer draaien geeft hetzelfde resultaat" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    cp "$ETC/nftables.conf" "$BATS_TEST_TMPDIR/conf1"
    cp "$ETC/inet-filter.rules" "$BATS_TEST_TMPDIR/rules1"
    sleep 1
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    cmp "$BATS_TEST_TMPDIR/conf1" "$ETC/nftables.conf"
    cmp "$BATS_TEST_TMPDIR/rules1" "$ETC/inet-filter.rules"
}

@test "firewall: ongeldige regels: niets veranderd, script stopt" {
    pro_attached
    touch "$MOCK_STATE/nft_check_fails"
    cp "$ETC/nftables.conf" "$BATS_TEST_TMPDIR/conf0"
    cp "$ETC/inet-filter.rules" "$BATS_TEST_TMPDIR/rules0"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"ongeldig; er is niets veranderd"* ]]
    cmp "$BATS_TEST_TMPDIR/conf0" "$ETC/nftables.conf"
    cmp "$BATS_TEST_TMPDIR/rules0" "$ETC/inet-filter.rules"
    not_called_prefix "nft -f"
    [ -z "$(call_line "$FINAL_RE")" ]
}

@test "firewall: laden mislukt: vorige configuratie teruggezet en opnieuw geladen" {
    pro_attached
    touch "$MOCK_STATE/nft_load_fails"
    cp "$ETC/nftables.conf" "$BATS_TEST_TMPDIR/conf0"
    cp "$ETC/inet-filter.rules" "$BATS_TEST_TMPDIR/rules0"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"vorige configuratie wordt teruggezet"* ]]
    cmp "$BATS_TEST_TMPDIR/conf0" "$ETC/nftables.conf"
    cmp "$BATS_TEST_TMPDIR/rules0" "$ETC/inet-filter.rules"
    [ "$(grep -c "^nft -f $ETC/nftables.conf$" "$MOCK_LOG")" -eq 2 ]
    [ -z "$(call_line "$FINAL_RE")" ]
}

@test "firewall: geen policy drop na laden: fatale fout" {
    pro_attached
    touch "$MOCK_STATE/nft_no_policy"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"geen 'policy drop'"* ]]
}

@test "firewall: nftables niet actief: waarschuwing, niets veranderd" {
    pro_attached
    touch "$MOCK_STATE/nftables_inactive"
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"nftables is niet actief"* ]]
    not_called_prefix "nft "
    [ -n "$(call_line "$FINAL_RE")" ]
}

@test "firewall: niet bij --audit-only of --module packages" {
    pro_attached
    run_bootstrap --audit-only --yes
    [ "$status" -eq 0 ]
    not_called_prefix "nft "
    : >"$MOCK_LOG"
    run_bootstrap --module packages --yes
    [ "$status" -eq 0 ]
    not_called_prefix "nft "
}

# --- Locking -----------------------------------------------------------------------

@test "lock: een tweede gelijktijdige uitvoering wordt geweigerd met exitcode 4" {
    pro_attached
    mkdir -p "$RUN_DIR"
    chmod 700 "$RUN_DIR"
    printf 'pid=999999\nrun_id=ANDERE-RUN\n' >"$RUN_DIR/primous.lock"
    flock -x "$RUN_DIR/primous.lock" sleep 30 3>&- &
    holder=$!
    for _ in $(seq 50); do
        flock -n "$RUN_DIR/primous.lock" true || break
        sleep 0.1
    done
    before="$(root_digest)"
    run_bootstrap --yes
    kill "$holder"
    [ "$status" -eq 4 ]
    [[ "$output" == *"andere Primous-uitvoering actief"* ]]
    [[ "$output" == *"run_id=ANDERE-RUN"* ]]
    not_called_prefix "pro"
    assert_no_changes "$before"
}

@test "lock: een achtergebleven lockbestand zonder houder blokkeert niet" {
    pro_attached
    mkdir -p "$RUN_DIR"
    chmod 700 "$RUN_DIR"
    printf 'pid=999999\nrun_id=OUDE-RUN\n' >"$RUN_DIR/primous.lock"
    run_bootstrap --module preflight
    [ "$status" -eq 0 ]
    run_id="$(sed -n 's/^Uitvoering \([^,]*\),.*/\1/p' <<<"$output")"
    [[ "$run_id" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$ ]]
    grep -qx "run_id=$run_id" "$RUN_DIR/primous.lock"
}

@test "lock: ook --module neemt de lock" {
    mkdir -p "$RUN_DIR"
    chmod 700 "$RUN_DIR"
    flock -x "$RUN_DIR/primous.lock" sleep 30 3>&- &
    holder=$!
    for _ in $(seq 50); do
        flock -n "$RUN_DIR/primous.lock" true || break
        sleep 0.1
    done
    run_bootstrap --module packages --yes
    kill "$holder"
    [ "$status" -eq 4 ]
    no_apt_calls
}

@test "lock: een lockmap die schrijfbaar is voor anderen wordt geweigerd (fail closed)" {
    mkdir -p "$RUN_DIR"
    chmod 777 "$RUN_DIR"
    run_bootstrap --module preflight
    [ "$status" -eq 1 ]
    [[ "$output" == *"kon niet worden aangemaakt"* ]]
    [ ! -s "$MOCK_LOG" ]
}

@test "lib/lock.sh: niet-blokkerend, vrijgeven en opnieuw verkrijgen" {
    export PRIMOUS_RUN_DIR="$BATS_TEST_TMPDIR/run"
    run bash -c '. "$1/lib/lock.sh"
        lock_acquire primous || exit 10
        ( _PRIMOUS_LOCK_FDS=(); lock_acquire primous; echo "tweede=$?" )
        lock_acquire "../x"; echo "ongeldig=$?"
        lock_release primous
        ( _PRIMOUS_LOCK_FDS=(); lock_acquire primous; echo "na-vrijgeven=$? $(lock_holder primous)" )' _ "$ROOT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"tweede=1"* ]]
    [[ "$output" == *"ongeldig=2"* ]]
    [[ "$output" == *"na-vrijgeven=0 pid="* ]]
}

# --- Testhaken en runtimecontext --------------------------------------------------

@test "testhaken: testmap zonder markeringsbestand wordt geweigerd" {
    rm "$PRIMOUS_TEST_ROOT/.primous-test-root"
    run_bootstrap --module preflight
    [ "$status" -eq 2 ]
    [[ "$output" == *"Testhaken geweigerd"* ]]
    [ ! -s "$MOCK_LOG" ]
}

@test "testhaken: testmap die schrijfbaar is voor anderen wordt geweigerd" {
    chmod 777 "$PRIMOUS_TEST_ROOT"
    run_bootstrap --module preflight
    [ "$status" -eq 2 ]
    [[ "$output" == *"schrijfbaar voor groep of anderen"* ]]
    [ ! -s "$MOCK_LOG" ]
}

@test "testhaken: relatief pad of symlink wordt geweigerd" {
    run /usr/bin/env PATH="$BIN" PRIMOUS_TEST_ROOT=root "$SCRIPT" --module preflight </dev/null
    [ "$status" -eq 2 ]
    ln -s "$PRIMOUS_TEST_ROOT" "$BATS_TEST_TMPDIR/link"
    run /usr/bin/env PATH="$BIN" PRIMOUS_TEST_ROOT="$BATS_TEST_TMPDIR/link" "$SCRIPT" --module preflight </dev/null
    [ "$status" -eq 2 ]
    [ ! -s "$MOCK_LOG" ]
}

@test "testhaken: losse testhaak zonder testcontext wordt geweigerd, vóór sudo" {
    run /usr/bin/env -u PRIMOUS_TEST_ROOT PATH="$BIN" PRIMOUS_TEST_TTY=1 "$SCRIPT" --yes </dev/null
    [ "$status" -eq 2 ]
    [[ "$output" == *"Testhaak PRIMOUS_TEST_TTY is gezet zonder geldige testcontext"* ]]
    [ ! -s "$MOCK_LOG" ]
}

@test "testhaken: testmap van een andere gebruiker wordt geweigerd (rootuitvoering)" {
    # Bij een rootuitvoering moet de testmap van root zijn; een gewone gebruiker kan
    # die niet aanmaken. Getest via de controlefunctie met een andere uid.
    other=0
    [[ $EUID -ne 0 ]] || other=65534
    run bash -c '. "$1/lib/core.sh"; core_test_root_check "$2" "$3"' _ "$ROOT" "$PRIMOUS_TEST_ROOT" "$other"
    [ "$status" -eq 1 ]
    [[ "$output" == *"niet van de uitvoerende gebruiker"* ]]
    run bash -c '. "$1/lib/core.sh"; core_test_root_check "$2" "$3"' _ "$ROOT" "$PRIMOUS_TEST_ROOT" "$EUID"
    [ "$status" -eq 0 ]
}

@test "zonder testcontext en zonder root: rechtenverhoging via sudo" {
    [[ $EUID -ne 0 ]] || skip "draait als root; een echte uitvoering wordt hier bewust niet gestart"
    run /usr/bin/env -u PRIMOUS_TEST_ROOT PATH="$BIN" "$SCRIPT" --yes </dev/null
    [ "$status" -eq 99 ]
    called_prefix "sudo -- $SCRIPT --yes"
}

@test "oorspronkelijke gebruiker wordt vastgelegd (SUDO_UID)" {
    getent passwd 65534 >/dev/null || skip "uid 65534 bestaat niet"
    name="$(getent passwd 65534 | cut -d: -f1)"
    run /usr/bin/env PATH="$BIN" SUDO_UID=65534 "$SCRIPT" --module preflight </dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"namens $name (uid 65534)"* ]]
}

@test "ongeldige oorspronkelijke gebruiker: exitcode 2" {
    run /usr/bin/env PATH="$BIN" SUDO_UID=abc "$SCRIPT" --module preflight </dev/null
    [ "$status" -eq 2 ]
    [[ "$output" == *"Ongeldige oorspronkelijke gebruiker"* ]]
}

# --- Modulecontract ----------------------------------------------------------------

@test "modulecontract: iedere module definieert alle functies en source heeft geen bijwerkingen" {
    for file in "$ROOT"/modules/*.sh; do
        id="$(basename "$file" .sh)"
        # shellcheck disable=SC2016 # het script krijgt de waarden als argumenten
        run /usr/bin/env PATH="$BIN" bash -c '. "$1/lib/core.sh"; . "$1/lib/pro.sh"; . "$2"
            for fn in describe requires preflight plan apply validate; do
                declare -F "mod_${3}_$fn" >/dev/null || { echo "ontbreekt: mod_${3}_$fn"; exit 1; }
            done' _ "$ROOT" "$file" "$id"
        [ "$status" -eq 0 ]
        [ -z "$output" ]
    done
    [ ! -s "$MOCK_LOG" ]
}

@test "modulecontract: iedere module staat in de keten en omgekeerd" {
    run /usr/bin/env -u PRIMOUS_TEST_ROOT PATH="$BIN" "$SCRIPT" --list-modules </dev/null
    [ "$status" -eq 0 ]
    for file in "$ROOT"/modules/*.sh; do
        id="$(basename "$file" .sh)"
        grep -qE "^$id +module " <<<"$output"
    done
    while read -r id type _; do
        [[ "$type" == "module" ]] || continue
        [ -f "$ROOT/modules/$id.sh" ]
    done <<<"$output"
}
