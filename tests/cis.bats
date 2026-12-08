#!/usr/bin/env bats
# Unittests voor de CIS-auditvalidatie (issue #8): lib/py/cis_results.py met
# XCCDF-fixtures (tests/fixtures/cis) en de herauditinterface in lib/cis.sh met de
# nep-usg (tests/mocks/usg). Er wordt nooit echt usg of oscap aangeroepen.

load test_helper

RUN_ID="20261208T100000Z-0123abcd"

setup() {
    setup_sandbox
    PY=(python3 -I "$ROOT/lib/py/cis_results.py")
    RENDER=(python3 -I "$ROOT/tests/fixtures/cis/render_results.py")
    POLICY="$ROOT/policy/cis.json"
    W="$BATS_TEST_TMPDIR/w"
    mkdir -p "$W"
    NOW="$(date +%s)"
}

# summarize XML FASE [extra argumenten]: valideert met een venster vanaf 60 s geleden.
summarize() {
    local xml="$1" phase="$2"
    shift 2
    run "${PY[@]}" summarize --policy "${POLICY_OVERRIDE:-$POLICY}" --results "$xml" --run-id "$RUN_ID" \
        --phase "$phase" --not-before "$((NOW - 60))" --owner-uid "$EUID" --out "$W/$phase.json" "$@"
}

# policy_with JSON-FRAGMENT: kopie van het beleid met een aangepaste waarde (python).
policy_with() {
    python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); exec(sys.argv[2]); json.dump(d, open(sys.argv[3], "w"))' \
        "$POLICY" "$1" "$W/policy.json"
    POLICY_OVERRIDE="$W/policy.json"
}

# --- Beleid ----------------------------------------------------------------------------

@test "beleid: vast profiel cis_level1_workstation zonder tailoring, error/unknown 0" {
    run "${PY[@]}" policy "$POLICY"
    [ "$status" -eq 0 ]
    [ "$output" = $'cis_level1_workstation\tnone\t0' ]
}

@test "beleid: ander profiel, tailoring of onbekende sleutel wordt geweigerd" {
    policy_with 'd["profile"] = "cis_level2_workstation"'
    run "${PY[@]}" policy "$POLICY_OVERRIDE"
    [ "$status" -eq 1 ]
    [[ "$output" == *"'profile' moet 'cis_level1_workstation' zijn"* ]]
    policy_with 'd["tailoring"] = "/etc/usg/default-tailoring.xml"'
    run "${PY[@]}" policy "$POLICY_OVERRIDE"
    [ "$status" -eq 1 ]
    [[ "$output" == *"'tailoring' moet 'none' zijn"* ]]
    policy_with 'd["extra"] = 1'
    run "${PY[@]}" policy "$POLICY_OVERRIDE"
    [ "$status" -eq 1 ]
    [[ "$output" == *"onbekende sleutel(s): extra"* ]]
}

@test "beleid: ongeldige bewuste afwijkingen en drempels worden geweigerd" {
    policy_with 'd["deliberate_deviations"].append(dict(d["deliberate_deviations"][0]))'
    run "${PY[@]}" policy "$POLICY_OVERRIDE"
    [ "$status" -eq 1 ]
    [[ "$output" == *"staat dubbel"* ]]
    policy_with 'd["deliberate_deviations"][0]["status"] = "ja"'
    run "${PY[@]}" policy "$POLICY_OVERRIDE"
    [ "$status" -eq 1 ]
    policy_with 'd["completeness"]["max_error_unknown"] = -1'
    run "${PY[@]}" policy "$POLICY_OVERRIDE"
    [ "$status" -eq 1 ]
    printf '{"schema_version": 1, "profile": NaN}' >"$W/nan.json"
    run "${PY[@]}" policy "$W/nan.json"
    [ "$status" -eq 1 ]
}

@test "beleid: alle voorgestelde bewuste afwijkingen zijn 'proposed' (niets zelf besloten)" {
    run python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print({x["status"] for x in d["deliberate_deviations"]})' "$POLICY"
    [ "$output" = "{'proposed'}" ]
}

# --- Samenvatting van één audit ----------------------------------------------------------

@test "samenvatting: fixture met alle soorten uitslagen wordt correct ingedeeld" {
    "${RENDER[@]}" "$W/r.xml" --set kernel_module_cramfs_disabled=fixed \
        --set sysctl_kernel_randomize_va_space=informational
    summarize "$W/r.xml" baseline
    [ "$status" -eq 0 ]
    # pass+fixed=3 (cramfs fixed, chronyd, timesyncd), fail=2, notapplicable=1, notchecked=1, informational=1
    [ "$output" = "3 2 1 1 1" ]
    run python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["counts"], d["totals"], d["complete"], d["tailoring"], d["profile_idref"])' "$W/baseline.json"
    for kv in "'pass': 2" "'fixed': 1" "'fail': 2" "'error': 0" "'unknown': 0" "'notchecked': 1" \
        "'notapplicable': 1" "'informational': 1" "'notselected': 1"; do
        [[ "$output" == *"$kv"* ]]
    done
    [[ "$output" == *"'selected': 8"* ]]
    [[ "$output" == *"'assessed': 5"* ]]
    [[ "$output" == *"True none xccdf_org.ssgproject.content_profile_cis_level1_workstation"* ]]
    [ "$(stat -c '%a' "$W/baseline.json")" = "600" ]
}

@test "samenvatting: onbekend uitslagtype wordt afgewezen" {
    "${RENDER[@]}" "$W/r.xml" --set grub2_password=bogus
    summarize "$W/r.xml" final
    [ "$status" -eq 1 ]
    [[ "$output" == *"heeft geen geldige uitslag"* ]]
}

@test "samenvatting: 'unknown' telt als niet beoordeeld; drempel komt uit het beleid" {
    "${RENDER[@]}" "$W/r.xml" --set grub2_password=unknown
    summarize "$W/r.xml" final
    [ "$status" -eq 1 ]
    [[ "$output" == *"error/unknown (toegestaan: 0)"* ]]
    grep -q '"complete": false' "$W/final.json"
    policy_with 'd["completeness"]["max_error_unknown"] = 1'
    summarize "$W/r.xml" final
    [ "$status" -eq 0 ]
    [ "$output" = "4 1 1 2 0" ]
}

@test "samenvatting: bestand ouder dan de fase of eindtijd in de toekomst wordt afgewezen" {
    "${RENDER[@]}" "$W/r.xml"
    touch -d "2020-01-01" "$W/r.xml"
    summarize "$W/r.xml" final
    [ "$status" -eq 1 ]
    [[ "$output" == *"ouder dan het begin van deze auditfase"* ]]
    "${RENDER[@]}" "$W/r.xml" --end 2099-01-01T00:00:00+00:00
    summarize "$W/r.xml" final
    [ "$status" -eq 1 ]
    [[ "$output" == *"eindigt na het controlemoment"* ]]
}

@test "samenvatting: tijden met 'Z' en zonder doel worden correct behandeld" {
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    "${RENDER[@]}" "$W/r.xml" --start "$now" --end "$now"
    summarize "$W/r.xml" final
    [ "$status" -eq 0 ]
    "${RENDER[@]}" "$W/r.xml" --no-target
    summarize "$W/r.xml" final
    [ "$status" -eq 1 ]
    [[ "$output" == *"target ontbreekt"* ]]
}

@test "samenvatting: ongeldige fase of uitvoerings-ID wordt afgewezen" {
    "${RENDER[@]}" "$W/r.xml"
    summarize "$W/r.xml" eind
    [ "$status" -eq 1 ]
    [[ "$output" == *"onbekende fase"* ]]
    run "${PY[@]}" summarize --policy "$POLICY" --results "$W/r.xml" --run-id "x;y" --phase final \
        --not-before 0 --owner-uid "$EUID" --out "$W/x.json"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ongeldig uitvoerings-ID"* ]]
}

@test "samenvatting: verkeerd gebruik geeft exitcode 2" {
    run "${PY[@]}"
    [ "$status" -eq 2 ]
    run "${PY[@]}" summarize --policy "$POLICY"
    [ "$status" -eq 2 ]
}

# --- Vergelijking ------------------------------------------------------------------------

# make_pair: baseline en final met de opgegeven extra argumenten voor final.
make_pair() {
    local phase
    "${RENDER[@]}" "$W/baseline.xml"
    "${RENDER[@]}" "$W/final.xml" "$@"
    for phase in baseline final; do
        "${PY[@]}" summarize --policy "$POLICY" --results "$W/$phase.xml" --run-id "$RUN_ID" \
            --phase "$phase" --not-before "$((NOW - 60))" --owner-uid "$EUID" --out "$W/$phase.json" >/dev/null
    done
}

compare() {
    run "${PY[@]}" compare --policy "${POLICY_OVERRIDE:-$POLICY}" --before "$W/baseline.json" \
        --after "$W/final.json" --out "$W/compare.json"
}

@test "vergelijking: regressie, verbetering, bestaande afwijking en onzekerheid" {
    make_pair --set kernel_module_cramfs_disabled=fail --set partition_for_var_tmp=pass \
        --set sysctl_kernel_randomize_va_space=notchecked
    compare
    [ "$status" -eq 0 ]
    # regressies verbeteringen bestaand bewust onzeker
    [ "${lines[0]}" = "1 1 1 0 2" ]
    [ "${lines[1]}" = $'regressie\tkernel_module_cramfs_disabled\tpass->fail\t' ]
    grep -q '"comparable": true' "$W/compare.json"
}

@test "vergelijking: goedgekeurde bewuste afwijking is geen regressie, voorgestelde wel" {
    make_pair --set service_chronyd_disabled=fail
    compare
    [ "${lines[0]}" = "1 0 2 0 1" ]
    [[ "${lines[1]}" == *"service_chronyd_disabled"*"voorgestelde bewuste afwijking, nog niet goedgekeurd" ]]
    policy_with 'd["deliberate_deviations"][0]["status"] = "approved"'
    compare
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "0 0 2 1 1" ]
}

@test "vergelijking: andere regelset, ander uitvoerings-ID of andere benchmark is niet vergelijkbaar" {
    make_pair --set kernel_module_cramfs_disabled=notselected
    compare
    [ "$status" -eq 1 ]
    [[ "$output" == *"andere regelset (1 verdwenen, 0 nieuw)"* ]]
    make_pair
    sed -i 's/"run_id": "[^"]*"/"run_id": "20261208T100000Z-ffffffff"/' "$W/final.json"
    compare
    [ "$status" -eq 1 ]
    [[ "$output" == *"'run_id' verschilt"* ]]
    make_pair
    sed -i 's/"version": "1.0.0"/"version": "2.0.0"/' "$W/final.json"
    compare
    [ "$status" -eq 1 ]
    [[ "$output" == *"'benchmark' verschilt"* ]]
}

@test "vergelijking: een onvolledige audit kan niet worden vergeleken" {
    "${RENDER[@]}" "$W/b.xml"
    summarize "$W/b.xml" baseline
    "${RENDER[@]}" "$W/f.xml" --set grub2_password=error
    summarize "$W/f.xml" final
    [ "$status" -eq 1 ]
    compare
    [ "$status" -eq 1 ]
    [[ "$output" == *"ongeldig of onvolledig"* ]]
}

@test "sectie: fasen, onvolledige fasen en vergelijkingen; rapportintegratie not_implemented" {
    mkdir -p "$W/run/baseline" "$W/run/final"
    make_pair --set kernel_module_cramfs_disabled=fail
    compare
    cp "$W/baseline.json" "$W/run/baseline/summary.json"
    cp "$W/final.json" "$W/run/final/summary.json"
    cp "$W/compare.json" "$W/run/compare-baseline-final.json"
    mkdir -p "$W/run/post-reboot"
    printf '{"schema_version": 1, "phase": "post-reboot", "complete": false, "reason": "x"}' \
        >"$W/run/post-reboot/summary.json"
    run "${PY[@]}" section --run-dir "$W/run" --out "$W/section.json"
    [ "$status" -eq 0 ]
    run python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(sorted(d["phases"]), d["phases"]["post-reboot"]["complete"], d["comparisons"][0]["regressions"], d["report_integration"])' "$W/section.json"
    [ "$output" = "['baseline', 'final', 'post-reboot'] False ['kernel_module_cramfs_disabled'] not_implemented" ]
}

# --- Herauditinterface (lib/cis.sh) ------------------------------------------------------

# lib_run BASH: voert BASH uit met lib/core.sh, lib/pro.sh en lib/cis.sh in de testcontext.
lib_run() {
    # shellcheck disable=SC2016 # het script krijgt de waarden via de omgeving
    run /usr/bin/env PATH="$BIN" PRIMOUS_ROOT="$ROOT" \
        PRIMOUS_STATE_DIR="$PRIMOUS_TEST_ROOT/var/lib/primous" bash -c '
        set -euo pipefail
        . "$PRIMOUS_ROOT/lib/core.sh"; . "$PRIMOUS_ROOT/lib/pro.sh"; . "$PRIMOUS_ROOT/lib/cis.sh"
        core_test_context_init
        '"$1"
}

@test "heraudit: zonder eindaudit van de uitvoering geweigerd" {
    lib_run "cis_reaudit $RUN_ID"
    [ "$status" -eq 1 ]
    [[ "$output" == *"geen eindaudit van uitvoering $RUN_ID"* ]]
    not_called_prefix "usg"
}

@test "heraudit: ongeldig uitvoerings-ID geweigerd" {
    lib_run 'cis_reaudit "../x"'
    [ "$status" -eq 1 ]
    [[ "$output" == *"Ongeldig uitvoerings-ID"* ]]
}

@test "heraudit: post-reboot-audit wordt afzonderlijk bewaard en met de eindaudit vergeleken" {
    lib_run "cis_audit_phase $RUN_ID final"
    [ "$status" -eq 0 ]
    printf '%s\n' --set grub2_password=fail >"$MOCK_STATE/render_args.2"
    lib_run "cis_reaudit $RUN_ID"
    [ "$status" -eq 0 ]
    dir="$PRIMOUS_TEST_ROOT/var/lib/primous/cis/$RUN_ID"
    [ -f "$dir/post-reboot/summary.json" ]
    [ -f "$dir/compare-final-post-reboot.json" ]
    [ -f "$dir/section.json" ]
    [[ "$output" == *"Vergelijking final -> post-reboot: 1 onbedoelde regressies"* ]]
    [[ "$output" == *"grub2_password (pass->fail)"* ]]
    grep -q '"post-reboot"' "$dir/section.json"
}

@test "heraudit: een fase wordt nooit hergebruikt of overschreven" {
    lib_run "cis_audit_phase $RUN_ID final"
    [ "$status" -eq 0 ]
    lib_run "cis_audit_phase $RUN_ID final"
    [ "$status" -eq 1 ]
    [[ "$output" == *"al uitgevoerd"* ]]
    lib_run "cis_audit_phase $RUN_ID eind"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Onbekende auditfase"* ]]
}

@test "heraudit: rapportmap met te ruime rechten of als symlink wordt geweigerd" {
    mkdir -p "$PRIMOUS_TEST_ROOT/var/lib/primous/cis"
    chmod 755 "$PRIMOUS_TEST_ROOT/var/lib/primous/cis"
    lib_run "cis_audit_phase $RUN_ID final"
    [ "$status" -eq 1 ]
    [[ "$output" == *"heeft rechten 755; vereist is 700"* ]]
    rmdir "$PRIMOUS_TEST_ROOT/var/lib/primous/cis"
    mkdir -p "$BATS_TEST_TMPDIR/elders"
    ln -s "$BATS_TEST_TMPDIR/elders" "$PRIMOUS_TEST_ROOT/var/lib/primous/cis"
    lib_run "cis_audit_phase $RUN_ID final"
    [ "$status" -eq 1 ]
    [[ "$output" == *"is een symlink; geweigerd"* ]]
    not_called_prefix "usg"
}
