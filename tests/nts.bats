#!/usr/bin/env bats
# Tests voor NTS en de veilige initialisatie (issue #18): modules/nts.sh, lib/nts.sh,
# lib/secure_init.sh en lib/py/nts_policy.py.
#
# Alles draait in een tijdelijke kopie van de installatie (PRIMOUS_ROOT) met een
# testsysteemmap (PRIMOUS_TEST_ROOT). In testcontext komen systeemcommando's uitsluitend
# uit $PRIMOUS_TEST_ROOT/bin en wordt de klok nooit echt gezet; chrony, timesyncd, DNS en
# de klok van de host worden niet geraakt. Integratiefuncties van #10, #14, #17 en #21 zijn
# hier testdoubles.

bats_require_minimum_version 1.5.0

setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    export PRIMOUS_ROOT="$T/root"
    export PRIMOUS_TEST_ROOT="$T/sys"
    export MOCK_LOG="$T/calls.log"
    export MOCK_STATE="$T/state"
    export PRIMOUS_ASSUME_YES=0 PRIMOUS_INTERACTIVE=0
    mkdir -p "$PRIMOUS_ROOT" "$PRIMOUS_TEST_ROOT/bin" "$MOCK_STATE"
    cp -R "$REPO/lib" "$REPO/modules" "$REPO/policy" "$PRIMOUS_ROOT/"
    cp "$REPO/tests/fixtures/nts/report_stub.py" "$PRIMOUS_ROOT/lib/py/report.py"
    local mock kind
    for mock in "$REPO"/tests/fixtures/nts/bin/*.sh; do
        ln -s "$mock" "$PRIMOUS_TEST_ROOT/bin/$(basename "$mock" .sh)"
    done
    for kind in tracking sources authdata; do
        cp "$REPO/tests/fixtures/nts/chronyc/synced.$kind" "$MOCK_STATE/chronyc.$kind"
    done
    : >"$MOCK_LOG"
    FLOOR="$(python3 -I "$REPO/lib/py/nts_policy.py" parse-utc 2026-12-08T00:00:00Z)"
    printf '%s' "$((FLOOR + 3600))" >"$PRIMOUS_TEST_ROOT/now"
}

use_fixture_providers() {
    cp "$REPO/tests/fixtures/nts/providers-verified.json" "$PRIMOUS_ROOT/policy/nts-providers.json"
}

load_libs() {
    # shellcheck source=modules/nts.sh
    source "$PRIMOUS_ROOT/modules/nts.sh"
    # shellcheck source=lib/nts.sh
    source "$PRIMOUS_ROOT/lib/nts.sh"
    # shellcheck source=lib/secure_init.sh
    source "$PRIMOUS_ROOT/lib/secure_init.sh"
}

# Testdoubles voor #10 (back-up) en #14 (configuratie).
load_integration_doubles() {
    config_get_array() {
        local -n target="$2"
        # shellcheck disable=SC2034  # namereference
        target=(timenl netnod ptb)
    }
    config_get() {
        case "$1" in
            nts.min_sources) printf -v "$2" '%s' 3 ;;
            timeouts.nts_sync_seconds)
                [[ -e "$MOCK_STATE/timeout_null" ]] && return 2
                printf -v "$2" '%s' 3
                ;;
            *) return 2 ;;
        esac
    }
    backup_register() {
        local path="$2"
        mkdir -p "$T/backup"
        printf '%s\n' "$path" >"$T/backup/path"
        if [[ -e "$path" ]]; then cp "$path" "$T/backup/content"; fi
        printf 'backup_register %s\n' "$1" >>"$MOCK_LOG"
    }
    atomic_write() {
        local path="$1" tmp
        shift 3
        tmp="$path.tmp"
        cat >"$tmp"
        if (($# > 0)) && ! "$@" "$tmp"; then
            rm -f "$tmp"
            return 1
        fi
        mv "$tmp" "$path"
    }
    backup_restore() {
        local path
        path="$(cat "$T/backup/path")"
        printf 'backup_restore %s\n' "$1" >>"$MOCK_LOG"
        if [[ -e "$T/backup/content" ]]; then cp "$T/backup/content" "$path"; else rm -f "$path"; fi
    }
}

# Testdoubles voor de initiële interfaces van #17 en #21.
load_init_doubles() {
    dns_initial_apply() {
        printf 'dns_initial_apply\n' >>"$MOCK_LOG"
        [[ ! -e "$MOCK_STATE/dns_fail" ]]
    }
    dns_initial_validate() { printf 'dns_initial_validate\n' >>"$MOCK_LOG"; }
    apt_initial_apply() { printf 'apt_initial_apply\n' >>"$MOCK_LOG"; }
    apt_initial_validate() { printf 'apt_initial_validate\n' >>"$MOCK_LOG"; }
}

chrony_conf() {
    printf '%s/etc/chrony/chrony.conf' "$PRIMOUS_TEST_ROOT"
}

@test "python: unittests van nts_policy.py slagen" {
    run python3 -I "$REPO/tests/py/test_nts_policy.py"
    [ "$status" -eq 0 ]
}

@test "module: source heeft geen bijwerkingen en definieert het contract" {
    run bash -c 'set -euo pipefail; for f in "$@"; do source "$f"; done; for f in describe requires preflight plan apply validate; do declare -F "mod_nts_$f" >/dev/null; done' _ \
        "$PRIMOUS_ROOT/modules/nts.sh" "$PRIMOUS_ROOT/lib/nts.sh" "$PRIMOUS_ROOT/lib/secure_init.sh"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -s "$MOCK_LOG" ]
}

@test "module: describe een regel, requires leeg, plan zonder secrets" {
    load_libs
    run mod_nts_describe
    [ "${#lines[@]}" -eq 1 ]
    run mod_nts_requires
    [ -z "$output" ]
    run mod_nts_plan
    [ "$status" -eq 0 ]
    [[ "$output" == *"geen NTP zonder NTS"* ]]
    [[ "$output" == *"timesyncd"* ]]
}

@test "preflight: slaagt met geldige data en faalt bij afwijkende netwerkbestemmingen" {
    load_libs
    run mod_nts_preflight
    [ "$status" -eq 0 ]
    sed -i 's/ptbtime2.ptb.de/ptbtime9.ptb.de/' "$PRIMOUS_ROOT/policy/network/nts.json"
    run mod_nts_preflight
    [ "$status" -ne 0 ]
}

@test "apply: zonder integratie (#10/#14) not_implemented en geen wijziging" {
    load_libs
    run mod_nts_apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"not_implemented"* ]]
    [ ! -e "$(chrony_conf)" ]
}

@test "apply: echte providerdata is nog niet bruikbaar (fail closed)" {
    load_libs
    load_integration_doubles
    run mod_nts_apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"geen goedgekeurde NTS-provider is bruikbaar"* ]]
    [ ! -e "$(chrony_conf)" ]
    run grep -q 'systemd-timesyncd' "$MOCK_LOG"
    [ "$status" -ne 0 ]
}

@test "apply: alleen NTS-bronnen, timesyncd uit, synchronisatie vastgesteld (klokvertrouwen nts)" {
    use_fixture_providers
    load_libs
    load_integration_doubles
    run mod_nts_apply
    [ "$status" -eq 0 ]
    [ "$(grep -c '^server .* iburst nts$' "$(chrony_conf)")" -eq 4 ]
    run grep -E 'g1.gamma|pool |sourcedir|nocerttimecheck' "$(chrony_conf)"
    [ "$status" -ne 0 ]
    grep -q 'systemctl disable --now systemd-timesyncd.service' "$MOCK_LOG"
    grep -q 'systemctl restart chrony.service' "$MOCK_LOG"
    grep -q $'^clock\t--trust\tnts' "$PRIMOUS_TEST_ROOT/report.log"
}

@test "apply: chrony ontbreekt (bijv. na USG-fix) geeft not_implemented via #21" {
    use_fixture_providers
    load_libs
    load_integration_doubles
    touch "$MOCK_STATE/no_chrony"
    run mod_nts_apply
    [ "$status" -ne 0 ]
    grep -q 'nts.chrony_installed.*not_implemented' "$PRIMOUS_TEST_ROOT/report.log"
}

@test "apply: mislukte herstart van chrony herstelt de vorige configuratie" {
    use_fixture_providers
    load_libs
    load_integration_doubles
    mkdir -p "$(dirname "$(chrony_conf)")"
    printf 'pool ntp.ubuntu.com iburst\n' >"$(chrony_conf)"
    touch "$MOCK_STATE/fail_restart"
    run mod_nts_apply
    [ "$status" -ne 0 ]
    grep -q 'backup_restore nts' "$MOCK_LOG"
    [ "$(cat "$(chrony_conf)")" = "pool ntp.ubuntu.com iburst" ]
}

@test "synchronisatie: timeout niet vastgesteld (null, M-NTS4) stopt fail closed" {
    use_fixture_providers
    load_libs
    load_integration_doubles
    touch "$MOCK_STATE/timeout_null"
    run nts_wait_sync
    [ "$status" -ne 0 ]
    [[ "$output" == *"M-NTS4"* ]]
}

@test "synchronisatie: na enkele pogingen geslaagd" {
    use_fixture_providers
    load_libs
    load_integration_doubles
    printf '3' >"$MOCK_STATE/sync_after"
    run nts_wait_sync
    [ "$status" -eq 0 ]
    [ "$(grep -c '^sleep 1$' "$MOCK_LOG")" -eq 2 ]
}

@test "synchronisatie: onvoldoende NTS-bronnen is kritiek na timeout en herhalingen" {
    use_fixture_providers
    load_libs
    load_integration_doubles
    sed -i 's/^\^,+,b1/^,-,b1/' "$MOCK_STATE/chronyc.sources"
    run nts_wait_sync
    [ "$status" -ne 0 ]
    [[ "$output" == *"minimaal 3"* ]]
    grep -q 'nieuwe poging 1 van 1' <<<"$output"
    run grep -q $'^clock\t--trust\tnts' "$PRIMOUS_TEST_ROOT/report.log"
    [ "$status" -ne 0 ]
}

@test "validatie: actieve timesyncd en onveilige configuratie zijn kritiek" {
    use_fixture_providers
    load_libs
    load_integration_doubles
    mkdir -p "$(dirname "$(chrony_conf)")"
    python3 -I "$PRIMOUS_ROOT/lib/py/nts_policy.py" render-chrony --order timenl,netnod --min-sources 3 >"$(chrony_conf)"
    run mod_nts_validate
    [ "$status" -eq 0 ]
    touch "$MOCK_STATE/timesyncd_active"
    printf 'server ntp.ubuntu.com iburst\n' >>"$(chrony_conf)"
    run mod_nts_validate
    [ "$status" -ne 0 ]
    grep -q $'nts.conflicting_service\t--severity\tcritical\t--fail' "$PRIMOUS_TEST_ROOT/report.log"
    grep -q $'nts.config\t--severity\tcritical\t--fail' "$PRIMOUS_TEST_ROOT/report.log"
}

@test "validatie: zonder configuratie-integratie (#14) not_implemented" {
    load_libs
    run mod_nts_validate
    [ "$status" -ne 0 ]
    grep -q 'nts.config.*not_implemented' "$PRIMOUS_TEST_ROOT/report.log"
}

@test "veilige initialisatie: niet-aannemelijke klok met --yes stopt vóór iedere netwerkstap" {
    use_fixture_providers
    load_libs
    load_integration_doubles
    load_init_doubles
    printf '%s' "$((FLOOR - 86400))" >"$PRIMOUS_TEST_ROOT/now"
    PRIMOUS_ASSUME_YES=1 PRIMOUS_INTERACTIVE=1 run secure_init_run <<<"2026-12-09T10:00:00Z"
    [ "$status" -ne 0 ]
    [[ "$output" == *"geen voldoende betrouwbare initiële klok"* ]]
    run grep -q 'dns_initial_apply' "$MOCK_LOG"
    [ "$status" -ne 0 ]
    [ ! -e "$PRIMOUS_TEST_ROOT/clock-set" ]
}

@test "veilige initialisatie: interactieve correctie telt als manual, niet als bewijs" {
    use_fixture_providers
    load_libs
    load_integration_doubles
    printf '%s' "$((FLOOR - 86400))" >"$PRIMOUS_TEST_ROOT/now"
    PRIMOUS_INTERACTIVE=1 run secure_init_run <<<"2026-12-09T10:00:00Z"
    [ "$status" -ne 0 ]
    [ -s "$PRIMOUS_TEST_ROOT/clock-set" ]
    grep -q $'^clock\t--trust\tmanual' "$PRIMOUS_TEST_ROOT/report.log"
    run grep -q $'^clock\t--trust\tnts' "$PRIMOUS_TEST_ROOT/report.log"
    [ "$status" -ne 0 ]
}

@test "veilige initialisatie: niet-aannemelijke handmatige invoer wordt geweigerd" {
    use_fixture_providers
    load_libs
    printf '%s' "$((FLOOR - 86400))" >"$PRIMOUS_TEST_ROOT/now"
    PRIMOUS_INTERACTIVE=1 run secure_init_run < <(printf '2020-01-01T00:00:00Z\nmorgen\n2001-01-01T00:00:00Z\n')
    [ "$status" -ne 0 ]
    [ ! -e "$PRIMOUS_TEST_ROOT/clock-set" ]
}

@test "veilige initialisatie: zonder DNS-interface van #17 not_implemented" {
    use_fixture_providers
    load_libs
    load_integration_doubles
    run secure_init_run
    [ "$status" -ne 0 ]
    [[ "$output" == *"not_implemented: interface van #17"* ]]
    [ ! -e "$(chrony_conf)" ]
}

@test "veilige initialisatie: mislukte initiële DNS-modus stopt zonder fallback" {
    use_fixture_providers
    load_libs
    load_integration_doubles
    load_init_doubles
    touch "$MOCK_STATE/dns_fail"
    run secure_init_run
    [ "$status" -ne 0 ]
    [[ "$output" == *"geen fallback"* ]]
    [ ! -e "$(chrony_conf)" ]
}

@test "veilige initialisatie: ontbrekende chrony zonder vertrouwde installatieroute (#21) stopt" {
    use_fixture_providers
    load_libs
    load_integration_doubles
    load_init_doubles
    touch "$MOCK_STATE/no_chrony"
    run secure_init_run
    [ "$status" -ne 0 ]
    [[ "$output" == *"apt_trusted_install"* ]]
    [ ! -e "$(chrony_conf)" ]
}

@test "veilige initialisatie: volledige volgorde en hervalidatie onder NTS-tijd" {
    use_fixture_providers
    load_libs
    load_integration_doubles
    load_init_doubles
    run secure_init_run
    [ "$status" -eq 0 ]
    run grep -E '^(dns_|apt_|systemctl restart chrony|chronyc -c tracking)' "$MOCK_LOG"
    [ "${lines[0]}" = dns_initial_apply ]
    [ "${lines[1]}" = apt_initial_apply ]
    [ "${lines[2]}" = "systemctl restart chrony.service" ]
    [ "${lines[3]}" = "chronyc -c tracking" ]
    [ "${lines[4]}" = dns_initial_validate ]
    [ "${lines[5]}" = apt_initial_validate ]
    grep -q $'^clock\t--trust\tnts' "$PRIMOUS_TEST_ROOT/report.log"
}

@test "netprep: source heeft geen bijwerkingen en definieert het contract" {
    run bash -c 'set -euo pipefail; source "$1"; for f in describe requires preflight plan apply validate; do declare -F "mod_netprep_$f" >/dev/null; done' _ \
        "$PRIMOUS_ROOT/modules/netprep.sh"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -s "$MOCK_LOG" ]
}

@test "netprep: apply voert de veilige initialisatie uit en validate hervalideert" {
    use_fixture_providers
    # shellcheck source=modules/netprep.sh
    source "$PRIMOUS_ROOT/modules/netprep.sh"
    load_integration_doubles
    load_init_doubles
    run mod_netprep_describe
    [ "${#lines[@]}" -eq 1 ]
    run mod_netprep_preflight
    [ "$status" -eq 0 ]
    run mod_netprep_apply
    [ "$status" -eq 0 ]
    grep -q '^dns_initial_apply$' "$MOCK_LOG"
    [ -e "$(chrony_conf)" ]
    : >"$MOCK_LOG"
    run mod_netprep_validate
    [ "$status" -eq 0 ]
    grep -q '^dns_initial_validate$' "$MOCK_LOG"
    grep -q '^apt_initial_validate$' "$MOCK_LOG"
}

@test "netprep: validate zonder interfaces van #17/#21 meldt not_implemented" {
    use_fixture_providers
    # shellcheck source=modules/netprep.sh
    source "$PRIMOUS_ROOT/modules/netprep.sh"
    load_integration_doubles
    run mod_netprep_validate
    [ "$status" -ne 0 ]
    [[ "$output" == *"not_implemented: interface dns_initial_validate"* ]]
    [[ "$output" == *"not_implemented: interface apt_initial_validate"* ]]
}

@test "nooit RTC schrijven of certificaatvalidatie versoepelen in de code" {
    run grep -nE '(timedatectl[[:space:]]+set-(time|local-rtc)|hwclock|nocerttimecheck [0-9]|ntstrustedcerts /)' \
        "$REPO/lib/nts.sh" "$REPO/lib/secure_init.sh" "$REPO/modules/nts.sh" "$REPO/modules/netprep.sh"
    [ "$status" -ne 0 ]
    grep -q 'time.clock_settime(time.CLOCK_REALTIME' "$REPO/lib/py/nts_policy.py"
}

@test "testcontext: een systeemcommando buiten de testmap wordt nooit uitgevoerd" {
    load_libs
    run -127 nts__sys timedatectl set-time 2020-01-01
    [[ "$output" == *"geweigerd"* ]]
}
