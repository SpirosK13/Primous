#!/usr/bin/env bash
# bootstrap.sh — centrale orchestrator van Primous. Voert standaard de volledige
# verplichte keten uit (preflight, één bevestiging, Ubuntu Pro, apt-updates, CIS
# Level 1 Workstation via USG, firewall, CIS-audit); zie docs/ARCHITECTURE.md.
#
# Gebruik: ./bootstrap.sh [opties]   (vraagt zelf om sudo indien nodig)
#
# Opties:
#   --module ID           Precies één module uitvoeren (onderhoud of diagnose), met
#                         preflight en controle van de vereiste modules. Geldt nooit
#                         als volledige bootstrap. Zie --list-modules.
#   --list-modules        Modules, vereisten en eigenaren tonen (zonder root)
#   --audit-only          Diagnostische modus, geen hardening: 'usg fix' en firewall
#                         niet, alleen 'usg audit'. Pro-koppeling, updates en
#                         USG-installatie gebeuren wel. Geldt nooit als volledige
#                         bootstrap.
#   --skip-cis            Verouderd, niet voor normaal gebruik: gelijk aan
#                         '--module packages' (alleen apt-updates)
#   --pro-token-file FILE Ubuntu Pro koppelen met het token uit FILE (eigenaar root,
#                         rechten 600 of 400, geen symlink)
#   -y, --yes             Niet om bevestiging vragen; alle controles blijven actief
#   -V, --version         Versie tonen
#   -h, --help            Deze hulp tonen
#
# Exitcodes: 0 uitgevoerd (of bevestiging afgewezen, niets gewijzigd), 1 fout
# tijdens de uitvoering, 2 ongeldig gebruik, 3 geweigerd in de preflight (niets
# gewijzigd), 4 er is al een andere Primous-uitvoering actief.

set -euo pipefail
shopt -s inherit_errexit

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/core.sh
. "$SCRIPT_DIR/lib/core.sh"
# shellcheck source=lib/lock.sh
. "$SCRIPT_DIR/lib/lock.sh"
# shellcheck source=lib/pro.sh
. "$SCRIPT_DIR/lib/pro.sh"

# --- De keten ------------------------------------------------------------------
# Eén geordende lijst in de runtimevolgorde van Epic #6. Per regel:
#   ID  TYPE  EIGENAAR  MODI
# TYPE    module   modules/ID.sh volgens het modulecontract (docs/INTERFACES.md)
#         gepland  nog niet geïntegreerd: meldt not_implemented, nooit succes
# MODI    full     volledige keten (standaard)
#         audit    --audit-only (diagnostisch)
#         altijd   afrondingshook, ook bij --module
readonly CHAIN=(
    "config        gepland #14 full"
    "preflight     module  #7  full,audit"
    "backup        gepland #10 full"
    "netprep       gepland #18 full"
    "pro           module  #7  full,audit"
    "packages      module  #7  full,audit"
    "usg           module  #8  full,audit"
    "cis           module  #8  full"
    "cis_baseline  gepland #8  full"
    "locale        gepland #15 full"
    "fqdn          gepland #16 full"
    "dns           gepland #17 full"
    "nts           gepland #18 full"
    "apt_sources   gepland #21 full"
    "auto_updates  gepland #22 full"
    "firewall      module  #9  full"
    "password      gepland #19 full"
    "luks          gepland #20 full"
    "cis_audit     module  #8  full,audit"
    "validation    module  #23 full"
    "report        gepland #11 full"
    "reboot        module  #24 full,audit,altijd"
)

declare -A CHAIN_TYPE=() CHAIN_OWNER=() CHAIN_MODES=() STEP_STATUS=()
CHAIN_IDS=()
for _entry in "${CHAIN[@]}"; do
    read -r _id _type _owner _modes <<<"$_entry"
    CHAIN_IDS+=("$_id")
    CHAIN_TYPE[$_id]="$_type"
    CHAIN_OWNER[$_id]="$_owner"
    CHAIN_MODES[$_id]="$_modes"
done
unset _entry _id _type _owner _modes

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

has_mode() { [[ ",${CHAIN_MODES[$1]}," == *",$2,"* ]]; }

# Laadt modules/ID.sh en controleert dat alle contractfuncties bestaan.
load_module() {
    local id="$1" fn file="$SCRIPT_DIR/modules/$1.sh"
    declare -F "mod_${id}_apply" >/dev/null && return 0
    [[ -f "$file" ]] || die "Module $id ontbreekt ($file)."
    # shellcheck source=/dev/null
    . "$file"
    for fn in describe requires preflight plan apply validate; do
        declare -F "mod_${id}_$fn" >/dev/null || die "Module $id mist de functie mod_${id}_$fn."
    done
}

# --- Actuele hercontrole voor de eindvalidatie (#23) ------------------------------
# Voert vlak vóór de eindvalidatie de alleen-lezen 'validate' van iedere eerdere fase
# van de volledige keten opnieuw uit, elk als afzonderlijk proces (zodat 'set -e' in de
# module werkzaam blijft; stdin /dev/null), begrensd door
# timeouts.module_validate_seconds uit policy/validation.json. Een geplande fase is
# not_implemented. De uitkomst staat in
# CHAIN_RECHECK ("ID TYPE EIGENAAR RESULTAAT", RESULTAAT ok, failed, timeout,
# not_implemented of missing) en wordt gelezen door modules/validation.sh. Zo roepen
# modules elkaar nooit rechtstreeks aan.
CHAIN_RECHECK=()
chain_recheck() {
    local target="$1" id limit pid deadline rc result
    limit="$(python3 -I "$SCRIPT_DIR/lib/py/validation.py" timeout "$SCRIPT_DIR/policy/validation.json" \
        module_validate_seconds)"
    CHAIN_RECHECK=()
    for id in "${CHAIN_IDS[@]}"; do
        [[ "$id" != "$target" ]] || break
        has_mode "$id" full || continue
        if [[ "${CHAIN_TYPE[$id]}" != "module" ]]; then
            CHAIN_RECHECK+=("$id gepland ${CHAIN_OWNER[$id]} not_implemented")
            continue
        fi
        if [[ ! -f "$SCRIPT_DIR/modules/$id.sh" ]]; then
            CHAIN_RECHECK+=("$id module ${CHAIN_OWNER[$id]} missing")
            continue
        fi
        load_module "$id"
        rc=0
        # Eigen procesgroep (set -m), zodat bij een timeout ook kindprocessen stoppen.
        set -m
        "mod_${id}_validate" </dev/null &
        pid=$!
        set +m
        deadline=$((SECONDS + limit))
        while kill -0 "$pid" 2>/dev/null && ((SECONDS < deadline)); do
            sleep 0.1
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill -TERM -- "-$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            result=timeout
            error "Hercontrole van $id duurde langer dan $limit s; afgebroken."
        else
            wait "$pid" || rc=$?
            result=failed
            [[ $rc -ne 0 ]] || result=ok
        fi
        CHAIN_RECHECK+=("$id module ${CHAIN_OWNER[$id]} $result")
    done
}

# Zet REQUIRED op alle (transitief) vereiste modules van ID, zonder ID zelf.
REQUIRED=()
requires_closure() {
    local -a todo=("$1") reqs
    local id req
    while [[ ${#todo[@]} -gt 0 ]]; do
        id="${todo[0]}"
        todo=("${todo[@]:1}")
        load_module "$id"
        mapfile -t reqs < <("mod_${id}_requires")
        for req in "${reqs[@]}"; do
            [[ -n "$req" && "$req" != "$1" ]] || continue
            if [[ "${CHAIN_TYPE[$req]:-}" != "module" ]]; then
                die "Module $id vereist onbekende module '$req'."
            fi
            if [[ " ${REQUIRED[*]} " != *" $req "* ]]; then
                REQUIRED+=("$req")
                todo+=("$req")
            fi
        done
    done
}

list_modules() {
    local id
    printf '%-13s %-8s %-6s %-20s %-12s %s\n' ID TYPE EIGENAAR MODI VEREIST BESCHRIJVING
    for id in "${CHAIN_IDS[@]}"; do
        if [[ "${CHAIN_TYPE[$id]}" == "module" ]]; then
            load_module "$id"
            printf '%-13s %-8s %-8s %-20s %-12s %s\n' "$id" module "${CHAIN_OWNER[$id]}" "${CHAIN_MODES[$id]}" \
                "$("mod_${id}_requires" | paste -sd, -)" "$("mod_${id}_describe")"
        else
            printf '%-13s %-8s %-8s %-20s %-12s %s\n' "$id" gepland "${CHAIN_OWNER[$id]}" "${CHAIN_MODES[$id]}" - \
                "Nog niet geïntegreerd (not_implemented)"
        fi
    done
}

# --- Opties verwerken (vóór sudo, zodat --help en --version geen root vragen) ----
MODE="full"
MODULE=""
ASSUME_YES=0
SKIP_CIS=0
AUDIT_ONLY=0
PRIMOUS_PRO_TOKEN_FILE=""
ORIG_ARGS=("$@")

while [[ $# -gt 0 ]]; do
    case "$1" in
        --module)
            [[ $# -ge 2 && -n "$2" ]] || die_usage "--module verwacht een module-ID (zie --list-modules)."
            MODULE="$2"
            shift
            ;;
        --list-modules)
            list_modules
            exit 0
            ;;
        --skip-cis) SKIP_CIS=1 ;;
        --audit-only) AUDIT_ONLY=1 ;;
        --pro-token-file)
            [[ $# -ge 2 && -n "$2" ]] || die_usage "--pro-token-file verwacht een bestand."
            if [[ "$2" == /* ]]; then
                PRIMOUS_PRO_TOKEN_FILE="$2"
            else
                PRIMOUS_PRO_TOKEN_FILE="$PWD/$2"
            fi
            shift
            ;;
        -y | --yes) ASSUME_YES=1 ;;
        -V | --version)
            core_version "$SCRIPT_DIR"
            exit 0
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            error "Onbekende optie: $1"
            usage >&2
            exit "$PRIMOUS_EXIT_USAGE"
            ;;
    esac
    shift
done

if [[ $((SKIP_CIS + AUDIT_ONLY + (${#MODULE} > 0 ? 1 : 0))) -gt 1 ]]; then
    die_usage "--module, --audit-only en --skip-cis kunnen niet worden gecombineerd."
fi
if [[ $SKIP_CIS -eq 1 ]]; then
    MODULE="packages"
fi
if [[ -n "$MODULE" ]]; then
    MODE="module"
    [[ -n "${CHAIN_TYPE[$MODULE]:-}" ]] || die_usage "Onbekende module '$MODULE' (zie --list-modules)."
    [[ "${CHAIN_TYPE[$MODULE]}" == "module" ]] ||
        die_usage "Module '$MODULE' is nog niet geïmplementeerd (gepland in ${CHAIN_OWNER[$MODULE]})."
elif [[ $AUDIT_ONLY -eq 1 ]]; then
    MODE="audit-only"
fi

# --- Selectie uit de keten -----------------------------------------------------
SELECTED=()
for id in "${CHAIN_IDS[@]}"; do
    case "$MODE" in
        full) mode_tag=full ;;
        audit-only) mode_tag=audit ;;
        *) mode_tag=altijd ;;
    esac
    if [[ "$id" == "$MODULE" ]] || has_mode "$id" "$mode_tag"; then
        SELECTED+=("$id")
    fi
done
if [[ -n "$PRIMOUS_PRO_TOKEN_FILE" && " ${SELECTED[*]} " != *" pro "* ]]; then
    die_usage "--pro-token-file is alleen bruikbaar als de module pro wordt uitgevoerd."
fi

# --- Initialisatie -------------------------------------------------------------
core_test_context_init
if core_needs_elevation; then
    exec sudo -- "$0" "${ORIG_ARGS[@]}"
fi
core_init_context "$MODE" "$ASSUME_YES" "$SCRIPT_DIR"
trap core_on_exit EXIT

echo "primous bootstrap $(core_version "$SCRIPT_DIR")"
echo "Uitvoering $PRIMOUS_RUN_ID, modus $PRIMOUS_MODE${MODULE:+ ($MODULE)}, namens $PRIMOUS_ORIG_USER (uid $PRIMOUS_ORIG_UID)"
if [[ $SKIP_CIS -eq 1 ]]; then
    warn "--skip-cis is verouderd en niet bedoeld voor normaal gebruik; dit is '--module packages' (alleen apt-updates, geen volledige bootstrap)."
fi

lock_rc=0
lock_acquire primous || lock_rc=$?
if [[ $lock_rc -eq 1 ]]; then
    error "Er is al een andere Primous-uitvoering actief ($(lock_holder primous || echo 'onbekend')); er is niets gewijzigd."
    exit "$PRIMOUS_EXIT_LOCKED"
elif [[ $lock_rc -ne 0 ]]; then
    die "De lock $PRIMOUS_RUN_DIR/primous.lock kon niet worden aangemaakt."
fi

for id in "${SELECTED[@]}"; do
    if [[ "${CHAIN_TYPE[$id]}" == "module" ]]; then
        load_module "$id"
    fi
done
if [[ "$MODE" == "module" ]]; then
    requires_closure "$MODULE"
fi

# --- Preflight: alleen lezen; een weigering stopt vóór iedere wijziging (exitcode 3) --
step "Preflight"
for id in "${REQUIRED[@]}"; do
    core_set_phase preflight "vereiste module $id"
    "mod_${id}_validate"
done
for id in "${SELECTED[@]}"; do
    [[ "${CHAIN_TYPE[$id]}" == "module" ]] || continue
    core_set_phase preflight "$id"
    "mod_${id}_preflight"
done
core_set_phase init
echo "Preflight geslaagd."

# --- Overzicht en één bevestiging ------------------------------------------------
PLAN=""
PLANNED=()
for id in "${SELECTED[@]}"; do
    if [[ "${CHAIN_TYPE[$id]}" == "module" ]]; then
        PLAN+="$("mod_${id}_plan")"$'\n'
    else
        PLANNED+=("$id (${CHAIN_OWNER[$id]})")
    fi
done
PLAN="$(sed '/^$/d' <<<"$PLAN")"

if [[ -n "$PLAN" ]]; then
    step "Overzicht van de beoogde wijzigingen"
    printf '%s\n' "$PLAN"
    if [[ ${#PLANNED[@]} -gt 0 ]]; then
        echo "Nog niet geïmplementeerd (worden gemeld als not_implemented): ${PLANNED[*]}"
    fi
    if [[ $PRIMOUS_ASSUME_YES -eq 1 ]]; then
        echo "Bevestiging overgeslagen (--yes)."
    elif [[ $PRIMOUS_INTERACTIVE -eq 1 ]]; then
        answer=""
        read -r -p "Doorgaan? [j/N] " answer || answer=""
        if [[ ! "$answer" =~ ^[jJyY]$ ]]; then
            echo "Afgewezen; er is niets gewijzigd."
            exit 0
        fi
    else
        die_usage "Bevestiging vereist, maar er is geen terminal. Gebruik --yes; er is niets gewijzigd."
    fi
fi

# --- Uitvoering in ketenvolgorde -------------------------------------------------
for id in "${SELECTED[@]}"; do
    if [[ "${CHAIN_TYPE[$id]}" != "module" ]]; then
        STEP_STATUS[$id]="not_implemented"
        continue
    fi
    core_set_phase apply "$id"
    if [[ "$id" == "validation" ]]; then
        chain_recheck "$id"
    fi
    "mod_${id}_apply"
    "mod_${id}_validate"
    STEP_STATUS[$id]="ok"
done
core_set_phase "done"

# --- Afronden ------------------------------------------------------------------
step "Klaar"
OK_STEPS=()
NI_STEPS=()
for id in "${SELECTED[@]}"; do
    if [[ "${STEP_STATUS[$id]}" == "ok" ]]; then
        OK_STEPS+=("$id")
    else
        NI_STEPS+=("$id (${CHAIN_OWNER[$id]})")
    fi
done
echo "Geslaagd: ${OK_STEPS[*]}"
case "$PRIMOUS_MODE" in
    full)
        if [[ ${#NI_STEPS[@]} -gt 0 ]]; then
            echo "not_implemented (gepland): ${NI_STEPS[*]}"
            warn "Niet alle verplichte fasen zijn geïmplementeerd: deze uitvoering geldt niet als gevalideerde bootstrap."
        fi
        ;;
    audit-only)
        warn "Diagnostische modus (--audit-only): dit is geen volledige bootstrap."
        ;;
    module)
        warn "Gedeeltelijke uitvoering (--module $MODULE): dit is geen volledige bootstrap."
        ;;
esac
lock_release primous
