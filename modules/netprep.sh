# shellcheck shell=bash
# modules/netprep.sh — module "netprep" (issue #18, B5): de fase "minimale veilige
# netwerkvoorbereiding" uit de keten van #7. Alleen functies; `source` heeft geen
# bijwerkingen. Het werk staat in lib/secure_init.sh en lib/nts.sh; zie docs/NTS.md.
#
# De initiële modi van DNS (#17) en pakketvertrouwen (#21) worden via hun
# bibliotheekinterfaces gebruikt (lib/dns.sh, lib van #21), niet via hun modules.

mod_netprep__load() {
    if ! declare -F nts_chrony_apply >/dev/null; then
        # shellcheck source=lib/nts.sh
        source "$PRIMOUS_ROOT/lib/nts.sh"
    fi
    if ! declare -F secure_init_run >/dev/null; then
        # shellcheck source=lib/secure_init.sh
        source "$PRIMOUS_ROOT/lib/secure_init.sh"
    fi
}

mod_netprep_describe() {
    printf '%s\n' "Minimale veilige netwerkvoorbereiding: klok, DNS, pakketvertrouwen en NTS (B5, #18)"
}

mod_netprep_requires() {
    return 0
}

mod_netprep_preflight() {
    mod_netprep__load || return 1
    nts__py check-providers
}

mod_netprep_plan() {
    mod_netprep__load || return 1
    printf '%s\n' "Netwerkvoorbereiding: klok controleren; zonder betrouwbare klok stopt --yes, interactief alleen gecontroleerde handmatige correctie"
    printf '%s\n' "Netwerkvoorbereiding: DNS alleen via DoT met DNSSEC, pakketbronnen alleen via HTTPS met handtekening, tijd alleen via NTS"
    printf '%s\n' "Netwerkvoorbereiding: nooit onversleutelde DNS, NTP zonder NTS of versoepelde certificaatvalidatie"
}

mod_netprep_apply() {
    mod_netprep__load || return 1
    secure_init_run
}

mod_netprep_validate() {
    mod_netprep__load || return 1
    local rc=0 fn
    for fn in dns_initial_validate apt_initial_validate; do
        if ! declare -F "$fn" >/dev/null; then
            nts__check critical "netprep.$fn" fail "not_implemented: interface $fn ontbreekt (#17/#21)"
            rc=1
        elif ! "$fn"; then
            rc=1
        fi
    done
    nts_validate || rc=1
    return "$rc"
}
