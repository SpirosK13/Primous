#!/usr/bin/env bats
# Unittests voor bootstrap.sh. Alle systeemcommando's zijn nep (tests/mocks).

load test_helper

OPTS="-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold"
APT_UPDATE="apt-get update"
APT_UPGRADE="apt-get $OPTS upgrade"
APT_DIST="apt-get $OPTS dist-upgrade"
APT_AUTOREMOVE="apt-get -y autoremove --purge"
APT_USG="apt-get $OPTS install usg"
USG_FIX="usg fix cis_level1_workstation"
USG_AUDIT="usg audit cis_level1_workstation"


setup() { setup_sandbox; }
teardown() {
    if [[ -z "${BATS_TEST_COMPLETED:-}" ]]; then
        show_calls
    fi
}

# --- Opties -----------------------------------------------------------------

@test "--help toont de opties en voert niets uit" {
    run_bootstrap --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"--skip-cis"* ]]
    [[ "$output" == *"--pro-token-file FILE"* ]]
    [[ "$output" == *"Updates en USG-installatie gebeuren wel"* ]]
    [[ "$output" != *"tailoring"* ]]
    [[ "$output" == *"-h, --help"* ]]
    [ ! -s "$MOCK_LOG" ]
}

@test "--version zonder git en zonder VERSION-bestand toont 'onbekend'" {
    # De sandbox heeft geen git in PATH en de repository geen VERSION-bestand;
    # de overige versiescenario's staan in tests/release.bats.
    run_bootstrap --version
    [ "$status" -eq 0 ]
    [ "$output" = "onbekend" ]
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

# --- Alleen updates ---------------------------------------------------------

@test "--skip-cis: apt-stappen in de juiste volgorde, geen pro of usg" {
    run_bootstrap --skip-cis
    [ "$status" -eq 0 ]
    called_before "$APT_UPDATE" "$APT_UPGRADE"
    called_before "$APT_UPGRADE" "$APT_DIST"
    called_before "$APT_DIST" "$APT_AUTOREMOVE"
    not_called_prefix "pro"
    not_called_prefix "usg"
    [[ "$output" != *"herstart"* ]]
}

@test "herstartmelding als reboot-required bestaat" {
    touch "$PRIMOUS_TEST_REBOOT_REQUIRED"
    run_bootstrap --skip-cis
    [ "$status" -eq 0 ]
    [[ "$output" == *"herstart is nodig"* ]]
}

# --- Voorbereiding: controles vóór de updates -------------------------------

@test "niet-ondersteunde Ubuntu-versie: stopt vóór koppelen en updates" {
    printf 'ID=ubuntu\nVERSION_ID="25.10"\n' >"$PRIMOUS_TEST_OS_RELEASE"
    printf 'TOKEN\n' >"$BATS_TEST_TMPDIR/token"
    run_bootstrap --yes --pro-token-file "$BATS_TEST_TMPDIR/token"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Ubuntu 25.10 wordt niet ondersteund"* ]]
    [[ "$output" == *"20.04 22.04 24.04"* ]]
    not_called_prefix "pro"
    no_apt_calls
}

@test "Ubuntu zonder VERSION_ID: stopt vóór de updates" {
    printf 'ID=ubuntu\n' >"$PRIMOUS_TEST_OS_RELEASE"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"Ubuntu onbekend wordt niet ondersteund"* ]]
    no_apt_calls
}

@test "Ubuntu 22.04 wordt ondersteund" {
    printf 'ID=ubuntu\nVERSION_ID="22.04"\n' >"$PRIMOUS_TEST_OS_RELEASE"
    pro_attached
    run_bootstrap --audit-only
    [ "$status" -eq 0 ]
    called "$USG_AUDIT"
}

@test "niet-ondersteunde versie met --skip-cis: updates gaan door" {
    printf 'ID=ubuntu\nVERSION_ID="25.10"\n' >"$PRIMOUS_TEST_OS_RELEASE"
    run_bootstrap --skip-cis
    [ "$status" -eq 0 ]
    called "$APT_DIST"
}

@test "geen Ubuntu: stopt vóór de updates" {
    printf 'ID=debian\n' >"$PRIMOUS_TEST_OS_RELEASE"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"alleen beschikbaar voor Ubuntu (gevonden: debian)"* ]]
    no_apt_calls
}

@test "pro ontbreekt: stopt vóór de updates" {
    rm "$BIN/pro"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"'pro' ontbreekt"* ]]
    no_apt_calls
}

@test "niet gekoppeld en geen terminal: stopt vóór de updates" {
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"niet aan Ubuntu Pro gekoppeld"* ]]
    [[ "$output" == *"--pro-token-file"* ]]
    no_apt_calls
}

@test "geen terminal en geen --yes: stopt vóór de updates" {
    pro_attached
    run_bootstrap
    [ "$status" -eq 1 ]
    [[ "$output" == *"vraagt om bevestiging"* ]]
    no_apt_calls
}

# --- Koppelen met Ubuntu Pro ------------------------------------------------

@test "--pro-token-file: koppelt via attach-config met rechten 600" {
    printf '  GEHEIM-TOKEN-123 \n' >"$BATS_TEST_TMPDIR/token"
    run_bootstrap --pro-token-file "$BATS_TEST_TMPDIR/token" --audit-only
    [ "$status" -eq 0 ]
    called_prefix "pro attach --attach-config "
    [ "$(cat "$MOCK_STATE/attach_config")" = "token: 'GEHEIM-TOKEN-123'" ]
    [ "$(cat "$MOCK_STATE/attach_config_mode")" = "600" ]
}

@test "--pro-token-file: token staat nooit in een aanroep of in de uitvoer" {
    printf 'GEHEIM-TOKEN-123\n' >"$BATS_TEST_TMPDIR/token"
    run_bootstrap --pro-token-file "$BATS_TEST_TMPDIR/token" --audit-only
    [ "$status" -eq 0 ]
    not_in_file "GEHEIM-TOKEN-123" "$MOCK_LOG"
    [[ "$output" != *"GEHEIM-TOKEN-123"* ]]
}

@test "--pro-token-file: tijdelijk configbestand wordt opgeruimd" {
    printf 'GEHEIM-TOKEN-123\n' >"$BATS_TEST_TMPDIR/token"
    run_bootstrap --pro-token-file "$BATS_TEST_TMPDIR/token" --audit-only
    [ "$status" -eq 0 ]
    [ -z "$(ls -A "$TMPDIR")" ]
}

@test "tokenbestand: pro attach meldt succes maar koppelt niet: stopt" {
    touch "$MOCK_STATE/attach_noop"
    printf 'TOKEN\n' >"$BATS_TEST_TMPDIR/token"
    run_bootstrap --pro-token-file "$BATS_TEST_TMPDIR/token" --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"Koppelen met Ubuntu Pro is niet gelukt"* ]]
    no_apt_calls
}

@test "koppelen met tokenbestand mislukt: stopt vóór de updates" {
    touch "$MOCK_STATE/attach_fails"
    printf 'FOUT-TOKEN\n' >"$BATS_TEST_TMPDIR/token"
    run_bootstrap --pro-token-file "$BATS_TEST_TMPDIR/token" --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"Koppelen met Ubuntu Pro is niet gelukt"* ]]
    no_apt_calls
    [ -z "$(ls -A "$TMPDIR")" ]
}

@test "al gekoppeld: geen pro attach" {
    pro_attached
    run_bootstrap --audit-only
    [ "$status" -eq 0 ]
    not_called_prefix "pro attach"
    [[ "$output" == *"Ubuntu Pro: gekoppeld"* ]]
}

@test "interactief: koppelen via de browser mislukt: stopt vóór de updates" {
    touch "$MOCK_STATE/attach_fails"
    run_bootstrap_tty $'1'
    [ "$status" -eq 1 ]
    [[ "$output" == *"Koppelen met Ubuntu Pro is niet gelukt"* ]]
    no_apt_calls
}

@test "interactief: leeg token wordt geweigerd" {
    run_bootstrap_tty $'2\n'
    [ "$status" -eq 1 ]
    [[ "$output" == *"Leeg Ubuntu Pro-token"* ]]
    no_apt_calls
}

# --- Interactief ------------------------------------------------------------

@test "interactief keuze 1: koppelen via de browser (pro attach zonder token)" {
    run_bootstrap_tty $'1\nj'
    [ "$status" -eq 0 ]
    called "pro attach"
    called "$USG_FIX"
}

@test "interactief keuze 2: token invoeren, niet zichtbaar in uitvoer" {
    run_bootstrap_tty $'2\nGETYPT-TOKEN\nj'
    [ "$status" -eq 0 ]
    [ "$(cat "$MOCK_STATE/attach_config")" = "token: 'GETYPT-TOKEN'" ]
    [[ "$output" != *"GETYPT-TOKEN"* ]]
    called "$USG_FIX"
}

@test "interactief keuze 3: CIS overslaan, updates wel" {
    run_bootstrap_tty $'3'
    [ "$status" -eq 0 ]
    called "$APT_DIST"
    not_called_prefix "pro attach"
    not_called_prefix "usg"
}

@test "interactief keuze 4: stoppen zonder updates" {
    run_bootstrap_tty $'4'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Gestopt."* ]]
    no_apt_calls
}

@test "interactief: bevestiging 'n' slaat CIS over, updates wel" {
    pro_attached
    run_bootstrap_tty $'n'
    [ "$status" -eq 0 ]
    [[ "$output" == *"overgeslagen op verzoek"* ]]
    called "$APT_DIST"
    not_called_prefix "usg"
}

@test "interactief: bevestiging gebeurt vóór de updates" {
    pro_attached
    run_bootstrap_tty $'j'
    [ "$status" -eq 0 ]
    # read -p toont de vraag alleen bij een echte terminal; de waarschuwing wel.
    [[ "$output" == *"wijzigt systeembrede instellingen"* ]]
    called_before "$APT_AUTOREMOVE" "$USG_FIX"
}

# --- CIS met USG ------------------------------------------------------------

@test "--yes: usg inschakelen, installeren, fix en audit na de updates" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    called "pro enable usg --assume-yes"
    called_before "$APT_AUTOREMOVE" "pro enable usg --assume-yes"
    called_before "pro enable usg --assume-yes" "$APT_USG"
    called_before "$APT_USG" "$USG_FIX"
    called_before "$USG_FIX" "$USG_AUDIT"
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

@test "--audit-only: geen usg fix en geen herstartmelding" {
    pro_attached
    run_bootstrap --audit-only
    [ "$status" -eq 0 ]
    not_called_prefix "usg fix"
    called "$USG_AUDIT"
    [[ "$output" != *"herstart"* ]]
}

@test "usg krijgt altijd het vaste profiel, zonder tailoringbestand" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    called "$USG_FIX"
    called "$USG_AUDIT"
    run grep -c -- "--tailoring-file" "$MOCK_LOG"
    [ "$output" = "0" ]
}

@test "audit met niet-geslaagde regels: waarschuwing en telling, exitcode 0" {
    pro_attached
    touch "$MOCK_STATE/audit_fails"
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"Uitslag: 2 geslaagd, 1 niet geslaagd, 0 fout/onbekend"* ]]
    [[ "$output" == *"Niet alle CIS-regels zijn geslaagd"* ]]
    [[ "$output" == *"usg-results-test.xml"* ]]
    [[ "$output" == *"Klaar"* ]]
}

@test "audit alles geslaagd: telling, geen waarschuwing" {
    pro_attached
    run_bootstrap --audit-only
    [ "$status" -eq 0 ]
    [[ "$output" == *"Uitslag: 2 geslaagd, 0 niet geslaagd, 0 fout/onbekend"* ]]
    [[ "$output" != *"Niet alle CIS-regels"* ]]
}

@test "audit met een regel met uitslag 'error': waarschuwing" {
    pro_attached
    touch "$MOCK_STATE/audit_rule_error"
    run_bootstrap --audit-only
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 fout/onbekend"* ]]
    [[ "$output" == *"Niet alle CIS-regels zijn geslaagd"* ]]
}

@test "audit kon niet worden uitgevoerd: fatale fout" {
    pro_attached
    touch "$MOCK_STATE/audit_error"
    run_bootstrap --audit-only
    [ "$status" -eq 1 ]
    [[ "$output" == *"de audit is niet uitgevoerd"* ]]
    [[ "$output" != *"Klaar"* ]]
}

@test "audit zonder foutcode maar zonder rapport: fatale fout" {
    pro_attached
    touch "$MOCK_STATE/audit_no_report"
    run_bootstrap --audit-only
    [ "$status" -eq 1 ]
    [[ "$output" == *"geen nieuw XML-rapport"* ]]
}

@test "audit met alleen een HTML-rapport: fatale fout" {
    pro_attached
    touch "$MOCK_STATE/audit_html_only"
    run_bootstrap --audit-only
    [ "$status" -eq 1 ]
    [[ "$output" == *"geen nieuw XML-rapport"* ]]
}

@test "audit met leeg XML-rapport: fatale fout" {
    pro_attached
    touch "$MOCK_STATE/audit_empty_report"
    run_bootstrap --audit-only
    [ "$status" -eq 1 ]
    [[ "$output" == *"Het auditrapport is ongeldig (onleesbaar of onvolledig"* ]]
    [[ "$output" != *"Klaar"* ]]
}

@test "audit met afgebroken XML-rapport: fatale fout" {
    pro_attached
    touch "$MOCK_STATE/audit_partial_report"
    run_bootstrap --audit-only
    [ "$status" -eq 1 ]
    [[ "$output" == *"Het auditrapport is ongeldig (onleesbaar of onvolledig"* ]]
}

@test "audit met XML zonder uitgevoerde regels: fatale fout" {
    pro_attached
    touch "$MOCK_STATE/audit_no_results"
    run_bootstrap --audit-only
    [ "$status" -eq 1 ]
    [[ "$output" == *"bevat geen uitgevoerde CIS-regels"* ]]
}

@test "audit: een oud rapport telt niet mee" {
    pro_attached
    printf '<?xml version="1.0"?><B><rule-result><result>pass</result></rule-result></B>\n' \
        >"$PRIMOUS_TEST_USG_DIR/usg-results-oud.xml"
    touch -d "2020-01-01" "$PRIMOUS_TEST_USG_DIR/usg-results-oud.xml"
    touch "$MOCK_STATE/audit_error"
    run_bootstrap --audit-only
    [ "$status" -eq 1 ]
    [[ "$output" == *"de audit is niet uitgevoerd"* ]]
}

@test "usg fix mislukt: script stopt, geen audit" {
    pro_attached
    touch "$MOCK_STATE/fix_fails"
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    not_called_prefix "usg audit"
    [[ "$output" != *"Klaar"* ]]
}

@test "sudo wordt nooit aangeroepen in de tests" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    not_called_prefix "sudo"
}

# --- Firewall: standaard weigeren ----------------------------------------------

@test "firewall: na usg fix en vóór usg audit geladen" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    NFT_LOAD="nft -f $PRIMOUS_TEST_NFT_DIR/nftables.conf"
    called "$NFT_LOAD"
    called_before "$USG_FIX" "$NFT_LOAD"
    called_before "$NFT_LOAD" "$USG_AUDIT"
    [[ "$output" == *"Firewall: standaard weigeren actief"* ]]
}

@test "firewall: syntax wordt gecontroleerd vóór er iets verandert" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    called_prefix "nft -c -f "
    called_before "$(grep '^nft -c -f ' "$MOCK_LOG" | head -1)" "nft -f $PRIMOUS_TEST_NFT_DIR/nftables.conf"
}

@test "firewall: geïnstalleerde bestanden zijn juist en voldoen aan de CIS-controles" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    cmp "$ROOT/files/nftables/inet-filter.rules" "$PRIMOUS_TEST_NFT_DIR/inet-filter.rules"
    [ "$(stat -c '%a' "$PRIMOUS_TEST_NFT_DIR/inet-filter.rules")" = "600" ]
    grep -qx 'flush ruleset' "$PRIMOUS_TEST_NFT_DIR/nftables.conf"
    grep -qx "include \"$PRIMOUS_TEST_NFT_DIR/inet-filter.rules\"" "$PRIMOUS_TEST_NFT_DIR/nftables.conf"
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
    cp "$PRIMOUS_TEST_NFT_DIR/inet-filter.rules" "$BATS_TEST_TMPDIR/oud.rules"
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    backup="$(ls "$PRIMOUS_TEST_NFT_DIR"/inet-filter.rules.primous-bak-*)"
    cmp "$BATS_TEST_TMPDIR/oud.rules" "$backup"
    ls "$PRIMOUS_TEST_NFT_DIR"/nftables.conf.primous-bak-*
}

@test "firewall: twee keer draaien geeft hetzelfde resultaat" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    cp "$PRIMOUS_TEST_NFT_DIR/nftables.conf" "$BATS_TEST_TMPDIR/conf1"
    cp "$PRIMOUS_TEST_NFT_DIR/inet-filter.rules" "$BATS_TEST_TMPDIR/rules1"
    sleep 1
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    cmp "$BATS_TEST_TMPDIR/conf1" "$PRIMOUS_TEST_NFT_DIR/nftables.conf"
    cmp "$BATS_TEST_TMPDIR/rules1" "$PRIMOUS_TEST_NFT_DIR/inet-filter.rules"
}

@test "firewall: ongeldige regels: niets veranderd, script stopt" {
    pro_attached
    touch "$MOCK_STATE/nft_check_fails"
    cp "$PRIMOUS_TEST_NFT_DIR/nftables.conf" "$BATS_TEST_TMPDIR/conf0"
    cp "$PRIMOUS_TEST_NFT_DIR/inet-filter.rules" "$BATS_TEST_TMPDIR/rules0"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"ongeldig; er is niets veranderd"* ]]
    cmp "$BATS_TEST_TMPDIR/conf0" "$PRIMOUS_TEST_NFT_DIR/nftables.conf"
    cmp "$BATS_TEST_TMPDIR/rules0" "$PRIMOUS_TEST_NFT_DIR/inet-filter.rules"
    not_called_prefix "nft -f"
    not_called_prefix "usg audit"
}

@test "firewall: laden mislukt: vorige configuratie teruggezet en opnieuw geladen" {
    pro_attached
    touch "$MOCK_STATE/nft_load_fails"
    cp "$PRIMOUS_TEST_NFT_DIR/nftables.conf" "$BATS_TEST_TMPDIR/conf0"
    cp "$PRIMOUS_TEST_NFT_DIR/inet-filter.rules" "$BATS_TEST_TMPDIR/rules0"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"vorige configuratie wordt teruggezet"* ]]
    cmp "$BATS_TEST_TMPDIR/conf0" "$PRIMOUS_TEST_NFT_DIR/nftables.conf"
    cmp "$BATS_TEST_TMPDIR/rules0" "$PRIMOUS_TEST_NFT_DIR/inet-filter.rules"
    [ "$(grep -c "^nft -f $PRIMOUS_TEST_NFT_DIR/nftables.conf$" "$MOCK_LOG")" -eq 2 ]
    not_called_prefix "usg audit"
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
    called "$USG_AUDIT"
}

@test "firewall: niet bij --audit-only of --skip-cis" {
    pro_attached
    run_bootstrap --audit-only
    [ "$status" -eq 0 ]
    not_called_prefix "nft "
    : >"$MOCK_LOG"
    run_bootstrap --skip-cis
    [ "$status" -eq 0 ]
    not_called_prefix "nft "
}
