#!/usr/bin/env bats
# shellcheck disable=SC2016 # Python- en JSON-fragmenten bevatten bewust letterlijke $
# Tests voor lib/py/report.py en policy/report.schema.json (issue #11): schema geldig en
# ongeldig, uitbreidbaarheid, statuscontract (kritiek blijft niet-nul, CIS-afwijkingen
# blijven waarschuwing), foutscenario's, rechten en locale-onafhankelijkheid.
# Het vullen van statussen door #23/#24 en hervalidatie worden daar getest.

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    REPORT="$ROOT/lib/py/report.py"
    SCHEMA="$ROOT/policy/report.schema.json"
    export PRIMOUS_TEST_ROOT="$BATS_TEST_TMPDIR/root"
    mkdir -p "$PRIMOUS_TEST_ROOT/etc"
    printf 'NAME="Ubuntu"\nID=ubuntu\nVERSION_ID="24.04"\n' >"$PRIMOUS_TEST_ROOT/etc/os-release"
    export PRIMOUS_RUN_ID="20261208T075927Z-0123abcd"
    WORK="$PRIMOUS_TEST_ROOT/var/lib/primous/runs/$PRIMOUS_RUN_ID/report.json"
    FINAL="$PRIMOUS_TEST_ROOT/var/log/primous/$PRIMOUS_RUN_ID.json"
}

rep() { python3 -I "$REPORT" "$@"; }

# Waarde uit een JSON-bestand: jq-loze opvraging met een Python-expressie op 'r'.
jget() {
    python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); print(json.dumps(eval(sys.argv[2])))' "$1" "$2"
}

# Schrijft een geldig eindrapport naar $1 dat de tests daarna aanpassen.
valid_final() {
    rep init --version 0.3.0 --mode full
    rep step --id preflight --start
    rep step --id preflight --status ok
    rep check --module cis --id audit_complete --severity critical --ok
    rep status validated
    rep finalize >/dev/null
    cp "$FINAL" "$1"
}

# Past een rapportbestand aan met een Python-statement op 'r'.
jset() {
    python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); exec(sys.argv[2]); open(sys.argv[1],"w").write(json.dumps(r))' "$1" "$2"
}

@test "schema is geldige JSON en bruikbaar voor de eigen validator" {
    run python3 -I -c 'import json,sys; s=json.load(open(sys.argv[1])); assert s["properties"]["schema_version"]["const"]==1' "$SCHEMA"
    [ "$status" -eq 0 ]
    run rep validate /dev/null
    [ "$status" -eq 1 ]
}

@test "init maakt een root-only werkbestand (mappen 0700, bestand 0600)" {
    run rep init --version 0.3.0 --mode full
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$WORK")" = 600 ]
    [ "$(stat -c %a "$(dirname "$WORK")")" = 700 ]
    [ "$(stat -c %a "$PRIMOUS_TEST_ROOT/var/lib/primous")" = 700 ]
    [ "$(stat -c %a "$PRIMOUS_TEST_ROOT/var/lib/primous/runs")" = 700 ]
    [ "$(jget "$WORK" 'r["status"]')" = '"running"' ]
    [ "$(jget "$WORK" 'r["os"]')" = '{"id": "ubuntu", "version_id": "24.04"}' ]
    [ "$(jget "$WORK" 'r["clock"]["trust_at_start"]')" = '"unconfirmed"' ]
    run rep validate --stage work "$WORK"
    [ "$status" -eq 0 ]
}

@test "init twee keer voor hetzelfde run-ID wordt geweigerd" {
    rep init --version 0.3.0 --mode full
    run rep init --version 0.3.0 --mode full
    [ "$status" -eq 1 ]
}

@test "ongeldig run-ID of ongeldig gebruik geeft 2" {
    run env PRIMOUS_RUN_ID=../../x python3 -I "$REPORT" init --version 1 --mode full
    [ "$status" -eq 2 ]
    run rep init --version 0.3.0 --mode onbekend
    [ "$status" -eq 2 ]
    run rep init --version 0.3.0 --mode full --module dns
    [ "$status" -eq 2 ]
    rep init --version 0.3.0 --mode full
    run rep check --module CIS --id x --severity critical --ok
    [ "$status" -eq 2 ]
    run rep clock --trust exact
    [ "$status" -eq 2 ]
}

@test "succesvolle uitvoering: eindrapport geldig, root-only, status validated, exit 0" {
    rep init --version 0.3.0 --mode full
    rep step --id preflight --start
    rep step --id preflight --status ok --message "klaar"
    rep check --module cis --id audit_complete --severity critical --ok
    rep clock --trust nts --offset-seconds -2 --detail "NTS gesynchroniseerd"
    echo '{"provider":"quad9","status":"ok","changes":[]}' | rep section --module dns
    rep status validated
    run rep finalize
    [ "$status" -eq 0 ]
    [ "$output" = validated ]
    [ "$(stat -c %a "$FINAL")" = 600 ]
    [ "$(stat -c %a "$(dirname "$FINAL")")" = 700 ]
    run rep validate "$FINAL"
    [ "$status" -eq 0 ]
    [ "$(jget "$FINAL" 'r["clock"]["duration_source"]')" = '"monotonic"' ]
    [ "$(jget "$FINAL" 'r["duration_seconds"] >= 0')" = true ]
    [ "$(jget "$FINAL" 'r["clock"]["changes"][0]["offset_seconds"]')" = -2 ]
    [ "$(jget "$FINAL" 'r["steps"][0]["message"]')" = '"klaar"' ]
}

@test "geldige CIS-afwijkingen blijven een waarschuwing: validated blijft mogelijk" {
    rep init --version 0.3.0 --mode full
    rep check --module cis --id audit_complete --severity critical --ok
    rep check --module cis --id deviations --severity warning --fail "12 geldige afwijkingen"
    rep step --id cis --start
    rep step --id cis --status warning
    run rep status validated
    [ "$status" -eq 0 ]
    run rep finalize
    [ "$status" -eq 0 ]
    [ "$output" = validated ]
}

@test "kritieke fout blokkeert validated en blijft niet-nul" {
    rep init --version 0.3.0 --mode full
    rep check --module dns --id dnssec --severity critical --fail "DNSSEC niet actief"
    run rep status validated
    [ "$status" -eq 1 ]
    [[ "$output" == *"kritieke controle dns/dnssec"* ]]
    run rep finalize
    [ "$status" -eq 1 ]
    [ "$output" = failed ]
    run rep validate "$FINAL"
    [ "$status" -eq 0 ]
}

@test "kritieke fout na validated maakt het eindrapport failed (fail closed)" {
    rep init --version 0.3.0 --mode full
    rep status validated
    rep check --module nts --id synced --severity critical --fail
    run rep finalize
    [ "$status" -eq 1 ]
    [ "$(jget "$FINAL" 'r["status"]')" = '"failed"' ]
    [[ "$(jget "$FINAL" 'r["status_reason"]')" == *"Inconsistent"* ]]
}

@test "mislukte of niet-geïmplementeerde stap blokkeert validated" {
    rep init --version 0.3.0 --mode full
    rep step --id luks --status not_implemented
    run rep status validated
    [ "$status" -eq 1 ]
    rep step --id luks --status ok
    rep step --id fqdn --status failed
    run rep status validated
    [ "$status" -eq 1 ]
}

@test "finalize zonder eindstatus geeft failed (eindvalidatie #23 ontbreekt)" {
    rep init --version 0.3.0 --mode full
    rep status completed
    run rep finalize
    [ "$status" -eq 1 ]
    [ "$(jget "$FINAL" 'r["status"]')" = '"failed"' ]
    [ "$(jget "$FINAL" '[c["ok"] for c in r["checks"] if c["id"]=="final_status_determined"]')" = '[false]' ]
    run rep validate "$FINAL"
    [ "$status" -eq 0 ]
}

@test "finalize na een fout: lopende stap wordt failed, rapport blijft geldig" {
    rep init --version 0.3.0 --mode full
    rep step --id apt --start
    rep recovery --module firewall --action "ruleset hersteld" --result ok
    rep status failed --reason "apt-get upgrade mislukt"
    run rep finalize
    [ "$status" -eq 1 ]
    [ "$output" = failed ]
    [ "$(jget "$FINAL" 'r["steps"][0]["status"]')" = '"failed"' ]
    [ "$(jget "$FINAL" 'r["status_reason"]')" = '"apt-get upgrade mislukt"' ]
    [ "$(jget "$FINAL" 'r["recovery"][0]["result"]')" = '"ok"' ]
    run rep validate "$FINAL"
    [ "$status" -eq 0 ]
}

@test "corrupt werkbestand: bewerkingen geweigerd, finalize schrijft noodrapport en geeft niet-nul" {
    rep init --version 0.3.0 --mode full
    printf '{"status": "running", ' >"$WORK"
    run rep step --id x --status ok
    [ "$status" -eq 1 ]
    [[ "$output" == *"geen geldige JSON"* ]]
    run rep finalize
    [ "$status" -eq 1 ]
    [ "$(jget "$FINAL" 'r["status"]')" = '"failed"' ]
    [ "$(jget "$FINAL" 'r["reboot"]["required"]')" = null ]
    run rep validate "$FINAL"
    [ "$status" -eq 0 ]
}

@test "werkbestand dat niet aan het schema voldoet wordt geweigerd" {
    rep init --version 0.3.0 --mode full
    jset "$WORK" 'r["status"]="klaar"'
    chmod 600 "$WORK"
    run rep check --module cis --id x --severity warning --ok
    [ "$status" -eq 1 ]
    run rep finalize
    [ "$status" -eq 1 ]
}

@test "finalize zonder init schrijft een noodrapport" {
    run rep finalize
    [ "$status" -eq 1 ]
    run rep validate "$FINAL"
    [ "$status" -eq 0 ]
}

@test "werkbestand met te ruime rechten of als symlink wordt geweigerd" {
    rep init --version 0.3.0 --mode full
    chmod 644 "$WORK"
    run rep check --module cis --id x --severity warning --ok
    [ "$status" -eq 1 ]
    [[ "$output" == *"onveilige eigenaar of rechten"* ]]
    chmod 600 "$WORK"
    mv "$WORK" "$BATS_TEST_TMPDIR/elders.json"
    ln -s "$BATS_TEST_TMPDIR/elders.json" "$WORK"
    run rep check --module cis --id x --severity warning --ok
    [ "$status" -eq 1 ]
}

@test "status failed is definitief; validated alleen bij mode=full" {
    rep init --version 0.3.0 --mode full
    rep status failed
    run rep status validated
    [ "$status" -eq 1 ]
    rm -rf "${PRIMOUS_TEST_ROOT:?}/var"
    rep init --version 0.3.0 --mode module --module dns
    run rep status validated
    [ "$status" -eq 1 ]
}

@test "reboot_required vereist een geregistreerde herstartbehoefte" {
    rep init --version 0.3.0 --mode full
    run rep status reboot_required
    [ "$status" -eq 1 ]
    rep reboot --reason "nieuwe kernel"
    rep reboot --reason "nieuwe kernel"
    run rep status reboot_required
    [ "$status" -eq 0 ]
    run rep finalize
    [ "$status" -eq 0 ]
    [ "$output" = reboot_required ]
    [ "$(jget "$FINAL" 'r["reboot"]')" = '{"required": true, "reasons": ["nieuwe kernel"]}' ]
}

@test "validated met openstaande herstart wordt failed zonder verwerking door #24" {
    rep init --version 0.3.0 --mode full
    rep status validated
    rep reboot --reason "nieuwe kernel"
    run rep finalize
    [ "$status" -eq 1 ]
    [ "$output" = failed ]
}

@test "controles worden per module en ID bijgewerkt, niet gedupliceerd" {
    rep init --version 0.3.0 --mode full
    rep check --module cis --id audit_complete --severity critical --fail "eerste poging"
    rep check --module cis --id audit_complete --severity critical --ok
    [ "$(jget "$WORK" 'len(r["checks"])')" = 1 ]
    run rep status validated
    [ "$status" -eq 0 ]
}

@test "schema-uitbreidbaarheid: nieuwe modulesectie zonder schemawijziging" {
    rep init --version 0.3.0 --mode full
    echo '{"versie": 2, "items": [{"naam": "x"}], "genest": {"diep": true}}' | rep section --module toekomstige_module
    rep status validated
    rep finalize >/dev/null
    run rep validate "$FINAL"
    [ "$status" -eq 0 ]
    [ "$(jget "$FINAL" 'r["sections"]["toekomstige_module"]["versie"]')" = 2 ]
}

@test "secties: alleen objecten, strikte JSON, geen NaN of dubbele sleutels" {
    rep init --version 0.3.0 --mode full
    run bash -c "echo '[1,2]' | python3 -I '$REPORT' section --module x"
    [ "$status" -eq 1 ]
    run bash -c "echo '{\"a\": NaN}' | python3 -I '$REPORT' section --module x"
    [ "$status" -eq 1 ]
    run bash -c "echo '{\"a\": Infinity}' | python3 -I '$REPORT' section --module x"
    [ "$status" -eq 1 ]
    run bash -c "echo '{\"a\": 1, \"a\": 2}' | python3 -I '$REPORT' section --module x"
    [ "$status" -eq 1 ]
    run bash -c "python3 -I -c 'print(\"{\\\"a\\\":\" * 40 + \"1\" + \"}\" * 40)' | python3 -I '$REPORT' section --module x"
    [ "$status" -eq 1 ]
    [ "$(jget "$WORK" 'r["sections"]')" = '{}' ]
}

@test "B6: geen DNS-queryhistorie in het rapport" {
    rep init --version 0.3.0 --mode full
    run bash -c "echo '{\"provider\":\"quad9\",\"queries\":[\"example.org\"]}' | python3 -I '$REPORT' section --module dns"
    [ "$status" -eq 1 ]
    run bash -c "echo '{\"provider\":\"quad9\",\"log\":[]}' | python3 -I '$REPORT' section --module dns"
    [ "$status" -eq 1 ]
    run bash -c "echo '{\"x\":{\"query_log\":[]}}' | python3 -I '$REPORT' section --module elders"
    [ "$status" -eq 1 ]
    run bash -c "echo '{\"status\":\"degraded\",\"provider\":\"restena\",\"fallback_active\":true,\"changes\":[{\"at\":\"2026-12-08T08:00:00Z\",\"from\":\"quad9\",\"to\":\"restena\",\"reason\":\"time-out\"}]}' | python3 -I '$REPORT' section --module dns"
    [ "$status" -eq 0 ]
}

@test "geen secretvelden in secties; wachtwoord en LUKS alleen als resultaat" {
    rep init --version 0.3.0 --mode full
    run bash -c "echo '{\"requested\":true,\"result\":\"changed\",\"password\":\"x\"}' | python3 -I '$REPORT' section --module password"
    [ "$status" -eq 1 ]
    run bash -c "echo '{\"requested\":true,\"result\":\"changed\"}' | python3 -I '$REPORT' section --module password"
    [ "$status" -eq 0 ]
    run bash -c "echo '{\"requested\":false,\"result\":\"unchanged\",\"luks_header\":\"AAAA\"}' | python3 -I '$REPORT' section --module luks"
    [ "$status" -eq 1 ]
    run bash -c "echo '{\"pro\":{\"Token\":\"x\"}}' | python3 -I '$REPORT' section --module apt"
    [ "$status" -eq 1 ]
}

@test "validate: ongeldige eindrapporten worden afgewezen" {
    valid_final "$BATS_TEST_TMPDIR/ok.json"
    run rep validate "$BATS_TEST_TMPDIR/ok.json"
    [ "$status" -eq 0 ]
    local mutation
    for mutation in \
        'r["schema_version"]=2' \
        'r["extra"]=1' \
        'del r["clock"]' \
        'r["status"]="running"' \
        'r["status"]="completed"' \
        'r["started_at"]="2026-12-08 07:59:27"' \
        'r["started_at"]="2026-12-08T08:59:27+01:00"' \
        'r["started_at"]="2026-12-08T07:59:27.123Z"' \
        'r["run_id"]="20261208T075927Z-0123abcd\n"' \
        'r["duration_seconds"]=-1' \
        'r["duration_seconds"]=1.5' \
        'r["clock"]["trust"]="ntp"' \
        'r["checks"][0]["severity"]="info"' \
        'r["checks"][0]["ok"]=1' \
        'r["checks"][0]["ok"]=False' \
        'r["recovery"].append({"module": "fw", "action": "x", "result": "failed", "detail": None, "at": r["started_at"]})' \
        'r["steps"][0]["status"]="running"' \
        'r["checks"].append(dict(r["checks"][0]))' \
        'r["finished_at"]=None' \
        'r["mode"]="audit-only"' \
        'r["reboot"]["required"]=True'; do
        cp "$BATS_TEST_TMPDIR/ok.json" "$BATS_TEST_TMPDIR/m.json"
        jset "$BATS_TEST_TMPDIR/m.json" "$mutation"
        run rep validate "$BATS_TEST_TMPDIR/m.json"
        if [ "$status" -ne 1 ]; then
            echo "Niet afgewezen: $mutation" >&2
            return 1
        fi
    done
}

@test "validate: NaN, Infinity en dubbele sleutels in een rapport worden afgewezen" {
    valid_final "$BATS_TEST_TMPDIR/ok.json"
    sed 's/"duration_seconds": [0-9]*/"duration_seconds": NaN/' "$BATS_TEST_TMPDIR/ok.json" >"$BATS_TEST_TMPDIR/nan.json"
    run rep validate "$BATS_TEST_TMPDIR/nan.json"
    [ "$status" -eq 1 ]
    sed 's/"duration_seconds": [0-9]*/"duration_seconds": Infinity/' "$BATS_TEST_TMPDIR/ok.json" >"$BATS_TEST_TMPDIR/inf.json"
    run rep validate "$BATS_TEST_TMPDIR/inf.json"
    [ "$status" -eq 1 ]
    sed 's/"schema_version": 1,/"schema_version": 1, "schema_version": 1,/' "$BATS_TEST_TMPDIR/ok.json" >"$BATS_TEST_TMPDIR/dup.json"
    run rep validate "$BATS_TEST_TMPDIR/dup.json"
    [ "$status" -eq 1 ]
}

@test "validate --stage work staat interne statussen toe, final niet" {
    rep init --version 0.3.0 --mode full
    rep step --id apt --start
    run rep validate --stage work "$WORK"
    [ "$status" -eq 0 ]
    run rep validate --stage final "$WORK"
    [ "$status" -eq 1 ]
}

@test "validator weigert niet-ondersteunde schemasleutelwoorden (fail closed)" {
    run python3 -I -B -c '
import sys
sys.path.insert(0, sys.argv[1])
import report
try:
    report.Validator({"type": "object", "oneOf": []})
except report.SchemaError:
    sys.exit(0)
sys.exit(1)' "$ROOT/lib/py"
    [ "$status" -eq 0 ]
}

@test "tijdstempels in het rapport zijn UTC ongeacht TZ en locale" {
    before="$(date -u +%s)"
    TZ=Asia/Tokyo LANG=nl_NL.UTF-8 LC_ALL=nl_NL.UTF-8 rep init --version 0.3.0 --mode full
    TZ=America/New_York LC_ALL=C.UTF-8 rep check --module cis --id x --severity warning --ok
    after="$(date -u +%s)"
    for expr in 'r["started_at"]' 'r["checks"][0]["at"]'; do
        ts="$(jget "$WORK" "$expr" | tr -d '"')"
        [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
        epoch="$(date -u -d "$ts" +%s)"
        [ "$epoch" -ge $((before - 1)) ]
        [ "$epoch" -le $((after + 1)) ]
    done
}

@test "klokvertrouwen (B5): wijzigingen worden vastgelegd zonder schijnprecisie" {
    rep init --version 0.3.0 --mode full
    rep clock --trust manual --detail "interactief gecorrigeerd"
    rep clock --trust nts --offset-seconds 4
    [ "$(jget "$WORK" 'r["clock"]["trust_at_start"]')" = '"unconfirmed"' ]
    [ "$(jget "$WORK" 'r["clock"]["trust"]')" = '"nts"' ]
    [ "$(jget "$WORK" '[c["trust"] for c in r["clock"]["changes"]]')" = '["manual", "nts"]' ]
    [ "$(jget "$WORK" 'r["clock"]["changes"][0]["offset_seconds"]')" = null ]
    run rep clock --trust nts --offset-seconds 1.5
    [ "$status" -eq 2 ]
}

@test "mode=module vereist een module-ID" {
    run rep init --version 0.3.0 --mode module
    [ "$status" -eq 2 ]
    run rep init --version 0.3.0 --mode module --module dns
    [ "$status" -eq 0 ]
    [ "$(jget "$WORK" 'r["module"]')" = '"dns"' ]
}

@test "path geeft werk- en eindbestand" {
    run rep path --work
    [ "$output" = "$WORK" ]
    run rep path --final
    [ "$output" = "$FINAL" ]
}

@test "zonder testmap vereist report.py root" {
    if [ "$(id -u)" -eq 0 ]; then
        skip "test vereist een gewone gebruiker"
    fi
    run env -u PRIMOUS_TEST_ROOT python3 -I "$REPORT" init --version 0.3.0 --mode full
    [ "$status" -eq 1 ]
    [[ "$output" == *"rootrechten vereist"* ]]
}
