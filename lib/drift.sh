# shellcheck shell=bash
# lib/drift.sh — statusbewuste driftdetectie, -correctie en -rapportage over alle modules.
# Eigenaar: issue #12. Contract: docs/INTERFACES.md ("Drift en idempotentie (eigenaar #12)").
#
# De orchestrator (bootstrap.sh, #7) roept deze haken aan; modules leveren per module
# de driftinterface (mod_<id>_drift, mod_<id>_managed_paths, optioneel
# mod_<id>_preserved_paths). Driftcorrectie draait uitsluitend binnen een uitvoering die
# de lock 'primous' van #7 houdt; er is geen permanente driftservice.
#
# Bij 'source' worden alleen functies gedefinieerd; er wordt niets uitgevoerd.

[[ -z "${_PRIMOUS_DRIFT_LOADED:-}" ]] || return 0
_PRIMOUS_DRIFT_LOADED=1

# Modules die nooit een driftinterface mogen hebben: credentials worden alleen op
# verzoek of bij verlopen status gewijzigd (#19, #20), nooit als driftcorrectie.
readonly DRIFT_FORBIDDEN_MODULES=(password luks)
# Modules die de USG-fix uitvoeren; driftbewuste modules moeten daarna komen (B10).
readonly DRIFT_HARDENING_MODULES=(cis)

readonly _DRIFT_CHECK_RE='^[a-z0-9_]{1,64}$'
readonly _DRIFT_PATH_RE='^(/[A-Za-z0-9._@+-]+)+$'
readonly _DRIFT_PATTERN_RE='^(/[A-Za-z0-9._@+-]+)*/[A-Za-z0-9._@+*-]+$'

_DRIFT_RC=0
_DRIFT_FINDINGS=()
_DRIFT_PATHS=()
_DRIFT_BEGUN=0
_DRIFT_PLAN=()
_DRIFT_RECORDS=""
_DRIFT_PREVIOUS=""

_drift_py() { python3 -I "$PRIMOUS_ROOT/lib/py/drift.py" "$@"; }
_drift_dir() { printf '%s/drift\n' "$PRIMOUS_STATE_DIR"; }
_drift_marker() { printf '%s/drift/in-progress\n' "$PRIMOUS_STATE_DIR"; }
_drift_run_dir() { printf '%s/runs/%s\n' "$PRIMOUS_STATE_DIR" "$PRIMOUS_RUN_ID"; }

_drift_in_list() {
    local needle="$1" item
    shift
    for item in "$@"; do
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

# Registratie voor het driftrapport; na drift_run_begin ook direct op schijf, zodat een
# afgebroken uitvoering haar bevindingen nalaat.
_drift_record() {
    local IFS=$'\t'
    _DRIFT_RECORDS+="$*"$'\n'
    if [[ $_DRIFT_BEGUN -eq 1 ]]; then
        printf '%s\n' "$*" >>"$(_drift_run_dir)/drift.tsv"
    fi
}

# drift_capable ID: 0 als de module de driftinterface levert, 1 als ze die niet levert,
# 2 als de interface onvolledig is of verboden (credentialmodule).
drift_capable() {
    local id="$1" has_drift=0 has_paths=0
    declare -F "mod_${id}_drift" >/dev/null && has_drift=1
    declare -F "mod_${id}_managed_paths" >/dev/null && has_paths=1
    if _drift_in_list "$id" "${DRIFT_FORBIDDEN_MODULES[@]}"; then
        if [[ $has_drift -eq 1 || $has_paths -eq 1 ]]; then
            error "Module $id mag geen driftinterface hebben: credentials worden nooit als driftcorrectie gewijzigd (#19, #20)."
            return 2
        fi
        return 1
    fi
    if [[ $has_drift -ne $has_paths ]]; then
        error "Module $id levert een onvolledige driftinterface (mod_${id}_drift en mod_${id}_managed_paths zijn beide verplicht)."
        return 2
    fi
    [[ $has_drift -eq 1 ]]
}

# De lock 'primous' moet door deze uitvoering worden gehouden (#7); anders geen drift.
_drift_require_lock() {
    local holder
    holder="$(lock_holder primous 2>/dev/null)" || holder=""
    [[ -n "${PRIMOUS_RUN_ID:-}" && " $holder " == *" pid=$$ "* && " $holder " == *" run_id=$PRIMOUS_RUN_ID "* ]] && return 0
    error "Driftcorrectie geweigerd: deze uitvoering houdt de lock 'primous' niet (#7)."
    return 1
}

# Voert mod_<id>_<fn> uit in een subshell met errexit en zet _DRIFT_OUT en _DRIFT_FN_RC.
# Bash negeert errexit binnen een conditionele context (if, ||, &&), ook in subshells;
# een mislukte opdracht in de module zou dan onopgemerkt blijven. Daarom eerst een
# controle: werkt errexit hier niet, dan is het resultaat 'niet te bepalen' (fail closed).
_drift_call() {
    local id="$1" fn="$2" probe
    _DRIFT_OUT=""
    _DRIFT_FN_RC=0
    set +e
    probe="$(
        set -e
        false
        echo onveilig
    )"
    set -e
    if [[ -n "$probe" ]]; then
        error "Module $id: mod_${id}_$fn aangeroepen in een conditionele context (errexit werkt niet); geweigerd."
        _DRIFT_FN_RC=2
        return 0
    fi
    set +e
    _DRIFT_OUT="$(
        set -e
        "mod_${id}_$fn"
    )"
    _DRIFT_FN_RC=$?
    set -e
}

# _drift_collect ID: zet _DRIFT_RC (0 geen drift, 1 drift/conflict, 2 niet te bepalen) en
# _DRIFT_FINDINGS (regels 'soort<TAB>controle<TAB>detail'). Uitvoer die niet aan het
# contract voldoet, geldt als niet te bepalen (fail closed).
_drift_collect() {
    local id="$1" line kind check detail rest
    _DRIFT_FINDINGS=()
    _drift_call "$id" drift
    _DRIFT_RC=$_DRIFT_FN_RC
    if [[ $_DRIFT_RC -ne 0 && $_DRIFT_RC -ne 1 ]]; then
        _DRIFT_RC=2
        return 0
    fi
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        IFS=$'\t' read -r kind check detail rest <<<"$line"
        if [[ "$kind" != drift && "$kind" != conflict ]] || [[ ! "$check" =~ $_DRIFT_CHECK_RE ]] ||
            [[ -n "${rest:-}" || ${#detail} -gt 500 || "$detail" == *[[:cntrl:]]* ]]; then
            error "Module $id: ongeldige driftregel; drift is niet te bepalen."
            _DRIFT_RC=2
            _DRIFT_FINDINGS=()
            return 0
        fi
        _DRIFT_FINDINGS+=("$kind"$'\t'"$check"$'\t'"$detail")
    done <<<"$_DRIFT_OUT"
    if [[ $_DRIFT_RC -eq 0 && ${#_DRIFT_FINDINGS[@]} -gt 0 ]] ||
        [[ $_DRIFT_RC -eq 1 && ${#_DRIFT_FINDINGS[@]} -eq 0 ]]; then
        error "Module $id: exitcode en driftregels zijn tegenstrijdig; drift is niet te bepalen."
        _DRIFT_RC=2
        _DRIFT_FINDINGS=()
    fi
}

_drift_has_conflict() {
    local f
    for f in "${_DRIFT_FINDINGS[@]}"; do
        [[ "$f" == conflict$'\t'* ]] && return 0
    done
    return 1
}

# _drift_paths ID FN REGEX: zet _DRIFT_PATHS uit mod_<id>_<fn> (één logisch pad per regel).
_drift_paths() {
    local id="$1" fn="$2" re="$3" line
    _DRIFT_PATHS=()
    _drift_call "$id" "$fn"
    if [[ $_DRIFT_FN_RC -ne 0 ]]; then
        error "Module $id: mod_${id}_$fn is mislukt."
        return 1
    fi
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        if [[ ! "$line" =~ $re || "$line" == */./* || "$line" == */../* || "$line" == */. || "$line" == */.. ]]; then
            error "Module $id: ongeldig pad in mod_${id}_$fn."
            return 1
        fi
        _DRIFT_PATHS+=("$line")
    done <<<"$_DRIFT_OUT"
}

_drift_managed() { _drift_paths "$1" managed_paths "$_DRIFT_PATH_RE"; }

_drift_preserved() {
    _DRIFT_PATHS=()
    declare -F "mod_${1}_preserved_paths" >/dev/null || return 0
    _drift_paths "$1" preserved_paths "$_DRIFT_PATTERN_RE"
}

# Beheerde en behouden paden mogen elkaar niet overlappen (contractfout).
_drift_check_overlap() {
    local id="$1" m p
    local -a managed preserved
    # Buiten een conditionele context aanroepen (zie _drift_call); een fout stopt de run.
    _drift_managed "$id"
    managed=("${_DRIFT_PATHS[@]}")
    _drift_preserved "$id"
    preserved=("${_DRIFT_PATHS[@]}")
    for m in "${managed[@]}"; do
        for p in "${preserved[@]}"; do
            # shellcheck disable=SC2053 # p is bewust een patroon
            if [[ "$m" == $p ]]; then
                error "Module $id: beheerd pad $m valt onder de behouden uitbreidingen ($p)."
                return 1
            fi
        done
    done
}

_drift_snapshot() {
    [[ $# -gt 0 ]] || return 0
    _drift_py snapshot "$(core_path "")" "$@"
}

# Toestand van een eerdere uitvoering volgens #10: none, restored, restore_failed of
# unknown (herstel van #10 nog niet geïntegreerd of niet leesbaar).
_drift_backup_status() {
    local run_id="$1" status="" py="$PRIMOUS_ROOT/lib/py/backup.py"
    if declare -F backup_run_status >/dev/null; then
        status="$(backup_run_status "$run_id" 2>/dev/null)" || true
    elif [[ -f "$py" && ! -L "$py" ]]; then
        status="$(python3 -I "$py" status --run-id "$run_id" 2>/dev/null)" || true
    fi
    case "$status" in
        none | restored | restore_failed) printf '%s\n' "$status" ;;
        *) printf 'unknown\n' ;;
    esac
}

# Herstart na een gedeeltelijke of mislukte uitvoering: alleen lezen.
_drift_previous_run() {
    local marker line prev_id prev_mode prev_start status
    marker="$(_drift_marker)"
    _DRIFT_PREVIOUS=""
    [[ -e "$marker" || -L "$marker" ]] || return 0
    if ! line="$(_drift_py marker-read "$marker")"; then
        warn "Herstart: de markering van een eerdere uitvoering is ongeldig; die uitvoering wordt als onvolledig behandeld."
        _DRIFT_PREVIOUS=$'-\tinvalid'
        return 0
    fi
    [[ -n "$line" ]] || return 0
    IFS=$'\t' read -r prev_id prev_mode prev_start <<<"$line"
    status="$(_drift_backup_status "$prev_id")"
    _DRIFT_PREVIOUS="$prev_id"$'\t'"$status"
    warn "Herstart: uitvoering $prev_id ($prev_mode, gestart $prev_start) is niet volledig afgerond (herstelstatus volgens #10: $status)."
    case "$status" in
        restore_failed)
            if [[ "$PRIMOUS_MODE" != full ]]; then
                error "Na een onvolledig herstel kan alleen een volledige uitvoering een consistente toestand herstellen; voer bootstrap.sh zonder --module uit (zie het herstel van #10)."
                return 1
            fi
            warn "Herstel van uitvoering $prev_id was onvolledig; deze volledige uitvoering past alle beheerde configuraties opnieuw toe. Onderdelen buiten de beheerde scope moeten handmatig worden hersteld (zie het herstel van #10)."
            ;;
        unknown)
            warn "Herstelstatus onbekend (herstel van #10 niet geïntegreerd); de driftcontrole bepaalt per module de toestand opnieuw."
            ;;
        *)
            warn "De driftcontrole bepaalt per module de toestand opnieuw en corrigeert alleen binnen de beheerde scope."
            ;;
    esac
}

# drift_preflight ID...: alleen lezen. Controleert het contract, de ketenvolgorde, een
# eerdere onvolledige uitvoering en onverenigbare uitbreidingen; maakt het driftoverzicht.
# Niet-nul: de run stopt vóór iedere wijziging.
drift_preflight() {
    local id rc seen_capable="" n
    _DRIFT_PLAN=()
    _drift_previous_run
    for id in "$@"; do
        declare -F "mod_${id}_apply" >/dev/null || continue
        rc=0
        drift_capable "$id" || rc=$?
        [[ $rc -ne 2 ]] || return 1
        if _drift_in_list "$id" "${DRIFT_HARDENING_MODULES[@]}" && [[ -n "$seen_capable" ]]; then
            error "Ketenvolgorde: $id (USG-fix) staat na de driftbewuste module $seen_capable; geen USG-fix na de definitieve configuratie (B10)."
            return 1
        fi
        [[ $rc -eq 0 ]] || continue
        seen_capable="${seen_capable:-$id}"
        _drift_check_overlap "$id"
        _drift_collect "$id"
        case $_DRIFT_RC in
            0) _DRIFT_PLAN+=("Drift ($id): geen afwijkingen; geen correctie nodig") ;;
            1)
                if _drift_has_conflict; then
                    error "Module $id: onverenigbare regels gevonden; deze worden nooit automatisch verwijderd:"
                    printf '%s\n' "${_DRIFT_FINDINGS[@]}" | awk -F'\t' '$1 == "conflict" { print "  " $2 ": " $3 }' >&2
                    return 1
                fi
                n=${#_DRIFT_FINDINGS[@]}
                _DRIFT_PLAN+=("Drift ($id): $n afwijking(en) worden gecorrigeerd binnen de beheerde scope")
                ;;
            *) _DRIFT_PLAN+=("Drift ($id): nu niet te bepalen; opnieuw beoordeeld bij de module") ;;
        esac
    done
}

# drift_plan: regels voor het bevestigingsoverzicht (vooraf, vóór de USG-fix).
drift_plan() {
    [[ ${#_DRIFT_PLAN[@]} -gt 0 ]] || return 0
    printf '%s\n' "${_DRIFT_PLAN[@]}"
}

# drift_run_begin: markeert de uitvoering als bezig (herstart na een fout herkenbaar).
drift_run_begin() {
    _drift_require_lock || return 1
    (umask 077 && mkdir -p -- "$(_drift_dir)" "$(_drift_run_dir)")
    _drift_py marker-write "$(_drift_marker)" "$PRIMOUS_RUN_ID" "$PRIMOUS_MODE"
    (umask 077 && : >"$(_drift_run_dir)/drift.tsv")
    _DRIFT_RECORDS=""
    _DRIFT_BEGUN=1
    if [[ -n "$_DRIFT_PREVIOUS" ]]; then
        _drift_record P "$_DRIFT_PREVIOUS"
    fi
}

# drift_run_module ID: apply en validate van één module, statusbewust.
#   geen driftinterface  apply + validate (de module is zelf idempotent)
#   geen drift           apply overgeslagen (niets herschreven, geen herstart), validate
#   drift                apply binnen de beheerde scope, scopecontrole (#10), behouden
#                        uitbreidingen ongewijzigd, opnieuw drift (moet 0 zijn), validate
#   conflict/onbepaald   kritiek: de run stopt (exitcode 1), herstel via #10
drift_run_module() {
    local id="$1" rc f before after reg
    local -a managed preserved registered
    _drift_require_lock || die "Module $id niet uitgevoerd."
    rc=0
    drift_capable "$id" || rc=$?
    [[ $rc -ne 2 ]] || die "Module $id: driftinterface ongeldig."
    if [[ $rc -eq 1 ]]; then
        "mod_${id}_apply"
        "mod_${id}_validate"
        _drift_record M "$id" unsupported applied n/a
        return 0
    fi

    _drift_collect "$id"
    for f in "${_DRIFT_FINDINGS[@]}"; do
        _drift_record F "$id" "$f"
    done
    case $_DRIFT_RC in
        0)
            say "Drift ($id): geen afwijkingen; correctie overgeslagen."
            "mod_${id}_validate"
            _drift_record M "$id" none skipped none
            return 0
            ;;
        2)
            _drift_record M "$id" unknown failed unknown
            die "Drift ($id): de toestand is niet te bepalen; er is niets gecorrigeerd."
            ;;
    esac
    if _drift_has_conflict; then
        _drift_record M "$id" drift failed drift
        die "Drift ($id): onverenigbare regels; die worden nooit automatisch verwijderd. Los ze handmatig op."
    fi
    say "Drift ($id): ${#_DRIFT_FINDINGS[@]} afwijking(en), correctie binnen de beheerde scope:"
    printf '%s\n' "${_DRIFT_FINDINGS[@]}" | awk -F'\t' '{ print "  " $2 ": " $3 }'

    _drift_managed "$id"
    managed=("${_DRIFT_PATHS[@]}")
    _drift_preserved "$id"
    preserved=("${_DRIFT_PATHS[@]}")
    before="$(_drift_snapshot "${preserved[@]}")"

    "mod_${id}_apply"

    # Alleen binnen de beheerde scope: iedere back-upregistratie (#10) moet een beheerd pad zijn.
    if ! declare -F backup_registered_paths >/dev/null; then
        _drift_record M "$id" drift failed unknown
        die "Drift ($id): scopecontrole niet mogelijk (backup_registered_paths van #10 ontbreekt; not_implemented)."
    fi
    mapfile -t registered < <(backup_registered_paths "$id")
    for reg in "${registered[@]}"; do
        [[ -n "$reg" ]] || continue
        if ! _drift_in_list "$reg" "${managed[@]}"; then
            _drift_record M "$id" drift failed unknown
            die "Drift ($id): $reg is gewijzigd maar valt buiten de beheerde scope."
        fi
    done
    after="$(_drift_snapshot "${preserved[@]}")"
    if [[ "$before" != "$after" ]]; then
        _drift_record M "$id" drift failed unknown
        die "Drift ($id): een behouden deploymentuitbreiding is gewijzigd; dat is nooit toegestaan."
    fi

    _drift_collect "$id"
    if [[ $_DRIFT_RC -ne 0 ]]; then
        _drift_record M "$id" drift failed "$([[ $_DRIFT_RC -eq 1 ]] && echo drift || echo unknown)"
        die "Drift ($id): na de correctie is de gewenste toestand niet bereikt."
    fi
    "mod_${id}_validate"
    _drift_record M "$id" drift corrected none
}

# drift_run_end: rapport schrijven en de markering verwijderen (alleen na succes).
drift_run_end() {
    local corrected="" clean="" other=""
    [[ $_DRIFT_BEGUN -eq 1 ]] || return 0
    _drift_py render "$(_drift_run_dir)/drift.tsv" "$(_drift_run_dir)/drift.json"
    _drift_py marker-clear "$(_drift_marker)" "$PRIMOUS_RUN_ID"
    _DRIFT_BEGUN=0
    corrected="$(awk -F'\t' '$1 == "M" && $4 == "corrected" { printf "%s%s", sep, $2; sep = " " }' <<<"$_DRIFT_RECORDS")"
    clean="$(awk -F'\t' '$1 == "M" && $4 == "skipped" { printf "%s%s", sep, $2; sep = " " }' <<<"$_DRIFT_RECORDS")"
    other="$(awk -F'\t' '$1 == "M" && $3 == "unsupported" { printf "%s%s", sep, $2; sep = " " }' <<<"$_DRIFT_RECORDS")"
    say "Drift: gecorrigeerd: ${corrected:-geen}; zonder drift: ${clean:-geen}; zonder driftinterface: ${other:-geen}"
}
