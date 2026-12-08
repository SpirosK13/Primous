#!/usr/bin/env bats
# shellcheck disable=SC2016  # letterlijke $(...) en `...` zijn hier bedoeld als data
# Tests voor de bootstrapconfiguratie (issue #14, B9): lib/py/config.py en
# lib/config.sh. Alles draait in een tijdelijke testmap (PRIMOUS_TEST_ROOT);
# /etc/primous en andere systeembestanden worden nooit aangeraakt.
#
# PRIMOUS_TEST_ROOT wordt bij uitvoering als root bewust geweigerd; draai deze
# tests daarom als gewone gebruiker (zoals in CI). Als root worden ze
# overgeslagen met een melding (zie docs/TESTING.md).

setup() {
    if ((EUID == 0)); then
        skip "configuratietests draaien als niet-root (PRIMOUS_TEST_ROOT wordt bij root geweigerd)"
    fi
    umask 022
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    CFG="$ROOT/lib/py/config.py"
    TR="$BATS_TEST_TMPDIR/root"
    mkdir -p "$TR/etc/primous"
    chmod 0755 "$TR" "$TR/etc"
    chmod 0700 "$TR/etc/primous"
    export PRIMOUS_TEST_ROOT="$TR"
    LOCAL="$TR/etc/primous/bootstrap.json"
    INPUT="$TR/etc/primous/input.json"
    export PRIMOUS_ROOT="$ROOT"
}

cfg() { python3 -I "$CFG" "$@"; }

# Schrijft een lokaal configuratiebestand met veilige rechten.
write_file() {
    printf '%s' "$2" >"$1"
    chmod 0600 "$1"
}
write_local() { write_file "$LOCAL" "$1"; }

VALID='{"schema_version": 1, "fqdn": "ws01.example.org"}'

# Valideert JSON van stdin; verwacht exitcode 2 en een melding.
refused_stdin() {
    run cfg validate --stdin <<<"$1"
    echo "$output"
    [ "$status" -eq 2 ]
    [[ "$output" == *"config: FOUT:"* ]]
}

# Kopie van de installatie (code + beleid) voor tests met gewijzigd beleid.
make_install() {
    INST="$BATS_TEST_TMPDIR/inst"
    rm -rf "$INST"
    mkdir -p "$INST/lib/py" "$INST/policy"
    cp "$ROOT/lib/py/config.py" "$INST/lib/py/"
    cp "$ROOT/lib/config.sh" "$INST/lib/"
    cp "$ROOT"/policy/bootstrap.schema.json "$ROOT"/policy/defaults.json "$INST/policy/"
}

# Past een JSON-bestand aan met een Python-expressie op 'd' (alleen testcode).
edit_json() {
    python3 -I -c 'import json,sys
p = sys.argv[1]
with open(p) as f:
    d = json.load(f)
exec(sys.argv[2])
with open(p, "w") as f:
    json.dump(d, f)' "$1" "$2"
}

# --- Centraal beleid ---------------------------------------------------------------

@test "centraal: schema en standaardwaarden in Git zijn geldig" {
    run cfg validate --central
    [ "$status" -eq 0 ]
    [[ "$output" == *"versie 1"* ]]
}

@test "centraal: standaardwaarden volgen Epic #6 (locale, DNS, NTS) en hebben geen FQDN" {
    run python3 -I -c 'import json,sys
d = json.load(open(sys.argv[1]))
assert "fqdn" not in d
assert d["locale"]["system"] == "en_US.UTF-8"
assert d["locale"]["regional"] == "nl_NL.UTF-8"
assert d["locale"]["timezone"] == "Europe/Amsterdam"
assert d["locale"]["keyboard"] == {"layout": "us", "variant": "intl", "model": "pc105"}
assert d["dns"]["providers"] == ["quad9_unfiltered", "restena", "digitalcourage"]
assert d["dns"]["dot"] is True and d["dns"]["dnssec"] is True
assert d["nts"]["providers"] == ["timenl", "netnod", "ptb"]
assert d["nts"]["min_sources"] >= 3 and d["nts"]["nts_only"] is True
' "$ROOT/policy/defaults.json"
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "centraal: verzwakte centrale standaardwaarde wordt door het schema geweigerd" {
    make_install
    edit_json "$INST/policy/defaults.json" 'd["dns"]["dot"] = False'
    run python3 -I "$INST/lib/py/config.py" validate --central
    [ "$status" -eq 2 ]
    [[ "$output" == *"dns.dot"*"afzwakken"* ]]
}

@test "centraal: FQDN als centrale standaardwaarde wordt geweigerd" {
    make_install
    edit_json "$INST/policy/defaults.json" 'd["fqdn"] = "a.example.org"'
    run python3 -I "$INST/lib/py/config.py" validate --central
    [ "$status" -eq 2 ]
    [[ "$output" == *"fqdn mag geen standaardwaarde"* ]]
}

@test "centraal: ontbrekende standaardwaarde en onbekend schema-attribuut worden geweigerd" {
    make_install
    edit_json "$INST/policy/defaults.json" 'del d["locale"]["timezone"]'
    run python3 -I "$INST/lib/py/config.py" validate --central
    [ "$status" -eq 2 ]
    [[ "$output" == *"locale.timezone"* ]]

    make_install
    edit_json "$INST/policy/bootstrap.schema.json" 'd["root"]["properties"]["fqdn"]["exec"] = "x"'
    run python3 -I "$INST/lib/py/config.py" validate --central
    [ "$status" -eq 2 ]
    [[ "$output" == *"onbekende attributen"* ]]
}

@test "centraal: secretveld in het schema wordt geweigerd" {
    make_install
    edit_json "$INST/policy/bootstrap.schema.json" 'd["root"]["properties"]["luks_passphrase"] = {"type": "string", "override": "allowed"}'
    run python3 -I "$INST/lib/py/config.py" validate --central
    [ "$status" -eq 2 ]
    [[ "$output" == *"secret"* ]]
}

@test "centraal: symlink of wereldschrijfbaar beleidsbestand wordt geweigerd" {
    make_install
    mv "$INST/policy/defaults.json" "$INST/policy/echt.json"
    ln -s echt.json "$INST/policy/defaults.json"
    run python3 -I "$INST/lib/py/config.py" validate --central
    [ "$status" -eq 2 ]

    make_install
    chmod 0666 "$INST/policy/defaults.json"
    run python3 -I "$INST/lib/py/config.py" validate --central
    [ "$status" -eq 2 ]
    [[ "$output" == *"wereldschrijfbaar"* ]]
}

# --- Eerste en herhaalde uitvoering (decide) -----------------------------------------

@test "eerste run: --yes zonder configuratie stopt (FQDN verplicht)" {
    run cfg decide --assume-yes 1 --interactive 0
    [ "$status" -eq 2 ]
    [[ "$output" == *"FQDN is verplicht bij de eerste uitvoering"* ]]
    [ -z "$(find "$TR/etc/primous" -type f)" ]
}

@test "eerste run: --yes negeert een terminal en vraagt nooit" {
    run cfg decide --assume-yes 1 --interactive 1
    [ "$status" -eq 2 ]
}

@test "eerste run: interactief wordt om de FQDN gevraagd" {
    run cfg decide --assume-yes 0 --interactive 1
    [ "$status" -eq 0 ]
    [ "$output" = "ask" ]
}

@test "eerste run: zonder terminal en zonder --yes stopt" {
    run cfg decide --assume-yes 0 --interactive 0
    [ "$status" -eq 2 ]
}

@test "eerste run: --yes met vooraf aangeleverde geldige configuratie" {
    write_file "$INPUT" "$VALID"
    run cfg decide --assume-yes 1 --interactive 0 --input "$INPUT"
    [ "$status" -eq 0 ]
    [ "$output" = "use_input" ]
}

@test "eerste run: vooraf aangeleverde ongeldige configuratie wordt geweigerd" {
    write_file "$INPUT" '{"schema_version": 1, "fqdn": "ws01.example.org", "dns": {"dot": false}}'
    run cfg decide --assume-yes 1 --interactive 0 --input "$INPUT"
    [ "$status" -eq 2 ]
    write_file "$INPUT" '{"schema_version": 1}'
    run cfg decide --assume-yes 1 --interactive 0 --input "$INPUT"
    [ "$status" -eq 2 ]
    [[ "$output" == *"fqdn ontbreekt"* ]]
}

@test "herhaalde run: opgeslagen configuratie wordt hergebruikt (--yes en interactief)" {
    write_local "$VALID"
    run cfg decide --assume-yes 1 --interactive 0
    [ "$status" -eq 0 ]
    [ "$output" = "reuse" ]
    run cfg decide --assume-yes 0 --interactive 1
    [ "$status" -eq 0 ]
    [ "$output" = "reuse" ]
}

@test "herhaalde run: ongeldige opgeslagen configuratie wordt nooit stilzwijgend vervangen" {
    write_local '{"schema_version": 1, "fqdn": "ws01.example.org", "nts": {"insecure_fallback": true}}'
    run cfg decide --assume-yes 1 --interactive 0
    [ "$status" -eq 2 ]
    run cfg decide --assume-yes 0 --interactive 1
    [ "$status" -eq 2 ]
}

@test "herhaalde run: aangeleverde configuratie gaat voor de opgeslagen (M14c)" {
    write_local "$VALID"
    write_file "$INPUT" '{"schema_version": 1, "fqdn": "ws02.example.org"}'
    run cfg decide --assume-yes 1 --interactive 0 --input "$INPUT"
    [ "$status" -eq 0 ]
    [ "$output" = "use_input" ]
}

@test "decide: ongeldige vlagwaarden worden geweigerd" {
    run cfg decide --assume-yes ja --interactive 0
    [ "$status" -eq 2 ]
    run cfg decide --interactive 0
    [ "$status" -eq 2 ]
}

# --- set: nieuwe configuratie produceren -------------------------------------------

@test "set: nieuwe configuratie met FQDN is geldig en genormaliseerd" {
    run cfg set --new fqdn=WS01.Example.ORG locale.timezone=Europe/Brussels dns.providers=restena,quad9_unfiltered
    [ "$status" -eq 0 ]
    [[ "$output" == *'"fqdn": "ws01.example.org"'* ]]
    write_local "$output"
    run cfg validate
    [ "$status" -eq 0 ]
    [ "$(cfg get --array dns.providers | tr '\0' ' ')" = "restena quad9_unfiltered " ]
}

@test "set: bestaande configuratie wordt aangevuld en --unset herstelt de standaard" {
    write_local '{"schema_version": 1, "fqdn": "ws01.example.org", "locale": {"timezone": "Europe/Brussels"}}'
    run cfg set locale.keyboard.variant=
    [ "$status" -eq 0 ]
    [[ "$output" == *'"variant": ""'* ]]
    [[ "$output" == *'"timezone": "Europe/Brussels"'* ]]
    run cfg set --unset locale.timezone
    [ "$status" -eq 0 ]
    [[ "$output" != *"timezone"* ]]
    [[ "$output" != *'"locale"'* ]]
}

@test "set: vergrendelde, centrale en onbekende sleutels worden geweigerd" {
    write_local "$VALID"
    local kv
    for kv in dns.dot=false dns.approved_providers=restena limits.log_retention_days=1 \
        firewall.output_policy=accept nts.insecure_fallback=true onbekend=1 dns=x; do
        run cfg set "$kv"
        echo "$kv: $output"
        [ "$status" -eq 2 ]
    done
}

@test "set: shell-metatekens in waarden worden geweigerd en nooit uitgevoerd" {
    local v
    cd "$BATS_TEST_TMPDIR"
    for v in '$(touch PWNED)' '`touch PWNED`' 'a.example.org;touch PWNED' 'a.example.org && touch PWNED' \
        "a.example.org'" 'a.example.org|touch PWNED' $'a.example.org\ntouch PWNED'; do
        run cfg set --new "fqdn=$v"
        [ "$status" -eq 2 ]
    done
    [ ! -e "$BATS_TEST_TMPDIR/PWNED" ]
}

@test "set: verzwakking via een te kleine providerselectie wordt geweigerd" {
    run cfg set --new fqdn=ws01.example.org nts.providers=ptb
    [ "$status" -eq 2 ]
    [[ "$output" == *"minimaal 3 vereist"* ]]
    run cfg set --new fqdn=ws01.example.org nts.min_sources=2
    [ "$status" -eq 2 ]
    run cfg set --new fqdn=ws01.example.org nts.min_sources=4 nts.providers=timenl,ptb
    [ "$status" -eq 0 ]
}

# --- Strikte validatie en kwaadaardige invoer ----------------------------------------

@test "validatie: geldige minimale lokale configuratie" {
    run cfg validate --stdin <<<"$VALID"
    [ "$status" -eq 0 ]
    write_local "$VALID"
    run cfg validate "$LOCAL"
    [ "$status" -eq 0 ]
}

@test "validatie: dubbele sleutels (hoogste niveau en genest)" {
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "fqdn": "b.example.org"}'
    [[ "$output" == *"dubbele sleutel"* ]]
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "locale": {"timezone": "UTC", "timezone": "Europe/Amsterdam"}}'
    [[ "$output" == *"dubbele sleutel"* ]]
}

@test "validatie: onbekende sleutels (hoogste niveau en genest)" {
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "extra": 1}'
    [[ "$output" == *"onbekende sleutel"* ]]
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "dns": {"resolver": "x"}}'
    [[ "$output" == *"dns.resolver"* ]]
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "status": "validated"}'
}

@test "validatie: NaN, Infinity en -Infinity worden geweigerd" {
    local v
    for v in NaN Infinity -Infinity; do
        refused_stdin "{\"schema_version\": 1, \"fqdn\": \"a.example.org\", \"nts\": {\"min_sources\": $v}}"
        [[ "$output" == *"niet-standaard JSON-waarde"* ]]
    done
}

@test "validatie: drijvende komma, te grote getallen en verkeerde types" {
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "nts": {"min_sources": 4.0}}'
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "nts": {"min_sources": 4e0}}'
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "nts": {"min_sources": 99999999999999999999999}}'
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "nts": {"min_sources": "4"}}'
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "nts": {"min_sources": true}}'
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "nts": {"min_sources": 17}}'
    refused_stdin '{"schema_version": 1, "fqdn": ["a.example.org"]}'
    refused_stdin '{"schema_version": "1", "fqdn": "a.example.org"}'
    refused_stdin '["schema_version", 1]'
    refused_stdin '{"schema_version": 1, "fqdn": null}'
}

@test "validatie: ongeldige FQDN's" {
    local v
    for v in localhost -a.example.org a-.example.org a..example.org a.example.org. \
        A_B.example.org 1.2.3.4 "$(printf 'a%.0s' {1..64}).example.org" 'a b.example.org'; do
        refused_stdin "{\"schema_version\": 1, \"fqdn\": \"$v\"}"
    done
}

@test "validatie: extreem grote invoer wordt geweigerd" {
    python3 -I -c 'import sys; sys.stdout.write("{\"schema_version\": 1, \"fqdn\": \"a.example.org\"" + " " * 70000 + "}")' >"$BATS_TEST_TMPDIR/groot.json"
    run cfg validate --stdin <"$BATS_TEST_TMPDIR/groot.json"
    [ "$status" -eq 2 ]
    [[ "$output" == *"groter dan 65536 bytes"* ]]
    cp "$BATS_TEST_TMPDIR/groot.json" "$LOCAL"
    chmod 0600 "$LOCAL"
    run cfg validate
    [ "$status" -eq 2 ]
    [[ "$output" == *"groter dan"* ]]
}

@test "validatie: extreem diep geneste invoer wordt geweigerd" {
    local deep
    deep="$(python3 -I -c 'print("{\"schema_version\": 1, \"x\": " + "[" * 30000 + "]" * 30000 + "}")')"
    refused_stdin "$deep"
    [[ "$output" == *"dieper genest"* ]]
    refused_stdin '{"schema_version": 1, "a": {"b": {"c": {"d": {"e": {"f": {"g": {"h": {}}}}}}}}}'
    [[ "$output" == *"dieper genest"* ]]
}

@test "validatie: stuurtekens, ANSI-escapes, bidi-tekens en NUL in tekst worden geweigerd" {
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "locale": {"timezone": "Europe/\u001b[31mX"}}'
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "locale": {"timezone": "Europe/‮X"}}'
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org\u0000.evil"}'
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "locale": {"timezone": "\ud800"}}'
}

@test "validatie: ongeldige UTF-8 en BOM worden geweigerd" {
    run cfg validate --stdin < <(printf '{"schema_version": 1, "fqdn": "a.example.org\xff"}')
    [ "$status" -eq 2 ]
    [[ "$output" == *"UTF-8"* ]]
    run cfg validate --stdin < <(printf '\xef\xbb\xbf{"schema_version": 1, "fqdn": "a.example.org"}')
    [ "$status" -eq 2 ]
    [[ "$output" == *"BOM"* ]]
}

@test "validatie: secretvelden worden expliciet geweigerd" {
    local k
    for k in password user_password luks_passphrase pro_token secret apiKey private_key credentials; do
        refused_stdin "{\"schema_version\": 1, \"fqdn\": \"a.example.org\", \"$k\": \"x\"}"
        [[ "$output" == *"secret"* ]]
        [[ "$output" != *'"x"'* ]]
    done
    refused_stdin '{"schema_version": 1, "fqdn": "a.example.org", "dns": {"token": "geheim123"}}'
    [[ "$output" != *"geheim123"* ]]
}

@test "verzwakking: vergrendelde centrale beveiligingseisen kunnen lokaal niet worden afgezwakt" {
    local o
    for o in '"dns": {"dot": false}' '"dns": {"dnssec": false}' '"dns": {"plaintext_fallback": true}' \
        '"dns": {"ecs": true}' '"dns": {"filtering": true}' '"dns": {"query_logging": true}' \
        '"dns": {"llmnr": true}' '"dns": {"mdns": true}' '"nts": {"nts_only": false}' \
        '"nts": {"certificate_validation": false}' '"nts": {"insecure_fallback": true}' \
        '"apt": {"https_only": false}' '"apt": {"signature_verification": false}' \
        '"apt": {"unauthorized_ppas": true}' '"updates": {"automatic_reboot": true}' \
        '"updates": {"regular_updates": true}' '"updates": {"security_updates": false}' \
        '"firewall": {"output_policy": "accept"}' '"firewall": {"general_web_access": true}' \
        '"locale": {"rtc_utc": false}' '"locale": {"system": "en_US.ISO-8859-1"}' \
        '"nts": {"min_sources": 2}' '"nts": {"sources_per_provider": 4}' \
        '"dns": {"providers": ["google"]}' '"dns": {"approved_providers": ["quad9_unfiltered"]}' \
        '"nts": {"providers": ["pool_ntp_org"]}' '"limits": {"log_retention_days": 1}' \
        '"timeouts": {"nts_sync_seconds": 1}' '"dns": {"providers": []}'; do
        refused_stdin "{\"schema_version\": 1, \"fqdn\": \"a.example.org\", $o}"
    done
}

@test "verzwakking: herhalen van een vergrendelde waarde en strenger maken is toegestaan" {
    run cfg validate --stdin <<<'{"schema_version": 1, "fqdn": "a.example.org", "dns": {"dot": true}, "nts": {"min_sources": 5}}'
    [ "$status" -eq 0 ]
}

@test "versie: ontbrekende, oudere en nieuwere schemaversie" {
    refused_stdin '{"fqdn": "a.example.org"}'
    [[ "$output" == *"mist schema_version"* ]]
    refused_stdin '{"schema_version": 2, "fqdn": "a.example.org"}'
    [[ "$output" == *"nieuwer"* ]]
    refused_stdin '{"schema_version": 0, "fqdn": "a.example.org"}'
    [[ "$output" == *"migratie vereist"* ]]
}

@test "migrate: huidige versie blijft gelijk; ontbrekende migratie wordt geweigerd" {
    write_local "$VALID"
    run cfg migrate
    [ "$status" -eq 0 ]
    [[ "$output" == *'"schema_version": 1'* ]]
    write_local '{"schema_version": 0, "fqdn": "ws01.example.org"}'
    run cfg migrate
    [ "$status" -eq 2 ]
    run cfg decide --assume-yes 1 --interactive 0
    [ "$status" -eq 2 ]
}

# --- Rechten, eigenaar en symlinks -------------------------------------------------

@test "rechten: groep- of wereldschrijfbaar configuratiebestand wordt geweigerd" {
    write_local "$VALID"
    chmod 0620 "$LOCAL"
    run cfg validate
    [ "$status" -eq 2 ]
    [[ "$output" == *"schrijfbaar door groep of anderen"* ]]
    chmod 0602 "$LOCAL"
    run cfg decide --assume-yes 1 --interactive 0
    [ "$status" -eq 2 ]
    chmod 0644 "$LOCAL"
    run cfg validate
    [ "$status" -eq 0 ]
}

@test "rechten: schrijfbare of ontbrekend beveiligde bovenliggende map wordt geweigerd" {
    write_local "$VALID"
    chmod 0770 "$TR/etc/primous"
    run cfg validate
    [ "$status" -eq 2 ]
    [[ "$output" == *"map"*"schrijfbaar"* ]]
    chmod 0700 "$TR/etc/primous"
    chmod 0757 "$TR/etc"
    run cfg get fqdn
    [ "$status" -eq 2 ]
    # Ook bij een eerste run (bestand ontbreekt) telt een onveilige map.
    chmod 0755 "$TR/etc"
    rm "$LOCAL"
    chmod 0777 "$TR/etc/primous"
    run cfg decide --assume-yes 0 --interactive 1
    [ "$status" -eq 2 ]
}

@test "rechten: symlink als bestand of als bovenliggende map wordt geweigerd" {
    write_file "$TR/elders.json" "$VALID"
    ln -s "$TR/elders.json" "$LOCAL"
    run cfg validate
    [ "$status" -eq 2 ]
    [[ "$output" == *"symlink"* ]]
    rm "$LOCAL"
    mv "$TR/etc/primous" "$TR/etc/echt"
    ln -s echt "$TR/etc/primous"
    write_file "$TR/etc/echt/bootstrap.json" "$VALID"
    run cfg validate
    [ "$status" -eq 2 ]
    [[ "$output" == *"symlink"* ]]
}

@test "rechten: FIFO, map en harde link worden geweigerd zonder te blokkeren" {
    mkfifo -m 0600 "$LOCAL"
    run timeout 10 python3 -I "$CFG" validate
    [ "$status" -eq 2 ]
    [[ "$output" == *"geen gewoon bestand"* ]]
    rm "$LOCAL"
    mkdir -m 0700 "$LOCAL"
    run cfg validate
    [ "$status" -eq 2 ]
    rmdir "$LOCAL"
    write_file "$TR/etc/primous/ander.json" "$VALID"
    ln "$TR/etc/primous/ander.json" "$LOCAL"
    run cfg validate
    [ "$status" -eq 2 ]
    [[ "$output" == *"harde links"* ]]
}

@test "eigenaar: buiten de testmap gelden de productie-eisen (eigenaar root)" {
    mkdir -m 0700 "$BATS_TEST_TMPDIR/buiten"
    write_file "$BATS_TEST_TMPDIR/buiten/bootstrap.json" "$VALID"
    run cfg validate --local "$BATS_TEST_TMPDIR/buiten/bootstrap.json"
    echo "$output"
    [ "$status" -eq 2 ]
    [[ "$output" == *"verwacht uid 0"* || "$output" == *"schrijfbaar door groep of anderen"* ]]
    unset PRIMOUS_TEST_ROOT
    write_file "$BATS_TEST_TMPDIR/buiten/bootstrap.json" "$VALID"
    run cfg validate --local "$BATS_TEST_TMPDIR/buiten/bootstrap.json"
    [ "$status" -eq 2 ]
}

@test "testcontext: onveilige PRIMOUS_TEST_ROOT wordt geweigerd" {
    PRIMOUS_TEST_ROOT="relatief" run cfg validate --central
    [ "$status" -eq 2 ]
    PRIMOUS_TEST_ROOT="$TR/../root" run cfg validate --central
    [ "$status" -eq 2 ]
    chmod 0777 "$TR"
    run cfg validate --central
    [ "$status" -eq 2 ]
    chmod 0755 "$TR"
    ln -s "$TR" "$BATS_TEST_TMPDIR/link"
    PRIMOUS_TEST_ROOT="$BATS_TEST_TMPDIR/link" run cfg validate --central
    [ "$status" -eq 2 ]
}

@test "pad: '..' in een configuratiepad wordt geweigerd" {
    write_local "$VALID"
    run cfg validate --local "$TR/etc/primous/../primous/bootstrap.json"
    [ "$status" -eq 2 ]
}

# --- effective, get en lib/config.sh -----------------------------------------------

@test "effective: centraal + lokaal, genormaliseerd en volledig" {
    write_local '{"schema_version": 1, "fqdn": "ws01.example.org", "locale": {"keyboard": {"layout": "nl"}}}'
    run cfg effective
    [ "$status" -eq 0 ]
    run python3 -I -c 'import json,sys
d = json.loads(sys.stdin.read())
assert list(d)[0] == "schema_version" and d["schema_version"] == 1
assert d["fqdn"] == "ws01.example.org"
assert d["locale"]["keyboard"] == {"layout": "nl", "variant": "intl", "model": "pc105"}
assert d["dns"]["dot"] is True
' <<<"$output"
    [ "$status" -eq 0 ]
    rm "$LOCAL"
    run cfg effective
    [ "$status" -eq 2 ]
    [[ "$output" == *"fqdn ontbreekt"* ]]
    run cfg effective --allow-incomplete
    [ "$status" -eq 0 ]
}

@test "get: NUL-afgesloten uitvoer, juiste types en fail closed" {
    write_local "$VALID"
    run bash -c 'python3 -I "$1" get fqdn | od -An -c | tr -s " "' _ "$CFG"
    [[ "$output" == *"\\0"* ]]
    run cfg get nts.min_sources
    [ "$output" = "3" ]
    run cfg get dns.dot
    [ "$output" = "true" ]
    run cfg get dns.providers
    [ "$status" -eq 2 ]
    run cfg get --array fqdn
    [ "$status" -eq 2 ]
    run cfg get dns
    [ "$status" -eq 2 ]
    run cfg get 'fqdn;id'
    [ "$status" -eq 2 ]
    run cfg get timeouts.nts_sync_seconds
    [ "$status" -eq 2 ]
    [[ "$output" == *"nog niet vastgesteld"*"#18"* ]]
    rm "$LOCAL"
    run cfg get fqdn
    [ "$status" -eq 2 ]
    [[ "$output" == *"verplicht bij de eerste uitvoering"* ]]
}

@test "config.sh: config_get en config_get_array lezen veilig in" {
    write_local '{"schema_version": 1, "fqdn": "ws01.example.org", "dns": {"providers": ["restena", "digitalcourage"]}}'
    run bash -c 'set -euo pipefail
source "$PRIMOUS_ROOT/lib/config.sh"
config_get fqdn f
config_get nts.min_sources n
config_get_array dns.providers p
printf "%s|%s|%s|%s\n" "$f" "$n" "${#p[@]}" "${p[*]}"'
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$output" = "ws01.example.org|3|2|restena digitalcourage" ]
}

@test "config.sh: fouten worden doorgegeven en variabelen niet gevuld" {
    write_local "$VALID"
    run bash -c 'source "$PRIMOUS_ROOT/lib/config.sh"
x=oud
config_get timeouts.nts_sync_seconds x; echo "rc=$? x=$x"
config_get fqdn "x;touch PWNED"; echo "rc=$?"
config_get fqdn config__values; echo "rc=$?"
config_get fqdn; echo "rc=$?"
config_get_array fqdn arr; echo "rc=$?"'
    echo "$output"
    [[ "$output" == *"rc=2 x=oud"* ]]
    [ "$(grep -c '^rc=2' <<<"$output")" -eq 5 ]
    [ ! -e PWNED ]
}

@test "config.sh: waarden met shell-metatekens worden letterlijk doorgegeven, nooit uitgevoerd" {
    make_install
    # Testschema met een vrij tekstveld, om de bash-kant los van het patroon te toetsen.
    edit_json "$INST/policy/bootstrap.schema.json" 'd["root"]["properties"]["locale"]["properties"]["timezone"]["pattern"] = ".*"'
    write_local '{"schema_version": 1, "fqdn": "ws01.example.org", "locale": {"timezone": "$(touch PWNED1); `touch PWNED2` \"q\" * ~ $HOME"}}'
    PRIMOUS_ROOT="$INST" run bash -c 'set -euo pipefail
cd "$1"
source "$PRIMOUS_ROOT/lib/config.sh"
config_get locale.timezone tz
printf "%s\n" "$tz"' _ "$BATS_TEST_TMPDIR"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$output" = '$(touch PWNED1); `touch PWNED2` "q" * ~ $HOME' ]
    [ ! -e "$BATS_TEST_TMPDIR/PWNED1" ]
    [ ! -e "$BATS_TEST_TMPDIR/PWNED2" ]
}

@test "config.sh: config_summary toont de configuratie zonder secrets" {
    write_local '{"schema_version": 1, "fqdn": "ws01.example.org", "locale": {"timezone": "Europe/Brussels"}}'
    run bash -c 'source "$PRIMOUS_ROOT/lib/config.sh"; config_summary'
    [ "$status" -eq 0 ]
    [[ "$output" == *"FQDN"*"ws01.example.org"*"[lokaal]"* ]]
    [[ "$output" == *"Europe/Brussels  [lokaal]"* ]]
    [[ "$output" == *"DNS over TLS met certificaatvalidatie"*"ja"*"vergrendeld"* ]]
    [[ "$output" == *"(nog niet vastgesteld)"* ]]
    run bash -c 'source "$PRIMOUS_ROOT/lib/config.sh"; python3 -I "$PRIMOUS_ROOT/lib/py/config.py" set --new fqdn=ws02.example.org | config_summary --stdin'
    [ "$status" -eq 0 ]
    [[ "$output" == *"ws02.example.org"* ]]
    rm "$LOCAL"
    run bash -c 'source "$PRIMOUS_ROOT/lib/config.sh"; config_summary'
    [ "$status" -eq 0 ]
    [[ "$output" == *"FQDN"*"verplicht bij de eerste uitvoering"* ]]
}

@test "config.sh: config_save weigert fail closed (integratie #10 pending), valideert eerst" {
    run bash -c 'source "$PRIMOUS_ROOT/lib/config.sh"; config_save <<<"$1"' _ "$VALID"
    [ "$status" -eq 1 ]
    [[ "$output" == *"not_implemented"*"#10"* ]]
    [ ! -e "$LOCAL" ]
    run bash -c 'source "$PRIMOUS_ROOT/lib/config.sh"; config_save <<<"{\"schema_version\": 1, \"dns\": {\"dot\": false}}"'
    [ "$status" -eq 2 ]
    [ ! -e "$LOCAL" ]
}

@test "config.sh: source heeft geen bijwerkingen" {
    run bash -c 'unset PRIMOUS_ROOT; set -euo pipefail; source "$1"; echo ok' _ "$ROOT/lib/config.sh"
    [ "$status" -eq 0 ]
    [ "$output" = "ok" ]
}

@test "cli: onbekend subcommando of optie en ontbrekende invoer geven exitcode 2" {
    run cfg
    [ "$status" -eq 2 ]
    run cfg uitvoeren
    [ "$status" -eq 2 ]
    run cfg validate --eval x
    [ "$status" -eq 2 ]
    run cfg validate --stdin --local "$LOCAL"
    [ "$status" -eq 2 ]
    run cfg validate
    [ "$status" -eq 2 ]
    [[ "$output" == *"ontbreekt"* ]]
}

# --- Migraties en eenheden (Python, in-process) ------------------------------------

@test "python: migraties, eigenaarcontrole en testcontext (tests/py/test_config.py)" {
    run python3 -I "$ROOT/tests/py/test_config.py"
    echo "$output"
    [ "$status" -eq 0 ]
}
