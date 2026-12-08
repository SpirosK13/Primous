#!/usr/bin/env bats
# Unittests voor de eindvalidatie (#23): lib/py/validation.py, modules/validation.sh,
# policy/validation.json en de hercontrole in bootstrap.sh. Alle systeemcommando's zijn
# nep (tests/mocks); alle paden liggen in de testmap (PRIMOUS_TEST_ROOT).

load test_helper

RUN_ID="20261208T080000Z-0123abcd"
BOOT_ID="0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0"
FIX="$BATS_TEST_DIRNAME/fixtures/validation"
# De fasen van de keten waarnaar de criteria verwijzen; voor de Python-tests allemaal
# geïntegreerd (type module).
CHAIN_IDS=(pro usg cis cis_baseline locale fqdn dns netprep nts apt_sources packages auto_updates firewall
    password cis_audit)

setup() {
    setup_sandbox
    VPY=(/usr/bin/env PATH="$BIN" python3 -I "$ROOT/lib/py/validation.py")
    POLICY="$ROOT/policy/validation.json"
    STATE="$PRIMOUS_TEST_ROOT/var/lib/primous"
    RESULT="$STATE/runs/$RUN_ID/validation.json"
    mkdir -p "$PRIMOUS_TEST_ROOT/proc/sys/kernel/random" "$BATS_TEST_TMPDIR/in"
    echo "$BOOT_ID" >"$PRIMOUS_TEST_ROOT/proc/sys/kernel/random/boot_id"
    RECHECK="$BATS_TEST_TMPDIR/in/recheck"
    : >"$RECHECK"
    for id in "${CHAIN_IDS[@]}"; do
        echo "$id module #7 ok" >>"$RECHECK"
    done
    private_copy "$FIX/cis-section.json" "$BATS_TEST_TMPDIR/in/cis.json"
    private_copy "$FIX/report-work.json" "$BATS_TEST_TMPDIR/in/work.json"
}

teardown() {
    if [[ -z "${BATS_TEST_COMPLETED:-}" ]]; then
        show_calls
        [[ ! -f "$RESULT" ]] || cat "$RESULT"
    fi
}

# Begint opnieuw met een schone testomgeving (meerdere gevallen in één test).
reset() {
    rm -rf -- "${BATS_TEST_TMPDIR:?}/bin" "${BATS_TEST_TMPDIR:?}/root" "${BATS_TEST_TMPDIR:?}/state" "${BATS_TEST_TMPDIR:?}/in"
    setup
}

# Kopie met rechten 0600 (de invoer moet privé zijn).
private_copy() {
    cp "$1" "$2"
    chmod 600 "$2"
}

# Past een JSON-bestand aan met een Python-expressie op 'd' (alleen voor tests).
json_edit() {
    python3 -I -c 'import json,sys
p=sys.argv[1]; d=json.load(open(p)); exec(sys.argv[2]); json.dump(d, open(p, "w"))' "$1" "$2"
}

# Zet het resultaat van fase $1 in de hercontrole op $2.
recheck_set() {
    sed -i "s/^$1 module #7 [a-z_]*$/$1 module #7 $2/" "$RECHECK"
}

# Draait 'evaluate' met de standaardinvoer; extra opties via "$@".
evaluate() {
    local -a expect=()
    local id
    for id in "${CHAIN_IDS[@]}"; do
        expect+=(--expect "$id:module")
    done
    run "${VPY[@]}" evaluate --policy "${EVAL_POLICY:-$POLICY}" --mode "${EVAL_MODE:-full}" --run-id "$RUN_ID" \
        --state-dir "$STATE" --sysroot "$PRIMOUS_TEST_ROOT" "${expect[@]}" \
        --report-work "$BATS_TEST_TMPDIR/in/work.json" --cis-section "$BATS_TEST_TMPDIR/in/cis.json" "$@" <"$RECHECK"
}

# Waarde uit het resultaat (Python-expressie op 'd').
result() {
    python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$RESULT" "$1"
}

check_ok() { result "next(c['ok'] for c in d['checks'] if c['id'] == '$1')"; }
check_category() { result "next(c['category'] for c in d['checks'] if c['id'] == '$1')"; }

# --- Beleid (policy/validation.json) ------------------------------------------------

@test "beleid: geldig, voorlopig, met essentiële diensten per ondersteunde versie" {
    run "${VPY[@]}" policy "$POLICY"
    [ "$status" -eq 0 ]
    [[ "$output" == *"versies essentiële diensten: 22.04, 24.04; voorlopig: ja"* ]]
    run python3 -I "$ROOT/lib/py/policy.py" ubuntu-list "$ROOT/policy/ubuntu-support.json"
    for version in $output; do
        python3 -I -c 'import json,sys; assert json.load(open(sys.argv[1]))["essential_services"][sys.argv[2]]' \
            "$POLICY" "$version"
    done
}

@test "beleid: schijfruimtegrenzen zijn toetsbaar en minstens zo streng als de preflight" {
    python3 -I - "$POLICY" "$ROOT/policy/preflight.json" <<'PY'
import json, sys
v = json.load(open(sys.argv[1]))["disk"]
p = json.load(open(sys.argv[2]))["min_free_mib"]
for path, mib in p.items():
    assert v[path]["critical_min_free_mib"] >= mib, path
    assert v[path]["warning_min_free_mib"] > v[path]["critical_min_free_mib"], path
PY
}

@test "beleid: timeouts uitleesbaar" {
    run "${VPY[@]}" timeout "$POLICY" module_validate_seconds
    [ "$status" -eq 0 ]
    [ "$output" = "120" ]
    run "${VPY[@]}" timeout "$POLICY" onbekend
    [ "$status" -eq 2 ]
}

@test "beleid: ieder criterium verwijst naar een fase van de volledige keten vóór validation" {
    run /usr/bin/env -u PRIMOUS_TEST_ROOT PATH="$BIN" "$SCRIPT" --list-modules </dev/null
    [ "$status" -eq 0 ]
    chain="$output"
    before="$(awk '$1 == "validation" { exit } NR > 1 && $4 ~ /(^|,)full(,|$)/ { print $1 }' <<<"$chain")"
    while read -r mod; do
        grep -qxF "$mod" <<<"$before" || {
            echo "criterium verwijst naar $mod, niet vóór validation in de keten"
            return 1
        }
    done < <(python3 -I -c 'import json,sys
for c in json.load(open(sys.argv[1]))["criteria"]:
    print("\n".join(c["modules"]))' "$POLICY" | sed '/^$/d')
    grep -qE '^validation +module +#23 +full ' <<<"$chain"
}

@test "beleid: ongeldige invoer wordt geweigerd" {
    bad="$BATS_TEST_TMPDIR/bad.json"
    for expr in \
        'd["extra"] = 1' \
        'd["schema_version"] = 2' \
        'd["disk"]["/"]["warning_min_free_mib"] = 10' \
        'd["disk"]["/x/../y"] = {"critical_min_free_mib": 1, "warning_min_free_mib": 2}' \
        'd["essential_services"]["24.10"] = ["dbus.service"]' \
        'd["essential_services"]["24.04"] = ["dbus"]' \
        'd["essential_services"]["24.04"] = []' \
        'd["conflicting_services"].append("ufw.service")' \
        'd["allowed_listeners"].append({"protocol": "sctp", "port": 1, "scope": "any", "purpose": "x"})' \
        'd["allowed_listeners"][0]["scope"] = "lan"' \
        'd["timeouts"]["module_validate_seconds"] = 0' \
        'd["timeouts"]["command_seconds"] = True' \
        'del d["timeouts"]["recheck_max_age_seconds"]' \
        'd["criteria"].append({"id": "leeg", "description": "x", "modules": [], "sources": []})' \
        'd["criteria"][0]["sources"] = ["onbekend"]' \
        'd["criteria"].append(dict(d["criteria"][0]))' \
        'd["criteria"] = [c for c in d["criteria"] if "disk" not in c["sources"]]'; do
        private_copy "$POLICY" "$bad"
        json_edit "$bad" "$expr"
        run "${VPY[@]}" policy "$bad"
        [ "$status" -eq 1 ] || {
            echo "niet geweigerd: $expr"
            return 1
        }
    done
    printf '{"schema_version": 1, "schema_version": 1}' >"$bad"
    run "${VPY[@]}" policy "$bad"
    [ "$status" -eq 1 ]
    [[ "$output" == *"dubbele sleutel"* ]]
    sed 's/"command_seconds": 30/"command_seconds": NaN/' "$POLICY" >"$bad"
    run "${VPY[@]}" policy "$bad"
    [ "$status" -eq 1 ]
    ln -s "$POLICY" "$BATS_TEST_TMPDIR/link.json"
    run "${VPY[@]}" policy "$BATS_TEST_TMPDIR/link.json"
    [ "$status" -eq 1 ]
}

# --- Inventaris (alleen lezen) -------------------------------------------------------

@test "inventaris: diensten, poorten en schijfruimte; alleen lezende aanroepen" {
    run "${VPY[@]}" inventory --policy "$POLICY" --sysroot "$PRIMOUS_TEST_ROOT"
    [ "$status" -eq 0 ]
    python3 -I -c 'import json,sys
d = json.loads(sys.argv[1])
assert d["complete"] is True
assert "dbus.service" in d["services"]["active"]
assert "chrony.service" in d["services"]["enabled"]
assert d["services"]["failed"] == []
ports = {(x["protocol"], x["address"], x["port"]): x for x in d["listeners"]}
assert ports[("udp", "127.0.0.53", 53)]["expected"] and ports[("udp", "127.0.0.53", 53)]["process"] == "systemd-resolve"
assert ports[("udp", "::1", 323)]["loopback"]
assert all(x["expected"] for x in d["listeners"])
assert [x["path"] for x in d["disk"]] == ["/", "/var", "/boot"] and all(x["level"] == "ok" for x in d["disk"])' "$output"
    called "systemctl list-units --type=service --all --plain --no-legend --no-pager"
    called "systemctl list-unit-files --type=service --state=enabled --no-legend --no-pager"
    called "ss -H -l -n -t -u -p"
    not_called_prefix "systemctl stop"
    not_called_prefix "systemctl disable"
    not_called_prefix "systemctl mask"
}

@test "inventaris: onverwachte poorten en open adressen worden herkend" {
    cat >"$MOCK_STATE/ss_output" <<'OUT'
tcp   LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=900,fd=3))
tcp   LISTEN 0 128 [::]:631 [::]:* users:(("cupsd",pid=901,fd=7))
tcp   LISTEN 0 128 [::1]:631 [::]:* users:(("cupsd",pid=901,fd=8))
udp   UNCONN 0 0 *:5353 *:*
udp   UNCONN 0 0 0.0.0.0:68 0.0.0.0:*
OUT
    run "${VPY[@]}" inventory --policy "$POLICY" --sysroot "$PRIMOUS_TEST_ROOT"
    [ "$status" -eq 0 ]
    python3 -I -c 'import json,sys
d = json.loads(sys.argv[1])
exp = {(x["protocol"], x["address"], x["port"]): x["expected"] for x in d["listeners"]}
assert exp == {("tcp", "0.0.0.0", 22): False, ("tcp", "::", 631): False, ("tcp", "::1", 631): True,
               ("udp", "*", 5353): False, ("udp", "0.0.0.0", 68): True}, exp' "$output"
}

@test "inventaris: onleesbare uitvoer of mislukt commando geeft een onvolledige inventaris" {
    echo "dit is geen ss-uitvoer" >"$MOCK_STATE/ss_output"
    run "${VPY[@]}" inventory --policy "$POLICY" --sysroot "$PRIMOUS_TEST_ROOT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ss: 1 onleesbare regel(s)"* ]]
    rm "$MOCK_STATE/ss_output"
    touch "$MOCK_STATE/systemctl_list_fail"
    run "${VPY[@]}" inventory --policy "$POLICY" --sysroot "$PRIMOUS_TEST_ROOT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"systemctl: exitcode 1"* ]]
}

# --- Beoordeling: positief -------------------------------------------------------------

@test "alles in orde: validated, gereed voor deployment, resultaat root-only" {
    evaluate
    [ "$status" -eq 0 ]
    [ "$(result "d['outcome']")" = "validated" ]
    [ "$(result "d['ready_for_deployment']")" = "True" ]
    [ "$(result "d['counts']['critical_failed']")" = "0" ]
    [ "$(result "d['boot_id']")" = "$BOOT_ID" ]
    [ "$(result "d['ubuntu_version']")" = "24.04" ]
    [ "$(result "all(c['ok'] for c in d['criteria'])")" = "True" ]
    [ "$(result "len(d['criteria'])")" = "13" ]
    [ "$(stat -c '%a' "$RESULT")" = "600" ]
    [ "$(stat -c '%a' "$STATE")" = "700" ]
    [ "$(stat -c '%a' "$STATE/runs/$RUN_ID")" = "700" ]
}

@test "Ubuntu 22.04: eigen lijst essentiële diensten" {
    printf 'ID=ubuntu\nVERSION_ID="22.04"\n' >"$OS_RELEASE"
    evaluate
    [ "$status" -eq 0 ]
    [ "$(result "d['ubuntu_version']")" = "22.04" ]
}

@test "waarschuwingen blokkeren niet: CIS-afwijkingen, regressies, diensten, poorten, beperkte ruimte" {
    json_edit "$BATS_TEST_TMPDIR/in/cis.json" '
d["phases"]["final"]["totals"]["deviations"] = 3
d["comparisons"][0]["regressions"] = ["service_chronyd_disabled"]
d["comparisons"][0]["uncertain"] = ["rule_x"]'
    json_edit "$BATS_TEST_TMPDIR/in/work.json" '
d["checks"].append({"module": "dns", "id": "approved_fallback", "severity": "warning", "ok": False,
    "detail": "goedgekeurde fallback actief", "at": "2026-12-08T08:00:11Z"})
d["checks"].append({"module": "nts", "id": "provider_lost", "severity": "warning", "ok": False,
    "detail": "een provider uitgevallen, voldoende bronnen", "at": "2026-12-08T08:00:12Z"})'
    printf '%s\n' "dbus.service loaded active running D-Bus" "apparmor.service loaded active exited AppArmor" \
        "systemd-journald.service loaded active running Journal" "systemd-logind.service loaded active running Login" \
        "systemd-udevd.service loaded active running udev" "cups-browsed.service loaded failed failed CUPS" \
        "systemd-timesyncd.service loaded active running timesync" >"$MOCK_STATE/systemctl_units"
    echo "tcp LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:((\"sshd\",pid=1,fd=3))" >"$MOCK_STATE/ss_output"
    echo $((5000 * 1024)) >"$MOCK_STATE/df_avail_kib"
    evaluate
    [ "$status" -eq 0 ]
    [ "$(result "d['outcome']")" = "validated" ]
    for id in cis_deviations cis_regressions cis_uncertain module_warnings failed_services conflicting_services \
        unexpected_ports disk_space_margin; do
        [ "$(check_ok "$id")" = "False" ] || {
            echo "geen waarschuwing: $id"
            return 1
        }
        [ "$(result "next(c['severity'] for c in d['checks'] if c['id'] == '$id')")" = "warning" ]
    done
    [[ "$output" == *"waarschuwing: cis_regressions: 1 regressie(s) baseline en final: service_chronyd_disabled"* ]]
    [[ "$output" == *"conflicterende dienst(en) actief of ingeschakeld; niet uitgeschakeld: systemd-timesyncd.service"* ]]
    [[ "$output" == *"tcp/0.0.0.0:22 (sshd)"* ]]
    [ "$(result "d['counts']['warnings']")" = "8" ]
}

# --- Beoordeling: negatief per criterium ------------------------------------------------

@test "ieder criterium: een mislukte validate van een eigenaar-module is kritiek" {
    while read -r crit mod; do
        reset
        recheck_set "$mod" failed
        evaluate
        [ "$status" -eq 1 ] || {
            echo "$mod: exitcode $status"
            return 1
        }
        [ "$(result "d['outcome']")" = "failed" ]
        [ "$(result "d['ready_for_deployment']")" = "False" ]
        [ "$(check_ok "criterion_$crit")" = "False" ]
        [ "$(check_ok "chain_$mod")" = "False" ]
    done < <(python3 -I -c 'import json,sys
for c in json.load(open(sys.argv[1]))["criteria"]:
    for m in c["modules"]:
        print(c["id"], m)' "$POLICY")
}

@test "timeout of ontbrekende module bij de hercontrole is kritiek" {
    recheck_set firewall timeout
    recheck_set fqdn missing
    evaluate
    [ "$status" -eq 1 ]
    [ "$(check_ok criterion_firewall)" = "False" ]
    [ "$(check_ok criterion_fqdn)" = "False" ]
    [[ "$(result "next(c['detail'] for c in d['checks'] if c['id'] == 'chain_firewall')")" == *"overschreed 120 s"* ]]
}

@test "not_implemented is kritiek (fail closed), maar als eigen categorie" {
    recheck_set dns not_implemented
    evaluate
    [ "$status" -eq 10 ]
    [ "$(result "d['outcome']")" = "failed" ]
    [ "$(check_ok criterion_dns)" = "False" ]
    [ "$(check_category criterion_dns)" = "not_implemented" ]
    [[ "$output" == *"[n.i.] dns"* ]]
}

@test "hercontrole onvolledig, dubbel, onverwacht of ongeldig: kritiek" {
    sed -i '/^nts /d' "$RECHECK"
    evaluate
    [ "$status" -eq 1 ]
    [ "$(check_ok recheck_complete)" = "False" ]
    [ "$(check_ok criterion_nts)" = "False" ]
    reset
    echo "pro module #7 ok" >>"$RECHECK"
    evaluate
    [ "$status" -eq 1 ]
    reset
    echo "extra module #7 ok" >>"$RECHECK"
    evaluate
    [ "$status" -eq 1 ]
    reset
    echo "pro; module #7 ok" >>"$RECHECK"
    evaluate
    [ "$status" -eq 1 ]
    reset
    : >"$RECHECK"
    evaluate
    [ "$status" -eq 1 ]
    [[ "$(result "next(c['detail'] for c in d['checks'] if c['id'] == 'recheck_complete')")" == *"ontbreekt"* ]]
}

@test "criterium verwijst naar een module die niet in de keten staat: kritiek" {
    EVAL_POLICY="$BATS_TEST_TMPDIR/policy.json"
    private_copy "$POLICY" "$EVAL_POLICY"
    json_edit "$EVAL_POLICY" 'd["criteria"][0]["modules"].append("onbekend")'
    evaluate
    [ "$status" -eq 1 ]
    [[ "$(result "next(c['detail'] for c in d['checks'] if c['id'] == 'criterion_pro_usg')")" == *"onbekend ontbreekt in de keten"* ]]
}

@test "essentiële dienst mislukt of ontbreekt: kritiek" {
    printf '%s\n' "dbus.service loaded failed failed D-Bus" "apparmor.service loaded active exited AppArmor" \
        "systemd-journald.service loaded active running Journal" "systemd-logind.service loaded active running Login" \
        >"$MOCK_STATE/systemctl_units"
    evaluate
    [ "$status" -eq 1 ]
    [ "$(check_ok criterion_essential_services)" = "False" ]
    detail="$(result "next(c['detail'] for c in d['checks'] if c['id'] == 'essential_services')")"
    [[ "$detail" == *"dbus.service (failed)"* ]]
    [[ "$detail" == *"systemd-udevd.service (ontbreekt)"* ]]
    # Een mislukte essentiële dienst telt niet nog eens als overige mislukte dienst.
    [ "$(check_ok failed_services)" = "True" ]
}

@test "geen lijst essentiële diensten voor de versie: kritiek" {
    printf 'ID=ubuntu\nVERSION_ID="26.04"\n' >"$OS_RELEASE"
    evaluate
    [ "$status" -eq 1 ]
    [ "$(check_ok essential_services)" = "False" ]
}

@test "onvoldoende schijfruimte: kritiek" {
    echo $((1000 * 1024)) >"$MOCK_STATE/df_avail_kib"
    evaluate
    [ "$status" -eq 1 ]
    [ "$(check_ok criterion_disk_space)" = "False" ]
    [[ "$(result "next(c['detail'] for c in d['checks'] if c['id'] == 'disk_space')")" == *"/ 1000 MiB vrij (minimaal 2048)"* ]]
}

@test "inventaris niet te bepalen: kritiek (fail closed)" {
    touch "$MOCK_STATE/ss_fail"
    evaluate
    [ "$status" -eq 1 ]
    [ "$(check_ok inventory)" = "False" ]
    reset
    touch "$MOCK_STATE/systemctl_list_fail"
    evaluate
    [ "$status" -eq 1 ]
    [ "$(check_ok criterion_essential_services)" = "False" ]
}

@test "CIS (#8): ontbrekende uitkomst is not_implemented, onvolledige audit en vergelijking zijn kritiek" {
    evaluate --cis-section "$BATS_TEST_TMPDIR/bestaat-niet.json"
    [ "$status" -eq 10 ]
    [ "$(check_category cis_section)" = "not_implemented" ]
    [ "$(check_ok criterion_cis_audit)" = "False" ]
    for expr in \
        'd["phases"]["final"] = {"complete": False, "reason": "afgebroken"}' \
        'del d["phases"]["final"]' \
        'd["comparisons"] = []' \
        'd["phases"]["final"]["tailoring"] = "custom"' \
        'd["phases"]["final"]["profile"] = "cis_level2_server"' \
        'd["module"] = "andere"'; do
        reset
        json_edit "$BATS_TEST_TMPDIR/in/cis.json" "$expr"
        evaluate
        [ "$status" -eq 1 ] || {
            echo "niet kritiek: $expr"
            return 1
        }
        [ "$(check_ok criterion_cis_audit)" = "False" ]
    done
    reset
    chmod 644 "$BATS_TEST_TMPDIR/in/cis.json"
    evaluate
    [ "$status" -eq 1 ]
}

@test "rapport (#11): mislukte kritieke modulecontrole is kritiek, ontbrekend rapport not_implemented" {
    json_edit "$BATS_TEST_TMPDIR/in/work.json" 'd["checks"][0]["ok"] = False'
    evaluate
    [ "$status" -eq 1 ]
    [ "$(check_ok module_checks)" = "False" ]
    [ "$(check_ok criterion_dns)" = "False" ]
    reset
    evaluate --report-work "$BATS_TEST_TMPDIR/bestaat-niet.json"
    [ "$status" -eq 10 ]
    [ "$(check_category report_interface)" = "not_implemented" ]
    reset
    printf '{"checks": [], "checks": []}' >"$BATS_TEST_TMPDIR/in/work.json"
    evaluate
    [ "$status" -eq 1 ]
    [ "$(check_category report_interface)" = "failed" ]
}

@test "herstart nodig: geen validated; de status bepaalt #24" {
    json_edit "$BATS_TEST_TMPDIR/in/work.json" 'd["reboot"] = {"required": True, "reasons": ["kernel"]}'
    evaluate
    [ "$status" -eq 0 ]
    [ "$(result "d['outcome']")" = "reboot_pending" ]
    [ "$(result "d['ready_for_deployment']")" = "False" ]
}

# --- Hervalidatie na herstart en enkele module --------------------------------------------

@test "post-reboot: hervalidatie gebruikt de post-reboot-audit en de vergelijking met final" {
    EVAL_MODE=revalidate evaluate
    [ "$status" -eq 0 ]
    [ "$(result "d['outcome']")" = "validated" ]
    [[ "$(result "next(c['detail'] for c in d['checks'] if c['id'] == 'cis_compared')")" == *"final en post-reboot"* ]]
    [ "$(result "d['ready_for_deployment']")" = "True" ]
}

@test "post-reboot: ontbrekende post-reboot-audit, vergelijking of mislukte module is kritiek" {
    json_edit "$BATS_TEST_TMPDIR/in/cis.json" 'del d["phases"]["post-reboot"]'
    EVAL_MODE=revalidate evaluate
    [ "$status" -eq 1 ]
    [ "$(result "d['outcome']")" = "failed" ]
    reset
    json_edit "$BATS_TEST_TMPDIR/in/cis.json" 'd["comparisons"] = d["comparisons"][:1]'
    EVAL_MODE=revalidate evaluate
    [ "$status" -eq 1 ]
    reset
    recheck_set firewall failed
    EVAL_MODE=revalidate evaluate
    [ "$status" -eq 1 ]
    [ "$(check_ok criterion_firewall)" = "False" ]
}

@test "enkele module (--module validation): nooit validated, CIS-hercontrole not_implemented" {
    EVAL_MODE=module evaluate
    [ "$status" -eq 10 ]
    [ "$(result "d['outcome']")" = "failed" ]
    [ "$(result "d['ready_for_deployment']")" = "False" ]
    [ "$(check_category cis_section)" = "not_implemented" ]
}

# --- Rapportuitvoer en privacy -------------------------------------------------------------

@test "checks en secties: geldige ID's, geen verboden sleutelnamen, geen tabs of regeleinden" {
    evaluate
    run "${VPY[@]}" checks "$RESULT"
    [ "$status" -eq 0 ]
    while IFS=$'\t' read -r id severity okfail detail; do
        [[ "$id" =~ ^[a-z0-9_]{1,64}$ ]]
        [[ "$severity" == critical || "$severity" == warning ]]
        [[ "$okfail" == ok || "$okfail" == fail ]]
        [ -n "$detail" ]
    done <<<"$output"
    [ "$(wc -l <<<"$output")" -eq "$(result "len(d['checks'])")" ]
    for which in system validation; do
        run "${VPY[@]}" section "$RESULT" "$which"
        [ "$status" -eq 0 ]
        python3 -I -c 'import json,re,sys
bad = re.compile(r"^(password|passwords|passphrase|secret|secrets|token|tokens|private_key|query|queries|query_log)$", re.I)
def walk(v):
    if isinstance(v, dict):
        for k, x in v.items():
            assert not bad.match(k), k
            walk(x)
    elif isinstance(v, list):
        for x in v:
            walk(x)
walk(json.loads(sys.argv[1]))' "$output"
    done
    run "${VPY[@]}" outcome "$RESULT"
    [ "$output" = "validated" ]
}

# --- Deploymentpoort: validated én actuele hercontrole --------------------------------------

# Eindrapport met status $1, afgerond $2 seconden geleden.
final_report() {
    python3 -I - "$BATS_TEST_TMPDIR/in/final.json" "$1" "$2" <<'PY'
import json, sys, time
path, status, age = sys.argv[1], sys.argv[2], int(sys.argv[3])
doc = {"schema_version": 1, "mode": "full", "status": status,
       "finished_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - age)),
       "reboot": {"required": False, "reasons": []}}
json.dump(doc, open(path, "w"))
PY
    chmod 600 "$BATS_TEST_TMPDIR/in/final.json"
}

ready() {
    run "${VPY[@]}" ready --policy "$POLICY" --report "$BATS_TEST_TMPDIR/in/final.json" --recheck "$RESULT" \
        --sysroot "$PRIMOUS_TEST_ROOT"
}

@test "deploymentpoort: validated en actuele hercontrole zijn samen voldoende" {
    final_report validated 60
    evaluate
    ready
    [ "$status" -eq 0 ]
    [[ "$output" == "gereed voor deployment"* ]]
}

@test "deploymentpoort: oud rapport alleen is onvoldoende" {
    final_report validated 60
    run "${VPY[@]}" ready --policy "$POLICY" --report "$BATS_TEST_TMPDIR/in/final.json" \
        --recheck "$BATS_TEST_TMPDIR/bestaat-niet.json" --sysroot "$PRIMOUS_TEST_ROOT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"geen geldige actuele hercontrole"* ]]
    evaluate
    json_edit "$RESULT" 'd["generated_at"] = "2026-01-01T00:00:00Z"'
    ready
    [ "$status" -eq 1 ]
    [[ "$output" == *"een oud resultaat is onvoldoende"* ]]
}

@test "deploymentpoort: geweigerd bij failed, herstart, andere boot, kritieke hercontrole of hercontrole vóór het rapport" {
    final_report failed 60
    evaluate
    ready
    [ "$status" -eq 1 ]
    [[ "$output" == *"rapportstatus is failed"* ]]

    final_report validated 60
    json_edit "$BATS_TEST_TMPDIR/in/final.json" 'd["reboot"]["required"] = True'
    ready
    [ "$status" -eq 1 ]
    [[ "$output" == *"herstart vereist"* ]]

    final_report validated 60
    json_edit "$BATS_TEST_TMPDIR/in/final.json" 'd["mode"] = "module"'
    ready
    [ "$status" -eq 1 ]

    final_report validated 60
    echo "11111111-2222-3333-4444-555555555555" >"$PRIMOUS_TEST_ROOT/proc/sys/kernel/random/boot_id"
    ready
    [ "$status" -eq 1 ]
    [[ "$output" == *"huidige boot"* ]]
    echo "$BOOT_ID" >"$PRIMOUS_TEST_ROOT/proc/sys/kernel/random/boot_id"

    final_report validated -3600
    ready
    [ "$status" -eq 1 ]
    [[ "$output" == *"ouder dan het eindrapport"* ]]

    final_report validated 60
    recheck_set firewall failed
    evaluate
    ready
    [ "$status" -eq 1 ]
    [[ "$output" == *"kritieke fouten"* ]]
}

@test "deploymentpoort: onveilige rechten van rapport of hercontrole worden geweigerd" {
    final_report validated 60
    evaluate
    chmod 644 "$BATS_TEST_TMPDIR/in/final.json"
    ready
    [ "$status" -eq 1 ]
    chmod 600 "$BATS_TEST_TMPDIR/in/final.json"
    chmod 644 "$RESULT"
    ready
    [ "$status" -eq 1 ]
}

# --- Module en orchestrator ------------------------------------------------------------------

# Draait mod_validation_validate in een eigen shell, zoals de orchestrator. CHAIN en
# CHAIN_RECHECK komen uit $CHAIN_FILE en $RECHECK; $REPORT_PY vervangt report.py.
run_module() {
    local mode="$1"
    # shellcheck disable=SC2016 # het script krijgt de waarden als argumenten
    run /usr/bin/env PATH="$BIN" PRIMOUS_MODE="$mode" REPORT_LOG="$BATS_TEST_TMPDIR/report.log" \
        bash -c 'set -euo pipefail
        shopt -s inherit_errexit
        . "$1/lib/core.sh"
        . "$1/modules/validation.sh"
        core_test_context_init
        PRIMOUS_ROOT="$1" PRIMOUS_RUN_ID="$2" PRIMOUS_STATE_DIR="$(core_path /var/lib/primous)"
        mapfile -t CHAIN <"$3"
        mapfile -t CHAIN_RECHECK <"$4"
        _VALIDATION_REPORT_PY="$5"
        mod_validation_validate' _ "$ROOT" "$RUN_ID" "$CHAIN_FILE" "$RECHECK" "${REPORT_PY:-/bestaat/niet}"
}

module_setup() {
    CHAIN_FILE="$BATS_TEST_TMPDIR/in/chain"
    : >"$CHAIN_FILE"
    for id in "${CHAIN_IDS[@]}"; do
        echo "$id module #7 full" >>"$CHAIN_FILE"
    done
    echo "validation module #23 full" >>"$CHAIN_FILE"
    echo "reboot module #24 full,audit,altijd" >>"$CHAIN_FILE"
    mkdir -p "$STATE/runs/$RUN_ID" "$STATE/cis/$RUN_ID"
    chmod 700 "$STATE" "$STATE/runs" "$STATE/runs/$RUN_ID"
    private_copy "$FIX/cis-section.json" "$STATE/cis/$RUN_ID/section.json"
    private_copy "$FIX/report-work.json" "$STATE/runs/$RUN_ID/report.json"
    REPORT_PY="$FIX/report_stub.py"
}

report_calls() {
    python3 -I -c 'import json,sys
for line in open(sys.argv[1]):
    print(" ".join(json.loads(line)["argv"]))' "$BATS_TEST_TMPDIR/report.log"
}

@test "module: alles in orde: controles, secties system en validation en status validated in het rapport" {
    module_setup
    run_module full
    [ "$status" -eq 0 ]
    [[ "$output" == *"Gereed voor deployment"* ]]
    calls="$(report_calls)"
    grep -qx "check --module validation --id criterion_pro_usg --severity critical --ok Ubuntu Pro gekoppeld en USG beschikbaar" <<<"$calls"
    grep -qx "check --module validation --id disk_space_margin --severity warning --ok ruime marge" <<<"$calls"
    grep -qx "section --module system" <<<"$calls"
    grep -qx "section --module validation" <<<"$calls"
    [ "$(tail -1 <<<"$calls")" = "status validated --reason eindvalidatie (#23): alle kritieke voorwaarden in orde" ]
}

@test "module: kritieke fout: status failed in het rapport en niet-nul" {
    module_setup
    recheck_set packages failed
    run_module full
    [ "$status" -eq 1 ]
    [[ "$output" == *"Uitkomst: failed. Kritieke fout(en)"* ]]
    [ "$(report_calls | tail -1)" = "status failed --reason eindvalidatie (#23): kritieke fout(en)" ]
    grep -qx "check --module validation --id criterion_packages --severity critical --fail .*" <<<"$(report_calls)"
}

@test "module: herstart nodig: status completed, #24 bepaalt reboot_required" {
    module_setup
    json_edit "$STATE/runs/$RUN_ID/report.json" 'd["reboot"]["required"] = True'
    run_module full
    [ "$status" -eq 0 ]
    [ "$(report_calls | tail -1)" = "status completed --reason eindvalidatie (#23) in orde; herstartbehoefte bepaalt #24" ]
}

@test "module: rapport weigert de uitkomst: niet-nul (fail closed)" {
    module_setup
    REPORT_STUB_REFUSE=status run_module full
    [ "$status" -eq 1 ]
    [[ "$output" == *"het rapport (#11) weigerde de uitkomst"* ]]
}

@test "module: zonder hercontrole van de orchestrator: kritiek" {
    module_setup
    : >"$RECHECK"
    run_module full
    [ "$status" -eq 1 ]
}

@test "module: zonder report.py: not_implemented, geen status, geen gereedmelding" {
    module_setup
    REPORT_PY=/bestaat/niet run_module full
    [ "$status" -eq 0 ]
    [[ "$output" == *"Rapportinterface (#11) ontbreekt"* ]]
    [[ "$output" == *"Uitkomst: failed. Niet gereed voor deployment"* ]]
    [[ "$output" != *"Gereed voor deployment"* ]]
    [ ! -s "$BATS_TEST_TMPDIR/report.log" ]
}

@test "module: post-reboot-hervalidatie (#24) zonder CIS-koppeling: kritiek; geen status van #23" {
    module_setup
    run_module revalidate
    [ "$status" -eq 10 ] || [ "$status" -eq 0 ]
    [[ "$output" == *"CIS-uitkomst (section.json van #8) ontbreekt"* ]]
    run grep -c "^status" <<<"$(report_calls)"
    [ "$output" = "0" ]
}

@test "module: preflight weigert een ongeldig beleid" {
    cp -r "$ROOT/lib" "$ROOT/modules" "$BATS_TEST_TMPDIR/"
    mkdir "$BATS_TEST_TMPDIR/policy"
    echo '{"schema_version": 1}' >"$BATS_TEST_TMPDIR/policy/validation.json"
    # shellcheck disable=SC2016 # het script krijgt de waarden als argumenten
    run /usr/bin/env PATH="$BIN" bash -c '. "$1/lib/core.sh"; . "$1/modules/validation.sh"; PRIMOUS_ROOT="$1"
        mod_validation_preflight' _ "$BATS_TEST_TMPDIR"
    [ "$status" -eq 1 ]
    [[ "$output" == *"validatiebeleid"*"is ongeldig"* ]]
}

@test "bootstrap: volledige run voert de hercontrole en eindvalidatie uit na de audit, vóór de herstartmelding" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"==> CIS-controle (usg audit)"*"==> Eindvalidatie (#23)"*"herstart is nodig"* ]]
    [[ "$output" == *"[ok  ] pro_usg"* ]]
    [[ "$output" == *"[n.i.] dns"* ]]
    [[ "$output" == *"Uitkomst: failed. Niet gereed voor deployment"* ]]
    [[ "$output" != *"validated"* ]]
    result_file="$(find "$PRIMOUS_TEST_ROOT/var/lib/primous/runs" -name validation.json)"
    [ "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["outcome"])' "$result_file")" = "failed" ]
    python3 -I -c 'import json,sys
d = json.load(open(sys.argv[1]))
r = {c["id"]: c["result"] for c in d["chain"]}
assert r["pro"] == r["usg"] == r["firewall"] == r["cis_audit"] == "ok", r
assert r["config"] == r["luks"] == "not_implemented", r
assert "validation" not in r and "reboot" not in r and "report" not in r, r' "$result_file"
    called "systemctl list-units --type=service --all --plain --no-legend --no-pager"
}

@test "bootstrap: mislukte essentiële dienst laat de volledige run falen (exitcode 1)" {
    pro_attached
    printf '%s\n' "dbus.service loaded failed failed D-Bus" >"$MOCK_STATE/systemctl_units"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"essentiële dienst(en) niet actief"* ]]
    [[ "$output" == *"Stap 'validation' is mislukt"* ]]
}

@test "bootstrap: de actuele hercontrole vangt een later verbroken toestand (firewall na de audit)" {
    pro_attached
    # Na de audit (dus na apply en validate van de firewall) is standaard weigeren weg.
    rm "$BIN/usg"
    printf '%s\n' '#!/usr/bin/env bash' \
        "\"$ROOT/tests/mocks/usg\" \"\$@\" || exit" \
        "[[ \"\$1\" != audit ]] || sed -i 's/policy drop;/policy accept;/' \"$MOCK_STATE/ruleset\"" >"$BIN/usg"
    chmod +x "$BIN/usg"
    run_bootstrap --yes
    [ "$status" -eq 1 ]
    [[ "$output" == *"[FOUT] firewall"* ]]
    [[ "$output" == *"Stap 'validation' is mislukt"* ]]
}

@test "bootstrap: --module validation is alleen lezen, vraagt niets en geldt nooit als gevalideerd" {
    pro_attached
    usg_enabled
    run_bootstrap --module validation
    [ "$status" -eq 1 ]
    [[ "$output" == *"==> Eindvalidatie (#23)"* ]]
    [[ "$output" == *"geen CIS-hercontrole buiten een volledige uitvoering"* ]]
    [[ "$output" != *"Doorgaan?"* ]]
    no_apt_calls
    not_called_prefix "pro attach"
    not_called_prefix "pro enable"
    not_called_prefix "usg fix"
    not_called_prefix "nft -f"
}

@test "bootstrap: een hangende validate wordt na de timeout afgebroken en is kritiek" {
    copy="$BATS_TEST_TMPDIR/copy"
    mkdir "$copy"
    cp -r "$ROOT/bootstrap.sh" "$ROOT/lib" "$ROOT/modules" "$ROOT/policy" "$ROOT/files" "$copy/"
    json_edit "$copy/policy/validation.json" 'd["timeouts"]["module_validate_seconds"] = 1'
    sed -i 's/^mod_preflight_validate() { _preflight_checks; }$/mod_preflight_validate() { sleep 30; }/' \
        "$copy/modules/preflight.sh"
    grep -q 'sleep 30' "$copy/modules/preflight.sh"
    pro_attached
    usg_enabled
    start=$SECONDS
    run /usr/bin/env PATH="$BIN" "$copy/bootstrap.sh" --module validation </dev/null
    [ "$status" -eq 1 ]
    [ $((SECONDS - start)) -lt 20 ]
    [[ "$output" == *"Hercontrole van preflight duurde langer dan 1 s; afgebroken."* ]]
    [[ "$output" == *"kritiek: chain_preflight: preflight (#7): validate overschreed 1 s"* ]]
}
