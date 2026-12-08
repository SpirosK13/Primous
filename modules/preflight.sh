# shellcheck shell=bash
# modules/preflight.sh — algemene systeemvereisten vóór iedere wijziging.
# Eigenaar: #7. Modulecontract: docs/INTERFACES.md.
#
# Controleert alleen (wijzigt niets): Ubuntu en de versie volgens de centrale
# versielijst policy/ubuntu-support.json (B1), rootrechten, benodigde
# hulpprogramma's en de vrije schijfruimte volgens policy/preflight.json.
# Controles van andere eigenaren (Pro: modules/pro.sh, APT-status: modules/packages.sh,
# netwerk #18, wachtwoord #19, LUKS #20) zitten in de preflight van hun eigen module.

mod_preflight_describe() { echo "Systeemvereisten: Ubuntu LTS-versie (centrale lijst), rechten, hulpprogramma's en vrije schijfruimte"; }
mod_preflight_requires() { :; }

# Leest één sleutel uit os-release als data (nooit via 'source').
_preflight_os_value() {
    local key="$1" file="$2" k v
    while IFS='=' read -r k v || [[ -n "$k" ]]; do
        [[ "$k" == "$key" ]] || continue
        v="${v#\"}"
        v="${v%\"}"
        v="${v#\'}"
        v="${v%\'}"
        printf '%s\n' "$v"
        return 0
    done <"$file"
    return 0
}

_preflight_policy() { python3 -I "$PRIMOUS_ROOT/lib/py/policy.py" "$@"; }

_preflight_os() {
    local file id version status supported
    file="$(core_path /etc/os-release)"
    [[ -f "$file" ]] || {
        error "$file ontbreekt; het besturingssysteem is onbekend."
        return 1
    }
    id="$(_preflight_os_value ID "$file")"
    version="$(_preflight_os_value VERSION_ID "$file")"
    if [[ "$id" != "ubuntu" ]]; then
        error "Primous is alleen beschikbaar voor Ubuntu (gevonden: ${id:-onbekend})."
        return 1
    fi
    status="$(_preflight_policy ubuntu-status "$PRIMOUS_ROOT/policy/ubuntu-support.json" "${version:-onbekend}")" || return 1
    supported="$(_preflight_policy ubuntu-list "$PRIMOUS_ROOT/policy/ubuntu-support.json" supported | tr '\n' ' ')" || return 1
    supported="${supported% }"
    case "$status" in
        supported)
            return 0
            ;;
        candidate)
            error "Ubuntu $version wordt niet ondersteund: het is een kandidaat-versie die nog niet is geverifieerd (ondersteund: $supported)."
            ;;
        excluded*)
            error "Ubuntu $version wordt niet ondersteund: uitgesloten wegens ${status#excluded$'\t'} (ondersteund: $supported)."
            ;;
        *)
            error "Ubuntu ${version:-onbekend} wordt niet ondersteund (ondersteund: $supported)."
            ;;
    esac
    return 1
}

_preflight_tools() {
    local tool missing=()
    for tool in apt-get dpkg python3 flock df; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        error "Benodigde hulpprogramma's ontbreken: ${missing[*]}."
        return 1
    fi
}

# Vrije schijfruimte per pad volgens policy/preflight.json (voorlopige grenswaarden).
# Bestaat een pad niet (bijv. geen aparte /boot), dan telt het bestandssysteem van de
# dichtstbijzijnde bovenliggende map.
_preflight_disk() {
    local limits mount mib target avail rc=0
    limits="$(_preflight_policy disk-limits "$PRIMOUS_ROOT/policy/preflight.json")" || return 1
    while IFS=$'\t' read -r mount mib; do
        target="$(core_path "$mount")"
        while [[ ! -d "$target" && "$target" == */* ]]; do
            target="${target%/*}"
            [[ -n "$target" ]] || target="/"
        done
        avail="$(df -Pk -- "$target" | awk 'NR == 2 { print $4 }')" || avail=""
        if [[ ! "$avail" =~ ^[0-9]+$ ]]; then
            error "Vrije schijfruimte op $mount kon niet worden bepaald."
            rc=1
        elif ((avail / 1024 < mib)); then
            error "Onvoldoende vrije schijfruimte op $mount: $((avail / 1024)) MiB vrij, minimaal $mib MiB nodig."
            rc=1
        fi
    done <<<"$limits"
    return "$rc"
}

_preflight_checks() {
    _preflight_os || return 1
    if [[ $EUID -ne 0 ]] && ! core_is_test_context; then
        error "Rootrechten zijn vereist."
        return 1
    fi
    _preflight_tools || return 1
    _preflight_disk || return 1
}

mod_preflight_preflight() { _preflight_checks; }
mod_preflight_plan() { :; }
mod_preflight_apply() { :; }
mod_preflight_validate() { _preflight_checks; }
