# shellcheck shell=bash
# modules/cis.sh — CIS Level 1 Workstation-hardening met 'usg fix', zonder tailoring.
# Inhoudelijke eigenaar: #8 (CIS-hardening, baseline- en eindaudit, vergelijking).
# Verplaatst uit bootstrap.sh zonder gedragswijziging. Modulecontract: docs/INTERFACES.md.
#
# De audit staat in modules/cis_audit.sh, later in de keten (na de firewall), zoals in
# de huidige uitvoering.

mod_cis_describe() { echo "CIS Level 1 Workstation-hardening: usg fix $CIS_PROFILE (zonder tailoring)"; }
mod_cis_requires() { echo usg; }
mod_cis_preflight() { :; }

mod_cis_plan() {
    echo "CIS: 'usg fix $CIS_PROFILE' wijzigt systeembrede instellingen"
    echo "     (o.a. firewall, SSH, wachtwoordbeleid, auditd, kernelparameters)."
    echo "     Er is geen automatische 'ongedaan maken'. Maak eerst een back-up of snapshot."
}

mod_cis_apply() {
    step "CIS Level 1 Workstation (usg fix)"
    echo "Hardening toepassen (usg fix)"
    usg fix "$CIS_PROFILE"
    core_reboot_reason "CIS-hardening (usg fix)"
}

# Alleen lezen. De inhoudelijke controle van de hardening is de CIS-audit
# (modules/cis_audit.sh); de vergelijking baseline/eind is eigendom van #8.
mod_cis_validate() {
    command -v usg >/dev/null 2>&1 || {
        error "usg ontbreekt."
        return 1
    }
}
