# shellcheck shell=bash
# modules/usg.sh — Ubuntu Security Guide inschakelen en installeren of bijwerken.
# Inhoudelijke eigenaar: #8 (CIS-hardening). Verplaatst uit bootstrap.sh zonder
# gedragswijziging. Modulecontract: docs/INTERFACES.md.

mod_usg_describe() { echo "USG: Pro-dienst usg inschakelen en pakket usg installeren of bijwerken"; }
mod_usg_requires() { echo pro; }
mod_usg_preflight() { :; }

mod_usg_plan() {
    echo "USG: dienst inschakelen (indien nodig) en pakket usg installeren of bijwerken"
}

mod_usg_apply() {
    step "Ubuntu Security Guide (USG)"
    if [[ "$(pro_service_status usg)" != "enabled" ]]; then
        echo "USG-dienst inschakelen (pro enable usg)"
        pro enable usg --assume-yes
    fi

    echo "USG installeren of bijwerken"
    apt-get "${PRIMOUS_APT_OPTS[@]}" install usg
}

mod_usg_validate() {
    if [[ "$(pro_service_status usg)" != "enabled" ]] || ! command -v usg >/dev/null 2>&1; then
        error "USG is niet ingeschakeld of niet geïnstalleerd."
        return 1
    fi
}
