# shellcheck shell=bash
# modules/auto_updates.sh — automatische beveiligingsupdates (issue #22, eigenaar B4).
#
# Module volgens het modulecontract van docs/INTERFACES.md (eigenaar #7): dit
# bestand definieert uitsluitend functies; `source` heeft geen bijwerkingen.
# Beleidslogica en gewenste inhoud staan in lib/py/updates_policy.py
# (python3 -I, alleen stdlib).
#
# Beheerde bestanden (zie policy/unattended-upgrades.json):
#   /etc/apt/apt.conf.d/52primous-unattended-upgrades   origins, geen herstart
#   /etc/apt/apt.conf.d/21primous-periodic              dagelijkse uitvoering
#   /etc/systemd/system/apt-daily{,-upgrade}.service.d/50-primous-lock.conf
#                                                       ronde overslaan bij lock
#
# Integratiestatus (voorbereidende branch, niet op main):
#   - apply:    alleen met de herstelinterface van #10 (backup_register,
#               atomic_write); anders not_implemented, niets gewijzigd.
#               Installatie van unattended-upgrades en het inschakelen van de
#               timers gebeuren niet automatisch (not_implemented / handmatig).
#   - validate: registreert controles via lib/py/report.py (#11); ontbreekt
#               dat, dan not_implemented (fail closed). Zonder het
#               pakketbronbeleid van #21 is de origincontrole kritiek.
#   - config:   updates.* via config_get (#14), vergrendelde eisen.
#
# Paden: alleen onder PRIMOUS_TEST_ROOT als die gezet is (tests); anders /.

mod_auto_updates_describe() {
    printf '%s\n' "Automatische beveiligingsupdates: unattended-upgrades voor Ubuntu- en Pro/ESM-beveiligingsupdates, zonder herstart (#22)"
}

# Het pakketbronbeleid (#21, module apt_sources) moet eerder in de keten
# geslaagd zijn. Zolang apt_sources in de keten `gepland` is, weigert
# `--module auto_updates` (fail closed).
mod_auto_updates_requires() {
    printf '%s\n' apt_sources
}

# Systeemroot: via core_path van #7 (lib/core.sh, testcontext onder de testmap);
# zonder lib/core.sh (losse moduletests) PRIMOUS_TEST_ROOT of /.
mod_auto_updates__root() {
    if declare -F core_path >/dev/null; then
        core_path /
    else
        printf '%s' "${PRIMOUS_TEST_ROOT:-/}"
    fi
}

mod_auto_updates__py() {
    if [[ -z "${PRIMOUS_ROOT:-}" ]]; then
        printf 'auto_updates: FOUT: PRIMOUS_ROOT is niet gezet\n' >&2
        return 2
    fi
    python3 -I "$PRIMOUS_ROOT/lib/py/updates_policy.py" --root "$(mod_auto_updates__root)" "$@"
}

mod_auto_updates__log() {
    local level="$1"
    shift
    case "$level" in
        INFO) declare -F log_info >/dev/null && log_info "$*" && return 0 ;;
        WARN) declare -F log_warn >/dev/null && log_warn "$*" && return 0 ;;
        ERROR) declare -F log_error >/dev/null && log_error "$*" && return 0 ;;
    esac
    if [[ "$level" == ERROR ]] && declare -F error >/dev/null; then
        error "[auto_updates] $*"
        return 0
    fi
    if [[ "$level" == WARN ]] && declare -F warn >/dev/null; then
        warn "[auto_updates] $*"
        return 0
    fi
    printf '%s %s [auto_updates] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$*" >&2
}

# Vergrendelde eisen uit de configuratie (#14); zonder configuratielaag gelden
# de waarden uit het beleid in Git.
mod_auto_updates__config_guard() {
    declare -F config_get >/dev/null || return 0
    local key expected value
    for key in security_updates:true regular_updates:false automatic_reboot:false; do
        expected="${key#*:}"
        key="${key%%:*}"
        value=""
        if ! config_get "updates.$key" value; then
            mod_auto_updates__log ERROR "configuratiesleutel updates.$key niet leesbaar"
            return 2
        fi
        if [[ "$value" != "$expected" ]]; then
            mod_auto_updates__log ERROR "configuratiesleutel updates.$key moet $expected zijn (beveiligingseis, niet af te zwakken)"
            return 2
        fi
    done
}

# Exitcode 3: rapport (#11) niet beschikbaar.
mod_auto_updates__check() {
    local id="$1" severity="$2" result="$3" detail="$4"
    local report="${PRIMOUS_ROOT:-}/lib/py/report.py"
    [[ -f "$report" ]] || return 3
    # report.py (#11) accepteert alleen [a-z0-9_] als controle-ID.
    python3 -I "$report" check --module auto_updates --id "${id//-/_}" --severity "$severity" "--$result" -- "$detail"
}

mod_auto_updates__package_installed() {
    local pkg status
    pkg="$(mod_auto_updates__py package | tr -d '\0')" || return 2
    # shellcheck disable=SC2016  # ${Status} is een dpkg-query-veld, geen shellvariabele
    status="$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null)" || return 1
    [[ "$status" == "install ok installed" ]]
}

# Geeft beheerde paden die afwijken van de gewenste inhoud, NUL-gescheiden.
mod_auto_updates__changed_paths() {
    local root path
    root="$(mod_auto_updates__root)"
    root="${root%/}"
    local -a paths=()
    mapfile -d '' -t paths < <(mod_auto_updates__py managed-paths)
    wait "$!" || return 2
    ((${#paths[@]} > 0)) || return 2
    for path in "${paths[@]}"; do
        if [[ -f "$root$path" && ! -L "$root$path" ]] &&
            mod_auto_updates__py check-file --target "$path" "$root$path" 2>/dev/null; then
            continue
        fi
        printf '%s\0' "$path"
    done
}

mod_auto_updates_preflight() {
    if ! command -v python3 >/dev/null 2>&1; then
        mod_auto_updates__log ERROR "python3 ontbreekt"
        return 1
    fi
    mod_auto_updates__config_guard || return 1
    if ! mod_auto_updates__py policy-check --network "$PRIMOUS_ROOT/policy/network/auto_updates.json" >/dev/null; then
        mod_auto_updates__log ERROR "updatebeleid of netwerkbeleid ongeldig"
        return 1
    fi
    if ! mod_auto_updates__py managed-paths >/dev/null; then
        mod_auto_updates__log ERROR "Ubuntu-release niet ondersteund door het updatebeleid"
        return 1
    fi
    if ! mod_auto_updates__package_installed; then
        mod_auto_updates__log ERROR "not_implemented: unattended-upgrades is niet geïnstalleerd; installatie via de vertrouwde pakketroute (#21, #7) is nog niet geïntegreerd"
        return 1
    fi
}

mod_auto_updates_plan() {
    local -a changed=()
    local path
    mapfile -d '' -t changed < <(mod_auto_updates__changed_paths)
    wait "$!" || return 1
    printf '%s\n' "Automatische beveiligingsupdates: dagelijks via unattended-upgrades, alleen Ubuntu-security en Ubuntu Pro ESM; geen automatische herstart."
    if ((${#changed[@]} == 0)); then
        printf '  %s\n' "geen wijzigingen nodig"
        return 0
    fi
    for path in "${changed[@]}"; do
        printf '  write    %s\n' "$path"
    done
}

mod_auto_updates_apply() {
    local path root reload=0
    mod_auto_updates__config_guard || return 1
    if ! declare -F backup_register >/dev/null || ! declare -F atomic_write >/dev/null; then
        mod_auto_updates__log ERROR "not_implemented: configuratie van unattended-upgrades vereist de herstelinterface van #10 (backup_register, atomic_write); niets gewijzigd"
        return 1
    fi
    if ! mod_auto_updates__package_installed; then
        mod_auto_updates__log ERROR "not_implemented: unattended-upgrades is niet geïnstalleerd; niets gewijzigd"
        return 1
    fi
    root="$(mod_auto_updates__root)"
    root="${root%/}"
    local -a changed=()
    mapfile -d '' -t changed < <(mod_auto_updates__changed_paths)
    wait "$!" || {
        mod_auto_updates__log ERROR "beheerde paden niet te bepalen"
        return 1
    }
    for path in "${changed[@]}"; do
        backup_register auto_updates "$root$path" || return 1
        mkdir -p -- "$(dirname -- "$root$path")" || return 1
        mod_auto_updates__py content --path "$path" |
            atomic_write "$root$path" 0644 root:root \
                python3 -I "$PRIMOUS_ROOT/lib/py/updates_policy.py" --root "$(mod_auto_updates__root)" \
                check-file --target "$path" || return 1
        mod_auto_updates__log INFO "geschreven: $path"
        [[ "$path" == /etc/systemd/* ]] && reload=1
    done
    if ((reload == 1)); then
        systemctl daemon-reload || return 1
    fi
    # Hercontrole van de beheerde bestanden; een afwijking laat #10 herstellen.
    mod_auto_updates__py drift >/dev/null
}

mod_auto_updates_validate() {
    local out line rc=0 crc missing_report=0 id severity detail timer state
    out="$(apt-config dump | mod_auto_updates__py audit --dump - --format text)" || rc=$?
    if ((rc == 2)); then
        mod_auto_updates__log ERROR "updatebeleid niet te controleren"
        return 1
    fi
    local -a checks=()
    while IFS= read -r line; do
        [[ "$line" =~ ^(CRITICAL|WARNING)\ +([a-z0-9-]+):\ (.*)$ ]] || continue
        checks+=("${BASH_REMATCH[2]}" "${BASH_REMATCH[1],,}" "${BASH_REMATCH[3]}")
    done <<<"$out"

    local -a timers=()
    mapfile -d '' -t timers < <(mod_auto_updates__py timers)
    for timer in "${timers[@]}"; do
        state="$(systemctl is-enabled "$timer" 2>/dev/null)" || true
        if [[ "$state" != enabled ]]; then
            checks+=(timer-disabled critical "$timer is niet ingeschakeld (${state:-onbekend}); geen automatische inschakeling")
            rc=1
        fi
    done
    if ! mod_auto_updates__package_installed; then
        checks+=(package-missing critical "unattended-upgrades is niet geïnstalleerd")
        rc=1
    fi

    local i
    for ((i = 0; i < ${#checks[@]}; i += 3)); do
        id="${checks[i]}"
        severity="${checks[i + 1]}"
        detail="${checks[i + 2]}"
        crc=0
        mod_auto_updates__check "$id" "$severity" fail "$detail" || crc=$?
        case "$crc" in
            0) ;;
            3) missing_report=1 ;;
            *) return 1 ;;
        esac
        if [[ "$severity" == critical ]]; then
            mod_auto_updates__log ERROR "$detail"
        else
            mod_auto_updates__log WARN "$detail"
        fi
    done
    if ((rc == 0)); then
        crc=0
        mod_auto_updates__check security-updates critical ok "automatische beveiligingsupdates conform beleid" || crc=$?
        case "$crc" in
            0) ;;
            3) missing_report=1 ;;
            *) return 1 ;;
        esac
    fi
    if ((missing_report == 1)); then
        mod_auto_updates__log ERROR "not_implemented: controles kunnen niet in het rapport worden geregistreerd (lib/py/report.py, #11)"
        return 1
    fi
    ((rc == 0))
}
