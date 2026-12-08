# shellcheck shell=bash
# modules/cis.sh — CIS Level 1 Workstation-hardening met 'usg fix', zonder tailoring.
# Inhoudelijke eigenaar: #8 (CIS-hardening, baseline- en eindaudit, vergelijking).
# Modulecontract: docs/INTERFACES.md; CIS-contract: docs/INTERFACES.md (CIS-audit).
#
# De exitcode van 'usg fix' zegt niets over de afzonderlijke remediaties (USG negeert de
# exitcode van het fixscript). Een mislukte fix wordt daarom vastgesteld met de exitcode
# van usg zelf (fout in USG/OpenSCAP) én met de baseline-audit direct daarna
# (modules/cis_baseline.sh): een onvolledige baseline stopt de uitvoering.

mod_cis_describe() { echo "CIS Level 1 Workstation-hardening: usg fix $CIS_PROFILE (zonder tailoring)"; }
mod_cis_requires() { echo usg; }
mod_cis_preflight() { cis_policy_check; }

mod_cis_plan() {
    echo "CIS: 'usg fix $CIS_PROFILE' wijzigt systeembrede instellingen"
    echo "     (o.a. firewall, SSH, wachtwoordbeleid, auditd, kernelparameters)."
    echo "     Er is geen automatische 'ongedaan maken'. Maak eerst een back-up of snapshot."
}

mod_cis_apply() {
    local rc=0
    step "CIS Level 1 Workstation (usg fix)"
    echo "Hardening toepassen (usg fix $CIS_PROFILE, zonder tailoring)"
    usg fix "$CIS_PROFILE" || rc=$?
    if [[ $rc -ne 0 ]]; then
        die "usg fix gaf exitcode $rc: de hardening is mislukt; de uitvoering stopt (geen tweede fix)."
    fi
    core_reboot_reason "CIS-hardening (usg fix)"
}

# Alleen lezen. De inhoudelijke controle van de hardening is de baseline-audit
# (modules/cis_baseline.sh) direct na deze stap.
mod_cis_validate() {
    command -v usg >/dev/null 2>&1 || {
        error "usg ontbreekt."
        return 1
    }
}
