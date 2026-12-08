#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031 # export per test is bedoeld (bats-subshell per test)
# Unittests voor de integrale acceptatietests (issue #13), zonder echte VM: manifest,
# scenario's en hun poorten (via tests/vm/run.sh met de nep-commando's van #25),
# rapportbeoordeling, samenvatting per matrixcel, statische workflowcontrole en de
# firewalltest in netwerk-namespaces (alleen als root met iproute2).

TOKEN="C1testtokenNIETECHT0123456789"

setup_file() {
    export KEYS="$BATS_FILE_TMPDIR/keys"
    mkdir -p "$KEYS/home" && chmod 700 "$KEYS/home"
    local g=(gpg --batch --quiet --homedir "$KEYS/home" --pinentry-mode loopback --passphrase '')
    "${g[@]}" --quick-gen-key 'Primous test <a@example.invalid>' ed25519 sign never 2>/dev/null
    "${g[@]}" --with-colons --list-keys | awk -F: '$1 == "fpr" { print $10 }' >"$KEYS/fprs"
    "${g[@]}" --export >"$KEYS/keyring.gpg"
}

make_images() {
    local v name
    mkdir -p "$MOCK_IMAGES"
    : >"$MOCK_IMAGES/SHA256SUMS"
    for v in 22.04 24.04 26.04; do
        name="ubuntu-$v-server-cloudimg-amd64.img"
        printf 'nep-cloudimage %s\n' "$v" >"$MOCK_IMAGES/$name"
        (cd "$MOCK_IMAGES" && sha256sum --binary "$name" >>SHA256SUMS)
    done
    gpg --batch --quiet --homedir "$KEYS/home" --pinentry-mode loopback --passphrase '' \
        --local-user "$(sed -n 1p "$KEYS/fprs")" --detach-sign -o "$MOCK_IMAGES/SHA256SUMS.gpg" \
        "$MOCK_IMAGES/SHA256SUMS" 2>/dev/null
}

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    PY=(python3 -I "$ROOT/tests/acceptance/acceptance.py")
    FIX="$ROOT/tests/fixtures/acceptance"
    REPO="$T/repo"
    mkdir -p "$REPO/tests"
    cp -R "$ROOT/tests/vm" "$REPO/tests/vm"
    cp -R "$ROOT/tests/acceptance" "$REPO/tests/acceptance"
    printf '#!/usr/bin/env bash\necho nep-bootstrap\n' >"$REPO/bootstrap.sh"
    chmod +x "$REPO/bootstrap.sh"
    printf '/tests export-ignore\n' >"$REPO/.gitattributes"
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    git -C "$REPO" init -q -b main
    git -C "$REPO" add -A
    git -C "$REPO" -c user.name=Test -c user.email=test@example.invalid commit -q -m "test: start"

    POLICY="$ROOT/tests/fixtures/vm/ubuntu-support.json"
    ART="$T/artifacts"
    WORK="$T/work"
    export MOCK_LOG="$T/calls.log" MOCK_STATE="$T/state" MOCK_IMAGES="$T/images"
    mkdir -p "$MOCK_STATE" "$T/bin"
    : >"$MOCK_LOG"
    make_images
    # Nep-ssh voor de acceptatiecommando's; al het andere gaat naar de nep-ssh van #25.
    cat >"$T/bin/ssh" <<'EOF'
#!/usr/bin/env bash
cmd="${!#}"
case "$cmd" in
    *--list-modules*)
        printf 'ssh %s\n' "$*" >>"$MOCK_LOG"
        cat "$MOCK_LIST_MODULES"
        exit 0
        ;;
    *flock*) printf 'ssh lock\n' >>"$MOCK_LOG"; exit "${MOCK_LOCK_RC:-4}" ;;
    *lib/py/firewall.py*) [[ -n "${MOCK_HAS_FIREWALL_PY:-}" ]]; exit ;;
esac
exec "$MOCK_VM_SSH" "$@"
EOF
    chmod +x "$T/bin/ssh"
    export MOCK_VM_SSH="$REPO/tests/vm/mocks/ssh"
    export MOCK_LIST_MODULES="$FIX/list-modules-planned.txt"
    export PATH="$T/bin:$REPO/tests/vm/mocks:$PATH"
    export PRIMOUS_VM_TEST_MODE=1 PRIMOUS_VM_TEST_KVM=ok
    export PRIMOUS_VM_TEST_KEYRING="$KEYS/keyring.gpg"
    PRIMOUS_VM_TEST_FPR="$(sed -n 1p "$KEYS/fprs")"
    export PRIMOUS_VM_TEST_FPR
    export VM_POLL_INTERVAL=0.1 VM_BOOT_TIMEOUT=5
    unset GITHUB_ACTIONS VM_EXEC_FIREWALL_SAFE MOCK_HAS_FIREWALL_PY MOCK_LOCK_RC
    (umask 077 && printf '%s\n' "$TOKEN" >"$T/token")
}

teardown() {
    if [[ -f "$MOCK_STATE/qemu.pid" ]]; then
        kill "$(cat "$MOCK_STATE/qemu.pid")" 2>/dev/null || true
    fi
}

run_acc() {
    run "$REPO/tests/vm/run.sh" --policy "$POLICY" --artifacts "$ART" --workdir "$WORK" --ubuntu 24.04 "$@"
}

check_status() { # NAAM -> status uit result.json
    python3 -I -c 'import json,sys
for c in json.load(open(sys.argv[1]))["checks"]:
    if c["name"] == sys.argv[2]: print(c["status"])' "$ART/result.json" "$1"
}

result_field() {
    python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1]))[sys.argv[2]]; print(json.dumps(v) if isinstance(v,bool) else v)' \
        "$ART/result.json" "$1"
}

# Past een rapportfixture aan met een Python-expressie op r (het rapport).
mutate_report() {
    python3 -I -c 'import json,sys
r = json.load(open(sys.argv[1]))
exec(sys.argv[2])
json.dump(r, open(sys.argv[3], "w"))' "$FIX/report-validated.json" "$1" "$T/report.json"
}

# --- Manifest en scenario's ---------------------------------------------------------

@test "manifest: consistent met scenario's en fasefuncties" {
    run "${PY[@]}" manifest "$ROOT/tests/acceptance/scenarios.json" "$ROOT/tests/vm/scenarios" "$ROOT/tests/acceptance/lib.sh"
    [ "$status" -eq 0 ]
    run "${PY[@]}" release-scenarios "$ROOT/tests/acceptance/scenarios.json"
    [ "$status" -eq 0 ]
    [ "$output" = "acceptance" ]
}

@test "manifest: ontbrekend, niet vermeld of onvolledig scenario wordt geweigerd" {
    local m="$T/m.json" s="$T/scen"
    cp -R "$ROOT/tests/vm/scenarios" "$s"
    rm "$s/acceptance-reboot.sh"
    run "${PY[@]}" manifest "$ROOT/tests/acceptance/scenarios.json" "$s" "$ROOT/tests/acceptance/lib.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"acceptance-reboot.sh ontbreekt"* ]]

    cp -R "$ROOT/tests/vm/scenarios/." "$s/"
    cp "$s/acceptance-reboot.sh" "$s/acceptance-extra.sh"
    run "${PY[@]}" manifest "$ROOT/tests/acceptance/scenarios.json" "$s" "$ROOT/tests/acceptance/lib.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"acceptance-extra.sh staat niet in het manifest"* ]]

    rm "$s/acceptance-extra.sh"
    sed -i 's/acc_run lock bootstrap firewall second_run rollback reboot/acc_run lock bootstrap reboot/' "$s/acceptance.sh"
    run "${PY[@]}" manifest "$ROOT/tests/acceptance/scenarios.json" "$s" "$ROOT/tests/acceptance/lib.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"slaat fase 'firewall' over"* ]]

    python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); d["release_scenarios"]=[]; json.dump(d,open(sys.argv[2],"w"))' \
        "$ROOT/tests/acceptance/scenarios.json" "$m"
    run "${PY[@]}" manifest "$m" "$ROOT/tests/vm/scenarios" "$ROOT/tests/acceptance/lib.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"geen verplichte scenario's"* ]]
}

@test "manifest: fase zonder functie in lib.sh wordt geweigerd" {
    sed 's/^acc_phase_rollback()/acc__rollback()/' "$ROOT/tests/acceptance/lib.sh" >"$T/lib.sh"
    run "${PY[@]}" manifest "$ROOT/tests/acceptance/scenarios.json" "$ROOT/tests/vm/scenarios" "$T/lib.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"geen functie acc_phase_rollback"* ]]
}

@test "scenario's: iedere acceptatie vereist Ubuntu Pro (volledige bootstrap)" {
    local f
    for f in "$ROOT"/tests/vm/scenarios/acceptance*.sh; do
        run "$REPO/tests/vm/run.sh" --scenario "$(basename "$f" .sh)" --print-requirements
        [ "$status" -eq 0 ]
        [ "$output" = "pro" ]
    done
}

@test "scenario zonder Pro-token: not_run (exitcode 5), nooit geslaagd" {
    run_acc --scenario acceptance
    [ "$status" -eq 5 ]
    [ "$(result_field status)" = "not_run" ]
    [ "$(result_field counts_as_acceptance)" = "false" ]
}

@test "huidige keten: geplande fasen geven not_implemented (exitcode 7), geen Pro-koppeling" {
    run_acc --scenario acceptance --pro-token-file "$T/token"
    [ "$status" -eq 7 ]
    [ "$(result_field status)" = "not_implemented" ]
    [ "$(result_field counts_as_acceptance)" = "false" ]
    [ "$(check_status module-dns)" = "not_implemented" ]
    [ "$(check_status modulelijst)" = "not_implemented" ]
    [ "$(check_status testkanaal)" = "not_implemented" ]
    [ "$(check_status lock-tweede-uitvoering)" = "passed" ]
    [ "$(check_status fase-bootstrap)" = "not_implemented" ]
    [ "$(check_status fase-reboot)" = "not_implemented" ]
    run grep -c 'pro attach' "$MOCK_LOG"
    [ "$output" = "0" ]
    [ ! -e "$WORK" ]
}

@test "diagnostische scenario's geven met de huidige keten ook not_implemented" {
    local s
    for s in acceptance-bootstrap acceptance-firewall acceptance-second-run acceptance-rollback acceptance-reboot acceptance-deployment-rules; do
        rm -rf "$ART" "$WORK" "$MOCK_STATE" && mkdir -p "$MOCK_STATE"
        run_acc --scenario "$s" --pro-token-file "$T/token"
        [ "$status" -eq 7 ]
        [ "$(result_field status)" = "not_implemented" ]
    done
}

@test "alle modules geïntegreerd maar geen firewallbestendig testkanaal: not_implemented" {
    export MOCK_LIST_MODULES="$FIX/list-modules-integrated.txt"
    run_acc --scenario acceptance --pro-token-file "$T/token"
    [ "$status" -eq 7 ]
    [ "$(check_status modulelijst)" = "passed" ]
    [ "$(check_status testkanaal)" = "not_implemented" ]
    [ "$(check_status fase-firewall)" = "not_implemented" ]
    run grep -c 'pro attach' "$MOCK_LOG"
    [ "$output" = "0" ]
}

@test "testkanaal aanwezig, deploymentuitbreidingen ontbreken: not_implemented vóór Pro-koppeling" {
    export MOCK_LIST_MODULES="$FIX/list-modules-integrated.txt" VM_EXEC_FIREWALL_SAFE=1
    run_acc --scenario acceptance-bootstrap --pro-token-file "$T/token"
    [ "$status" -eq 7 ]
    [ "$(check_status testkanaal)" = "passed" ]
    [ "$(check_status deploymentregels)" = "not_implemented" ]
    run grep -c 'pro attach' "$MOCK_LOG"
    [ "$output" = "0" ]
}

@test "onleesbare modulelijst: failed, volgende fasen not_run" {
    printf 'iets anders\n' >"$T/list.txt"
    export MOCK_LIST_MODULES="$T/list.txt"
    run_acc --scenario acceptance --pro-token-file "$T/token"
    [ "$status" -eq 1 ]
    [ "$(check_status modulelijst)" = "failed" ]
    [ "$(check_status fase-lock)" = "not_run" ]
}

@test "lock niet geweigerd (exitcode 0): failed (fail closed)" {
    export MOCK_LOCK_RC=0
    run_acc --scenario acceptance --pro-token-file "$T/token"
    [ "$status" -eq 1 ]
    [ "$(check_status lock-tweede-uitvoering)" = "failed" ]
}

# --- Modulelijst ---------------------------------------------------------------------

@test "modules: geplande fasen per eigenaar, geïntegreerde keten, onleesbare invoer" {
    run "${PY[@]}" modules "$FIX/list-modules-planned.txt"
    [ "$status" -eq 7 ]
    [[ "$output" == *$'module-nts\tnot_implemented\tfase \'nts\' van #18'* ]]
    run "${PY[@]}" modules "$FIX/list-modules-integrated.txt"
    [ "$status" -eq 0 ]
    printf 'ID TYPE EIGENAAR MODI VEREIST BESCHRIJVING\npreflight onbekend #7 full - x\n' >"$T/l.txt"
    run "${PY[@]}" modules "$T/l.txt"
    [ "$status" -eq 1 ]
    head -n 3 "$FIX/list-modules-integrated.txt" >"$T/d.txt"
    sed -n 3p "$FIX/list-modules-integrated.txt" >>"$T/d.txt"
    run "${PY[@]}" modules "$T/d.txt"
    [ "$status" -eq 1 ]
    [[ "$output" == *"dubbel"* ]]
}

# --- Rapportbeoordeling ----------------------------------------------------------------

@test "rapport: geldige volledige run met CIS-afwijkingen als waarschuwing" {
    run "${PY[@]}" report "$FIX/report-validated.json" first
    [ "$status" -eq 0 ]
    [[ "$output" == *$'b10-volgorde\tpassed'* ]]
    [[ "$output" == *"geldige audit, 1 CIS-afwijking(en) als waarschuwing"* ]]
}

@test "rapport: tweede USG-fix of fix na de configuratie schendt B10" {
    mutate_report 'r["steps"].append({"id": "cis", "status": "ok"})'
    run "${PY[@]}" report "$T/report.json" second
    [ "$status" -eq 1 ]
    [[ "$output" == *$'b10-volgorde\tfailed\tverwacht precies één stap'* ]]
    mutate_report 's = r["steps"]; i = [x["id"] for x in s].index("locale"); s.insert(0, s.pop(i))'
    run "${PY[@]}" report "$T/report.json" first
    [ "$status" -eq 1 ]
    [[ "$output" == *"vóór alle Primous-configuratie"* ]]
    mutate_report 's = r["steps"]; i = [x["id"] for x in s].index("cis_audit"); s.insert(10, s.pop(i))'
    run "${PY[@]}" report "$T/report.json" first
    [ "$status" -eq 1 ]
    [[ "$output" == *"eindaudit moet na alle Primous-configuratie"* ]]
}

@test "rapport: onvolledige audit, ontbrekende vergelijking en mislukte stap zijn fouten" {
    mutate_report 'r["checks"] = [c for c in r["checks"] if c["module"] != "cis_audit"]'
    run "${PY[@]}" report "$T/report.json" first
    [ "$status" -eq 1 ]
    [[ "$output" == *$'audit-eind\tfailed\teindaudit: geen auditcontroles'* ]]
    mutate_report 'r["checks"][2]["ok"] = False'
    run "${PY[@]}" report "$T/report.json" first
    [ "$status" -eq 1 ]
    [[ "$output" == *"onvolledige of mislukte audit"* ]]
    mutate_report 'del r["sections"]["cis_audit"]'
    run "${PY[@]}" report "$T/report.json" first
    [ "$status" -eq 1 ]
    [[ "$output" == *$'audit-vergelijking\tfailed'* ]]
    mutate_report 'r["steps"][11]["status"] = "not_implemented"'
    run "${PY[@]}" report "$T/report.json" first
    [ "$status" -eq 1 ]
    [[ "$output" == *"dns=not_implemented"* ]]
}

@test "rapport: status failed, inconsistente herstartstatus en ongeldige JSON" {
    mutate_report 'r["status"] = "failed"'
    run "${PY[@]}" report "$T/report.json" first
    [ "$status" -eq 1 ]
    mutate_report 'r["status"] = "reboot_required"'
    run "${PY[@]}" report "$T/report.json" first
    [ "$status" -eq 1 ]
    [[ "$output" == *"spreken elkaar tegen"* ]]
    mutate_report 'r["mode"] = "module"'
    run "${PY[@]}" report "$T/report.json" first
    [ "$status" -eq 1 ]
    printf '{"schema_version": 1, "schema_version": 1}' >"$T/dup.json"
    run "${PY[@]}" report "$T/dup.json" first
    [ "$status" -eq 1 ]
    [[ "$output" == *"dubbele sleutel"* ]]
    printf '{"schema_version": NaN}' >"$T/nan.json"
    run "${PY[@]}" report "$T/nan.json" first
    [ "$status" -eq 1 ]
}

@test "rapport: na foutinjectie alleen status failed; post-reboot met hervalidatie" {
    mutate_report 'r["status"] = "failed"'
    run "${PY[@]}" report "$T/report.json" fault
    [ "$status" -eq 0 ]
    run "${PY[@]}" report "$FIX/report-validated.json" fault
    [ "$status" -eq 1 ]
    mutate_report 'r["sections"]["revalidation"] = {"previous_run_id": "20261208T090000Z-aaaabbbb"}; r["checks"].append({"module": "cis_postboot", "id": "audit-volledig", "severity": "critical", "ok": True})'
    run "${PY[@]}" report "$T/report.json" postboot 20261208T090000Z-aaaabbbb
    [ "$status" -eq 0 ]
    run "${PY[@]}" report "$T/report.json" postboot 20261208T080000Z-ccccdddd
    [ "$status" -eq 1 ]
    [[ "$output" == *$'hervalidatie-rapport\tfailed'* ]]
}

# --- Samenvatting per matrixcel ---------------------------------------------------------

SHA=0123456789abcdef0123456789abcdef01234567

make_result() { # MAP SCENARIO STATUS [SHA] [UBUNTU] [KANDIDAAT]
    mkdir -p "$1"
    python3 -I -c 'import json,sys
d, name, status, sha, ubuntu, cand = sys.argv[1:7]
json.dump({"scenario": name, "status": status, "ubuntu": ubuntu, "source": "git:" + sha,
           "candidate": cand == "1", "counts_as_acceptance": status == "passed" and cand != "1",
           "checks": [{"name": "x", "status": status, "detail": ""}]}, open(d + "/result.json", "w"))' \
        "$1" "$2" "$3" "${4:-$SHA}" "${5:-24.04}" "${6:-0}"
}

summarize() {
    run "${PY[@]}" summarize --manifest "$ROOT/tests/acceptance/scenarios.json" --sha "$SHA" \
        --ubuntu 24.04 --out "$T/summary.json" "$@"
}

@test "samenvatting: alleen passed op exact deze commit en versie telt" {
    make_result "$T/r1" acceptance passed
    summarize "$T/r1"
    [ "$status" -eq 0 ]
    run python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["decision"])' "$T/summary.json"
    [ "$output" = "passed" ]
}

@test "samenvatting: not_implemented, not_run, infra_unavailable en failed blokkeren" {
    local s
    for s in not_implemented not_run infra_unavailable failed; do
        rm -rf "$T/r1"
        make_result "$T/r1" acceptance "$s"
        summarize "$T/r1"
        [ "$status" -eq 1 ]
        [[ "$output" == *"status '$s'"* ]]
    done
}

@test "samenvatting: ontbrekend, verouderd, andere versie, kandidaat of dubbel resultaat blokkeert" {
    summarize
    [ "$status" -eq 1 ]
    [[ "$output" == *"geen resultaat (ontbreekt)"* ]]
    make_result "$T/r1" acceptance passed fedcba9876543210fedcba9876543210fedcba98
    summarize "$T/r1"
    [ "$status" -eq 1 ]
    [[ "$output" == *"verouderd of andere code"* ]]
    rm -rf "$T/r1" && make_result "$T/r1" acceptance passed "$SHA" 22.04
    summarize "$T/r1"
    [ "$status" -eq 1 ]
    rm -rf "$T/r1" && make_result "$T/r1" acceptance passed "$SHA" 24.04 1
    summarize "$T/r1"
    [ "$status" -eq 1 ]
    [[ "$output" == *"telt niet als acceptatie"* ]]
    rm -rf "$T/r1" && make_result "$T/r1" acceptance passed && make_result "$T/r2" acceptance passed
    summarize "$T/r1" "$T/r2"
    [ "$status" -eq 1 ]
    [[ "$output" == *"meerdere resultaten"* ]]
    mkdir -p "$T/r3" && printf 'geen json' >"$T/r3/result.json"
    summarize "$T/r1" "$T/r3"
    [ "$status" -eq 1 ]
}

# --- Workflow -------------------------------------------------------------------------

@test "workflow: voldoet aan de regels (B1, B7, vastgepinde actions)" {
    run python3 -I "$ROOT/tests/acceptance/check_workflow.py" "$ROOT/.github/workflows/acceptance.yml"
    [ "$status" -eq 0 ]
}

@test "workflow: overtredingen worden gevonden" {
    local wf="$ROOT/.github/workflows/acceptance.yml" bad="$T/bad.yml"
    check_bad() {
        run python3 -I "$ROOT/tests/acceptance/check_workflow.py" "$bad"
        [ "$status" -eq 1 ]
        [[ "$output" == *"$1"* ]]
    }
    sed 's/^  pull_request:$/  pull_request_target:/' "$wf" >"$bad"
    check_bad "pull_request_target"
    sed 's/fromJSON(needs.matrix.outputs.supported)/["22.04", "24.04"]/' "$wf" >"$bad"
    check_bad "tweede versielijst"
    sed 's/          max-parallel: 1//; s/      max-parallel: 1//' "$wf" >"$bad"
    check_bad "Pro-gelijktijdigheid"
    # shellcheck disable=SC2016 # letterlijke tekst uit de workflow
    sed 's/ --source-ref "\$SHA"//' "$wf" >"$bad"
    check_bad "exact github.sha"
    sed 's/@3d3c42e5aac5ba805825da76410c181273ba90b1/@v7/' "$wf" >"$bad"
    check_bad "niet vastgepind"
    sed "s/if: always() \&\& steps.geheimcontrole.outcome == 'success'/if: always()/" "$wf" >"$bad"
    check_bad "geheimcontrole"
    sed "s/if: github.event_name != 'pull_request' \&\& github.ref == 'refs\/heads\/main'/if: github.event_name != 'pull_request'/" "$wf" >"$bad"
    check_bad "beperkt zijn tot main"
    sed 's/      - name: nftables installeren/      - name: x\n        env:\n          T: ${{ secrets.PRO_TOKEN }}\n        run: true\n      - name: nftables installeren/' "$wf" >"$bad"
    check_bad "secrets buiten de environment"
    sed 's/          SHA: \${{ github.sha }}/          SHA: ${{ github.sha }}\n          VM_EXEC_FIREWALL_SAFE: 1/' "$wf" >"$bad"
    check_bad "VM_EXEC_FIREWALL_SAFE"
    # shellcheck disable=SC2016 # letterlijke tekst uit de workflow
    sed 's/ || \[ "\$CEL_RESULT" != "success" \]//' "$wf" >"$bad"
    check_bad "verzameljob moet falen"
}

# --- Firewall in netwerk-namespaces -------------------------------------------------------

@test "fw-netns: ongeldig gebruik geeft exitcode 2" {
    run "$ROOT/tests/acceptance/fw-netns.sh" "$ROOT/files/nftables/inet-filter.rules"
    [ "$status" -eq 2 ]
    run "$ROOT/tests/acceptance/fw-netns.sh" --uitgaand misschien "$ROOT/files/nftables/inet-filter.rules"
    [ "$status" -eq 2 ]
    run "$ROOT/tests/acceptance/fw-netns.sh" --uitgaand gepland "$T/bestaat-niet"
    [ "$status" -eq 2 ]
}

@test "fw-netns: huidige ruleset weigert inkomend IPv4/IPv6 (alleen als root met iproute2)" {
    if [[ $EUID -ne 0 ]] || ! command -v ip >/dev/null || ! command -v nft >/dev/null; then
        skip "vereist root, iproute2 en nftables (draait in de job acceptatie-pr)"
    fi
    run "$ROOT/tests/acceptance/fw-netns.sh" --uitgaand gepland "$ROOT/files/nftables/inet-filter.rules"
    [ "$status" -eq 7 ]
    [[ "$output" == *$'inkomend-v4-geweigerd\tpassed'* ]]
    [[ "$output" == *$'inkomend-v6-geweigerd\tpassed'* ]]
    [[ "$output" == *$'uitgaand-v6-geweigerd\tnot_implemented'* ]]
    run "$ROOT/tests/acceptance/fw-netns.sh" --uitgaand afgedwongen "$ROOT/files/nftables/inet-filter.rules"
    [ "$status" -eq 1 ]
}
