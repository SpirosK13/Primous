# shellcheck shell=bash
# lib/lock.sh — lokale locking en coördinatie tussen Primous-uitvoeringen.
# Eigenaar: issue #7. Contract: docs/INTERFACES.md (Locking en coördinatie).
#
# Een lock is een flock op $PRIMOUS_RUN_DIR/<naam>.lock (standaard /run/primous, tmpfs).
# De kernel geeft de lock vrij zodra het proces eindigt; een achtergebleven lockbestand
# na een crash of herstart blokkeert dus nooit (geen verouderde locks). Het lockbestand
# bevat PID, run-ID en starttijd, alleen ter diagnose.
#
# Bij 'source' wordt niets uitgevoerd.

[[ -z "${_PRIMOUS_LOCK_LOADED:-}" ]] || return 0
_PRIMOUS_LOCK_LOADED=1

declare -gA _PRIMOUS_LOCK_FDS=()

_lock_file() {
    [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] || return 1
    printf '%s/%s.lock\n' "${PRIMOUS_RUN_DIR:?PRIMOUS_RUN_DIR ontbreekt}" "$1"
}

# lock_acquire NAAM [WACHTSECONDEN]
#   0  lock verkregen
#   1  lock bezet (een andere uitvoering is actief)
#   2  lock kon niet worden aangemaakt (ongeldige naam, map of symlink)
# Zonder WACHTSECONDEN (of 0) is de poging niet-blokkerend; dat is verplicht voor
# achtergrondtaken (#12, #17, #22), die een bezette lock overslaan in plaats van te
# wachten, zodat er geen deadlock kan ontstaan.
lock_acquire() {
    local name="$1" wait="${2:-0}" file fd
    file="$(_lock_file "$name")" || return 2
    [[ "$wait" =~ ^[0-9]+$ ]] || return 2
    [[ -z "${_PRIMOUS_LOCK_FDS[$name]:-}" ]] || return 2
    (umask 077 && mkdir -p -- "$PRIMOUS_RUN_DIR") || return 2
    [[ -d "$PRIMOUS_RUN_DIR" && ! -L "$PRIMOUS_RUN_DIR" && ! -L "$file" ]] || return 2
    # De lockmap moet van de uitvoerende gebruiker zijn en niet schrijfbaar voor anderen.
    [[ "$(stat -c '%u' -- "$PRIMOUS_RUN_DIR")" == "$EUID" ]] || return 2
    (((8#$(stat -c '%a' -- "$PRIMOUS_RUN_DIR") & 8#022) == 0)) || return 2
    if [[ -e "$file" && ! -f "$file" ]]; then
        return 2
    fi
    exec {fd}>>"$file" || return 2
    if [[ $wait -gt 0 ]]; then
        flock -x -w "$wait" "$fd" || {
            exec {fd}>&-
            return 1
        }
    else
        flock -x -n "$fd" || {
            exec {fd}>&-
            return 1
        }
    fi
    _PRIMOUS_LOCK_FDS[$name]="$fd"
    printf 'pid=%s\nrun_id=%s\nsince=%s\n' "$$" "${PRIMOUS_RUN_ID:-}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$file"
}

# lock_release NAAM: geeft een eerder verkregen lock vrij (geen fout als die er niet is).
lock_release() {
    local name="$1" fd
    fd="${_PRIMOUS_LOCK_FDS[$name]:-}"
    [[ -n "$fd" ]] || return 0
    flock -u "$fd" || true
    exec {fd}>&-
    unset "_PRIMOUS_LOCK_FDS[$name]"
}

# lock_holder NAAM: diagnose-informatie van de huidige houder (één regel).
lock_holder() {
    local file
    file="$(_lock_file "$1")" || return 1
    [[ -f "$file" && ! -L "$file" ]] || return 1
    tr '\n' ' ' <"$file" | sed 's/ *$//'
}
