# shellcheck shell=bash
# modules/fqdn.sh — FQDN en systeemidentiteit (issue #16).
#
# Modulecontract: docs/INTERFACES.md ("Modulecontract"). Alleen functies; `source`
# heeft geen bijwerkingen. Validatie en /etc/hosts-weergave: lib/py/fqdn.py
# (python3 -I, alleen standaardbibliotheek).
#
# De gewenste FQDN komt uit de configuratie (#14, sleutel `fqdn`, verplicht bij de
# eerste uitvoering; vragen of --yes-afhandeling is van #14/#7). Latere runs lezen
# dezelfde opgeslagen waarde en corrigeren drift. Geen externe DNS-records, geen
# machine-ID-beheer.
#
# Gebruikte interfaces van andere issues (nog niet op deze branch; integratie pending):
#   config_get SLEUTEL VARNAAM                    #14 (lib/config.sh)
#   backup_register MODULE PAD..., atomic_write   #10 (lib/backup.sh)
#   log_info/log_warn/log_error                   #11 (lib/log.sh), met stderr-terugval
#   python3 -I lib/py/report.py check|section     #11
# Ontbreekt een verplichte interface, dan meldt de module `not_implemented` en geeft
# niet-nul terug (fail closed).
#
# Extra functies (voorstel, zie docs/INTERFACES.md "FQDN en systeemidentiteit"):
#   mod_fqdn_managed_paths   beheerde configuraties (registratie #10, drift #12)
#   mod_fqdn_drift           alleen lezen: afwijkingen; 0 geen, 1 drift, 2 onbepaald
#   mod_fqdn_post_restore    na backup_restore: actieve hostname gelijk aan /etc/hostname

_fqdn_log() {
    local level="$1" msg="$2"
    if declare -F log_info >/dev/null; then
        if [[ "$level" == INFO ]]; then
            log_info "$msg"
        elif [[ "$level" == WARN ]]; then
            log_warn "$msg"
        else
            log_error "$msg"
        fi
        return 0
    fi
    # Binnen de orchestrator (#7, lib/core.sh): terminaluitvoer via say/warn/error.
    if declare -F say >/dev/null && declare -F warn >/dev/null && declare -F error >/dev/null; then
        if [[ "$level" == INFO ]]; then
            say "$msg"
        elif [[ "$level" == WARN ]]; then
            warn "$msg"
        else
            error "$msg"
        fi
        return 0
    fi
    # Terugval tot de integratie met #11: contractformaat naar stderr.
    printf '%s %s [fqdn] %s\n' "$(LC_ALL=C TZ=UTC date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$msg" >&2
}

# Doelmap: binnen de orchestrator core_path (#7); anders / of (alleen voor tests,
# nooit als root) PRIMOUS_TEST_ROOT.
_fqdn_root() {
    local sysroot
    if declare -F core_path >/dev/null; then
        sysroot="$(core_path "")" || return
        printf '%s' "${sysroot:-/}"
        return 0
    fi
    if [[ -z "${PRIMOUS_TEST_ROOT:-}" ]]; then
        printf '/'
        return 0
    fi
    if ((EUID == 0)); then
        _fqdn_log ERROR "PRIMOUS_TEST_ROOT is bij uitvoering als root niet toegestaan"
        return 2
    fi
    if [[ "$PRIMOUS_TEST_ROOT" != /* || "$PRIMOUS_TEST_ROOT" == *..* || ! -d "$PRIMOUS_TEST_ROOT" || -L "$PRIMOUS_TEST_ROOT" ]]; then
        _fqdn_log ERROR "PRIMOUS_TEST_ROOT moet een bestaande map met absoluut pad zijn"
        return 2
    fi
    printf '%s' "$PRIMOUS_TEST_ROOT"
}

_fqdn_path() {
    local root="$1" rel="$2"
    if [[ "$root" == / ]]; then
        printf '/%s' "$rel"
    else
        printf '%s/%s' "$root" "$rel"
    fi
}

_fqdn_py() {
    if [[ -z "${PRIMOUS_ROOT:-}" ]]; then
        _fqdn_log ERROR "PRIMOUS_ROOT is niet gezet"
        return 2
    fi
    LC_ALL=C python3 -I "$PRIMOUS_ROOT/lib/py/fqdn.py" "$@"
}

# Zet _fqdn_want (FQDN) en _fqdn_root_dir; de aanroeper declareert ze lokaal.
_fqdn_desired() {
    if ! declare -F config_get >/dev/null; then
        _fqdn_log ERROR "not_implemented: configuratie-interface config_get (#14) ontbreekt"
        return 1
    fi
    _fqdn_root_dir="$(_fqdn_root)" || return
    if ! config_get fqdn _fqdn_want; then
        _fqdn_log ERROR "geen geldige FQDN in de configuratie; verplicht bij de eerste uitvoering (#14)"
        return 2
    fi
    _fqdn_py validate --fqdn "$_fqdn_want" || return
}

_fqdn_report() {
    local report="${PRIMOUS_ROOT:-}/lib/py/report.py"
    if [[ ! -f "$report" ]]; then
        _fqdn_log ERROR "not_implemented: rapportinterface report.py (#11) ontbreekt"
        return 1
    fi
    LC_ALL=C python3 -I "$report" "$@"
}

_fqdn_require_backup() {
    local fn
    for fn in backup_register atomic_write; do
        if ! declare -F "$fn" >/dev/null; then
            _fqdn_log ERROR "not_implemented: herstelinterface $fn (#10) ontbreekt; niets gewijzigd"
            return 1
        fi
    done
}

# Statische controle (bestanden) in TSV-vorm in _fqdn_state.
_fqdn_check_static() {
    _fqdn_state="$(_fqdn_py check --fqdn "$_fqdn_want" --root "$_fqdn_root_dir" --static-only --format tsv)"
}

# Volledige controle inclusief actieve hostname en lokale resolutie. Alle
# commando's met LC_ALL=C; een mislukt commando geeft een lege waarde (controle faalt).
_fqdn_check_full() {
    local format="$1" kernel resolved gfqdn gshort short="${_fqdn_want%%.*}"
    kernel="$(LC_ALL=C hostname </dev/null 2>/dev/null)" || kernel=""
    resolved="$(LC_ALL=C hostname -f </dev/null 2>/dev/null)" || resolved=""
    gfqdn="$(LC_ALL=C getent hosts "$_fqdn_want" </dev/null 2>/dev/null | head -n 1)" || gfqdn=""
    gshort="$(LC_ALL=C getent hosts "$short" </dev/null 2>/dev/null | head -n 1)" || gshort=""
    _fqdn_py check --fqdn "$_fqdn_want" --root "$_fqdn_root_dir" --kernel-hostname "$kernel" \
        --hostname-f "$resolved" --getent-fqdn "$gfqdn" --getent-short "$gshort" --format "$format"
}

_fqdn_state_has() {
    grep -qxF -- "$1" <<<"$_fqdn_state"
}

mod_fqdn_describe() {
    printf 'FQDN, hostname en /etc/hosts (issue #16)\n'
}

mod_fqdn_requires() {
    # Definitieve configuratie na de CIS-baseline (Epic #6, B10). ID volgens de keten
    # van #7 (CHAIN in bootstrap.sh op feat/issue-7-bootstrap; daar nog gepland, #8).
    printf 'cis_baseline\n'
}

mod_fqdn_preflight() {
    local cmd _fqdn_want _fqdn_root_dir _fqdn_state
    for cmd in python3 hostnamectl hostname getent; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            _fqdn_log ERROR "vereist commando ontbreekt: $cmd"
            return 1
        fi
    done
    _fqdn_desired || return
    # Faalt bij een conflicterende of onleesbare /etc/hosts (exit 3): niets wijzigen.
    _fqdn_py render --what hosts --fqdn "$_fqdn_want" --root "$_fqdn_root_dir" >/dev/null || return
    _fqdn_check_static || return
}

mod_fqdn_plan() {
    local _fqdn_want _fqdn_root_dir _fqdn_state kind name short
    _fqdn_desired || return
    _fqdn_check_static || return
    short="${_fqdn_want%%.*}"
    if ! _fqdn_state_has $'change\thosts' && ! _fqdn_state_has $'change\thostname'; then
        printf 'fqdn: %s is al ingesteld (geen wijziging)\n' "$_fqdn_want"
        return 0
    fi
    if _fqdn_state_has $'change\thosts'; then
        printf 'fqdn: /etc/hosts: 127.0.1.1 %s %s (overige vermeldingen blijven behouden)\n' "$_fqdn_want" "$short"
    fi
    while IFS=$'\t' read -r kind name; do
        [[ "$kind" == removed ]] || continue
        printf 'fqdn: /etc/hosts: naam %s verdwijnt van 127.0.1.1\n' "$name"
    done <<<"$_fqdn_state"
    if _fqdn_state_has $'change\thostname'; then
        printf 'fqdn: hostname: %s (hostnamectl --static; /etc/hostname)\n' "$short"
    fi
}

mod_fqdn_apply() {
    local _fqdn_want _fqdn_root_dir _fqdn_state hosts content short kernel
    _fqdn_require_backup || return
    _fqdn_desired || return
    _fqdn_check_static || return
    short="${_fqdn_want%%.*}"
    hosts="$(_fqdn_path "$_fqdn_root_dir" etc/hosts)"

    # Eerst /etc/hosts, zodat de nieuwe naam lokaal oplost zodra de hostname wijzigt.
    if _fqdn_state_has $'change\thosts'; then
        content="$(_fqdn_py render --what hosts --fqdn "$_fqdn_want" --root "$_fqdn_root_dir")" || return
        backup_register fqdn "$hosts" || return
        printf '%s\n' "$content" |
            atomic_write "$hosts" 0644 root:root \
                python3 -I "$PRIMOUS_ROOT/lib/py/fqdn.py" verify --what hosts --fqdn "$_fqdn_want" \
                --root "$_fqdn_root_dir" || return
        _fqdn_log INFO "/etc/hosts bijgewerkt (127.0.1.1 $_fqdn_want $short)"
    fi

    # Statische én actieve hostname via hostnamed. Niet de 'pretty' hostname en geen
    # machine-ID. Ook uitvoeren als alleen de actieve hostname afwijkt (drift).
    kernel="$(LC_ALL=C hostname </dev/null 2>/dev/null)" || kernel=""
    if _fqdn_state_has $'change\thostname' || [[ "$kernel" != "$short" ]]; then
        backup_register fqdn "$(_fqdn_path "$_fqdn_root_dir" etc/hostname)" || return
        if ! LC_ALL=C hostnamectl set-hostname --static "$short" </dev/null; then
            _fqdn_log ERROR "hostnamectl set-hostname mislukt"
            return 1
        fi
        _fqdn_log INFO "hostname ingesteld op $short"
    fi

    # Hercontrole van bestanden, actieve hostname en lokale resolutie.
    _fqdn_state="$(_fqdn_check_full tsv)" || return
    if ! _fqdn_state_has $'ok\t1'; then
        _fqdn_log ERROR "identiteit voldoet na toepassen nog niet (hostname -f of lokale resolutie)"
        return 1
    fi
}

mod_fqdn_validate() {
    local _fqdn_want _fqdn_root_dir _fqdn_state kind id ok severity detail failed=0
    _fqdn_desired || return
    _fqdn_state="$(_fqdn_check_full tsv)" || return
    while IFS=$'\t' read -r kind id ok severity detail; do
        [[ "$kind" == item ]] || continue
        if [[ "$ok" == 1 ]]; then
            _fqdn_report check --module fqdn --id "$id" --severity "$severity" --ok "$detail" </dev/null || return
        else
            _fqdn_report check --module fqdn --id "$id" --severity "$severity" --fail "$detail" </dev/null || return
            if [[ "$severity" == critical ]]; then
                failed=1
            fi
        fi
    done <<<"$_fqdn_state"
    _fqdn_check_full json | _fqdn_report section --module fqdn || return
    return "$failed"
}

mod_fqdn_drift() {
    local _fqdn_want _fqdn_root_dir _fqdn_state kind id ok severity detail drift=0
    _fqdn_desired || return 2
    _fqdn_state="$(_fqdn_check_full tsv)" || return 2
    while IFS=$'\t' read -r kind id ok severity detail; do
        [[ "$kind" == item && "$ok" == 0 && "$severity" == critical ]] || continue
        printf 'drift\t%s\t%s\n' "$id" "$detail"
        drift=1
    done <<<"$_fqdn_state"
    return "$drift"
}

mod_fqdn_managed_paths() {
    _fqdn_py paths
}

# Na backup_restore fqdn (#10) staat /etc/hostname weer op de oude waarde, maar de
# actieve hostname niet. Deze functie zet de actieve hostname gelijk aan het
# herstelde bestand (integratiepunt met #10, voorstel).
mod_fqdn_post_restore() {
    local root file name
    root="$(_fqdn_root)" || return
    file="$(_fqdn_path "$root" etc/hostname)"
    if [[ ! -f "$file" || -L "$file" ]]; then
        _fqdn_log ERROR "/etc/hostname ontbreekt na herstel; actieve hostname niet gewijzigd"
        return 1
    fi
    IFS= read -r name <"$file" || true
    if [[ ! "$name" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,61}[A-Za-z0-9])?$ ]]; then
        _fqdn_log ERROR "herstelde /etc/hostname bevat geen geldige hostname; handmatig herstel nodig"
        return 1
    fi
    LC_ALL=C hostnamectl set-hostname --static "$name" </dev/null
}
