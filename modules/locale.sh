# shellcheck shell=bash
# modules/locale.sh — locales, tijdzone, RTC-modus en toetsenbord (issue #15).
#
# Modulecontract: docs/INTERFACES.md ("Modulecontract"). Alleen functies; `source`
# heeft geen bijwerkingen. Het lees- en schrijfwerk op bestandsniveau doet
# lib/py/regional.py (python3 -I, alleen standaardbibliotheek).
#
# Gebruikte interfaces van andere issues (nog niet op deze branch; integratie pending):
#   config_get SLEUTEL VARNAAM                    #14 (lib/config.sh)
#   backup_register MODULE PAD..., atomic_write   #10 (lib/backup.sh)
#   log_info/log_warn/log_error                   #11 (lib/log.sh), met stderr-terugval
#   python3 -I lib/py/report.py check|section     #11
# Ontbreekt een verplichte interface, dan meldt de module `not_implemented` en geeft
# niet-nul terug (fail closed); nooit stilzwijgend succes.
#
# Extra functies (voorstel, zie docs/INTERFACES.md "Regionale instellingen"):
#   mod_locale_managed_paths   beheerde configuraties (registratie #10, drift #12)
#   mod_locale_drift           alleen lezen: afwijkingen; 0 geen, 1 drift, 2 onbepaald

_locale_log() {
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
    printf '%s %s [locale] %s\n' "$(LC_ALL=C TZ=UTC date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$msg" >&2
}

# Doelmap. Binnen de orchestrator via core_path van #7 (die de testcontext al
# heeft gevalideerd); daarbuiten / of (alleen voor tests, nooit als root)
# PRIMOUS_TEST_ROOT.
_locale_root() {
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
        _locale_log ERROR "PRIMOUS_TEST_ROOT is bij uitvoering als root niet toegestaan"
        return 2
    fi
    if [[ "$PRIMOUS_TEST_ROOT" != /* || "$PRIMOUS_TEST_ROOT" == *..* || ! -d "$PRIMOUS_TEST_ROOT" || -L "$PRIMOUS_TEST_ROOT" ]]; then
        _locale_log ERROR "PRIMOUS_TEST_ROOT moet een bestaande map met absoluut pad zijn"
        return 2
    fi
    printf '%s' "$PRIMOUS_TEST_ROOT"
}

# Absoluut pad van een systeembestand onder de doelmap.
_locale_path() {
    local root="$1" rel="$2"
    if [[ "$root" == / ]]; then
        printf '/%s' "$rel"
    else
        printf '%s/%s' "$root" "$rel"
    fi
}

_locale_py() {
    if [[ -z "${PRIMOUS_ROOT:-}" ]]; then
        _locale_log ERROR "PRIMOUS_ROOT is niet gezet"
        return 2
    fi
    LC_ALL=C python3 -I "$PRIMOUS_ROOT/lib/py/regional.py" "$@"
}

# Vult de array _locale_want (argumenten voor regional.py) en de associatieve array
# _locale_cfg met de gewenste waarden uit de configuratie (#14). De aanroeper
# declareert beide lokaal.
_locale_desired() {
    local root system regional timezone layout variant model rtc
    if ! declare -F config_get >/dev/null; then
        _locale_log ERROR "not_implemented: configuratie-interface config_get (#14) ontbreekt"
        return 1
    fi
    root="$(_locale_root)" || return
    config_get locale.system system || return
    config_get locale.regional regional || return
    config_get locale.timezone timezone || return
    config_get locale.keyboard.layout layout || return
    config_get locale.keyboard.variant variant || return
    config_get locale.keyboard.model model || return
    config_get locale.rtc_utc rtc || return
    if [[ "$rtc" != true ]]; then
        _locale_log ERROR "locale.rtc_utc moet true zijn (RTC in UTC is verplicht)"
        return 2
    fi
    _locale_cfg=([system]="$system" [regional]="$regional" [timezone]="$timezone")
    _locale_want=(--root "$root" --system "$system" --regional "$regional" --timezone "$timezone"
        --layout "$layout" --variant "$variant" --model "$model")
}

# Controle in TSV-vorm (zie regional.py write_tsv) in de variabele _locale_state.
_locale_check() {
    local rc=0
    _locale_state="$(LC_ALL=C locale -a | _locale_py check "${_locale_want[@]}" --available-locales - --format tsv)" || rc=$?
    return "$rc"
}

_locale_state_has() {
    grep -qxF -- "$1" <<<"$_locale_state"
}

_locale_report() {
    local report="${PRIMOUS_ROOT:-}/lib/py/report.py"
    if [[ ! -f "$report" ]]; then
        _locale_log ERROR "not_implemented: rapportinterface report.py (#11) ontbreekt"
        return 1
    fi
    LC_ALL=C python3 -I "$report" "$@"
}

_locale_require_backup() {
    local fn
    for fn in backup_register atomic_write; do
        if ! declare -F "$fn" >/dev/null; then
            _locale_log ERROR "not_implemented: herstelinterface $fn (#10) ontbreekt; niets gewijzigd"
            return 1
        fi
    done
}

# Schrijft één beheerd bestand: back-up registreren, inhoud weergeven, atomair
# schrijven met regional.py verify als validatiecommando.
_locale_write() {
    local what="$1" rel="$2" root path content
    root="$(_locale_root)" || return
    path="$(_locale_path "$root" "$rel")"
    content="$(_locale_py render --what "$what" "${_locale_want[@]}")" || return
    backup_register locale "$path" || return
    printf '%s\n' "$content" |
        atomic_write "$path" 0644 root:root \
            python3 -I "$PRIMOUS_ROOT/lib/py/regional.py" verify --what "$what" "${_locale_want[@]}" || return
    _locale_log INFO "$path bijgewerkt"
}

mod_locale_describe() {
    printf 'Locales, tijdzone, RTC in UTC en toetsenbord (issue #15)\n'
}

mod_locale_requires() {
    # Definitieve regionale configuratie pas na de CIS-baseline (Epic #6, B10). ID
    # volgens de keten van #7 (CHAIN in bootstrap.sh op feat/issue-7-bootstrap; daar
    # nog gepland, #8).
    printf 'cis_baseline\n'
}

mod_locale_preflight() {
    local cmd
    for cmd in python3 locale locale-gen; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            _locale_log ERROR "vereist commando ontbreekt: $cmd"
            return 1
        fi
    done
    local -a _locale_want
    local -A _locale_cfg
    local _locale_state
    _locale_desired || return
    _locale_check || return
    if _locale_state_has $'blocked\t1'; then
        _locale_log WARN "toetsenbordwijziging op een systeem met LUKS wordt niet uitgevoerd (#20, #25)"
    fi
    return 0
}

mod_locale_plan() {
    local -a _locale_want
    local -A _locale_cfg
    local _locale_state line kind name
    # Planregels per wijziging (bevestigingsoverzicht).
    local -A _locale_plan_text=(
        [generate]="benodigde locales genereren (locale-gen)"
        [locale]="/etc/default/locale: LANG/LC_MESSAGES en regionale categorieën instellen, geen LC_ALL"
        [environment]="/etc/environment: permanente LC_ALL verwijderen"
        [timezone]="tijdzone instellen (/etc/localtime, /etc/timezone), zonder schrijfactie naar de RTC"
        [adjtime]="/etc/adjtime: RTC-modus naar UTC (de RTC zelf wordt niet beschreven)"
        [keyboard]="/etc/default/keyboard: toetsenbordindeling (console en initramfs)"
    )
    _locale_desired || return
    _locale_check || return
    if _locale_state_has $'ok\t1'; then
        printf 'locale: regionale instellingen voldoen al (geen wijziging)\n'
        return 0
    fi
    while IFS=$'\t' read -r kind name; do
        [[ "$kind" == change ]] || continue
        line="${_locale_plan_text[$name]:-$name}"
        printf 'locale: %s\n' "$line"
    done <<<"$_locale_state"
    if _locale_state_has $'blocked\t1'; then
        printf 'locale: toetsenbord NIET gewijzigd: LUKS aanwezig, invoer niet geverifieerd (not_implemented, #20/#25)\n'
    fi
}

mod_locale_apply() {
    local -a _locale_want missing=() changes=()
    local -A _locale_cfg
    local _locale_state root kind name rc=0
    _locale_require_backup || return
    _locale_desired || return
    _locale_check || return
    root="$(_locale_root)" || return

    # Eerst de lijst lezen: de stappen zelf krijgen nooit de controle-uitvoer als stdin.
    while IFS=$'\t' read -r kind name; do
        if [[ "$kind" == change ]]; then
            changes+=("$name")
        elif [[ "$kind" == missing ]]; then
            missing+=("$name")
        fi
    done <<<"$_locale_state"
    for name in "${changes[@]}"; do
        if [[ "$name" == generate ]]; then
            backup_register locale \
                "$(_locale_path "$root" etc/locale.gen)" \
                "$(_locale_path "$root" var/lib/locales/supported.d/local)" \
                "$(_locale_path "$root" usr/lib/locale/locale-archive)" || return
            if ! LC_ALL=C locale-gen "${missing[@]}" </dev/null; then
                _locale_log ERROR "locale-gen mislukt"
                return 1
            fi
        elif [[ "$name" == environment ]]; then
            _locale_write environment etc/environment || return
        elif [[ "$name" == locale ]]; then
            _locale_write locale etc/default/locale || return
        elif [[ "$name" == adjtime ]]; then
            # RTC-modus vóór de tijdzone: in LOCAL-modus zou een tijdzonewijziging de
            # RTC raken. Alleen /etc/adjtime; nooit hwclock of timedatectl
            # set-local-rtc (schrijft de RTC; B5, eigenaar #18).
            _locale_write adjtime etc/adjtime || return
        elif [[ "$name" != timezone && "$name" != keyboard ]]; then
            _locale_log ERROR "onbekende wijziging: $name"
            return 1
        fi
    done

    if _locale_state_has $'change\ttimezone'; then
        local tzfile
        tzfile="$(_locale_path "$root" etc/timezone)"
        backup_register locale "$(_locale_path "$root" etc/localtime)" "$tzfile" || return
        _locale_py set-localtime --root "$root" --timezone "${_locale_cfg[timezone]}" || return
        if [[ -f "$tzfile" ]]; then
            _locale_write timezone etc/timezone || return
        fi
        _locale_log INFO "tijdzone ingesteld op ${_locale_cfg[timezone]}"
    fi

    if _locale_state_has $'change\tkeyboard'; then
        if _locale_state_has $'blocked\t1'; then
            _locale_log ERROR "not_implemented: toetsenbord niet gewijzigd; LUKS aanwezig en invoer in de initramfs niet geverifieerd (#20, #25)"
            rc=1
        else
            # Console (console-setup) en initramfs lezen /etc/default/keyboard; de
            # initramfs volgt bij de eerstvolgende update-initramfs. Zonder LUKS is er
            # geen buitensluitingsrisico bij het opstarten.
            _locale_write keyboard etc/default/keyboard || return
        fi
    fi

    # Hercontrole: alles wat niet geblokkeerd is, moet nu voldoen.
    _locale_check || return
    if ! _locale_state_has $'ok\t1' && ((rc == 0)); then
        _locale_log ERROR "regionale instellingen voldoen na toepassen nog niet"
        return 1
    fi
    return "$rc"
}

mod_locale_validate() {
    local -a _locale_want
    local -A _locale_cfg
    local _locale_state kind id ok severity detail failed=0
    _locale_desired || return
    _locale_check || return
    while IFS=$'\t' read -r kind id ok severity detail; do
        [[ "$kind" == item ]] || continue
        if [[ "$ok" == 1 ]]; then
            _locale_report check --module locale --id "$id" --severity "$severity" --ok "$detail" </dev/null || return
        else
            _locale_report check --module locale --id "$id" --severity "$severity" --fail "$detail" </dev/null || return
            if [[ "$severity" == critical ]]; then
                failed=1
            fi
        fi
    done <<<"$_locale_state"
    LC_ALL=C locale -a |
        _locale_py check "${_locale_want[@]}" --available-locales - --format json |
        _locale_report section --module locale || return
    return "$failed"
}

mod_locale_drift() {
    local -a _locale_want
    local -A _locale_cfg
    local _locale_state kind id ok severity detail drift=0
    _locale_desired || return 2
    _locale_check || return 2
    while IFS=$'\t' read -r kind id ok severity detail; do
        [[ "$kind" == item && "$ok" == 0 ]] || continue
        printf 'drift\t%s\t%s\n' "$id" "$detail"
        drift=1
    done <<<"$_locale_state"
    return "$drift"
}

mod_locale_managed_paths() {
    _locale_py paths
}
