# shellcheck shell=bash
# modules/dns.sh — module "dns" (issue #17, B6) volgens het modulecontract van
# docs/INTERFACES.md. Alleen functies; `source` heeft geen bijwerkingen. Het werk staat in
# lib/dns.sh en lib/py/dns_policy.py; zie docs/DNS.md.
#
# Status: voorbereidend. De definitieve modus wacht op de resolverkeuze (M-DNS1) en op de
# integratie met #7, #10, #11 en #14; tot dan melden apply en validate not_implemented.

mod_dns__load() {
    if ! declare -F dns_initial_apply >/dev/null; then
        # shellcheck source=lib/dns.sh
        source "$PRIMOUS_ROOT/lib/dns.sh"
    fi
}

mod_dns_describe() {
    printf '%s\n' "Beveiligde DNS: DoT met certificaatvalidatie, lokale DNSSEC-validatie en prioriteitsfailover (#17)"
}

mod_dns_requires() {
    # (A) De initiele DNS-modus draait in de veilige initialisatie van #18; de definitieve
    # modus volgt de runtimevolgorde van #7. Module-ID's voor afhankelijkheden zijn nog niet
    # vastgesteld door #7; daarom hier geen.
    return 0
}

mod_dns_preflight() {
    mod_dns__load || return 1
    local rc=0 cmd
    dns__py check-providers || rc=1
    dns__py check-network-policy "$PRIMOUS_ROOT/policy/network/dns.json" || rc=1
    for cmd in resolvectl systemctl; do
        if [[ -z "${PRIMOUS_TEST_ROOT:-}" ]] && ! command -v "$cmd" >/dev/null; then
            dns__log ERROR "vereist commando ontbreekt: $cmd"
            rc=1
        fi
    done
    local resolv
    resolv="$(dns__path /etc/resolv.conf)"
    if [[ ! -L "$resolv" || "$(realpath -m -- "$resolv")" != *"/systemd/resolve/stub-resolv.conf" ]]; then
        dns__log ERROR "resolv.conf verwijst niet naar de stub van systemd-resolved; Primous overschrijft resolv.conf niet"
        rc=1
    fi
    return "$rc"
}

mod_dns_plan() {
    mod_dns__load || return 1
    local definitive
    definitive="$(dns__py resolver definitive)" || return 1
    printf '%s\n' "DNS: alleen DoT (TCP 853) met certificaat- en naamcontrole; lokale DNSSEC-validatie; geen fallback"
    printf '%s\n' "DNS: per-link DNS (DHCP/RDNSS) geneutraliseerd; LLMNR en mDNS uit; resolv.conf blijft ongewijzigd"
    printf '%s\n' "DNS: definitieve resolver: ${definitive} (beslispunt M-DNS1)"
    printf '%s\n' "DNS: health-timer primous-dns-health (limits/timeouts; standaard 60 s, failover na 3 en failback na 5 checks)"
}

mod_dns_apply() {
    mod_dns__load || return 1
    local definitive
    definitive="$(dns__py resolver definitive)" || return 1
    case "$definitive" in
        systemd-resolved)
            dns_initial_apply || return 1
            dns__check critical dns.health_timer fail "not_implemented: installatie van primous-dns-health (installatiepad, #7)"
            return 1
            ;;
        unbound)
            dns__check critical dns.definitive fail "not_implemented: Unbound-installatie via vertrouwde pakketroute (#21)"
            return 1
            ;;
        *)
            dns__check critical dns.definitive fail "not_implemented: definitieve resolverkeuze open (M-DNS1)"
            return 1
            ;;
    esac
}

mod_dns_validate() {
    mod_dns__load || return 1
    local rc=0
    dns_initial_validate || rc=1
    if [[ "$(dns__py resolver definitive)" == undecided ]]; then
        dns__check critical dns.definitive fail "not_implemented: definitieve resolverkeuze open (M-DNS1)"
        rc=1
    fi
    if dns__sys systemctl is-active --quiet primous-dns-health.timer; then
        dns__check critical dns.health_timer ok "primous-dns-health.timer actief"
    else
        dns__check critical dns.health_timer fail "primous-dns-health.timer niet actief"
        rc=1
    fi
    return "$rc"
}
