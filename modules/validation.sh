# shellcheck shell=bash
# modules/validation.sh — definitieve systeemvalidatie: bepaalt validated of failed.
# Eigenaar: #23 (B4). Contract: docs/INTERFACES.md (Validatie en eindstatus).
#
# Wijzigt niets aan het systeem. De beoordeling zit in 'validate', zodat de
# hervalidatie na een herstart (#24, die alleen 'validate' aanroept) dezelfde route
# gebruikt. Invoer:
#   - CHAIN_RECHECK: de actuele hercontrole van iedere eerdere fase van de volledige
#     keten, vlak vóór deze module door de orchestrator bepaald (bootstrap.sh,
#     chain_recheck); modules roepen elkaar nooit rechtstreeks aan;
#   - CHAIN: de keten (alleen lezen), om te bepalen welke fasen verwacht worden;
#   - policy/validation.json: criteria, essentiële diensten, schijfruimtegrenzen,
#     toegestane luisterende poorten en timeouts (voorlopig);
#   - de CIS-uitkomst van #8 en het werkrapport van #11, zodra die er zijn.
# Ontbreekt een fase, module of interface, dan is dat kritiek (fail closed).

# Pad van report.py (#11); alleen in unittests te vervangen door een testdubbel.
_VALIDATION_REPORT_PY=""

mod_validation_describe() { echo "Eindvalidatie: kritieke criteria, diensten, poorten en schijfruimte; bepaalt validated of failed"; }
mod_validation_requires() { :; }

_validation_py() { python3 -I "$PRIMOUS_ROOT/lib/py/validation.py" "$@"; }
_validation_policy() { printf '%s\n' "$PRIMOUS_ROOT/policy/validation.json"; }
_validation_report_py() { printf '%s\n' "${_VALIDATION_REPORT_PY:-$PRIMOUS_ROOT/lib/py/report.py}"; }

# Alleen lezen: een ongeldig beleid stopt de run vóór iedere wijziging.
mod_validation_preflight() {
    _validation_py policy "$(_validation_policy)" >/dev/null || {
        error "Het validatiebeleid $(_validation_policy) is ongeldig."
        return 1
    }
}

# Geen planregels: de eindvalidatie wijzigt niets (--module validation vraagt dus geen
# bevestiging).
mod_validation_plan() { :; }
mod_validation_apply() { :; }

# De fasen van de volledige keten vóór deze module, als ID:TYPE.
_validation_expected() {
    local entry id type modes
    for entry in "${CHAIN[@]}"; do
        read -r id type _ modes <<<"$entry"
        [[ "$id" != "validation" ]] || return 0
        [[ ",$modes," == *",full,"* ]] || continue
        printf '%s:%s\n' "$id" "$type"
    done
}

_validation_mode() {
    case "${PRIMOUS_MODE:-}" in
        full | module | revalidate) printf '%s\n' "$PRIMOUS_MODE" ;;
        *) return 1 ;;
    esac
}

# Legt controles, secties en de status vast in het rapport (#11). Niet-nul als
# report.py iets weigert (fail closed).
_validation_record() {
    local result="$1" mode="$2" outcome="$3" report id severity okfail detail
    report="$(_validation_report_py)"
    while IFS=$'\t' read -r id severity okfail detail; do
        python3 -I "$report" check --module validation --id "$id" --severity "$severity" "--$okfail" "$detail" </dev/null ||
            return 1
    done < <(_validation_py checks "$result")
    wait "$!" || return 1
    _validation_py section "$result" system | python3 -I "$report" section --module system || return 1
    _validation_py section "$result" validation | python3 -I "$report" section --module validation || return 1
    [[ "$mode" == "full" ]] || return 0
    case "$outcome" in
        validated) python3 -I "$report" status validated --reason "eindvalidatie (#23): alle kritieke voorwaarden in orde" ;;
        reboot_pending) python3 -I "$report" status completed --reason "eindvalidatie (#23) in orde; herstartbehoefte bepaalt #24" ;;
        *) python3 -I "$report" status failed --reason "eindvalidatie (#23): kritieke fout(en)" ;;
    esac
}

mod_validation_validate() {
    local mode rc=0 result outcome work entry
    local -a args recheck=()
    step "Eindvalidatie (#23)"
    mode="$(_validation_mode)" || {
        error "Eindvalidatie: onbekende modus '${PRIMOUS_MODE:-}'."
        return 1
    }
    if ! declare -p CHAIN >/dev/null 2>&1; then
        error "Eindvalidatie: de keten (CHAIN) is onbekend; niet te beoordelen."
        return 1
    fi
    args=(evaluate --policy "$(_validation_policy)" --mode "$mode" --run-id "$PRIMOUS_RUN_ID"
    --state-dir "$PRIMOUS_STATE_DIR" --sysroot "$(core_path "")")
    while IFS= read -r entry; do
        args+=(--expect "$entry")
    done < <(_validation_expected)
    # De CIS-uitkomst van deze uitvoering (#8). Bij de hervalidatie hoort die bij de
    # vorige uitvoering; die koppeling levert #24 (rebasepunt), tot dan not_implemented.
    if [[ "$mode" == "full" ]]; then
        args+=(--cis-section "$PRIMOUS_STATE_DIR/cis/$PRIMOUS_RUN_ID/section.json")
    fi
    work="$PRIMOUS_STATE_DIR/runs/$PRIMOUS_RUN_ID/report.json"
    if [[ -f "$(_validation_report_py)" ]]; then
        args+=(--report-work "$work")
    fi
    if declare -p CHAIN_RECHECK >/dev/null 2>&1; then
        recheck=("${CHAIN_RECHECK[@]}")
    fi

    printf '%s\n' "${recheck[@]}" | _validation_py "${args[@]}" || rc=$?
    result="$PRIMOUS_STATE_DIR/runs/$PRIMOUS_RUN_ID/validation.json"
    if [[ $rc -ne 0 && $rc -ne 1 && $rc -ne 10 ]] || [[ ! -f "$result" ]]; then
        error "Eindvalidatie kon niet worden uitgevoerd (exitcode $rc); status failed."
        return 1
    fi
    outcome="$(_validation_py outcome "$result")" || return 1

    if [[ -f "$(_validation_report_py)" && -f "$work" ]]; then
        _validation_record "$result" "$mode" "$outcome" || {
            error "Eindvalidatie: het rapport (#11) weigerde de uitkomst; status failed."
            return 1
        }
    else
        warn "Rapportinterface (#11) ontbreekt: de eindstatus is niet in een rapport vastgelegd (not_implemented)."
    fi

    case "$mode:$rc" in
        full:0)
            if [[ "$outcome" == "reboot_pending" ]]; then
                say "Eindvalidatie: alle kritieke voorwaarden in orde; een herstart is nodig (status bepaalt #24)."
            else
                say "Eindvalidatie: alle kritieke voorwaarden in orde. Gereed voor deployment;" \
                    "een deployscript controleert de kritieke voorwaarden opnieuw (validation.py ready)."
            fi
            ;;
        module:0) say "Hercontrole: geen kritieke fouten (een enkele module geldt nooit als gevalideerde bootstrap)." ;;
        revalidate:0) say "Hervalidatie: alle kritieke voorwaarden in orde." ;;
        *:10)
            # (M23-1) Uitsluitend not_implemented: dezelfde keuze als (M5) van #7. De uitkomst
            # is failed en er volgt geen gereedmelding, maar de run faalt hierdoor niet.
            warn "Uitkomst: failed. Niet gereed voor deployment: kritieke voorwaarden zijn nog niet" \
                "geïmplementeerd (not_implemented; zie M23-1)."
            ;;
        *)
            error "Uitkomst: failed. Kritieke fout(en); niet gereed voor deployment."
            return 1
            ;;
    esac
}
