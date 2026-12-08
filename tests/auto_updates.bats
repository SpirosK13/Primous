#!/usr/bin/env bats
# Tests voor modules/auto_updates.sh en lib/py/updates_policy.py (issue #22).
#
# Alles draait in tijdelijke mappen (PRIMOUS_TEST_ROOT). apt-config, dpkg-query,
# systemctl, report.py (#11) en de herstelinterface (#10) zijn testdubbels uit
# tests/doubles; de APT- en systemd-configuratie van de host wordt nooit gewijzigd.

setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    export REPO
    export PRIMOUS_ROOT="$BATS_TEST_TMPDIR/primous"
    mkdir -p "$PRIMOUS_ROOT/lib/py" "$PRIMOUS_ROOT/modules"
    cp "$REPO/lib/py/updates_policy.py" "$PRIMOUS_ROOT/lib/py/"
    cp "$REPO/modules/auto_updates.sh" "$PRIMOUS_ROOT/modules/"
    cp -r "$REPO/policy" "$PRIMOUS_ROOT/policy"
    export PATH="$REPO/tests/doubles/bin:$PATH"
    export REPORT_LOG="$BATS_TEST_TMPDIR/report.log"
    export BACKUP_LOG="$BATS_TEST_TMPDIR/backup.log"
    export BACKUP_DIR="$BATS_TEST_TMPDIR/backups"
    export MOCK_SYSTEMCTL_LOG="$BATS_TEST_TMPDIR/systemctl.log"
    export MOCK_APT_CONFIG_DUMP="$REPO/tests/fixtures/updates/dump-noble-conform.txt"
    : >"$REPORT_LOG"
    : >"$BACKUP_LOG"
    : >"$MOCK_SYSTEMCTL_LOG"
    unset WITH_BACKUP MOCK_DPKG_STATUS MOCK_TIMER_STATE
    export PRIMOUS_TEST_ROOT="$BATS_TEST_TMPDIR/root"
    cp -a "$REPO/tests/fixtures/updates/ubuntu-default" "$PRIMOUS_TEST_ROOT"
}

# Pakketbronbeleid van #21 beschikbaar maken (op deze branch alleen als fixture).
with_apt_policy() {
    cp "$REPO/tests/fixtures/updates/apt-sources.json" "$PRIMOUS_ROOT/policy/apt-sources.json"
}

with_report() {
    cp "$REPO/tests/doubles/report.py" "$PRIMOUS_ROOT/lib/py/report.py"
}

run_mod() {
    run bash -c 'set -euo pipefail
        source "$PRIMOUS_ROOT/modules/auto_updates.sh"
        if [[ -n "${WITH_BACKUP:-}" ]]; then source "$REPO/tests/doubles/backup.bash"; fi
        "$@"' _ "$@"
}

install_managed() {
    WITH_BACKUP=1 run_mod mod_auto_updates_apply
    [ "$status" -eq 0 ]
    : >"$BACKUP_LOG"
    : >"$MOCK_SYSTEMCTL_LOG"
}

@test "source heeft geen bijwerkingen; requires noemt de module apt_sources" {
    run bash -c 'set -euo pipefail
        before="$(declare -F)"
        source "$PRIMOUS_ROOT/modules/auto_updates.sh"
        comm -13 <(printf "%s\n" "$before") <(declare -F) | awk "{print \$3}"'
    [ "$status" -eq 0 ]
    for fn in $output; do
        [[ "$fn" == mod_auto_updates_* ]]
    done
    [[ "$output" == *mod_auto_updates_validate* ]]
    run_mod mod_auto_updates_requires
    [ "$output" = apt_sources ]
    [ ! -s "$MOCK_SYSTEMCTL_LOG" ]
}

@test "preflight slaagt op 24.04 en 22.04 met unattended-upgrades" {
    run_mod mod_auto_updates_preflight
    [ "$status" -eq 0 ]
    printf 'ID=ubuntu\nVERSION_ID="22.04"\n' >"$PRIMOUS_TEST_ROOT/etc/os-release"
    run_mod mod_auto_updates_preflight
    [ "$status" -eq 0 ]
}

@test "preflight weigert zonder pakket (not_implemented), op 26.04 en bij afgezwakte configuratie" {
    MOCK_DPKG_STATUS="" run_mod mod_auto_updates_preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *not_implemented* ]]
    printf 'ID=ubuntu\nVERSION_ID="26.04"\n' >"$PRIMOUS_TEST_ROOT/etc/os-release"
    run_mod mod_auto_updates_preflight
    [ "$status" -ne 0 ]
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$PRIMOUS_TEST_ROOT/etc/os-release"
    run bash -c 'set -euo pipefail
        source "$PRIMOUS_ROOT/modules/auto_updates.sh"
        config_get() {
            case "$1" in
                updates.security_updates | updates.automatic_reboot) printf -v "$2" true ;;
                *) printf -v "$2" false ;;
            esac
        }
        mod_auto_updates_preflight'
    [ "$status" -ne 0 ]
    [[ "$output" == *"updates.automatic_reboot moet false zijn"* ]]
}

@test "plan toont de beheerde bestanden en wijzigt niets" {
    run_mod mod_auto_updates_plan
    [ "$status" -eq 0 ]
    [[ "$output" == *"write    /etc/apt/apt.conf.d/52primous-unattended-upgrades"* ]]
    [[ "$output" == *"write    /etc/systemd/system/apt-daily-upgrade.service.d/50-primous-lock.conf"* ]]
    run diff -r "$REPO/tests/fixtures/updates/ubuntu-default" "$PRIMOUS_TEST_ROOT"
    [ "$status" -eq 0 ]
}

@test "apply zonder herstelinterface (#10) meldt not_implemented en wijzigt niets" {
    run_mod mod_auto_updates_apply
    [ "$status" -eq 1 ]
    [[ "$output" == *not_implemented* ]]
    run diff -r "$REPO/tests/fixtures/updates/ubuntu-default" "$PRIMOUS_TEST_ROOT"
    [ "$status" -eq 0 ]
}

@test "apply schrijft met back-ups, herlaadt systemd en een herhaalde run wijzigt niets" {
    WITH_BACKUP=1 run_mod mod_auto_updates_apply
    [ "$status" -eq 0 ]
    grep -q "^backup auto_updates $PRIMOUS_TEST_ROOT/etc/apt/apt.conf.d/52primous-unattended-upgrades$" "$BACKUP_LOG"
    grep -q "^write $PRIMOUS_TEST_ROOT/etc/systemd/system/apt-daily.service.d/50-primous-lock.conf$" "$BACKUP_LOG"
    grep -q '^daemon-reload$' "$MOCK_SYSTEMCTL_LOG"
    grep -q 'Automatic-Reboot "false"' "$PRIMOUS_TEST_ROOT/etc/apt/apt.conf.d/52primous-unattended-upgrades"
    # De Ubuntu-standaardbestanden blijven ongewijzigd.
    run diff "$REPO/tests/fixtures/updates/ubuntu-default/etc/apt/apt.conf.d/50unattended-upgrades" \
        "$PRIMOUS_TEST_ROOT/etc/apt/apt.conf.d/50unattended-upgrades"
    [ "$status" -eq 0 ]
    : >"$BACKUP_LOG"
    : >"$MOCK_SYSTEMCTL_LOG"
    WITH_BACKUP=1 run_mod mod_auto_updates_apply
    [ "$status" -eq 0 ]
    [ ! -s "$BACKUP_LOG" ]
    [ ! -s "$MOCK_SYSTEMCTL_LOG" ]
}

@test "apply corrigeert drift in een beheerd bestand" {
    install_managed
    printf 'Unattended-Upgrade::Automatic-Reboot "true";\n' >>"$PRIMOUS_TEST_ROOT/etc/apt/apt.conf.d/52primous-unattended-upgrades"
    WITH_BACKUP=1 run_mod mod_auto_updates_apply
    [ "$status" -eq 0 ]
    run grep -c 'Automatic-Reboot "true"' "$PRIMOUS_TEST_ROOT/etc/apt/apt.conf.d/52primous-unattended-upgrades"
    [ "$output" = 0 ]
    grep -q 'Automatic-Reboot "true"' "$BACKUP_DIR$PRIMOUS_TEST_ROOT/etc/apt/apt.conf.d/52primous-unattended-upgrades"
}

@test "validate zonder rapportinterface (#11) meldt not_implemented" {
    install_managed
    with_apt_policy
    run_mod mod_auto_updates_validate
    [ "$status" -eq 1 ]
    [[ "$output" == *not_implemented* ]]
}

@test "validate zonder pakketbronbeleid van #21 is kritiek (not_implemented)" {
    install_managed
    with_report
    rm -f "$PRIMOUS_ROOT/policy/apt-sources.json"
    run_mod mod_auto_updates_validate
    [ "$status" -eq 1 ]
    grep -q -e $'--id\tapt_policy_missing\t--severity\tcritical\t--fail' "$REPORT_LOG"
}

@test "validate slaagt op een conform systeem" {
    install_managed
    with_apt_policy
    with_report
    run_mod mod_auto_updates_validate
    [ "$status" -eq 0 ]
    grep -q $'^check\t--module\tauto_updates\t--id\tsecurity_updates\t--severity\tcritical\t--ok' "$REPORT_LOG"
}

@test "validate weigert de Ubuntu-standaardorigins, uitgeschakelde timers en ontbrekend pakket" {
    install_managed
    with_apt_policy
    with_report
    MOCK_APT_CONFIG_DUMP="$REPO/tests/fixtures/updates/dump-ubuntu-default.txt" run_mod mod_auto_updates_validate
    [ "$status" -eq 1 ]
    grep -q -e $'--id\torigin_not_allowed' "$REPORT_LOG"
    : >"$REPORT_LOG"
    MOCK_TIMER_STATE=disabled run_mod mod_auto_updates_validate
    [ "$status" -eq 1 ]
    grep -q -e $'--id\ttimer_disabled' "$REPORT_LOG"
    : >"$REPORT_LOG"
    MOCK_DPKG_STATUS="" run_mod mod_auto_updates_validate
    [ "$status" -eq 1 ]
    grep -q -e $'--id\tpackage_missing' "$REPORT_LOG"
    run grep -c 'security_updates' "$REPORT_LOG"
    [ "$output" = 0 ]
}

@test "lockcoördinatie: de updateronde wordt overgeslagen zolang de Primous-lock bezet is" {
    local lock="$BATS_TEST_TMPDIR/run/primous.lock"
    mkdir -p "$(dirname "$lock")"
    python3 -I - "$PRIMOUS_ROOT/policy/unattended-upgrades.json" "$lock" <<'PY'
import json, sys
path, lock = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as handle:
    data = json.load(handle)
data["lock_path"] = lock
with open(path, "w", encoding="utf-8") as handle:
    json.dump(data, handle)
PY
    run python3 -I "$PRIMOUS_ROOT/lib/py/updates_policy.py" --root "$PRIMOUS_TEST_ROOT" content \
        --path /etc/systemd/system/apt-daily-upgrade.service.d/50-primous-lock.conf
    [ "$status" -eq 0 ]
    local line cmd
    line="$(grep '^ExecCondition=' <<<"$output")"
    cmd="${line#ExecCondition=/bin/sh -c \'}"
    cmd="${cmd%\'}"
    [[ "$cmd" == "test ! -e $lock || exec /usr/bin/flock"* ]]
    # Geen lockbestand (geen Primous-uitvoering sinds de boot): doorgaan.
    run /bin/sh -c "$cmd"
    [ "$status" -eq 0 ]
    # Lockbestand aanwezig maar vrij: doorgaan.
    : >"$lock"
    run /bin/sh -c "$cmd"
    [ "$status" -eq 0 ]
    # Lock bezet door een Primous-uitvoering: overslaan (exitcode 1-254, geen fout).
    run flock "$lock" /bin/sh -c "$cmd"
    [ "$status" -eq 75 ]
}

@test "fixture van het pakketbronbeleid is gelijk aan policy/apt-sources.json (#21), indien aanwezig" {
    if [[ ! -f "$REPO/policy/apt-sources.json" ]]; then
        skip "pakketbronbeleid van #21 nog niet op deze branch"
    fi
    cmp "$REPO/policy/apt-sources.json" "$REPO/tests/fixtures/updates/apt-sources.json"
}

@test "Python-unittests van updates_policy.py slagen" {
    run python3 -I -B -m unittest discover -s "$REPO/tests/py" -p 'test_updates_policy.py'
    [ "$status" -eq 0 ]
}
