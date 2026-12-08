# shellcheck shell=bash
# lib/log.sh — gestructureerde logging voor Primous (eigenaar: issue #11).
#
# Contract: docs/INTERFACES.md, sectie "Logging". Kort:
#   log_new_run_id                 nieuw uitvoerings-ID op stdout (YYYYMMDDTHHMMSSZ-<8 hex>)
#   log_init                       opent /var/log/primous/<PRIMOUS_RUN_ID>.log (map 0700, bestand 0600)
#   log_info|log_warn|log_error    bericht op terminal en in het logbestand
#   log_step_start ID [OMSCHRIJVING]
#   log_step_end ID STATUS [DETAIL]
#   log_run CMD [ARG...]           voert CMD uit; stdout/stderr gaan via de redactie; exitcode blijft behouden
#   log_secret_register            leest een te maskeren waarde van stdin (alleen in het geheugen)
#   log_path                       pad van het logbestand op stdout
#
# Regelformaat in het bestand: "<UTC ISO 8601> <INFO|WARN|ERROR> [<module>] <bericht>".
# Tijdstempels zijn altijd UTC, ongeacht TZ en locale.
#
# Laden met `source`; dat heeft geen bijwerkingen behalve het definiëren van functies
# en interne variabelen. Paden zijn alleen voor tests om te leiden, uitsluitend via
# PRIMOUS_TEST_ROOT (afscherming bij echte rootuitvoering: #7).
#
# Secrets: geef ze nooit als argument of via de omgeving door. Registreer iedere
# ingelezen secret met `log_secret_register` (stdin via een omleiding, niet via een
# pijplijn: `log_secret_register <"$bestand"` of
# `log_secret_register < <(printf '%s' "$waarde")`); de waarde blijft alleen in het
# geheugen van deze shell en wordt nooit geëxporteerd. Gebruik geen `set -x` in code
# die secrets verwerkt; deze bibliotheek schakelt xtrace in haar eigen functies uit.

if [[ -n "${_PRIMOUS_LOG_LOADED:-}" ]]; then
    return 0
fi
_PRIMOUS_LOG_LOADED=1

_PRIMOUS_LOG_FD=""
_PRIMOUS_LOG_FILE=""
_PRIMOUS_LOG_RUN_ID=""
_PRIMOUS_LOG_CONTEXT="primous"
_PRIMOUS_LOG_WRITE_FAILED=0
# Subshell-niveau waarop de bibliotheek is geladen (zie log_secret_register).
_PRIMOUS_LOG_SUBSHELL="${BASH_SUBSHELL:-0}"
declare -ga _PRIMOUS_LOG_SECRETS=()
declare -gA _PRIMOUS_LOG_STEP_START=()

# Vervangtekst voor gemaskeerde waarden.
_PRIMOUS_LOG_MASK='[VERBORGEN]'
# Minimale lengte van een secretfragment (begin of einde van een secret) dat ook los
# wordt gemaskeerd, en van een regel uit een meerregelige secret.
_PRIMOUS_LOG_FRAGMENT_MIN=8
# Stuurtekens die nooit ongefilterd in het bestand of op de terminal komen
# (C0 behalve tab en newline, plus DEL). Expliciet opgesomd: geen locale-afhankelijke
# bereiken in patronen.
_PRIMOUS_LOG_CTRL=$'\001\002\003\004\005\006\007\010\013\014\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037\177'

_PRIMOUS_LOG_STEP_STATUSES=" ok warning failed skipped not_run not_implemented "

# --- interne hulpfuncties ----------------------------------------------------

# UTC ISO 8601 in REPLY, zonder fork en onafhankelijk van TZ/locale.
_log_ts() {
    local TZ=UTC0
    printf -v REPLY '%(%Y-%m-%dT%H:%M:%SZ)T' -1
}

# Basismap: leeg in productie, PRIMOUS_TEST_ROOT in tests. Resultaat in REPLY.
_log_base() {
    REPLY=""
    if [[ -n "${PRIMOUS_TEST_ROOT:-}" ]]; then
        if [[ "$PRIMOUS_TEST_ROOT" != /* || "$PRIMOUS_TEST_ROOT" == "/" || ! -d "$PRIMOUS_TEST_ROOT" || -L "$PRIMOUS_TEST_ROOT" ]]; then
            _log_term ERROR "PRIMOUS_TEST_ROOT moet een bestaande absolute testmap zijn."
            return 1
        fi
        REPLY="${PRIMOUS_TEST_ROOT%/}"
    fi
}

# Maskeert geregistreerde secrets in $1; resultaat in REPLY.
# Volledige voorkomens (ook meerregelig) en begin- of eindfragmenten van minstens
# _PRIMOUS_LOG_FRAGMENT_MIN tekens (bijv. een secret die over twee uitvoerregels is
# afgebroken of is ingekort).
_log_redact() {
    local s="$1" x n k min=$_PRIMOUS_LOG_FRAGMENT_MIN
    local mask="$_PRIMOUS_LOG_MASK"
    for x in "${_PRIMOUS_LOG_SECRETS[@]}"; do
        s="${s//"$x"/"$mask"}"
    done
    for x in "${_PRIMOUS_LOG_SECRETS[@]}"; do
        n=${#x}
        ((n > min)) || continue
        if [[ "$s" == *"${x:0:min}"* ]]; then
            for ((k = n - 1; k >= min; k--)); do
                [[ "$s" == *"${x:0:k}"* ]] && s="${s//"${x:0:k}"/"$mask"}"
            done
        fi
        if [[ "$s" == *"${x:n-min}"* ]]; then
            for ((k = n - 1; k >= min; k--)); do
                [[ "$s" == *"${x:n-k}"* ]] && s="${s//"${x:n-k}"/"$mask"}"
            done
        fi
    done
    REPLY="$s"
}

# Verwijdert CR en vervangt overige stuurtekens door '?'; resultaat in REPLY.
_log_sanitize() {
    local s="${1//$'\r'/}"
    REPLY="${s//[$_PRIMOUS_LOG_CTRL]/?}"
}

# Terminaluitvoer. INFO/STEP naar stdout, WARN/ERROR naar stderr; kleur alleen op een
# terminal en niet bij NO_COLOR. Een mislukte terminaluitvoer stopt de logging niet.
_log_term() {
    local level="$1" msg="$2" fd=1 color="" prefix=""
    if [[ "$level" == STEP ]]; then
        color=$'\033[1;34m' prefix='==> '
    elif [[ "$level" == WARN ]]; then
        fd=2 color=$'\033[1;33m' prefix='Waarschuwing: '
    elif [[ "$level" == ERROR ]]; then
        fd=2 color=$'\033[1;31m' prefix='Fout: '
    fi
    if [[ -n "$color" && -z "${NO_COLOR:-}" && -t "$fd" ]]; then
        printf '%s%s%s\033[0m\n' "$color" "$prefix" "$msg" >&"$fd" || true
    else
        printf '%s%s\n' "$prefix" "$msg" >&"$fd" || true
    fi
}

# Schrijft één (al gemaskeerde en geschoonde) regel naar het logbestand.
_log_file_line() {
    local level="$1" line="$2"
    [[ -n "$_PRIMOUS_LOG_FD" ]] || return 0
    _log_ts
    if ! { printf '%s %s [%s] %s\n' "$REPLY" "$level" "$_PRIMOUS_LOG_CONTEXT" "$line" >&"$_PRIMOUS_LOG_FD"; } 2>/dev/null; then
        if [[ "$_PRIMOUS_LOG_WRITE_FAILED" == 0 ]]; then
            _PRIMOUS_LOG_WRITE_FAILED=1
            _log_term ERROR "Schrijven naar het logbestand is mislukt ($_PRIMOUS_LOG_FILE)."
        fi
        return 1
    fi
}

# Logt een bericht (mogelijk meerregelig). $1: INFO|WARN|ERROR|STEP; $2: bericht;
# $3: optioneel "noterm" (alleen bestand) of "nofile" (alleen terminal).
_log_emit() {
    local level="$1" msg="$2" where="${3:-}" line rest rc=0 file_level="$1" last=0
    [[ "$file_level" == STEP ]] && file_level=INFO
    _log_redact "${msg%$'\n'}"
    rest="$REPLY"
    # Regel voor regel (zonder here-string: geen tijdelijke bestanden).
    while ((last == 0)); do
        if [[ "$rest" == *$'\n'* ]]; then
            line="${rest%%$'\n'*}"
            rest="${rest#*$'\n'}"
        else
            line="$rest"
            last=1
        fi
        _log_redact "$line"
        _log_sanitize "$REPLY"
        line="$REPLY"
        if [[ "$where" != nofile ]]; then
            _log_file_line "$file_level" "$line" || rc=1
        fi
        if [[ "$where" != noterm ]]; then
            _log_term "$level" "$line"
            # Alleen de eerste regel krijgt het voorvoegsel van een stap.
            [[ "$level" == STEP ]] && level=INFO
        fi
    done
    return "$rc"
}

# Voegt een te maskeren waarde toe (geen duplicaten; langste eerst).
_log_secret_add() {
    local v="$1" i placed=0
    local -a sorted=()
    for i in "${_PRIMOUS_LOG_SECRETS[@]}"; do
        [[ "$i" == "$v" ]] && return 0
    done
    # Langste waarde eerst, zodat een secret die een andere bevat volledig wordt gemaskeerd.
    for i in "${_PRIMOUS_LOG_SECRETS[@]}"; do
        if ((placed == 0 && ${#v} >= ${#i})); then
            sorted+=("$v")
            placed=1
        fi
        sorted+=("$i")
    done
    ((placed == 1)) || sorted+=("$v")
    _PRIMOUS_LOG_SECRETS=("${sorted[@]}")
}

# Controleert of beveiligt een logmap: geen symlink, map, eigenaar = huidige
# gebruiker (root in productie, groep root), modus 0700.
_log_secure_dir() {
    local dir="$1" owner group mode
    if [[ ! -e "$dir" && ! -L "$dir" ]]; then
        if ! (umask 077 && mkdir -m 0700 -- "$dir") 2>/dev/null; then
            _log_term ERROR "Logmap $dir kan niet worden aangemaakt."
            return 1
        fi
    fi
    if [[ -L "$dir" || ! -d "$dir" ]]; then
        _log_term ERROR "Logmap $dir is geen gewone map (symlink of bestand); geweigerd."
        return 1
    fi
    read -r owner group mode < <(stat -c '%u %g %a' -- "$dir") || {
        _log_term ERROR "Rechten van logmap $dir zijn niet te bepalen."
        return 1
    }
    if [[ "$owner" != "$EUID" ]]; then
        _log_term ERROR "Logmap $dir is niet van de uitvoerende gebruiker (uid $owner); geweigerd."
        return 1
    fi
    if [[ "$EUID" == 0 && "$group" != 0 ]]; then
        chgrp 0 -- "$dir" || return 1
    fi
    if [[ "$mode" != 700 ]]; then
        chmod 0700 -- "$dir" || return 1
        _log_term WARN "Rechten van logmap $dir hersteld naar 0700 (waren $mode)."
    fi
}

# --- publieke interface ------------------------------------------------------

# Nieuw uniek uitvoerings-ID (UTC-tijdstip + 32 willekeurige bits).
log_new_run_id() {
    local ts hex
    ts="$(LC_ALL=C TZ=UTC0 date -u +%Y%m%dT%H%M%SZ)" || return 1
    hex="$(LC_ALL=C od -An -N4 -tx1 /dev/urandom)" || return 1
    hex="${hex//[[:space:]]/}"
    [[ "$ts" =~ ^[0-9]{8}T[0-9]{6}Z$ && "$hex" =~ ^[0-9a-f]{8}$ ]] || return 1
    printf '%s-%s\n' "$ts" "$hex"
}

# Opent het logbestand van deze uitvoering. Vereist PRIMOUS_RUN_ID.
# Exitcodes: 0 gereed, 1 map/bestand onveilig of niet aan te maken, 2 ongeldig gebruik.
log_init() {
    local -
    set +x
    local run_id="${PRIMOUS_RUN_ID:-}" base dir file fd
    if [[ ! "$run_id" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$ ]]; then
        _log_term ERROR "log_init: PRIMOUS_RUN_ID ontbreekt of is ongeldig (verwacht YYYYMMDDTHHMMSSZ-<8 hex>)."
        return 2
    fi
    if [[ -n "$_PRIMOUS_LOG_FD" ]]; then
        if [[ "$_PRIMOUS_LOG_RUN_ID" == "$run_id" ]]; then
            return 0
        fi
        _log_term ERROR "log_init: logging is al gestart voor een andere uitvoering."
        return 2
    fi
    _log_base || return 2
    base="$REPLY"
    dir="$base/var/log/primous"
    if [[ -n "${PRIMOUS_LOG_DIR:-}" && "${PRIMOUS_LOG_DIR%/}" != "$dir" ]]; then
        _log_term ERROR "log_init: PRIMOUS_LOG_DIR ($PRIMOUS_LOG_DIR) wijkt af van $dir; geweigerd."
        return 2
    fi
    if [[ -z "$base" ]]; then
        if [[ "$EUID" != 0 ]]; then
            _log_term ERROR "log_init: rootrechten vereist voor $dir."
            return 1
        fi
    else
        mkdir -p -- "$base/var/log" || return 1
    fi
    _log_secure_dir "$dir" || return 1
    file="$dir/$run_id.log"
    if ! (set -o noclobber && umask 077 && : >"$file") 2>/dev/null; then
        _log_term ERROR "log_init: logbestand $file bestaat al of kan niet worden aangemaakt."
        return 1
    fi
    if [[ -L "$file" || ! -f "$file" ]]; then
        _log_term ERROR "log_init: $file is geen gewoon bestand; geweigerd."
        return 1
    fi
    chmod 0600 -- "$file" || return 1
    exec {fd}>>"$file" || return 1
    _PRIMOUS_LOG_FD="$fd"
    _PRIMOUS_LOG_FILE="$file"
    _PRIMOUS_LOG_RUN_ID="$run_id"
    _log_emit INFO "Primous-uitvoering $run_id; logbestand $file" noterm
}

log_path() {
    [[ -n "$_PRIMOUS_LOG_FILE" ]] || return 1
    printf '%s\n' "$_PRIMOUS_LOG_FILE"
}

log_info() {
    local -
    set +x
    _log_emit INFO "$*"
}

log_warn() {
    local -
    set +x
    _log_emit WARN "$*"
}

log_error() {
    local -
    set +x
    _log_emit ERROR "$*"
}

# Start van een stap; de stap-ID wordt de modulecontext in het logbestand.
log_step_start() {
    local -
    set +x
    local id="${1:-}" desc="${2:-}"
    if [[ ! "$id" =~ ^[a-z0-9_]+$ ]]; then
        _log_emit ERROR "log_step_start: ongeldige stap-ID."
        return 2
    fi
    _PRIMOUS_LOG_CONTEXT="$id"
    printf -v "_PRIMOUS_LOG_STEP_START[$id]" '%(%s)T' -1
    _log_emit STEP "${desc:-Stap $id}"
}

# Einde van een stap. STATUS: ok, warning, failed, skipped, not_run, not_implemented.
log_step_end() {
    local -
    set +x
    local id="${1:-}" status="${2:-}" detail="${3:-}" level=INFO now start msg
    if [[ ! "$id" =~ ^[a-z0-9_]+$ || "$_PRIMOUS_LOG_STEP_STATUSES" != *" $status "* ]]; then
        _log_emit ERROR "log_step_end: ongeldige stap-ID of status."
        return 2
    fi
    if [[ "$status" == warning || "$status" == not_run ]]; then
        level=WARN
    elif [[ "$status" == failed || "$status" == not_implemented ]]; then
        level=ERROR
    fi
    _PRIMOUS_LOG_CONTEXT="$id"
    msg="Stap $id: $status"
    start="${_PRIMOUS_LOG_STEP_START[$id]:-}"
    if [[ -n "$start" ]]; then
        printf -v now '%(%s)T' -1
        msg+=" ($((now - start)) s)"
    fi
    [[ -n "$detail" ]] && msg+=" — $detail"
    _log_emit "$level" "$msg"
    local rc=$?
    _PRIMOUS_LOG_CONTEXT="primous"
    return "$rc"
}

# Voert een commando uit; stdout en stderr (samengevoegd, volgorde behouden) gaan
# gemaskeerd naar terminal en logbestand. De exitcode van het commando blijft behouden;
# faalt alleen het loggen, dan is de exitcode 1. Stdin van het commando blijft die
# van de aanroeper (zo kan een secret via stdin worden doorgegeven).
# Is CMD een shellfunctie, dan geldt errexit daarin zoals bij de aanroeper; let op dat
# bash errexit negeert als log_run zelf in een conditie staat (`log_run f || ...`).
log_run() {
    local -
    set +x
    if (($# == 0)); then
        _log_emit ERROR "log_run: geen commando opgegeven."
        return 2
    fi
    local errexit=0 rc
    [[ $- == *e* ]] && errexit=1
    _log_emit INFO "Uitvoeren: $*" noterm
    set +e
    (
        if ((errexit)); then set -e; fi
        "$@"
    ) 2>&1 | _log_stream
    local -a st=("${PIPESTATUS[@]}")
    rc="${st[0]}"
    if [[ "${st[1]}" != 0 && "$rc" == 0 ]]; then
        rc=1
    fi
    if [[ "$rc" == 0 ]]; then
        _log_emit INFO "Exitcode 0: $1" noterm
    else
        _log_emit WARN "Exitcode $rc: $1" noterm
    fi
    return "$rc"
}

# Leest regels van stdin en logt ze gemaskeerd (INFO, voorvoegsel "| " in het bestand).
_log_stream() {
    local line rc=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        _log_redact "$line"
        _log_sanitize "$REPLY"
        line="$REPLY"
        _log_file_line INFO "| $line" || rc=1
        _log_term INFO "$line"
    done
    return "$rc"
}

# Registreert een te maskeren waarde, gelezen van stdin (één afsluitende newline wordt
# genegeerd). Bij een meerregelige waarde worden ook de afzonderlijke regels vanaf
# _PRIMOUS_LOG_FRAGMENT_MIN tekens gemaskeerd. De waarde wordt nooit gelogd of
# geëxporteerd.
log_secret_register() {
    local -
    set +x
    local value="" part="" rest=""
    if [[ -t 0 ]]; then
        _log_emit ERROR "log_secret_register: lees de waarde via stdin, niet van een terminal."
        return 2
    fi
    # In een pijplijn of subshell zou de registratie verloren gaan en zou de secret
    # ongemaskeerd blijven: weigeren (gebruik een omleiding, bijv. < bestand).
    if ((BASH_SUBSHELL > _PRIMOUS_LOG_SUBSHELL)); then
        _log_emit ERROR "log_secret_register: aangeroepen in een subshell of pijplijn; gebruik een omleiding (< bestand of < <(...))."
        return 2
    fi
    IFS= read -r -d '' value || true
    value="${value%$'\n'}"
    value="${value%$'\r'}"
    if [[ -z "$value" ]]; then
        _log_emit ERROR "log_secret_register: lege waarde."
        return 2
    fi
    _log_secret_add "$value"
    if [[ "$value" == *$'\n'* ]]; then
        # Regels afzonderlijk (zonder here-string: de waarde komt nooit in een tijdelijk bestand).
        rest="$value"
        while [[ -n "$rest" ]]; do
            if [[ "$rest" == *$'\n'* ]]; then
                part="${rest%%$'\n'*}"
                rest="${rest#*$'\n'}"
            else
                part="$rest"
                rest=""
            fi
            part="${part%$'\r'}"
            if ((${#part} >= _PRIMOUS_LOG_FRAGMENT_MIN)); then
                _log_secret_add "$part"
            fi
        done
    fi
    value=""
    part=""
    rest=""
}
