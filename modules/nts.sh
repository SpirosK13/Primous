# shellcheck shell=bash
# modules/nts.sh — module "nts" (issue #18, B5) volgens het modulecontract van
# docs/INTERFACES.md. Alleen functies; `source` heeft geen bijwerkingen. Het werk staat in
# lib/nts.sh, lib/secure_init.sh en lib/py/nts_policy.py; zie docs/NTS.md.
#
# Deze module is de definitieve NTS-configuratie (runtimestap "Definitieve beveiligde NTS",
# na de CIS-baseline). De veilige initialisatie (B5) is geen module maar wordt door de
# orchestrator (#7) aangeroepen via secure_init_run.

mod_nts__load() {
    if ! declare -F nts_chrony_apply >/dev/null; then
        # shellcheck source=lib/nts.sh
        source "$PRIMOUS_ROOT/lib/nts.sh"
    fi
}

mod_nts_describe() {
    printf '%s\n' "Tijdsynchronisatie uitsluitend via NTS (chrony) met klokvertrouwen (#18)"
}

mod_nts_requires() {
    # (A) Module-ID's van de keten zijn nog niet vastgesteld door #7; de volgorde (na de
    # CIS-baseline en na DNS) ligt in de orchestrator.
    return 0
}

mod_nts_preflight() {
    mod_nts__load || return 1
    local rc=0
    nts__py check-providers || rc=1
    nts__py check-network-policy "$PRIMOUS_ROOT/policy/network/nts.json" || rc=1
    if [[ -z "${PRIMOUS_TEST_ROOT:-}" ]] && ! command -v systemctl >/dev/null; then
        nts__log ERROR "vereist commando ontbreekt: systemctl"
        rc=1
    fi
    return "$rc"
}

mod_nts_plan() {
    mod_nts__load || return 1
    printf '%s\n' "NTS: chrony uitsluitend met NTS-bronnen van goedgekeurde providers (TimeNL, Netnod, PTB); geen NTP zonder NTS"
    printf '%s\n' "NTS: minimaal drie geauthenticeerde bronnen (minsources); certificaatvalidatie blijft altijd aan"
    printf '%s\n' "NTS: systemd-timesyncd wordt uitgeschakeld (USG schakelt het bij iedere fix weer in; bewuste CIS-afwijking, #8)"
    printf '%s\n' "NTS: geen onbetrouwbare systeemtijd naar de hardwareklok"
}

mod_nts_apply() {
    mod_nts__load || return 1
    if ! nts__sys chronyd --version >/dev/null 2>&1; then
        nts__check critical nts.chrony_installed fail "not_implemented: chrony ontbreekt (mogelijk verwijderd door de USG-fix); herinstallatie via de vertrouwde pakketroute (#21)"
        return 1
    fi
    nts_chrony_apply || return 1
    nts_wait_sync >/dev/null || return 1
}

mod_nts_validate() {
    mod_nts__load || return 1
    nts_validate
}
