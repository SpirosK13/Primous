#!/usr/bin/env bats
# shellcheck disable=SC2030,SC2031 # export per test is bedoeld (bats-subshell per test)
# Unittests voor de VM-acceptatie-infrastructuur (issue #25), zonder echte VM:
# argumentvalidatie, versiebeleid (fixture), imageverificatie (echte gpgv met een
# testsleutel), opruimen (ook bij fouten, timeout en signaal), Pro-afscherming en
# artefactredactie. qemu, ssh, ssh-keygen, cloud-localds en curl zijn nep-commando's
# uit tests/vm/mocks; er wordt nooit een echte VM gestart of het netwerk gebruikt.

TOKEN="C1testtokenNIETECHT0123456789"

setup_file() {
    export KEYS="$BATS_FILE_TMPDIR/keys"
    mkdir -p "$KEYS/home" && chmod 700 "$KEYS/home"
    local g=(gpg --batch --quiet --homedir "$KEYS/home" --pinentry-mode loopback --passphrase '')
    "${g[@]}" --quick-gen-key 'Primous test A <a@example.invalid>' ed25519 sign never 2>/dev/null
    "${g[@]}" --quick-gen-key 'Primous test B <b@example.invalid>' ed25519 sign never 2>/dev/null
    "${g[@]}" --with-colons --list-keys | awk -F: '$1 == "fpr" { print $10 }' >"$KEYS/fprs"
    "${g[@]}" --export >"$KEYS/keyring.gpg"
}

# Ondertekent SHA256SUMS in map $1 met sleutel $2 (1 = vastgepind, 2 = andere sleutel).
sign_sums() {
    local fpr
    fpr="$(sed -n "${2}p" "$KEYS/fprs")"
    rm -f "$1/SHA256SUMS.gpg"
    gpg --batch --quiet --homedir "$KEYS/home" --pinentry-mode loopback --passphrase '' \
        --local-user "$fpr" --detach-sign -o "$1/SHA256SUMS.gpg" "$1/SHA256SUMS" 2>/dev/null
}

make_images() {
    local v name
    rm -rf "$MOCK_IMAGES"
    mkdir -p "$MOCK_IMAGES"
    : >"$MOCK_IMAGES/SHA256SUMS"
    for v in 22.04 24.04 26.04; do
        name="ubuntu-$v-server-cloudimg-amd64.img"
        printf 'nep-cloudimage %s\n' "$v" >"$MOCK_IMAGES/$name"
        (cd "$MOCK_IMAGES" && sha256sum --binary "$name" >>SHA256SUMS)
    done
    sign_sums "$MOCK_IMAGES" 1
}

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    REPO="$T/repo"
    mkdir -p "$REPO/tests"
    cp -R "$ROOT/tests/vm" "$REPO/tests/vm"
    printf '#!/usr/bin/env bash\necho nep-bootstrap\n' >"$REPO/bootstrap.sh"
    chmod +x "$REPO/bootstrap.sh"
    printf '/tests export-ignore\n' >"$REPO/.gitattributes"
    # Scenario's die alleen voor deze tests bestaan.
    cat >"$REPO/tests/vm/scenarios/fail.sh" <<'EOF'
SCENARIO_REQUIRES=()
scenario_main() {
    vm_check eerste passed
    vm_exec 'fail-here' </dev/null
    vm_check nooit passed
}
EOF
    cat >"$REPO/tests/vm/scenarios/nochecks.sh" <<'EOF'
SCENARIO_REQUIRES=()
scenario_main() { vm_exec 'true' </dev/null; }
EOF
    cat >"$REPO/tests/vm/scenarios/hang.sh" <<'EOF'
SCENARIO_REQUIRES=()
scenario_main() {
    touch "$VM_HANG_MARKER"
    vm_exec 'sleep-forever' </dev/null
    vm_check nooit passed
}
EOF
    cat >"$REPO/tests/vm/scenarios/collect.sh" <<'EOF'
SCENARIO_REQUIRES=()
scenario_main() {
    vm_collect /var/log/primous-test
    vm_check verzameld passed
}
EOF
    cat >"$REPO/tests/vm/scenarios/badreq.sh" <<'EOF'
SCENARIO_REQUIRES=(internet)
scenario_main() { :; }
EOF
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    git -C "$REPO" init -q -b main
    git -C "$REPO" add -A
    git -C "$REPO" -c user.name=Test -c user.email=test@example.invalid commit -q -m "test: start"

    POLICY="$ROOT/tests/fixtures/vm/ubuntu-support.json"
    ART="$T/artifacts"
    WORK="$T/work"
    export MOCK_LOG="$T/calls.log" MOCK_STATE="$T/state" MOCK_IMAGES="$T/images"
    mkdir -p "$MOCK_STATE"
    : >"$MOCK_LOG"
    make_images
    export PATH="$REPO/tests/vm/mocks:$PATH"
    export PRIMOUS_VM_TEST_MODE=1 PRIMOUS_VM_TEST_KVM=ok
    export PRIMOUS_VM_TEST_KEYRING="$KEYS/keyring.gpg"
    PRIMOUS_VM_TEST_FPR="$(sed -n 1p "$KEYS/fprs")"
    export PRIMOUS_VM_TEST_FPR
    export VM_POLL_INTERVAL=0.1 VM_BOOT_TIMEOUT=5
    export VM_HANG_MARKER="$T/hang-started"
    unset GITHUB_ACTIONS MOCK_HAS_POLICY
}

teardown() {
    # Vangnet: geen achtergebleven nep-QEMU-processen.
    if [[ -f "$MOCK_STATE/qemu.pid" ]]; then
        kill "$(cat "$MOCK_STATE/qemu.pid")" 2>/dev/null || true
    fi
}

run_vm() {
    run "$REPO/tests/vm/run.sh" --policy "$POLICY" --artifacts "$ART" --workdir "$WORK" "$@"
}

result_field() {
    python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1]))[sys.argv[2]]; print(json.dumps(v) if isinstance(v,(bool,list,dict)) else v)' \
        "$ART/result.json" "$1"
}

check_status() {
    python3 -I -c 'import json,sys
for c in json.load(open(sys.argv[1]))["checks"]:
    if c["name"] == sys.argv[2]: print(c["status"])' "$ART/result.json" "$1"
}

qemu_gone() {
    local pid
    pid="$(cat "$MOCK_STATE/qemu.pid")"
    ! kill -0 "$pid" 2>/dev/null
}

# Faalt als het commando slaagt (in bats faalt '! cmd' een test niet).
refute() {
    if "$@"; then
        echo "Onverwacht geslaagd: $*" >&2
        return 1
    fi
}

not_in() {
    if grep -rqF -- "$1" "$2"; then
        echo "Onverwacht gevonden in $2: $1" >&2
        return 1
    fi
}

token_file() {
    (umask 077 && printf '%s\n' "$TOKEN" >"$T/pro-token")
}

# --- Argumentvalidatie ------------------------------------------------------------

@test "args: --help toont het gebruik" {
    run "$REPO/tests/vm/run.sh" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"--ubuntu VERSIE"* ]]
}

@test "args: ontbrekend scenario, onbekende optie en ontbrekende waarde geven exit 2" {
    run_vm --ubuntu 24.04
    [ "$status" -eq 2 ]
    run_vm --ubuntu 24.04 --scenario smoke --onbekend
    [ "$status" -eq 2 ]
    run_vm --scenario
    [ "$status" -eq 2 ]
}

@test "args: ongeldige of onbekende scenarionaam wordt geweigerd" {
    run_vm --ubuntu 24.04 --scenario ../../bootstrap
    [ "$status" -eq 2 ]
    run_vm --ubuntu 24.04 --scenario bestaat-niet
    [ "$status" -eq 2 ]
    run_vm --ubuntu 24.04 --scenario badreq
    [ "$status" -eq 2 ]
    [ ! -s "$MOCK_LOG" ]
}

@test "args: --ubuntu ontbreekt of --timeout is ongeldig" {
    run_vm --scenario smoke
    [ "$status" -eq 2 ]
    run_vm --scenario smoke --ubuntu 24.04 --timeout 0
    [ "$status" -eq 2 ]
    run_vm --scenario smoke --ubuntu 24.04 --timeout 999
    [ "$status" -eq 2 ]
}

@test "args: niet-lege artefactmap wordt geweigerd" {
    mkdir -p "$ART" && touch "$ART/oud"
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 2 ]
    [[ "$output" == *"niet leeg"* ]]
}

@test "args: --print-requirements toont de vereisten van een scenario" {
    run "$REPO/tests/vm/run.sh" --scenario smoke --print-requirements
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    run "$REPO/tests/vm/run.sh" --scenario pro-usg-audit --print-requirements
    [ "$output" = "pro" ]
    run "$REPO/tests/vm/run.sh" --scenario reboot --print-requirements
    [ "$output" = "luks" ]
}

# --- Versiebeleid (policy/ubuntu-support.json, eigenaar #7) -------------------------

@test "versie: uitgesloten 20.04 wordt geweigerd zonder VM" {
    run_vm --ubuntu 20.04 --scenario smoke
    [ "$status" -eq 2 ]
    [[ "$output" == *"uitgesloten"* ]]
    [ ! -s "$MOCK_LOG" ]
}

@test "versie: onbekende of niet-LTS-versie wordt geweigerd" {
    run_vm --ubuntu 25.10 --scenario smoke
    [ "$status" -eq 2 ]
    run_vm --ubuntu 18.04 --scenario smoke
    [ "$status" -eq 2 ]
    [ ! -s "$MOCK_LOG" ]
}

@test "versie: kandidaat 26.04 alleen met --candidate; --candidate niet voor supported" {
    run_vm --ubuntu 26.04 --scenario smoke
    [ "$status" -eq 2 ]
    [[ "$output" == *"--candidate"* ]]
    run_vm --ubuntu 24.04 --scenario smoke --candidate
    [ "$status" -eq 2 ]
    [ ! -s "$MOCK_LOG" ]
}

@test "versie: kandidaat-run telt nooit als acceptatie" {
    export MOCK_HAS_POLICY=1 MOCK_VERSION_ID=26.04
    run_vm --ubuntu 26.04 --scenario smoke --candidate
    [ "$status" -eq 0 ]
    [ "$(result_field status)" = "passed" ]
    [ "$(result_field candidate)" = "true" ]
    [ "$(result_field counts_as_acceptance)" = "false" ]
}

@test "versie: ontbrekend beleidsbestand geeft een duidelijke fout (integratie #7)" {
    run "$REPO/tests/vm/run.sh" --ubuntu 24.04 --scenario smoke --artifacts "$ART"
    [ "$status" -eq 2 ]
    [[ "$output" == *"policy/ubuntu-support.json"* ]]
    [[ "$output" == *"#7"* ]]
}

@test "versie: support.py levert de matrix uit het beleid" {
    run python3 -I "$ROOT/tests/vm/lib/support.py" matrix "$POLICY" supported
    [ "$status" -eq 0 ]
    [ "$output" = '["22.04","24.04"]' ]
    run python3 -I "$ROOT/tests/vm/lib/support.py" matrix "$POLICY" candidates
    [ "$output" = '["26.04"]' ]
    run python3 -I "$ROOT/tests/vm/lib/support.py" excluded "$POLICY"
    [ "$output" = "20.04" ]
}

@test "versie: support.py weigert afwijkende beleidsbestanden (fail closed)" {
    local f="$T/p.json" bad
    for bad in \
        '{"schema_version":1,"supported":["24.04"],"supported":["22.04"],"candidates":[],"excluded":{}}' \
        '{"schema_version":1,"supported":["24.04"],"candidates":[NaN],"excluded":{}}' \
        '{"schema_version":1,"supported":["24.04"],"candidates":[],"excluded":{},"extra":1}' \
        '{"schema_version":2,"supported":["24.04"],"candidates":[],"excluded":{}}' \
        '{"schema_version":true,"supported":["24.04"],"candidates":[],"excluded":{}}' \
        '{"schema_version":1,"supported":["23.10"],"candidates":[],"excluded":{}}' \
        '{"schema_version":1,"supported":[],"candidates":[],"excluded":{}}' \
        '{"schema_version":1,"supported":["24.04"],"candidates":["24.04"],"excluded":{}}' \
        '{"schema_version":1,"supported":["24.04","24.04"],"candidates":[],"excluded":{}}' \
        '{"schema_version":1,"supported":["24.04"],"candidates":[],"excluded":{"20.04":""}}' \
        '["24.04"]' 'geen json'; do
        printf '%s\n' "$bad" >"$f"
        run python3 -I "$ROOT/tests/vm/lib/support.py" matrix "$f" supported
        echo "$bad -> $status"
        [ "$status" -eq 2 ]
    done
}

# --- Imageverificatie ---------------------------------------------------------------

@test "image: geldige handtekening en controlesom worden geaccepteerd" {
    export MOCK_HAS_POLICY=1
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 0 ]
    expected="$(cd "$MOCK_IMAGES" && sha256sum ubuntu-24.04-server-cloudimg-amd64.img | cut -d' ' -f1)"
    [ "$(result_field image_sha256)" = "$expected" ]
}

@test "image: afwijkende controlesom wordt geweigerd, geen VM" {
    printf 'gemanipuleerd\n' >>"$MOCK_IMAGES/ubuntu-24.04-server-cloudimg-amd64.img"
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 1 ]
    [[ "$output" == *"controlesom"* ]]
    [ "$(result_field status)" = "failed" ]
    refute grep -q '^qemu-system' "$MOCK_LOG"
}

@test "image: ongeldige handtekening wordt geweigerd vóór de imagedownload" {
    printf '%064d *ubuntu-24.04-server-cloudimg-amd64.img\n' 0 >>"$MOCK_IMAGES/SHA256SUMS"
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 1 ]
    [[ "$output" == *"handtekening"* ]]
    refute grep -q 'cloudimg-amd64.img$' "$MOCK_LOG"
    refute grep -q '^qemu-system' "$MOCK_LOG"
}

@test "image: geldige handtekening van een andere sleutel uit de keyring wordt geweigerd" {
    sign_sums "$MOCK_IMAGES" 2
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 1 ]
    [[ "$output" == *"verwachte sleutel"* ]]
    refute grep -q '^qemu-system' "$MOCK_LOG"
}

@test "image: ontbrekende handtekening wordt geweigerd" {
    rm "$MOCK_IMAGES/SHA256SUMS.gpg"
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 1 ]
    refute grep -q '^qemu-system' "$MOCK_LOG"
}

@test "image: dubbele of ontbrekende regel in SHA256SUMS wordt geweigerd" {
    # shellcheck source=/dev/null
    . "$ROOT/tests/vm/lib/image.sh"
    printf '%064d *a.img\n%064d *a.img\n' 1 2 >"$T/sums"
    run image_expected_sha256 "$T/sums" a.img
    [ "$status" -eq 1 ]
    run image_expected_sha256 "$T/sums" b.img
    [ "$status" -eq 1 ]
    printf '%064d *a.img\n' 3 >"$T/sums"
    run image_expected_sha256 "$T/sums" a.img
    [ "$status" -eq 0 ]
}

@test "image: gecachet image wordt opnieuw geverifieerd" {
    export MOCK_HAS_POLICY=1
    mkdir -p "$T/cache"
    printf 'oud of gemanipuleerd\n' >"$T/cache/ubuntu-24.04-server-cloudimg-amd64.img"
    run_vm --ubuntu 24.04 --scenario smoke --image-cache "$T/cache"
    [ "$status" -eq 0 ]
    cmp "$T/cache/ubuntu-24.04-server-cloudimg-amd64.img" "$MOCK_IMAGES/ubuntu-24.04-server-cloudimg-amd64.img"
}

# --- KVM ------------------------------------------------------------------------------

@test "kvm: zonder bruikbare KVM fail closed met infra_unavailable (exit 6)" {
    export PRIMOUS_VM_TEST_KVM=absent
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 6 ]
    [ "$(result_field status)" = "infra_unavailable" ]
    [ "$(result_field counts_as_acceptance)" = "false" ]
    refute grep -q '^qemu-system' "$MOCK_LOG"
}

@test "kvm: capaciteitsproef meldt een ontbrekend apparaat met exit 6" {
    run "$ROOT/tests/vm/kvm-probe.sh" "$T/geen-kvm"
    [ "$status" -eq 6 ]
    [[ "$output" == *'"status": "infra_unavailable"'* ]]
    [[ "$output" == *"Infrastructuur niet beschikbaar"* ]]
    touch "$T/geen-kvm"
    run python3 -I "$ROOT/tests/vm/lib/vmctl.py" kvm-check "$T/geen-kvm"
    [ "$status" -eq 6 ]
}

# --- VM-run en opruimen ------------------------------------------------------------

@test "run: rooktest zonder versiebeleid in de tree meldt not_implemented (exit 7)" {
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 7 ]
    [ "$(result_field status)" = "not_implemented" ]
    [ "$(result_field counts_as_acceptance)" = "false" ]
    [ "$(check_status preflight)" = "not_implemented" ]
    [ "$(check_status help)" = "passed" ]
    qemu_gone
    [ ! -e "$WORK" ]
}

@test "run: rooktest met preflight-weigering (exit 3) slaagt" {
    export MOCK_HAS_POLICY=1
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 0 ]
    [ "$(result_field status)" = "passed" ]
    [ "$(result_field counts_as_acceptance)" = "true" ]
    [ "$(check_status preflight)" = "passed" ]
    [ "$(result_field source)" = "git:$(git -C "$REPO" rev-parse HEAD)" ]
    # De te testen tree komt uit git archive (export-ignore: geen tests/).
    grep -qx './bootstrap.sh' "$MOCK_STATE/copied.lst"
    refute grep -q 'tests/' "$MOCK_STATE/copied.lst"
}

@test "run: preflight zonder weigering of verkeerde OS-versie faalt" {
    export MOCK_HAS_POLICY=1 MOCK_PREFLIGHT_RC=0
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 1 ]
    [ "$(check_status preflight)" = "failed" ]
    rm -rf "$ART"
    export MOCK_PREFLIGHT_RC=3 MOCK_VERSION_ID=22.04
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 1 ]
    [ "$(check_status os-versie)" = "failed" ]
}

@test "run: SSH met vastgepinde hostsleutel, eenmalige sleutels en geen wachtwoorden" {
    export MOCK_HAS_POLICY=1
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 0 ]
    grep -q 'StrictHostKeyChecking=yes' "$MOCK_LOG"
    refute grep -q 'StrictHostKeyChecking=no' "$MOCK_LOG"
    grep -q 'ssh_pwauth: false' "$MOCK_STATE/user-data"
    grep -q 'lock_passwd: true' "$MOCK_STATE/user-data"
    refute grep -Eq '^[[:space:]-]*(passwd|plain_text_passwd|hashed_passwd|chpasswd):' "$MOCK_STATE/user-data"
    grep -q 'accel=kvm' "$MOCK_LOG"
    grep -q 'hostfwd=tcp:127.0.0.1:' "$MOCK_LOG"
    # Sleutels en seed zijn na afloop weg; geen privésleutel in de artefacten.
    [ ! -e "$WORK" ]
    not_in "PRIVATE KEY" "$ART"
}

@test "run: fout in het scenario → failed, en toch volledig opgeruimd" {
    run_vm --ubuntu 24.04 --scenario fail
    [ "$status" -eq 1 ]
    [ "$(result_field status)" = "failed" ]
    [ "$(check_status eerste)" = "passed" ]
    [ -z "$(check_status nooit)" ]
    qemu_gone
    [ ! -e "$WORK" ]
    [ -f "$ART/console.log" ]
    [ -f "$ART/redactie.json" ]
}

@test "run: scenario zonder controles geldt als mislukt" {
    run_vm --ubuntu 24.04 --scenario nochecks
    [ "$status" -eq 1 ]
    [ "$(result_field status)" = "failed" ]
    [[ "$(result_field reason)" == *"geen controles"* ]]
}

@test "run: VM start niet → failed, opgeruimd" {
    export MOCK_QEMU_FAIL=1
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 1 ]
    [[ "$(result_field reason)" == *"VM starten"* ]]
    [ ! -e "$WORK" ]
}

@test "run: SSH komt niet op (hangende boot) → timeout, failed, QEMU gestopt" {
    export MOCK_SSH_FAIL_FIRST=100000 VM_BOOT_TIMEOUT=1
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -eq 1 ]
    [[ "$output" == *"hangende boot"* ]]
    qemu_gone
    [ ! -e "$WORK" ]
}

@test "run: totale timeout breekt af, ruimt op en meldt failed" {
    export PRIMOUS_VM_TEST_TIMEOUT_SECONDS=2
    run timeout 60 "$REPO/tests/vm/run.sh" --policy "$POLICY" --artifacts "$ART" --workdir "$WORK" \
        --ubuntu 24.04 --scenario hang
    [ "$status" -eq 1 ]
    [[ "$(result_field reason)" == *"timeout"* ]]
    qemu_gone
    [ ! -e "$WORK" ]
    refute pgrep -x -f 'sleep 300'
}

@test "run: SIGTERM (geannuleerde job) ruimt op en meldt failed" {
    "$REPO/tests/vm/run.sh" --policy "$POLICY" --artifacts "$ART" --workdir "$WORK" \
        --ubuntu 24.04 --scenario hang >"$T/out" 2>&1 &
    pid=$!
    for _ in $(seq 1 100); do
        [ -e "$VM_HANG_MARKER" ] && break
        sleep 0.1
    done
    [ -e "$VM_HANG_MARKER" ]
    kill -TERM "$pid"
    rc=0
    wait "$pid" || rc=$?
    [ "$rc" -eq 1 ]
    [[ "$(result_field reason)" == *"signaal TERM"* ]]
    qemu_gone
    [ ! -e "$WORK" ]
}

@test "run: herstart met LUKS-testvolume; passphrase alleen via stdin" {
    run_vm --ubuntu 24.04 --scenario reboot
    [ "$status" -eq 7 ]
    [ "$(check_status luks-aanmaken)" = "passed" ]
    [ "$(check_status herstart)" = "passed" ]
    [ "$(check_status luks-na-herstart)" = "passed" ]
    [ "$(check_status luks-systeemvolume)" = "not_implemented" ]
    # De passphrase ging via stdin naar cryptsetup, nooit als argument.
    pass="$(cat "$MOCK_STATE"/luks-stdin.* | head -c 32)"
    [ "${#pass}" -eq 32 ]
    not_in "$pass" "$MOCK_LOG"
    not_in "$pass" "$ART"
    [[ "$output" != *"$pass"* ]]
}

@test "run: hangende herstart wordt gedetecteerd" {
    export MOCK_REBOOT_HANG=1 VM_BOOT_TIMEOUT=1
    run_vm --ubuntu 24.04 --scenario reboot
    [ "$status" -eq 1 ]
    [ "$(check_status herstart)" = "failed" ]
    qemu_gone
}

# --- Ubuntu Pro (B7) ----------------------------------------------------------------

@test "pro: zonder token not_run (exit 5), nooit geslaagd, geen VM" {
    run_vm --ubuntu 24.04 --scenario pro-usg-audit
    [ "$status" -eq 5 ]
    [ "$(result_field status)" = "not_run" ]
    [ "$(result_field reason)" = "geen Pro-token" ]
    [ "$(result_field counts_as_acceptance)" = "false" ]
    refute grep -q '^qemu-system' "$MOCK_LOG"
}

@test "pro: tokenbestand met verkeerde rechten of als symlink wordt geweigerd" {
    printf '%s\n' "$TOKEN" >"$T/pro-token"
    chmod 0644 "$T/pro-token"
    run_vm --ubuntu 24.04 --scenario pro-usg-audit --pro-token-file "$T/pro-token"
    [ "$status" -eq 2 ]
    chmod 0600 "$T/pro-token"
    ln -s "$T/pro-token" "$T/link"
    run_vm --ubuntu 24.04 --scenario pro-usg-audit --pro-token-file "$T/link"
    [ "$status" -eq 2 ]
}

@test "pro: token via stdin, nooit in argv, uitvoer of artefacten; altijd ontkoppeld" {
    token_file
    mkdir -p "$MOCK_STATE/vmfs/var/log/primous-test" "$MOCK_STATE/vmfs/var/lib/usg"
    printf 'attach met token %s\n' "$TOKEN" >"$MOCK_STATE/vmfs/var/log/primous-test/pro-attach.log"
    printf '<xml/>\n' >"$MOCK_STATE/vmfs/var/lib/usg/usg-results-1.xml"
    run_vm --ubuntu 24.04 --scenario pro-usg-audit --pro-token-file "$T/pro-token"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(result_field status)" = "passed" ]
    [ "$(result_field pro_detach)" = "ok" ]
    grep -q "^token: $TOKEN\$" "$MOCK_STATE/attach-stdin"
    not_in "$TOKEN" "$MOCK_LOG"
    not_in "$TOKEN" "$ART"
    [[ "$output" != *"$TOKEN"* ]]
    grep -q 'GEREDIGEERD' "$ART/vm/var/log/primous-test/pro-attach.log"
    [ ! -e "$MOCK_STATE/attached" ]
    [ ! -e "$WORK" ]
    # Het bestand van de aanroeper blijft van de aanroeper (de workflow wist het).
    [ -f "$T/pro-token" ]
}

@test "pro: mislukte koppeling wordt toch ontkoppeld" {
    token_file
    export MOCK_PRO_ATTACH_RC=1
    run_vm --ubuntu 24.04 --scenario pro-usg-audit --pro-token-file "$T/pro-token"
    [ "$status" -eq 1 ]
    [ "$(check_status pro-attach)" = "failed" ]
    [ -s "$MOCK_STATE/detach.count" ]
    [ "$(result_field pro_detach)" = "ok" ]
}

@test "pro: mislukte ontkoppeling wordt gemeld met dashboardinstructie en faalt" {
    token_file
    export MOCK_PRO_DETACH_FAIL=1
    run_vm --ubuntu 24.04 --scenario pro-usg-audit --pro-token-file "$T/pro-token"
    [ "$status" -eq 1 ]
    [ "$(result_field status)" = "failed" ]
    [ "$(result_field pro_detach)" = "failed" ]
    [[ "$output" == *"Ubuntu Pro-dashboard"* ]]
    [ ! -e "$WORK" ]
    qemu_gone
}

@test "pro: token met ongeldig formaat wordt niet doorgegeven" {
    (umask 077 && printf 'abc"; rm -rf /\n' >"$T/pro-token")
    run_vm --ubuntu 24.04 --scenario pro-usg-audit --pro-token-file "$T/pro-token"
    [ "$status" -eq 1 ]
    [ ! -e "$MOCK_STATE/attach-stdin" ]
}

# --- cleanup.sh ------------------------------------------------------------------------

@test "cleanup.sh: achtergebleven werkmap → ontkoppelen, QEMU stoppen, wissen" {
    # shellcheck source=/dev/null
    . "$REPO/tests/vm/lib/vm.sh"
    vm_prepare_workdir "$WORK"
    qemu-system-x86_64 -pidfile "$WORK/qemu.pid"
    echo 2222 >"$WORK/ssh.port"
    : >"$WORK/id_ed25519"
    : >"$WORK/state/pro-attach-attempted"
    run "$REPO/tests/vm/cleanup.sh" "$WORK"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ok"* ]]
    [ -s "$MOCK_STATE/detach.count" ]
    qemu_gone
    [ ! -e "$WORK" ]
    run "$REPO/tests/vm/cleanup.sh" "$WORK"
    [ "$status" -eq 0 ]
}

@test "cleanup.sh: wist geen map zonder eigen markering" {
    mkdir -p "$T/vreemd/state"
    echo /ergens/anders >"$T/vreemd/state/workdir"
    touch "$T/vreemd/belangrijk"
    run "$REPO/tests/vm/cleanup.sh" "$T/vreemd"
    [ "$status" -eq 1 ]
    [ -f "$T/vreemd/belangrijk" ]
}

@test "cleanup: werkmap die niet leeg is wordt niet overgenomen of gewist" {
    mkdir -p "$WORK" && touch "$WORK/van-iemand-anders"
    run_vm --ubuntu 24.04 --scenario smoke
    [ "$status" -ne 0 ]
    [ -f "$WORK/van-iemand-anders" ]
}

# --- Artefactredactie -----------------------------------------------------------------

@test "redactie: geheimen vervangen, LUKS-header en privésleutels niet gekopieerd" {
    local src="$T/src" secrets="$T/secrets"
    mkdir -p "$src/sub"
    (umask 077 && printf 'GEHEIMEWAARDE123\n' >"$secrets")
    printf 'regel met GEHEIMEWAARDE123 erin\n' >"$src/log.txt"
    printf 'LUKS\xba\xbe\x00\x02rest' >"$src/header.img"
    printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----\n' >"$src/sub/key"
    ln -s /etc/passwd "$src/link"
    printf 'schoon\n' >"$src/sub/ok.txt"
    run python3 -I "$ROOT/tests/vm/lib/redact.py" copy "$src" "$T/dst" "$secrets"
    [ "$status" -eq 0 ]
    grep -q 'GEREDIGEERD' "$T/dst/log.txt"
    not_in GEHEIMEWAARDE123 "$T/dst"
    [ ! -e "$T/dst/header.img" ]
    [ ! -e "$T/dst/sub/key" ]
    [ ! -e "$T/dst/link" ]
    [ -f "$T/dst/sub/ok.txt" ]
    grep -q 'LUKS-headerdata' "$T/dst/redactie.json"
    run python3 -I "$ROOT/tests/vm/lib/redact.py" check "$T/dst" "$secrets"
    [ "$status" -eq 0 ]
    run python3 -I "$ROOT/tests/vm/lib/redact.py" check "$src" "$secrets"
    [ "$status" -eq 1 ]
}

@test "redactie: geheimenbestand leesbaar voor anderen of te kort geheim → weigeren" {
    mkdir -p "$T/src"
    printf 'GEHEIMEWAARDE123\n' >"$T/secrets"
    chmod 0644 "$T/secrets"
    run python3 -I "$ROOT/tests/vm/lib/redact.py" copy "$T/src" "$T/dst" "$T/secrets"
    [ "$status" -eq 1 ]
    chmod 0600 "$T/secrets"
    printf 'kort\n' >"$T/secrets"
    run python3 -I "$ROOT/tests/vm/lib/redact.py" check "$T/src" "$T/secrets"
    [ "$status" -eq 1 ]
}

@test "redactie: LUKS-headerdata uit de VM komt niet in de artefacten" {
    mkdir -p "$MOCK_STATE/vmfs/var/log/primous-test"
    printf 'LUKS\xba\xbe\x00\x02' >"$MOCK_STATE/vmfs/var/log/primous-test/header-backup.img"
    printf 'gewoon log\n' >"$MOCK_STATE/vmfs/var/log/primous-test/run.log"
    run_vm --ubuntu 24.04 --scenario collect
    [ "$status" -eq 0 ]
    [ -f "$ART/vm/var/log/primous-test/run.log" ]
    [ ! -e "$ART/vm/var/log/primous-test/header-backup.img" ]
}

# --- Te testen tree ---------------------------------------------------------------------

make_dist() {
    mkdir -p "$T/dist/primous-1.2.3"
    cp "$REPO/bootstrap.sh" "$T/dist/primous-1.2.3/"
    printf '1.2.3\n' >"$T/dist/primous-1.2.3/VERSION"
    tar -C "$T/dist" -czf "$T/primous-1.2.3.tar.gz" primous-1.2.3
    (cd "$T" && sha256sum primous-1.2.3.tar.gz >primous-1.2.3.tar.gz.sha256)
}

@test "bron: distributiearchief met geldige controlesom wordt getest" {
    make_dist
    export MOCK_HAS_POLICY=1 MOCK_BOOTSTRAP_VERSION=1.2.3
    run_vm --ubuntu 24.04 --scenario smoke --dist-archive "$T/primous-1.2.3.tar.gz"
    [ "$status" -eq 0 ]
    [[ "$(result_field source)" == "dist:primous-1.2.3.tar.gz:sha256:"* ]]
    grep -qx './VERSION' "$MOCK_STATE/copied.lst"
}

@test "bron: gewijzigd distributiearchief of onbekende commit wordt geweigerd" {
    make_dist
    printf 'x' >>"$T/primous-1.2.3.tar.gz"
    run_vm --ubuntu 24.04 --scenario smoke --dist-archive "$T/primous-1.2.3.tar.gz"
    [ "$status" -eq 1 ]
    refute grep -q '^qemu-system' "$MOCK_LOG"
    rm -rf "$ART"
    run_vm --ubuntu 24.04 --scenario smoke --source-ref bestaat-niet
    [ "$status" -eq 2 ]
}

# --- Workflow (statische beveiligingscontroles) --------------------------------------

@test "workflow: vastgepinde actions, minimale rechten, geen secrets voor PR-code" {
    run python3 -I "$ROOT/tests/vm/lib/check_workflow.py" "$ROOT/.github/workflows/vm-acceptance.yml"
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "workflow: de controle weigert onveilige varianten" {
    local wf="$ROOT/.github/workflows/vm-acceptance.yml" f="$T/wf.yml"
    sed 's/^  workflow_dispatch:/  pull_request_target:\n  workflow_dispatch:/' "$wf" >"$f"
    run python3 -I "$ROOT/tests/vm/lib/check_workflow.py" "$f"
    [ "$status" -eq 1 ]
    sed -E 's/(uses: actions\/checkout)@[0-9a-f]{40}/\1@v7/' "$wf" >"$f"
    run python3 -I "$ROOT/tests/vm/lib/check_workflow.py" "$f"
    [ "$status" -eq 1 ]
    sed 's/persist-credentials: false/persist-credentials: true/' "$wf" >"$f"
    run python3 -I "$ROOT/tests/vm/lib/check_workflow.py" "$f"
    [ "$status" -eq 1 ]
    sed "s/github.ref == 'refs\/heads\/main'/true/" "$wf" >"$f"
    run python3 -I "$ROOT/tests/vm/lib/check_workflow.py" "$f"
    [ "$status" -eq 1 ]
}
