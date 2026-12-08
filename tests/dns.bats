#!/usr/bin/env bats
# Tests voor de DNS-module (issue #17): modules/dns.sh, lib/dns.sh en de Python-helper.
#
# Alles draait in een tijdelijke kopie van de installatie (PRIMOUS_ROOT) met een
# testsysteemmap (PRIMOUS_TEST_ROOT). lib/dns.sh voert in testcontext uitsluitend
# commando's uit $PRIMOUS_TEST_ROOT/bin uit; de echte DNS van de host wordt nooit geraakt.
# De integratiefuncties van #7, #10 en #14 zijn hier testdoubles.

bats_require_minimum_version 1.5.0

setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    export PRIMOUS_ROOT="$T/root"
    export PRIMOUS_TEST_ROOT="$T/sys"
    export MOCK_LOG="$T/calls.log"
    export MOCK_STATE="$T/state"
    mkdir -p "$PRIMOUS_ROOT" "$PRIMOUS_TEST_ROOT/bin" "$MOCK_STATE"
    cp -R "$REPO/lib" "$REPO/modules" "$REPO/policy" "$REPO/files" "$PRIMOUS_ROOT/"
    cp "$REPO/tests/fixtures/dns/report_stub.py" "$PRIMOUS_ROOT/lib/py/report.py"
    local mock
    for mock in "$REPO"/tests/fixtures/dns/bin/*.sh; do
        ln -s "$mock" "$PRIMOUS_TEST_ROOT/bin/$(basename "$mock" .sh)"
    done
    : >"$MOCK_LOG"
    mkdir -p "$PRIMOUS_TEST_ROOT/etc" "$PRIMOUS_TEST_ROOT/run/systemd/network"
    ln -s ../run/systemd/resolve/stub-resolv.conf "$PRIMOUS_TEST_ROOT/etc/resolv.conf"
    touch "$PRIMOUS_TEST_ROOT/run/systemd/network/10-netplan-eth0.network"
}

# Geverifieerde fictieve providers (alpha, beta, gamma; delta ongeschikt).
use_fixture_providers() {
    cp "$REPO/tests/fixtures/dns/providers-verified.json" "$PRIMOUS_ROOT/policy/dns-providers.json"
}

# Testdoubles voor de integratiefuncties van #7 (lock), #10 (back-up) en #14 (config).
load_integration_doubles() {
    # Exitcodes volgens lib/lock.sh van #7: 1 bezet, 2 niet aan te maken.
    lock_acquire() {
        printf 'lock_acquire %s\n' "$*" >>"$MOCK_LOG"
        [[ -e "$MOCK_STATE/lock_error" ]] && return 2
        [[ ! -e "$MOCK_STATE/lock_busy" ]] || return 1
    }
    lock_release() { printf 'lock_release %s\n' "$*" >>"$MOCK_LOG"; }
    config_get_array() {
        local -n target="$2"
        # shellcheck disable=SC2034  # namereference
        target=(alpha beta gamma)
    }
    config_get() {
        case "$1" in
            limits.dns_failover_failures) printf -v "$2" '%s' 3 ;;
            limits.dns_failback_successes) printf -v "$2" '%s' 5 ;;
            *) return 2 ;;
        esac
    }
    backup_register() {
        local module="$1" path
        shift
        mkdir -p "$T/backup"
        for path in "$@"; do
            printf '%s\n' "$path" >>"$T/backup/list"
            if [[ -e "$path" ]]; then
                cp "$path" "$T/backup/$(printf '%s' "$path" | tr / _)"
            fi
        done
        printf 'backup_register %s\n' "$module" >>"$MOCK_LOG"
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
        local path saved
        printf 'backup_restore %s\n' "$1" >>"$MOCK_LOG"
        while IFS= read -r path; do
            saved="$T/backup/$(printf '%s' "$path" | tr / _)"
            if [[ -e "$saved" ]]; then
                cp "$saved" "$path"
            else
                rm -f "$path"
            fi
        done <"$T/backup/list"
    }
}

load_module() {
    # shellcheck source=modules/dns.sh
    source "$PRIMOUS_ROOT/modules/dns.sh"
    # shellcheck source=lib/dns.sh
    source "$PRIMOUS_ROOT/lib/dns.sh"
}

resolved_dropin() {
    printf '%s/etc/systemd/resolved.conf.d/90-primous-dns.conf' "$PRIMOUS_TEST_ROOT"
}

@test "python: unittests van dns_policy.py slagen" {
    run python3 -I "$REPO/tests/py/test_dns_policy.py"
    [ "$status" -eq 0 ]
}

@test "module: source heeft geen bijwerkingen en definieert het contract" {
    run bash -c 'set -euo pipefail; source "$1"; for f in describe requires preflight plan apply validate; do declare -F "mod_dns_$f" >/dev/null; done' _ "$PRIMOUS_ROOT/modules/dns.sh"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -s "$MOCK_LOG" ]
    run bash -c 'set -euo pipefail; source "$1"' _ "$PRIMOUS_ROOT/lib/dns.sh"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "module: describe geeft een regel, requires geen" {
    load_module
    run mod_dns_describe
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 1 ]
    run mod_dns_requires
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "preflight: slaagt met geldige providerdata en resolved-stub" {
    load_module
    run mod_dns_preflight
    [ "$status" -eq 0 ]
}

@test "preflight: weigert een resolv.conf die geen symlink naar de stub is" {
    load_module
    rm "$PRIMOUS_TEST_ROOT/etc/resolv.conf"
    printf 'nameserver 192.168.1.1\n' >"$PRIMOUS_TEST_ROOT/etc/resolv.conf"
    run mod_dns_preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"overschrijft resolv.conf niet"* ]]
}

@test "preflight: weigert een netwerkbestemmingsbestand dat afwijkt van de providerdata" {
    load_module
    sed -i 's/9.9.9.10/9.9.9.9/' "$PRIMOUS_ROOT/policy/network/dns.json"
    run mod_dns_preflight
    [ "$status" -ne 0 ]
}

@test "plan: toont de open resolverkeuze en geen secrets" {
    load_module
    run mod_dns_plan
    [ "$status" -eq 0 ]
    [[ "$output" == *"undecided (beslispunt M-DNS1)"* ]]
}

@test "apply: meldt not_implemented zolang M-DNS1 open is" {
    load_module
    run mod_dns_apply
    [ "$status" -ne 0 ]
    grep -q $'dns\tdns.definitive\tcritical\tfail\tnot_implemented' "$PRIMOUS_TEST_ROOT/checks.log"
    [ ! -e "$(resolved_dropin)" ]
}

@test "initiele modus: zonder integratie (#10/#14) not_implemented en geen wijziging" {
    load_module
    run dns_initial_apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"not_implemented"* ]]
    [ ! -e "$(resolved_dropin)" ]
}

@test "initiele modus: echte providerdata is nog niet activeerbaar (fail closed)" {
    load_module
    load_integration_doubles
    # shellcheck disable=SC2317  # wordt indirect aangeroepen door dns_initial_apply
    config_get_array() {
        local -n target="$2"
        # shellcheck disable=SC2034  # namereference
        target=(quad9_unfiltered restena digitalcourage)
    }
    run dns_initial_apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"geen goedgekeurde provider is activeerbaar"* ]]
    [ ! -e "$(resolved_dropin)" ]
    run grep -q '^probe' "$MOCK_LOG"
    [ "$status" -ne 0 ]
}

@test "initiele modus: hoogst geprioriteerde bereikbare provider, per-link DNS geneutraliseerd" {
    use_fixture_providers
    load_module
    load_integration_doubles
    printf 'beta\ngamma\n' >"$MOCK_STATE/up"
    touch "$MOCK_STATE/nm_enabled"
    run dns_initial_apply
    [ "$status" -eq 0 ]
    grep -qx 'DNS=11.0.1.1#dot.beta.example.net' "$(resolved_dropin)"
    grep -qx 'DNSOverTLS=yes' "$(resolved_dropin)"
    grep -qx 'dns=none' "$PRIMOUS_TEST_ROOT/etc/NetworkManager/conf.d/90-primous-dns.conf"
    grep -qx 'UseDNS=no' "$PRIMOUS_TEST_ROOT/etc/systemd/network/10-netplan-eth0.network.d/90-primous-dns.conf"
    grep -q 'systemctl reload-or-restart systemd-resolved.service' "$MOCK_LOG"
    grep -q '"active": "beta"' "$PRIMOUS_TEST_ROOT/var/lib/primous/dns/state.json"
    [ "$(stat -c %a "$PRIMOUS_TEST_ROOT/var/lib/primous/dns/state.json")" = 600 ]
    grep -q $'dns\tdns.dnssec_local\tcritical\tok' "$PRIMOUS_TEST_ROOT/checks.log"
    grep -q $'dns\tdns.dnssec_bogus\tcritical\tok' "$PRIMOUS_TEST_ROOT/checks.log"
}

@test "initiele modus: alle providers onbereikbaar geeft fout zonder wijziging" {
    use_fixture_providers
    load_module
    load_integration_doubles
    run dns_initial_apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"geen onversleutelde of andere fallback"* ]]
    [ ! -e "$(resolved_dropin)" ]
}

@test "initiele modus: mislukte DNSSEC-validatie herstelt de vorige configuratie" {
    use_fixture_providers
    load_module
    load_integration_doubles
    printf 'alpha\n' >"$MOCK_STATE/up"
    touch "$MOCK_STATE/dnssec_broken"
    run dns_initial_apply
    [ "$status" -ne 0 ]
    grep -q 'backup_restore dns' "$MOCK_LOG"
    [ ! -e "$(resolved_dropin)" ]
    [ ! -e "$PRIMOUS_TEST_ROOT/var/lib/primous/dns/state.json" ]
}

@test "initiele modus: mislukte herlaadactie herstelt de vorige configuratie" {
    use_fixture_providers
    load_module
    load_integration_doubles
    mkdir -p "$(dirname "$(resolved_dropin)")"
    printf 'oud\n' >"$(resolved_dropin)"
    printf 'alpha\n' >"$MOCK_STATE/up"
    touch "$MOCK_STATE/fail_reload"
    run dns_initial_apply
    [ "$status" -ne 0 ]
    [ "$(cat "$(resolved_dropin)")" = oud ]
}

@test "validatie: per-link DNS-servers en geaccepteerde bogus-antwoorden zijn kritiek" {
    use_fixture_providers
    load_module
    printf 'alpha\n' >"$MOCK_STATE/up"
    mkdir -p "$(dirname "$(resolved_dropin)")"
    python3 -I "$PRIMOUS_ROOT/lib/py/dns_policy.py" render-resolved --provider alpha >"$(resolved_dropin)"
    run dns_initial_validate
    [ "$status" -eq 0 ]
    touch "$MOCK_STATE/per_link" "$MOCK_STATE/bogus_accepted"
    run dns_initial_validate
    [ "$status" -ne 0 ]
    grep -q $'dns\tdns.per_link\tcritical\tfail' "$PRIMOUS_TEST_ROOT/checks.log"
    grep -q $'dns\tdns.dnssec_bogus\tcritical\tfail' "$PRIMOUS_TEST_ROOT/checks.log"
}

@test "validatie: onveilige resolved-configuratie is kritiek" {
    use_fixture_providers
    load_module
    mkdir -p "$(dirname "$(resolved_dropin)")"
    python3 -I "$PRIMOUS_ROOT/lib/py/dns_policy.py" render-resolved --provider alpha |
        sed 's/DNSOverTLS=yes/DNSOverTLS=opportunistic/' >"$(resolved_dropin)"
    run dns_initial_validate
    [ "$status" -ne 0 ]
    grep -q $'dns\tdns.config\tcritical\tfail' "$PRIMOUS_TEST_ROOT/checks.log"
}

@test "validatie: zonder bogus-testnaam (M-DNS8) not_implemented, ook zonder report.py fail closed" {
    load_module
    run mod_dns_validate
    [ "$status" -ne 0 ]
    grep -q 'dns.dnssec_bogus.*not_implemented' "$PRIMOUS_TEST_ROOT/checks.log"
    rm "$PRIMOUS_ROOT/lib/py/report.py"
    run mod_dns_validate
    [ "$status" -ne 0 ]
    [[ "$output" == *"not_implemented: rapportage"* ]]
}

@test "health: zonder integratie (#7/#14) not_implemented" {
    load_module
    run dns_health_run
    [ "$status" -ne 0 ]
    [[ "$output" == *"not_implemented"* ]]
}

@test "health: bezette lock slaat de ronde over zonder probes" {
    use_fixture_providers
    load_module
    load_integration_doubles
    touch "$MOCK_STATE/lock_busy"
    run dns_health_run
    [ "$status" -eq 0 ]
    run grep -q '^probe' "$MOCK_LOG"
    [ "$status" -ne 0 ]
}

@test "health: een lock die niet aan te maken is, is kritiek" {
    use_fixture_providers
    load_module
    load_integration_doubles
    touch "$MOCK_STATE/lock_error"
    run dns_health_run
    [ "$status" -eq 1 ]
    run grep -q '^probe' "$MOCK_LOG"
    [ "$status" -ne 0 ]
}

@test "health: failover pas na drie mislukte rondes, failback pas na vijf successen" {
    use_fixture_providers
    load_module
    load_integration_doubles
    printf 'alpha\nbeta\n' >"$MOCK_STATE/up"
    dns_health_run
    grep -qx 'DNS=11.0.0.1#dot.alpha.example.net 11.0.0.2#dot.alpha.example.net 2001:4860::1#dot.alpha.example.net' "$(resolved_dropin)"
    printf 'beta\n' >"$MOCK_STATE/up"
    dns_health_run
    dns_health_run
    grep -q 'dot.alpha.example.net' "$(resolved_dropin)"
    dns_health_run
    grep -qx 'DNS=11.0.1.1#dot.beta.example.net' "$(resolved_dropin)"
    printf 'alpha\nbeta\n' >"$MOCK_STATE/up"
    for _ in 1 2 3 4; do
        dns_health_run
    done
    grep -q 'dot.beta.example.net' "$(resolved_dropin)"
    dns_health_run
    grep -q 'dot.alpha.example.net' "$(resolved_dropin)"
    grep -c 'lock_release primous' "$MOCK_LOG"
}

@test "health: volledige uitval laat de configuratie ongewijzigd en is kritiek" {
    use_fixture_providers
    load_module
    load_integration_doubles
    printf 'alpha\n' >"$MOCK_STATE/up"
    dns_health_run
    cp "$(resolved_dropin)" "$T/before"
    : >"$MOCK_STATE/up"
    dns_health_run
    dns_health_run
    run dns_health_run
    [ "$status" -ne 0 ]
    [[ "$output" == *"volledige uitval"* ]]
    cmp "$(resolved_dropin)" "$T/before"
    grep -q '"outage": true' "$PRIMOUS_TEST_ROOT/var/lib/primous/dns/state.json"
}

@test "testcontext: een systeemcommando buiten de testmap wordt nooit uitgevoerd" {
    load_module
    run -127 dns__sys unbound-control status
    [ "$status" -eq 127 ]
    [[ "$output" == *"geweigerd"* ]]
}
