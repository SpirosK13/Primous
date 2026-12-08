# shellcheck shell=bash
# modules/apt_sources.sh — pakketvertrouwen (issue #21, eigenaar B4).
#
# Module volgens het modulecontract van docs/INTERFACES.md (eigenaar #7): dit
# bestand definieert uitsluitend functies; `source` heeft geen bijwerkingen.
# Alle beleidslogica staat in lib/py/apt_policy.py (python3 -I, alleen stdlib);
# dit bestand regelt alleen de aanroep en de integratie met #10, #11 en #14.
#
# Integratiestatus (voorbereidende branch, niet op main):
#   - apply:    voert het correctieplan alleen uit als de herstelinterface van
#               #10 (backup_register, atomic_write) geladen is; anders meldt de
#               functie not_implemented en wijzigt niets.
#   - validate: registreert controles via lib/py/report.py (#11); ontbreekt dat,
#               dan meldt de functie not_implemented (fail closed).
#   - config:   leest apt.* via config_get (#14) als dat geladen is; de
#               beveiligingseisen zijn daar vergrendeld en worden hier opnieuw
#               gecontroleerd (geen afzwakking).
#
# Paden: via core_path (#7); in losse moduletests onder PRIMOUS_TEST_ROOT.

mod_apt_sources_describe() {
    printf '%s\n' "Pakketvertrouwen: officiële Ubuntu- en Pro-bronnen via HTTPS met Signed-By (#21)"
}

# Geen module-afhankelijkheden vastgelegd: de module-ID's van Pro/USG (#7, #8)
# en NTS (#18) staan nog niet vast (M-APT-REQ). De orchestrator bepaalt de
# volgorde (runtimestap 12 van Epic #6).
mod_apt_sources_requires() {
    :
}

# Systeemroot: via core_path van #7 (lib/core.sh, testcontext onder de testmap);
# zonder lib/core.sh (losse moduletests) PRIMOUS_TEST_ROOT of /.
mod_apt_sources__root() {
    if declare -F core_path >/dev/null; then
        core_path /
    else
        printf '%s' "${PRIMOUS_TEST_ROOT:-/}"
    fi
}

mod_apt_sources__py() {
    if [[ -z "${PRIMOUS_ROOT:-}" ]]; then
        printf 'apt_sources: FOUT: PRIMOUS_ROOT is niet gezet\n' >&2
        return 2
    fi
    python3 -I "$PRIMOUS_ROOT/lib/py/apt_policy.py" --root "$(mod_apt_sources__root)" "$@"
}

mod_apt_sources__log() {
    local level="$1"
    shift
    case "$level" in
        INFO) declare -F log_info >/dev/null && log_info "$*" && return 0 ;;
        WARN) declare -F log_warn >/dev/null && log_warn "$*" && return 0 ;;
        ERROR) declare -F log_error >/dev/null && log_error "$*" && return 0 ;;
    esac
    if [[ "$level" == ERROR ]] && declare -F error >/dev/null; then
        error "[apt_sources] $*"
        return 0
    fi
    if [[ "$level" == WARN ]] && declare -F warn >/dev/null; then
        warn "[apt_sources] $*"
        return 0
    fi
    printf '%s %s [apt_sources] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$*" >&2
}

mod_apt_sources__arch() {
    local arch
    if ! arch="$(dpkg --print-architecture 2>/dev/null)" || [[ -z "$arch" ]]; then
        mod_apt_sources__log ERROR "architectuur niet te bepalen (dpkg --print-architecture)"
        return 2
    fi
    printf '%s' "$arch"
}

# Controleert de vergrendelde beveiligingseisen uit de configuratie (#14).
# Zonder geladen configuratielaag gelden de waarden uit het beleid in Git.
mod_apt_sources__config_guard() {
    declare -F config_get >/dev/null || return 0
    local key expected value
    for key in https_only:true signature_verification:true unauthorized_ppas:false; do
        expected="${key#*:}"
        key="${key%%:*}"
        value=""
        if ! config_get "apt.$key" value; then
            mod_apt_sources__log ERROR "configuratiesleutel apt.$key niet leesbaar"
            return 2
        fi
        if [[ "$value" != "$expected" ]]; then
            mod_apt_sources__log ERROR "configuratiesleutel apt.$key moet $expected zijn (beveiligingseis, niet af te zwakken)"
            return 2
        fi
    done
}

# Registreert één controle in het rapport (#11). Exitcode 3: rapport niet
# beschikbaar (integratie ontbreekt).
mod_apt_sources__check() {
    local id="$1" severity="$2" result="$3" detail="$4"
    local report="${PRIMOUS_ROOT:-}/lib/py/report.py"
    [[ -f "$report" ]] || return 3
    # report.py (#11) accepteert alleen [a-z0-9_] als controle-ID.
    python3 -I "$report" check --module apt_sources --id "${id//-/_}" --severity "$severity" "--$result" -- "$detail"
}

mod_apt_sources_preflight() {
    local arch
    if ! command -v python3 >/dev/null 2>&1; then
        mod_apt_sources__log ERROR "python3 ontbreekt"
        return 1
    fi
    mod_apt_sources__config_guard || return 1
    arch="$(mod_apt_sources__arch)" || return 1
    if ! mod_apt_sources__py policy-check --network "$PRIMOUS_ROOT/policy/network/apt_sources.json" >/dev/null; then
        mod_apt_sources__log ERROR "pakketbronbeleid of netwerkbeleid ongeldig"
        return 1
    fi
    # Alleen lezen: controleert of release en architectuur in het beleid staan.
    if ! mod_apt_sources__py render --arch "$arch" >/dev/null; then
        mod_apt_sources__log ERROR "Ubuntu-release of architectuur niet ondersteund door het pakketbronbeleid"
        return 1
    fi
}

mod_apt_sources_plan() {
    local arch
    arch="$(mod_apt_sources__arch)" || return 1
    printf '%s\n' "Pakketbronnen: officiële Ubuntu- en Pro-bronnen via HTTPS met Signed-By; goedgekeurde deploymentbronnen blijven behouden."
    mod_apt_sources__py plan --arch "$arch" --format text | sed 's/^/  /'
}

# Read-only controle voor een bepaalde fase, voor integratie door #18 (B5,
# minimale veilige initialisatie: fase initial) en #7 (Pro-stap: fase pro).
# Geeft 0 als er geen kritieke bevindingen zijn.
mod_apt_sources_check_phase() {
    local phase="${1:-}" arch
    case "$phase" in
        initial | pro | final) ;;
        *)
            mod_apt_sources__log ERROR "onbekende fase: $phase"
            return 2
            ;;
    esac
    arch="$(mod_apt_sources__arch)" || return 2
    mod_apt_sources__py audit --arch "$arch" --phase "$phase" --format text
}

mod_apt_sources_apply() {
    local arch action path rc=0
    mod_apt_sources__config_guard || return 1
    if ! declare -F backup_register >/dev/null || ! declare -F atomic_write >/dev/null; then
        mod_apt_sources__log ERROR "not_implemented: correctie van pakketbronnen vereist de herstelinterface van #10 (backup_register, atomic_write); niets gewijzigd"
        return 1
    fi
    arch="$(mod_apt_sources__arch)" || return 1

    local -a plan=()
    mapfile -d '' -t plan < <(mod_apt_sources__py plan --arch "$arch" --format nul)
    wait "$!" || {
        mod_apt_sources__log ERROR "correctieplan niet te bepalen"
        return 1
    }

    local root
    root="$(mod_apt_sources__root)"
    root="${root%/}"
    local i
    for ((i = 0; i + 1 < ${#plan[@]}; i += 2)); do
        action="${plan[i]}"
        path="${plan[i + 1]}"
        case "$action" in
            keep) ;;
            write | disable)
                backup_register apt_sources "$root$path" || return 1
                mod_apt_sources__py content --arch "$arch" --path "$path" |
                    atomic_write "$root$path" 0644 root:root \
                        python3 -I "$PRIMOUS_ROOT/lib/py/apt_policy.py" --root "$(mod_apt_sources__root)" \
                        check-file --arch "$arch" --target "$path" || return 1
                mod_apt_sources__log INFO "$action: $path"
                ;;
            remove)
                backup_register apt_sources "$root$path" || return 1
                rm -f -- "$root$path" || return 1
                mod_apt_sources__log INFO "verwijderd: $path"
                ;;
            manual)
                mod_apt_sources__log ERROR "handmatige correctie nodig: $path"
                rc=1
                ;;
            *)
                mod_apt_sources__log ERROR "onbekende planactie: $action"
                return 1
                ;;
        esac
    done
    ((rc == 0)) || return 1
    # Hercontrole na de correctie; een kritieke afwijking laat #10 herstellen.
    mod_apt_sources__py audit --arch "$arch" --phase final >/dev/null
}

mod_apt_sources_validate() {
    local arch out line rc=0 crc missing_report=0 id severity detail
    arch="$(mod_apt_sources__arch)" || return 1
    out="$(mod_apt_sources__py audit --arch "$arch" --phase final --format text)" || rc=$?
    if ((rc == 2)); then
        mod_apt_sources__log ERROR "pakketbronbeleid niet te controleren"
        return 1
    fi
    while IFS= read -r line; do
        [[ "$line" =~ ^(CRITICAL|WARNING)\ +([a-z0-9-]+):\ (.*)$ ]] || continue
        severity="${BASH_REMATCH[1],,}"
        id="${BASH_REMATCH[2]}"
        detail="${BASH_REMATCH[3]}"
        crc=0
        mod_apt_sources__check "$id" "$severity" fail "$detail" || crc=$?
        case "$crc" in
            0) ;;
            3) missing_report=1 ;;
            *) return 1 ;;
        esac
        if [[ "$severity" == critical ]]; then
            mod_apt_sources__log ERROR "$detail"
        else
            mod_apt_sources__log WARN "$detail"
        fi
    done <<<"$out"
    if ((rc == 0)); then
        crc=0
        mod_apt_sources__check package-trust critical ok "pakketbronnen conform beleid" || crc=$?
        case "$crc" in
            0) ;;
            3) missing_report=1 ;;
            *) return 1 ;;
        esac
    fi
    if ((missing_report == 1)); then
        mod_apt_sources__log ERROR "not_implemented: controles kunnen niet in het rapport worden geregistreerd (lib/py/report.py, #11)"
        return 1
    fi
    ((rc == 0))
}
