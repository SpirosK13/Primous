# shellcheck shell=bash
# lib/backup.sh — configuratieback-ups, atomair schrijven en herstel (issue #10).
#
# Contract: docs/INTERFACES.md, sectie "Back-up, atomair schrijven en herstel".
# Alleen functies; 'source' heeft geen bijwerkingen. Het eigenlijke werk doet
# lib/py/backup.py (python3 -I, alleen standaardbibliotheek), dat ook de offline
# herstel-CLI is.
#
# Vereist: PRIMOUS_RUN_ID (gezet door de orchestrator, #7). Opslag:
# /var/lib/primous/backups/<run-id>/ (0700); alleen PRIMOUS_TEST_ROOT verplaatst die.
#
#   backup_register MODULE PAD...      back-up vóór een wijziging (idempotent per module/pad)
#   backup_register_nft MODULE         back-up van de actieve nftables-ruleset
#   atomic_write PAD MODUS EIGENAAR [VALIDATIECOMMANDO...]
#                                      stdin -> tijdelijk bestand -> validatie -> rename
#   backup_restore MODULE              herstel van één module (omgekeerde volgorde)
#   backup_restore_all                 herstel van alles uit deze uitvoering
#   rollback_arm SECONDEN MODULE       tijdgestuurd herstel (systemd-timer), los van deze sessie
#   rollback_disarm                    tijdgestuurd herstel uitschakelen na geslaagde verificatie
#   backup_recovery_status             none | restored | restore_failed; 0 alleen bij none (#23)
#   backup_recovery_json               herstelresultaten als JSON-array (rapport, #11)
#   backup_prune [AANTAL]              bewaarbeleid (standaard: laatste 10 uitvoeringen)

# Meldingen via de logfuncties van #11 (lib/log.sh). TERUGVAL TOT INTEGRATIE MET #11:
# zolang lib/log.sh niet geladen is, gaat een melding in het contractformaat naar
# stderr. Geen eigen logbestand; deze terugval verdwijnt bij de rebase op #11.
_backup_log() {
    local level="$1" msg="$2"
    if declare -F log_info >/dev/null; then
        case "$level" in
        INFO) log_info "$msg" ;;
        WARN) log_warn "$msg" ;;
        *) log_error "$msg" ;;
        esac
        return 0
    fi
    printf '%s %s [backup] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$msg" >&2
}

_backup_py_path() {
    printf '%s/py/backup.py' "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
}

# Voert lib/py/backup.py uit in machinemodus: meldingen gaan naar de log,
# DATA-regels naar stdout. Geeft de exitcode van het programma terug.
_backup_py() {
    local out rc=0 line
    out="$(python3 -I "$(_backup_py_path)" --machine "$@")" || rc=$?
    while IFS= read -r line; do
        case "$line" in
        INFO$'\t'* | WARN$'\t'* | ERROR$'\t'*) _backup_log "${line%%$'\t'*}" "${line#*$'\t'}" ;;
        DATA$'\t'*) printf '%s\n' "${line#*$'\t'}" ;;
        '') ;;
        *) _backup_log ERROR "onverwachte uitvoer van backup.py: $line" ;;
        esac
    done <<<"$out"
    return "$rc"
}

backup_register() {
    if [[ $# -lt 2 ]]; then
        _backup_log ERROR "gebruik: backup_register MODULE PAD..."
        return 2
    fi
    local module="$1"
    shift
    _backup_py register --module "$module" -- "$@"
}

backup_register_nft() {
    if [[ $# -ne 1 ]]; then
        _backup_log ERROR "gebruik: backup_register_nft MODULE"
        return 2
    fi
    _backup_py register-nft --module "$1"
}

# Leest de nieuwe inhoud van stdin en vervangt PAD in één keer. Het tijdelijke
# bestand staat in dezelfde map, heeft al de juiste modus en eigenaar en wordt
# als laatste argument aan VALIDATIECOMMANDO meegegeven; alleen bij exitcode 0
# volgen fsync en rename. Weigert symlinks en paden zonder backup_register.
atomic_write() {
    if [[ $# -lt 3 ]]; then
        _backup_log ERROR "gebruik: atomic_write PAD MODUS EIGENAAR [VALIDATIECOMMANDO...]"
        return 2
    fi
    local path="$1" mode="$2" owner="$3" tmp rc=0
    shift 3
    tmp="$(_backup_py tmp-create -- "$path" "$mode" "$owner")" || return 1
    if [[ -z "$tmp" ]]; then
        _backup_log ERROR "atomic_write: geen tijdelijk bestand voor $path"
        return 1
    fi
    if [[ $# -gt 0 ]]; then
        "$@" "$tmp" || rc=$?
        if [[ $rc -ne 0 ]]; then
            _backup_py tmp-discard -- "$tmp" "$path" || true
            _backup_log ERROR "validatie van de nieuwe inhoud van $path mislukt (exitcode $rc); niets gewijzigd"
            return 1
        fi
    fi
    if ! _backup_py tmp-commit -- "$tmp" "$path"; then
        _backup_py tmp-discard -- "$tmp" "$path" || true
        return 1
    fi
}

backup_restore() {
    if [[ $# -ne 1 ]]; then
        _backup_log ERROR "gebruik: backup_restore MODULE"
        return 2
    fi
    _backup_py restore --module "$1" --reason automatic
}

backup_restore_all() {
    _backup_py restore --all --reason automatic
}

backup_recovery_status() {
    _backup_py status
}

backup_recovery_json() {
    python3 -I "$(_backup_py_path)" recovery-json
}

backup_prune() {
    if [[ $# -gt 0 ]]; then
        _backup_py prune --keep "$1"
    else
        _backup_py prune
    fi
}

# Plant herstel van MODULE over SECONDEN seconden als een systemd-timer
# (transient unit, los van deze sessie en zonder netwerk). De timer voert een
# kopie van backup.py uit de root-only back-upmap uit.
rollback_arm() {
    if [[ $# -ne 2 || ! "$1" =~ ^[0-9]+$ ]]; then
        _backup_log ERROR "gebruik: rollback_arm SECONDEN MODULE"
        return 2
    fi
    local seconds="$1" module="$2" out unit run_dir python
    out="$(_backup_py rollback-prepare --module "$module" --seconds "$seconds")" || return 1
    { IFS= read -r unit && IFS= read -r run_dir; } <<<"$out" || true
    python="$(command -v python3)" || {
        _backup_log ERROR "python3 niet gevonden"
        return 1
    }
    if [[ -z "$unit" || -z "$run_dir" ]] ||
        ! systemd-run --quiet --collect --unit="$unit" \
            --description="Primous: tijdgestuurd herstel ($module)" \
            --on-active="${seconds}s" --timer-property=AccuracySec=1s \
            --property=Type=oneshot \
            -- "$python" -I "$run_dir/restore.py" restore \
            --run-dir "$run_dir" --module "$module" --reason timer; then
        _backup_py rollback-disarm >/dev/null || true
        _backup_log ERROR "tijdgestuurd herstel kon niet worden ingesteld; voer de wijziging niet uit"
        return 1
    fi
    _backup_log INFO "tijdgestuurd herstel ingesteld: $unit over $seconds seconden"
}

# Schakelt het tijdgestuurde herstel uit. Niet-nul als het herstel al is
# uitgevoerd (de wijziging is dan teruggedraaid) of niet kon worden uitgeschakeld.
rollback_disarm() {
    local unit="primous-rollback-${PRIMOUS_RUN_ID:-}"
    systemctl stop "$unit.timer" >/dev/null 2>&1 ||
        _backup_log WARN "timer $unit.timer kon niet worden gestopt; herstel wordt via de status uitgeschakeld"
    _backup_py rollback-disarm
}
