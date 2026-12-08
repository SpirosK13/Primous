# shellcheck shell=bash
# modules/cis_audit.sh — definitieve CIS-audit en vergelijking met de baseline.
# Inhoudelijke eigenaar: #8. Modulecontract: docs/INTERFACES.md; CIS-contract:
# docs/INTERFACES.md (CIS-audit en auditvergelijking).
#
# Volledige run: fase 'final' na alle Primous-configuratie, daarna de vergelijking per
# regel met de baseline van dezelfde uitvoering. '--audit-only' en '--module cis_audit':
# fase 'diagnostic', zonder vergelijking (er is geen baseline in die uitvoering).

_CIS_AUDIT_VALID=0

mod_cis_audit_describe() { echo "CIS-audit: usg audit $CIS_PROFILE, XCCDF-validatie en vergelijking met de baseline"; }
mod_cis_audit_requires() { echo usg; }
mod_cis_audit_preflight() { cis_policy_check; }

_cis_audit_phase_name() {
    if [[ "$PRIMOUS_MODE" == "full" ]]; then
        echo final
    else
        echo diagnostic
    fi
}

mod_cis_audit_plan() {
    echo "CIS-audit: usg audit $CIS_PROFILE (fase $(_cis_audit_phase_name)); rapport in $PRIMOUS_STATE_DIR/cis/<uitvoering>"
}

mod_cis_audit_apply() {
    local phase
    phase="$(_cis_audit_phase_name)"
    step "CIS-controle (usg audit, fase $phase)"
    cis_audit_phase "$PRIMOUS_RUN_ID" "$phase"
    if [[ "$phase" == "final" ]]; then
        cis_compare "$PRIMOUS_RUN_ID" baseline final
    fi
    cis_section "$PRIMOUS_RUN_ID"
    _CIS_AUDIT_VALID=1
}

# Alleen lezen: slaagt alleen als in deze uitvoering een volledig auditrapport is gelezen.
mod_cis_audit_validate() {
    if [[ $_CIS_AUDIT_VALID -ne 1 ||
        ! -f "$(cis_run_dir "$PRIMOUS_RUN_ID")/$(_cis_audit_phase_name)/summary.json" ]]; then
        error "Er is in deze uitvoering geen volledig CIS-auditrapport gelezen."
        return 1
    fi
}
