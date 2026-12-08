# shellcheck shell=bash
# modules/cis_baseline.sh — CIS-baseline-audit direct na de hardening (usg fix).
# Inhoudelijke eigenaar: #8. Modulecontract: docs/INTERFACES.md; CIS-contract:
# docs/INTERFACES.md (CIS-audit en auditvergelijking).
#
# De baseline wordt afzonderlijk bewaard (fase 'baseline') en is het vergelijkingspunt
# voor de eindaudit (modules/cis_audit.sh). Een ontbrekende, ongeldige of onvolledige
# baseline geldt als mislukte hardening en stopt de uitvoering.

_CIS_BASELINE_VALID=0

mod_cis_baseline_describe() { echo "CIS-baseline-audit: usg audit $CIS_PROFILE direct na usg fix, afzonderlijk bewaard"; }
mod_cis_baseline_requires() { echo cis; }
mod_cis_baseline_preflight() { cis_policy_check; }

mod_cis_baseline_plan() {
    echo "CIS-baseline: usg audit $CIS_PROFILE direct na de hardening; rapport in $PRIMOUS_STATE_DIR/cis/<uitvoering>/baseline"
}

mod_cis_baseline_apply() {
    step "CIS-baseline-audit (usg audit)"
    cis_audit_phase "$PRIMOUS_RUN_ID" baseline
    _CIS_BASELINE_VALID=1
}

# Alleen lezen: slaagt alleen als in deze uitvoering een volledige baseline is gelezen.
mod_cis_baseline_validate() {
    if [[ $_CIS_BASELINE_VALID -ne 1 || ! -f "$(cis_run_dir "$PRIMOUS_RUN_ID")/baseline/summary.json" ]]; then
        error "Er is in deze uitvoering geen volledige CIS-baseline-audit."
        return 1
    fi
}
