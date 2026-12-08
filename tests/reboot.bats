#!/usr/bin/env bats
# Unittests voor herstartbeheer en hervalidatie (#24): modules/reboot.sh,
# lib/py/revalidation.py, files/systemd/primous-revalidate.service en de modi
# --reboot en --revalidate van bootstrap.sh. Alle systeemcommando's zijn nep
# (tests/mocks); er wordt nooit echt herstart en niets op de host geïnstalleerd.

load test_helper

USG_FIX="usg fix cis_level1_workstation"
NEEDRESTART="needrestart -b -r l"

setup() { setup_sandbox; }
teardown() {
    if [[ -z "${BATS_TEST_COMPLETED:-}" ]]; then
        show_calls
    fi
}

reval() { python3 -I "$ROOT/lib/py/revalidation.py" --state-dir "$STATE_DIR" "$@"; }
marker_field() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$MARKER" "$1"; }

# Kopie van de runtimebestanden in een map die volledig van de testgebruiker is
# (geen .git, geen node_modules); voor de controle van de installatiemap.
make_copy() {
    COPY="$BATS_TEST_TMPDIR/primous"
    mkdir -p "$COPY"
    chmod 755 "$COPY"
    cp -r "$ROOT/bootstrap.sh" "$ROOT/lib" "$ROOT/modules" "$ROOT/policy" "$ROOT/files" "$COPY/"
    chmod -R go-w "$COPY"
}

run_copy() {
    run /usr/bin/env PATH="$BIN" "$COPY/bootstrap.sh" "$@" </dev/null
}

# Voert functies uit modules/reboot.sh direct uit (zonder orchestrator).
# $1 = modus; daarna de bash-opdrachten als één tekst.
reboot_unit() {
    local mode="$1" body="$2"
    # shellcheck disable=SC2016 # het script krijgt de waarden als argumenten
    run /usr/bin/env PATH="$BIN" bash -c 'set -euo pipefail; shopt -s inherit_errexit
        . "$1/lib/core.sh"; . "$1/modules/reboot.sh"
        core_test_context_init
        PRIMOUS_ROOT="$1"; PRIMOUS_MODE="$2"; PRIMOUS_RUN_ID="20261208T000000Z-0123abcd"
        PRIMOUS_STATE_DIR="$(core_path /var/lib/primous)"; PRIMOUS_RUN_DIR="$(core_path /run/primous)"
        '"$body" _ "$ROOT" "$mode" </dev/null
}

collect() {
    # shellcheck disable=SC2016 # wordt in de deelshell uitgevoerd
    reboot_unit full '_reboot_collect
        for r in "${_REBOOT_REASONS[@]}"; do echo "REDEN: $r"; done
        for s in "${_REBOOT_SERVICES[@]}"; do echo "DIENST: $s"; done'
}

# --- Opties --------------------------------------------------------------------------

@test "--reboot is alleen toegestaan bij een volledige uitvoering" {
    for opts in "--module packages --reboot" "--audit-only --reboot" "--revalidate --reboot" "--skip-cis --reboot"; do
        # shellcheck disable=SC2086 # bewust gesplitst
        run_bootstrap $opts --yes
        [ "$status" -eq 2 ]
    done
    [ ! -s "$MOCK_LOG" ]
}

@test "--retry zonder --revalidate en --revalidate met andere modi: exitcode 2" {
    run_bootstrap --retry
    [ "$status" -eq 2 ]
    run_bootstrap --revalidate --module packages
    [ "$status" -eq 2 ]
    run_bootstrap --revalidate --pro-token-file "$(make_token abc)"
    [ "$status" -eq 2 ]
    [ ! -s "$MOCK_LOG" ]
}

@test "--help noemt --reboot, --revalidate en dat --yes geen herstarttoestemming is" {
    run_bootstrap --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"--reboot"* ]]
    [[ "$output" == *"--revalidate"* ]]
    [[ "$output" == *"ook"*"niet met --yes"* ]]
}

# --- Herstartbeslissing -----------------------------------------------------------------

@test "--yes zonder --reboot herstart nooit; melding, marker en hervalidatiedienst" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    not_called_prefix "systemctl reboot"
    [[ "$output" == *"herstart is nodig"* ]]
    [[ "$output" == *"CIS-hardening (usg fix)"* ]]
    [[ "$output" == *"--yes is geen toestemming"* ]]
    [[ "$output" == *"Status: reboot_required"* ]]
    [ "$(marker_field status)" = "pending" ]
    [ "$(marker_field attempts)" = "0" ]
    [ "$(marker_field reboot_requested)" = "False" ]
    [ "$(marker_field boot_id)" = "11111111-2222-3333-4444-555555555555" ]
    [ "$(stat -c '%a' "$MARKER")" = "600" ]
    [ "$(stat -c '%a' "$STATE_DIR")" = "700" ]
    called "$NEEDRESTART"
}

@test "interactief zonder --reboot: geen herstartvraag, geen herstart" {
    pro_attached
    run_bootstrap_tty "j"
    [ "$status" -eq 0 ]
    not_called_prefix "systemctl reboot"
    [[ "$output" != *"Herstarten? "* ]]
}

@test "--reboot: overzicht noemt de herstart; herstart pas na marker en dienst" {
    pro_attached
    run_bootstrap --yes --reboot
    [ "$status" -eq 0 ]
    [[ "$output" == *"na afloop herstarten als dat nodig is (--reboot)"* ]]
    called "systemctl reboot"
    called_before "$USG_FIX" "systemctl reboot"
    [ "$(marker_field reboot_requested)" = "True" ]
    [ "$(marker_field status)" = "pending" ]
    # De lock is vrijgegeven en er staan geen tijdelijke bestanden meer in de lockmap.
    [ "$(grep -cv '\.lock$' "$MOCK_STATE/run_at_reboot")" -eq 0 ]
}

@test "--reboot met --pro-token-file: token opgeruimd vóór de herstart, nergens opgeslagen" {
    token="$(make_token GEHEIMTOKEN123)"
    run_bootstrap --yes --reboot --pro-token-file "$token"
    [ "$status" -eq 0 ]
    called "systemctl reboot"
    not_in_file "pro-attach" "$MOCK_STATE/run_at_reboot"
    not_in_file "GEHEIMTOKEN123" "$MARKER"
    [[ "$output" != *"GEHEIMTOKEN123"* ]]
}

@test "--reboot: achtergebleven tijdelijk bestand in de lockmap: geen herstart, exitcode 1" {
    pro_attached
    mkdir -p "$RUN_DIR"
    chmod 700 "$RUN_DIR"
    touch "$RUN_DIR/pro-attach.achtergebleven"
    run_bootstrap --yes --reboot
    [ "$status" -eq 1 ]
    not_called_prefix "systemctl reboot"
    [[ "$output" == *"er wordt niet herstart"* ]]
    [ "$(marker_field status)" = "pending" ]
}

@test "--reboot: herstart mislukt: zichtbaar, exitcode 1, marker blijft" {
    pro_attached
    touch "$MOCK_STATE/reboot_fails"
    run_bootstrap --yes --reboot
    [ "$status" -eq 1 ]
    [[ "$output" == *"Herstarten is mislukt"* ]]
    [ "$(marker_field status)" = "pending" ]
}

@test "--reboot: een mislukte run herstart nooit" {
    pro_attached
    touch "$MOCK_STATE/fix_fails"
    run_bootstrap --yes --reboot
    [ "$status" -eq 1 ]
    not_called_prefix "systemctl reboot"
    [ ! -e "$MARKER" ]
}

@test "--module met herstartbehoefte: alleen melding, geen marker, geen dienst, geen herstart" {
    touch "$REBOOT_REQUIRED"
    printf 'linux-image-6.8.0-51-generic\nlibc6\n; rm -rf /\n' >"$REBOOT_REQUIRED.pkgs"
    run_bootstrap --module packages --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"reboot-required: linux-image-6.8.0-51-generic, libc6)"* ]]
    [[ "$output" != *"rm -rf"* ]]
    [[ "$output" == *"registreert geen hervalidatie"* ]]
    [ ! -e "$MARKER" ]
    not_called_prefix "systemctl enable"
    not_called_prefix "systemctl reboot"
}

@test "LUKS: melding over ontgrendelen op de console; niets aan LUKS gewijzigd" {
    pro_attached
    printf '# opmerking\ndm_crypt-0 UUID=1234 none luks\n' >"$ETC/crypttab"
    cp "$ETC/crypttab" "$BATS_TEST_TMPDIR/crypttab"
    run_bootstrap --yes --reboot
    [ "$status" -eq 0 ]
    [[ "$output" == *"LUKS: na de herstart moet het versleutelde volume op de console worden ontgrendeld"* ]]
    cmp "$ETC/crypttab" "$BATS_TEST_TMPDIR/crypttab"
    not_called_prefix "cryptsetup"
}

# --- Herstartredenen ----------------------------------------------------------------------

@test "redenen: eigen reden, reboot-required(.pkgs) en kernel via needrestart" {
    touch "$REBOOT_REQUIRED"
    printf 'linux-image-6.8.0-51-generic\n' >"$REBOOT_REQUIRED.pkgs"
    printf '%s\n' "NEEDRESTART-KCUR: 6.8.0-50-generic" "NEEDRESTART-KEXP: 6.8.0-51-generic" \
        "NEEDRESTART-KSTA: 3" "NEEDRESTART-UCSTA: 2" "NEEDRESTART-SVC: ssh.service" \
        "NEEDRESTART-SVC: \$(evil)" >"$MOCK_STATE/needrestart_out"
    collect
    [ "$status" -eq 0 ]
    [[ "$output" == *"REDEN: Pakketupdates vereisen een herstart (reboot-required: linux-image-6.8.0-51-generic)"* ]]
    [[ "$output" == *"REDEN: Nieuwere kernel geïnstalleerd (actief: 6.8.0-50-generic, nieuwste: 6.8.0-51-generic)"* ]]
    [[ "$output" == *"REDEN: Nieuwere processormicrocode geïnstalleerd"* ]]
    [[ "$output" == *"DIENST: ssh.service"* ]]
    [[ "$output" != *"evil"* ]]
    called "$NEEDRESTART"
}

@test "redenen: kernel actueel en geen reboot-required: geen reden" {
    collect
    [ "$status" -eq 0 ]
    [[ "$output" != *"REDEN"* ]]
}

@test "redenen: needrestart KSTA 0 of mislukt: herstartbehoefte onbekend (fail closed)" {
    printf 'NEEDRESTART-KSTA: 0\n' >"$MOCK_STATE/needrestart_out"
    collect
    [[ "$output" == *"REDEN: Herstartbehoefte van de kernel onbekend"* ]]
    rm "$MOCK_STATE/needrestart_out"
    touch "$MOCK_STATE/needrestart_fails"
    collect
    [[ "$output" == *"REDEN: Herstartbehoefte van de kernel onbekend (needrestart gaf code 1)"* ]]
    printf 'onzin zonder velden\n' >"$MOCK_STATE/needrestart_out"
    rm "$MOCK_STATE/needrestart_fails"
    collect
    [[ "$output" == *"REDEN: Herstartbehoefte van de kernel onbekend"* ]]
}

@test "redenen zonder needrestart: eigen vergelijking met /boot" {
    rm "$BIN/needrestart"
    mkdir -p "$PRIMOUS_TEST_ROOT/boot"
    echo "6.8.0-50-generic" >"$PRIMOUS_TEST_ROOT/proc/sys/kernel/osrelease"
    touch "$PRIMOUS_TEST_ROOT/boot/vmlinuz-6.8.0-50-generic" "$PRIMOUS_TEST_ROOT/boot/vmlinuz-6.8.0-9-generic"
    collect
    [[ "$output" != *"REDEN"* ]]
    touch "$PRIMOUS_TEST_ROOT/boot/vmlinuz-6.8.0-100-generic"
    collect
    [[ "$output" == *"REDEN: Nieuwere kernel geïnstalleerd (actief: 6.8.0-50-generic, nieuwste: 6.8.0-100-generic)"* ]]
    rm "$PRIMOUS_TEST_ROOT/proc/sys/kernel/osrelease"
    collect
    [[ "$output" == *"REDEN: Herstartbehoefte van de kernel onbekend"* ]]
}

@test "diensten met verouderde bibliotheken worden alleen gemeld, nooit herstart" {
    printf '%s\n' "NEEDRESTART-KSTA: 1" "NEEDRESTART-SVC: ssh.service" >"$MOCK_STATE/needrestart_out"
    run_bootstrap --module packages --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"verouderde bibliotheken (niet automatisch herstart): ssh.service"* ]]
    not_called_prefix "systemctl restart"
    # needrestart alleen in batchmodus met '-r l' (alleen tonen).
    [ "$(grep '^needrestart' "$MOCK_LOG" | grep -cvxF "$NEEDRESTART")" -eq 0 ]
}

# --- Blokkade van nieuwe uitvoeringen -------------------------------------------------------

@test "open marker: volledige run en --module weigeren in de preflight (exitcode 3)" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    : >"$MOCK_LOG"
    run_bootstrap --yes
    [ "$status" -eq 3 ]
    [[ "$output" == *"staan nog open (status reboot_required)"* ]]
    no_apt_calls
    run_bootstrap --module packages --yes
    [ "$status" -eq 3 ]
    no_apt_calls
    not_called_prefix "usg "
}

@test "ongeldige of onveilige marker: fail closed" {
    mkdir -p "$STATE_DIR"
    chmod 700 "$STATE_DIR"
    printf '{"status": "pending", "status": "failed"}' >"$MARKER"
    chmod 600 "$MARKER"
    run_bootstrap --module preflight
    [ "$status" -eq 3 ]
    [[ "$output" == *"hervalidatiemarker"*"ongeldig"* ]]
    run reval gate
    [ "$status" -eq 1 ]
    rm "$MARKER"
    ln -s /etc/passwd "$MARKER"
    run_bootstrap --module preflight
    [ "$status" -eq 3 ]
    run_bootstrap --revalidate
    [ "$status" -eq 1 ]
}

# --- Hervalidatie na herstart -----------------------------------------------------------------

@test "--revalidate zonder marker: niets te doen, exitcode 0" {
    run_bootstrap --revalidate
    [ "$status" -eq 0 ]
    [[ "$output" == *"geen hervalidatie open"* ]]
    not_called_prefix "systemctl"
}

@test "--revalidate vóór de herstart (zelfde boot-ID): exitcode 3, marker ongewijzigd" {
    pro_attached
    run_bootstrap --yes
    cp "$MARKER" "$BATS_TEST_TMPDIR/marker"
    run_bootstrap --revalidate
    [ "$status" -eq 3 ]
    [[ "$output" == *"nog niet herstart"* ]]
    cmp "$MARKER" "$BATS_TEST_TMPDIR/marker"
}

@test "--revalidate na herstart: alleen validaties, #23 en #8 not_implemented, status failed" {
    pro_attached
    run_bootstrap --yes
    usg_enabled
    new_boot
    : >"$MOCK_LOG"
    run_bootstrap --revalidate
    [ "$status" -eq 1 ]
    [[ "$output" == *"Geslaagd: preflight pro packages usg cis firewall reboot"* ]]
    [[ "$output" == *"not_implemented (gepland): cis_postboot (#8) validation (#23)"* ]]
    [[ "$output" == *"deployment blijft geblokkeerd"* ]]
    [[ "$output" != *"validated"* ]]
    [ "$(marker_field status)" = "failed" ]
    [ "$(marker_field attempts)" = "1" ]
    [[ "$(marker_field detail)" == *"not_implemented: cis_postboot (#8) validation (#23)"* ]]
    # Niets gewijzigd en nooit herstart.
    no_apt_calls
    not_called_prefix "usg fix"
    not_called_prefix "nft -f"
    not_called_prefix "pro attach"
    not_called_prefix "systemctl"
    run reval gate
    [ "$status" -eq 1 ]
}

@test "--revalidate: mislukte validatie wordt zichtbaar als failed" {
    pro_attached
    run_bootstrap --yes
    usg_enabled
    new_boot
    rm "$MOCK_STATE/attached"
    run_bootstrap --revalidate
    [ "$status" -eq 1 ]
    [[ "$output" == *"Mislukt: pro"* ]]
    [[ "$(marker_field detail)" == *"mislukt: pro"* ]]
}

@test "--revalidate: nog steeds herstart nodig na herstart: failed, geen nieuwe herstart (lus)" {
    pro_attached
    run_bootstrap --yes --reboot
    usg_enabled
    new_boot
    touch "$REBOOT_REQUIRED"
    : >"$MOCK_LOG"
    run_bootstrap --revalidate
    [ "$status" -eq 1 ]
    [[ "$output" == *"Ook na de herstart is nog een herstart nodig"* ]]
    [[ "$output" == *"Mislukt: reboot"* ]]
    not_called_prefix "systemctl reboot"
}

@test "lusbeveiliging: geen tweede automatische poging; --retry is de handmatige route" {
    pro_attached
    run_bootstrap --yes
    usg_enabled
    new_boot
    run_bootstrap --revalidate
    [ "$status" -eq 1 ]
    run_bootstrap --revalidate
    [ "$status" -eq 1 ]
    [[ "$output" == *"Lusbeveiliging"* ]]
    [ "$(marker_field attempts)" = "1" ]
    run_bootstrap --revalidate --retry
    [ "$status" -eq 1 ]
    [ "$(marker_field attempts)" = "2" ]
    [ "$(marker_field status)" = "failed" ]
}

@test "onderbroken poging (status running): volgende start wordt failed, geen herhaling" {
    pro_attached
    run_bootstrap --yes
    new_boot
    python3 -I - "$MARKER" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d.update(status="running", attempts=1)
open(sys.argv[1], "w").write(json.dumps(d))
PY
    run_bootstrap --revalidate
    [ "$status" -eq 1 ]
    [[ "$output" == *"Lusbeveiliging"* ]]
    [ "$(marker_field status)" = "failed" ]
}

@test "na een mislukte hervalidatie mag een nieuwe volledige run (herstelroute)" {
    pro_attached
    run_bootstrap --yes
    usg_enabled
    new_boot
    run_bootstrap --revalidate
    [ "$status" -eq 1 ]
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"vorige hervalidatie na herstart is mislukt"* ]]
    [ "$(marker_field status)" = "pending" ]
    [ "$(marker_field attempts)" = "0" ]
}

@test "--revalidate: lock bezet: exitcode 4, marker ongewijzigd" {
    pro_attached
    run_bootstrap --yes
    new_boot
    cp "$MARKER" "$BATS_TEST_TMPDIR/marker"
    flock -x "$RUN_DIR/primous.lock" sleep 30 3>&- &
    holder=$!
    for _ in $(seq 50); do
        flock -n "$RUN_DIR/primous.lock" true || break
        sleep 0.1
    done
    run_bootstrap --revalidate
    kill "$holder"
    [ "$status" -eq 4 ]
    cmp "$MARKER" "$BATS_TEST_TMPDIR/marker"
}

# --- Hervalidatiedienst ------------------------------------------------------------------------

@test "dienst: veilige installatiemap: unit met ConditionPathExists, zonder Restart, ingeschakeld" {
    make_copy
    pro_attached
    run_copy --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"Hervalidatiedienst primous-revalidate.service ingericht"* ]]
    grep -qx "ExecStart=$COPY/bootstrap.sh --revalidate" "$UNIT_FILE"
    grep -qx "ConditionPathExists=/var/lib/primous/pending-revalidation" "$UNIT_FILE"
    grep -qx "Type=oneshot" "$UNIT_FILE"
    not_in_file "Restart=" "$UNIT_FILE"
    not_in_file "OnFailure=" "$UNIT_FILE"
    not_in_file "@PRIMOUS_ROOT@" "$UNIT_FILE"
    [ "$(stat -c '%a' "$UNIT_FILE")" = "644" ]
    called_before "systemctl daemon-reload" "systemctl enable primous-revalidate.service"
}

@test "dienst: installatiemap schrijfbaar voor anderen: geen dienst, handmatige route" {
    make_copy
    chmod g+w "$COPY/modules/reboot.sh"
    pro_attached
    run_copy --yes
    [ "$status" -eq 0 ]
    [ ! -e "$UNIT_FILE" ]
    not_called_prefix "systemctl enable"
    [[ "$output" == *"Hervalidatiedienst niet ingericht"* ]]
    [[ "$output" == *"sudo $COPY/bootstrap.sh --revalidate"* ]]
    [ "$(marker_field status)" = "pending" ]
}

@test "dienst: inschakelen mislukt: kritieke fout (exitcode 1), geen herstart" {
    make_copy
    pro_attached
    touch "$MOCK_STATE/enable_fails"
    run_copy --yes --reboot
    [ "$status" -eq 1 ]
    not_called_prefix "systemctl reboot"
}

@test "dienst: render-unit weigert onveilige installatiemappen" {
    # shellcheck disable=SC2016 # letterlijke tekst, bewust niet uitgevoerd
    for bad in "relatief" "/a b" "/a/../b" '/a;$(x)' "/a/" "/a//b"; do
        run python3 -I "$ROOT/lib/py/revalidation.py" render-unit \
            --template "$ROOT/files/systemd/primous-revalidate.service" --root "$bad" \
            --output "$BATS_TEST_TMPDIR/unit"
        [ "$status" -eq 1 ]
        [ ! -e "$BATS_TEST_TMPDIR/unit" ]
    done
}

# --- JSON-rapport (#11, rebasepunt) -----------------------------------------------------------

@test "rapport: zonder #11-integratie wordt not_implemented gemeld" {
    pro_attached
    run_bootstrap --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"JSON-rapport (#11): nog niet geïntegreerd"*"(not_implemented)"* ]]
}

@test "rapport: met report.py worden redenen, reboot_required en de sectie vastgelegd" {
    make_copy
    cp "$ROOT/tests/fixtures/report_mock.py" "$COPY/lib/py/report.py"
    mkdir -p "$STATE_DIR/runs/test"
    touch "$STATE_DIR/runs/test/report.json"
    pro_attached
    run_copy --yes
    [ "$status" -eq 0 ]
    called "report reboot --reason CIS-hardening (usg fix)"
    called_prefix "report status reboot_required --reason"
    usg_enabled
    new_boot
    run_copy --revalidate
    [ "$status" -eq 1 ]
    called "report section --module revalidation"
    grep -q '"result": "failed"' "$MOCK_STATE/report_section"
}

@test "rapport: geweigerde status blijft zichtbaar (fail closed)" {
    make_copy
    cp "$ROOT/tests/fixtures/report_mock.py" "$COPY/lib/py/report.py"
    mkdir -p "$STATE_DIR/runs/test"
    touch "$STATE_DIR/runs/test/report.json"
    touch "$MOCK_STATE/report_refuse_status"
    pro_attached
    run_copy --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"weigerde 'report.py status'"* ]]
}

# --- lib/py/revalidation.py ---------------------------------------------------------------------

@test "revalidation.py: geslaagde poging verwijdert de marker; gate gaat open" {
    run reval write --run-id 20261208T000000Z-0123abcd --boot-id 11111111-2222-3333-4444-555555555555 \
        --reason "test"
    [ "$status" -eq 0 ]
    run reval gate
    [ "$status" -eq 1 ]
    [[ "$output" == *"reboot_required"* ]]
    run reval begin --boot-id 99999999-8888-7777-6666-555555555555
    [ "$status" -eq 0 ]
    [ "$output" = "20261208T000000Z-0123abcd" ]
    run reval finish --result validated --print-section
    [ "$status" -eq 0 ]
    [[ "$output" == *'"result": "validated"'* ]]
    [ ! -e "$MARKER" ]
    run reval gate
    [ "$status" -eq 0 ]
    run reval state
    [ "$output" = "none" ]
}

@test "revalidation.py: strikt (geen redenen, stuurtekens, onbekende sleutels, ongeldige ID's)" {
    run reval write --run-id 20261208T000000Z-0123abcd --boot-id 11111111-2222-3333-4444-555555555555
    [ "$status" -eq 1 ]
    run reval write --run-id 20261208T000000Z-0123abcd --boot-id 11111111-2222-3333-4444-555555555555 \
        --reason $'a\nb'
    [ "$status" -eq 1 ]
    run reval write --run-id "x" --boot-id 11111111-2222-3333-4444-555555555555 --reason a
    [ "$status" -eq 1 ]
    run reval write --run-id 20261208T000000Z-0123abcd --boot-id 11111111-2222-3333-4444-555555555555 --reason a
    [ "$status" -eq 0 ]
    python3 -I - "$MARKER" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["token"] = "x"
open(sys.argv[1], "w").write(json.dumps(d))
PY
    run reval state
    [ "$status" -eq 1 ]
    run reval finish --result failed
    [ "$status" -eq 1 ]
}

@test "revalidation.py: marker en statusmap met verkeerde rechten worden geweigerd" {
    run reval write --run-id 20261208T000000Z-0123abcd --boot-id 11111111-2222-3333-4444-555555555555 --reason a
    [ "$status" -eq 0 ]
    chmod 644 "$MARKER"
    run reval state
    [ "$status" -eq 1 ]
    chmod 600 "$MARKER"
    chmod 777 "$STATE_DIR"
    run reval state
    [ "$status" -eq 1 ]
}

@test "revalidation.py: finish zonder lopende poging wordt geweigerd" {
    run reval write --run-id 20261208T000000Z-0123abcd --boot-id 11111111-2222-3333-4444-555555555555 --reason a
    run reval finish --result validated
    [ "$status" -eq 1 ]
    [ -e "$MARKER" ]
}
