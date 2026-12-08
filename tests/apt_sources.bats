#!/usr/bin/env bats
# Tests voor modules/apt_sources.sh en lib/py/apt_policy.py (issue #21, pakketvertrouwen).
#
# Alles draait in tijdelijke mappen: PRIMOUS_TEST_ROOT wijst naar een kopie van een
# fixture onder tests/fixtures/apt. De APT-configuratie van de host wordt nooit
# gelezen of gewijzigd. dpkg, report.py (#11) en de herstelinterface (#10) zijn
# testdubbels uit tests/doubles.

setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    export REPO
    export PRIMOUS_ROOT="$BATS_TEST_TMPDIR/primous"
    mkdir -p "$PRIMOUS_ROOT/lib/py" "$PRIMOUS_ROOT/modules"
    cp "$REPO/lib/py/apt_policy.py" "$PRIMOUS_ROOT/lib/py/"
    cp "$REPO/modules/apt_sources.sh" "$PRIMOUS_ROOT/modules/"
    cp -r "$REPO/policy" "$PRIMOUS_ROOT/policy"
    export PATH="$REPO/tests/doubles/bin:$PATH"
    export REPORT_LOG="$BATS_TEST_TMPDIR/report.log"
    export BACKUP_LOG="$BATS_TEST_TMPDIR/backup.log"
    export BACKUP_DIR="$BATS_TEST_TMPDIR/backups"
    : >"$REPORT_LOG"
    : >"$BACKUP_LOG"
    unset WITH_BACKUP MOCK_DPKG_ARCH
}

# Git bewaart geen lege mappen: sources.list.d (op Ubuntu altijd aanwezig) wordt
# hier aangemaakt. FIXTURE_REF is de ongewijzigde uitgangstoestand.
use_fixture() {
    export PRIMOUS_TEST_ROOT="$BATS_TEST_TMPDIR/root"
    FIXTURE_REF="$BATS_TEST_TMPDIR/ref"
    cp -a "$REPO/tests/fixtures/apt/$1" "$FIXTURE_REF"
    mkdir -p "$FIXTURE_REF/etc/apt/sources.list.d"
    cp -a "$FIXTURE_REF" "$PRIMOUS_TEST_ROOT"
}

with_report() {
    cp "$REPO/tests/doubles/report.py" "$PRIMOUS_ROOT/lib/py/report.py"
}

# Voert een modulefunctie uit zoals de orchestrator: set -euo pipefail en source.
run_mod() {
    run bash -c 'set -euo pipefail
        source "$PRIMOUS_ROOT/modules/apt_sources.sh"
        if [[ -n "${WITH_BACKUP:-}" ]]; then source "$REPO/tests/doubles/backup.bash"; fi
        "$@"' _ "$@"
}

@test "source heeft geen bijwerkingen en definieert alleen mod_apt-functies" {
    run bash -c 'set -euo pipefail
        before="$(declare -F)"
        source "$PRIMOUS_ROOT/modules/apt_sources.sh"
        comm -13 <(printf "%s\n" "$before") <(declare -F) | awk "{print \$3}"'
    [ "$status" -eq 0 ]
    for fn in $output; do
        [[ "$fn" == mod_apt_sources_* ]]
    done
    [[ "$output" == *mod_apt_sources_describe* && "$output" == *mod_apt_sources_requires* ]]
    [[ "$output" == *mod_apt_sources_preflight* && "$output" == *mod_apt_sources_plan* ]]
    [[ "$output" == *mod_apt_sources_apply* && "$output" == *mod_apt_sources_validate* ]]
    [ ! -s "$REPORT_LOG" ]
}

@test "describe geeft één regel; requires is leeg" {
    run_mod mod_apt_sources_describe
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 1 ]
    run_mod mod_apt_sources_requires
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "preflight slaagt op een conform 24.04- en 22.04-systeem" {
    use_fixture noble-conform
    run_mod mod_apt_sources_preflight
    [ "$status" -eq 0 ]
    rm -rf "$PRIMOUS_TEST_ROOT"
    use_fixture jammy-conform
    run_mod mod_apt_sources_preflight
    [ "$status" -eq 0 ]
}

@test "preflight weigert een release of architectuur buiten het beleid" {
    use_fixture noble-conform
    printf 'ID=ubuntu\nVERSION_ID="26.04"\n' >"$PRIMOUS_TEST_ROOT/etc/os-release"
    run_mod mod_apt_sources_preflight
    [ "$status" -ne 0 ]
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$PRIMOUS_TEST_ROOT/etc/os-release"
    MOCK_DPKG_ARCH=arm64 run_mod mod_apt_sources_preflight
    [ "$status" -ne 0 ]
}

@test "preflight weigert een afgezwakte configuratie (#14)" {
    use_fixture noble-conform
    run bash -c 'set -euo pipefail
        source "$PRIMOUS_ROOT/modules/apt_sources.sh"
        config_get() {
            case "$1" in
                apt.https_only | apt.unauthorized_ppas) printf -v "$2" false ;;
                *) printf -v "$2" true ;;
            esac
        }
        mod_apt_sources_preflight'
    [ "$status" -ne 0 ]
    [[ "$output" == *"apt.https_only moet true zijn"* ]]
}

@test "plan toont de correcties en wijzigt niets" {
    use_fixture jammy-installer
    run_mod mod_apt_sources_plan
    [ "$status" -eq 0 ]
    [[ "$output" == *"disable"*"/etc/apt/sources.list"* ]]
    [[ "$output" == *"write"*"/etc/apt/sources.list.d/ubuntu.sources"* ]]
    run diff -r "$FIXTURE_REF" "$PRIMOUS_TEST_ROOT"
    [ "$status" -eq 0 ]
}

@test "apply zonder herstelinterface (#10) meldt not_implemented en wijzigt niets" {
    use_fixture jammy-installer
    run_mod mod_apt_sources_apply
    [ "$status" -eq 1 ]
    [[ "$output" == *not_implemented* ]]
    run diff -r "$FIXTURE_REF" "$PRIMOUS_TEST_ROOT"
    [ "$status" -eq 0 ]
}

@test "apply corrigeert met back-ups en een herhaalde run wijzigt niets" {
    use_fixture jammy-installer
    WITH_BACKUP=1 run_mod mod_apt_sources_apply
    [ "$status" -eq 0 ]
    grep -q "^backup apt_sources $PRIMOUS_TEST_ROOT/etc/apt/sources.list$" "$BACKUP_LOG"
    grep -q "^write $PRIMOUS_TEST_ROOT/etc/apt/sources.list.d/ubuntu.sources$" "$BACKUP_LOG"
    [ -f "$BACKUP_DIR$PRIMOUS_TEST_ROOT/etc/apt/sources.list" ]
    grep -q '^# primous-uitgeschakeld: deb http://security.ubuntu.com' "$PRIMOUS_TEST_ROOT/etc/apt/sources.list"
    grep -q '^URIs: https://security.ubuntu.com/ubuntu$' "$PRIMOUS_TEST_ROOT/etc/apt/sources.list.d/ubuntu.sources"
    : >"$BACKUP_LOG"
    WITH_BACKUP=1 run_mod mod_apt_sources_apply
    [ "$status" -eq 0 ]
    [ ! -s "$BACKUP_LOG" ]
}

@test "apply behoudt geldige Pro-bronnen en verwijdert een globale sleutel" {
    use_fixture jammy-conform
    printf 'x\n' >"$PRIMOUS_TEST_ROOT/etc/apt/trusted.gpg.d/vendor.gpg"
    WITH_BACKUP=1 run_mod mod_apt_sources_apply
    [ "$status" -eq 0 ]
    [ ! -e "$PRIMOUS_TEST_ROOT/etc/apt/trusted.gpg.d/vendor.gpg" ]
    [ -f "$BACKUP_DIR$PRIMOUS_TEST_ROOT/etc/apt/trusted.gpg.d/vendor.gpg" ]
    [ -f "$PRIMOUS_TEST_ROOT/etc/apt/trusted.gpg.d/ubuntu-keyring-2018-archive.gpg" ]
    run diff "$REPO/tests/fixtures/apt/jammy-conform/etc/apt/sources.list.d/ubuntu-esm-infra.list" \
        "$PRIMOUS_TEST_ROOT/etc/apt/sources.list.d/ubuntu-esm-infra.list"
    [ "$status" -eq 0 ]
}

@test "apply stopt bij een onveilige APT-optie (geen automatische correctie)" {
    use_fixture noble-conform
    printf 'Acquire::AllowInsecureRepositories "true";\n' >"$PRIMOUS_TEST_ROOT/etc/apt/apt.conf.d/99onveilig"
    WITH_BACKUP=1 run_mod mod_apt_sources_apply
    [ "$status" -eq 1 ]
    [[ "$output" == *"handmatige correctie nodig: /etc/apt/apt.conf.d/99onveilig"* ]]
    [ -f "$PRIMOUS_TEST_ROOT/etc/apt/apt.conf.d/99onveilig" ]
}

@test "validate zonder rapportinterface (#11) meldt not_implemented" {
    use_fixture noble-conform
    run_mod mod_apt_sources_validate
    [ "$status" -eq 1 ]
    [[ "$output" == *not_implemented* ]]
}

@test "validate registreert een geslaagde controle op een conform systeem" {
    use_fixture noble-conform
    with_report
    run_mod mod_apt_sources_validate
    [ "$status" -eq 0 ]
    grep -q $'^check\t--module\tapt_sources\t--id\tpackage_trust\t--severity\tcritical\t--ok' "$REPORT_LOG"
}

@test "validate registreert kritieke afwijkingen en faalt" {
    use_fixture noble-installer
    with_report
    run_mod mod_apt_sources_validate
    [ "$status" -eq 1 ]
    grep -q -e $'--id\tinsecure_transport\t--severity\tcritical\t--fail' "$REPORT_LOG"
    run grep -c 'package_trust' "$REPORT_LOG"
    [ "$output" = 0 ]
}

@test "fasecontrole: initial weigert http; onbekende fase is ongeldig gebruik" {
    use_fixture noble-installer
    run_mod mod_apt_sources_check_phase initial
    [ "$status" -eq 1 ]
    [[ "$output" == *insecure-transport* ]]
    run_mod mod_apt_sources_check_phase onzin
    [ "$status" -eq 2 ]
}

@test "Python-unittests van apt_policy.py slagen" {
    run python3 -I -B -m unittest discover -s "$REPO/tests/py" -p 'test_apt_policy.py'
    [ "$status" -eq 0 ]
}
