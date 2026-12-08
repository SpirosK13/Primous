# shellcheck shell=bash
# Testdubbel (alleen voor tests/drift.bats): een configuratiemodule met de driftinterface
# van #12. tests/drift.bats installeert dit bestand in een kopie van de repository als
# modules/<id>.sh en vervangt daarbij 'fxmod' door het module-ID. Het beheert één bestand
# en leest de deploymentuitbreidingen van #9 alleen (nooit wijzigen).
#
# Gedrag via bestanden in $MOCK_STATE:
#   apply_fail          apply mislukt (gedeeltelijke uitvoering)
#   apply_noop          apply corrigeert niets
#   apply_outside       apply registreert een pad buiten de beheerde scope (#10)
#   apply_touch_deploy  apply wijzigt een deploymentuitbreiding
#   drift_unknown       drift is niet te bepalen (exitcode 2)
#   drift_badline       drift geeft een regel die niet aan het contract voldoet
#   drift_errexit       een opdracht in drift mislukt halverwege
#   no_backup_registry  #10 levert backup_registered_paths niet
#   backup_status       inhoud = herstelstatus volgens #10 (backup_run_status)
# Iedere aanroep van drift en apply wordt in $MOCK_LOG vastgelegd.

_fxmod_rel=/etc/primous-fixture/fxmod.conf
_fxmod_file() { core_path "$_fxmod_rel"; }
_fxmod_want() { printf 'beheerd=1\nwaarde=gewenst\n'; }

mod_fxmod_describe() { echo "Testdubbel met driftinterface"; }
mod_fxmod_requires() { echo preflight; }
mod_fxmod_preflight() { :; }
mod_fxmod_plan() { echo "Testdubbel fxmod: beheerd bestand $_fxmod_rel"; }

mod_fxmod_apply() {
    local file dir deploy
    printf 'apply fxmod\n' >>"$MOCK_LOG"
    file="$(_fxmod_file)"
    dir="$(dirname "$file")"
    : >"$MOCK_STATE/registered-fxmod"
    [[ ! -f "$MOCK_STATE/apply_fail" ]] || return 1
    printf '%s\n' "$_fxmod_rel" >>"$MOCK_STATE/registered-fxmod"
    if [[ -f "$MOCK_STATE/apply_outside" ]]; then
        printf '/etc/buiten-scope.conf\n' >>"$MOCK_STATE/registered-fxmod"
    fi
    if [[ -f "$MOCK_STATE/apply_touch_deploy" ]]; then
        for deploy in "$(core_path /etc/primous/network.d)"/deploy_*.json; do
            printf ' ' >>"$deploy"
        done
    fi
    [[ ! -f "$MOCK_STATE/apply_noop" ]] || return 0
    mkdir -p "$dir"
    _fxmod_want >"$file"
}

mod_fxmod_validate() {
    [[ "$(cat "$(_fxmod_file)")" == "$(_fxmod_want)" ]]
}

mod_fxmod_drift() {
    local file deploy rc=0
    file="$(_fxmod_file)"
    printf 'drift fxmod\n' >>"$MOCK_LOG"
    [[ ! -f "$MOCK_STATE/drift_unknown" ]] || return 2
    if [[ -f "$MOCK_STATE/drift_badline" ]]; then
        printf 'afwijking zonder tabs\n'
        return 1
    fi
    if [[ -f "$MOCK_STATE/drift_errexit" ]]; then
        false
        return 0
    fi
    for deploy in "$(core_path /etc/primous/network.d)"/deploy_*.json; do
        [[ -f "$deploy" ]] || continue
        if grep -q onverenigbaar "$deploy"; then
            printf 'conflict\tdeploy_rule\t%s is onverenigbaar met het basisbeleid\n' "${deploy##*/}"
            rc=1
        fi
    done
    if [[ ! -f "$file" ]]; then
        printf 'drift\tmanaged_file\t%s ontbreekt\n' "$_fxmod_rel"
        rc=1
    elif [[ "$(cat "$file")" != "$(_fxmod_want)" ]]; then
        printf 'drift\tmanaged_file\t%s wijkt af van de gewenste toestand\n' "$_fxmod_rel"
        rc=1
    fi
    return "$rc"
}

mod_fxmod_managed_paths() { printf '%s\n' "$_fxmod_rel"; }
mod_fxmod_preserved_paths() { printf '/etc/primous/network.d/deploy_*.json\n'; }

# Testdubbels van de interfaces van #10 (back-upregistraties en herstelstatus).
if [[ ! -f "${MOCK_STATE:-/nonexistent}/no_backup_registry" ]]; then
    backup_registered_paths() {
        [[ ! -f "$MOCK_STATE/registered-$1" ]] || cat "$MOCK_STATE/registered-$1"
    }
fi
backup_run_status() {
    if [[ -f "$MOCK_STATE/backup_status" ]]; then
        cat "$MOCK_STATE/backup_status"
    else
        echo none
    fi
}
