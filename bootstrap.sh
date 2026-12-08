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
#   --reboot              Toestemming om na een volledige uitvoering te herstarten als
#                         dat nodig is. Zonder deze optie wordt nooit herstart, ook
#                         niet met --yes; er volgt dan alleen een melding.
#   --revalidate          Eenmalige hervalidatie na een herstart (normaal gestart door
#                         de dienst primous-revalidate.service); wijzigt niets aan het
#                         systeem en herstart nooit
#   --retry               Met --revalidate: een eerder mislukte hervalidatie handmatig
#                         opnieuw proberen (herstelroute)
#   --pro-token-file FILE Ubuntu Pro koppelen met het token uit FILE (eigenaar root,
#                         rechten 600 of 400, geen symlink)
#   -y, --yes             Niet om bevestiging vragen; alle controles blijven actief
#   -V, --version         Versie tonen
#   -h, --help            Deze hulp tonen
#
# Exitcodes: 0 uitgevoerd (of bevestiging afgewezen, niets gewijzigd), 1 fout
# tijdens de uitvoering of mislukte hervalidatie, 2 ongeldig gebruik, 3 geweigerd in
# de preflight (niets gewijzigd; ook: herstart en hervalidatie staan nog open), 4 er is
# al een andere Primous-uitvoering actief.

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
#         herval   hervalidatie na herstart (--revalidate): alleen 'validate' (#24)
readonly CHAIN=(
    "config        gepland #14 full"
    "preflight     module  #7  full,audit,herval"
    "backup        gepland #10 full"
    "netprep       gepland #18 full"
    "pro           module  #7  full,audit,herval"
    "packages      module  #7  full,audit,herval"
    "usg           module  #8  full,audit,herval"
    "cis           module  #8  full,herval"
    "cis_baseline  gepland #8  full"
    "locale        gepland #15 full"
    "fqdn          gepland #16 full"
    "dns           gepland #17 full"
    "nts           gepland #18 full"
    "apt_sources   gepland #21 full"
    "auto_updates  gepland #22 full"
    "firewall      module  #9  full,herval"
    "password      gepland #19 full"
    "luks          gepland #20 full"
    "cis_audit     module  #8  full,audit"
    "cis_postboot  gepland #8  herval"
    "validation    gepland #23 full,herval"
    "report        gepland #11 full"
    "reboot        module  #24 full,audit,altijd,herval"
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
REVALIDATE=0
RETRY=0
PRIMOUS_ALLOW_REBOOT=0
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
        --reboot) PRIMOUS_ALLOW_REBOOT=1 ;;
        --revalidate) REVALIDATE=1 ;;
        --retry) RETRY=1 ;;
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

if [[ $((SKIP_CIS + AUDIT_ONLY + REVALIDATE + (${#MODULE} > 0 ? 1 : 0))) -gt 1 ]]; then
    die_usage "--module, --audit-only, --revalidate en --skip-cis kunnen niet worden gecombineerd."
fi
if [[ $RETRY -eq 1 && $REVALIDATE -eq 0 ]]; then
    die_usage "--retry is alleen bruikbaar met --revalidate."
fi
if [[ $PRIMOUS_ALLOW_REBOOT -eq 1 && $((SKIP_CIS + AUDIT_ONLY + REVALIDATE + ${#MODULE})) -gt 0 ]]; then
    die_usage "--reboot is alleen toegestaan bij een volledige uitvoering; de hervalidatie herstart nooit."
fi
if [[ $REVALIDATE -eq 1 && -n "$PRIMOUS_PRO_TOKEN_FILE" ]]; then
    die_usage "--pro-token-file is niet bruikbaar met --revalidate."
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
elif [[ $REVALIDATE -eq 1 ]]; then
    MODE="revalidate"
fi
# Gelezen door modules/reboot.sh (#24); --yes is nooit een herstarttoestemming.
readonly PRIMOUS_ALLOW_REBOOT

# --- Selectie uit de keten -----------------------------------------------------
SELECTED=()
for id in "${CHAIN_IDS[@]}"; do
    case "$MODE" in
        full) mode_tag=full ;;
        audit-only) mode_tag=audit ;;
        revalidate) mode_tag=herval ;;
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

# --- Hervalidatie na herstart (#24): alleen 'validate', geen wijzigingen, geen herstart --
if [[ "$MODE" == "revalidate" ]]; then
    core_set_phase revalidate
    step "Hervalidatie na herstart"
    reboot_revalidate_begin "$RETRY"
    FAILED_STEPS=()
    NI_STEPS=()
    OK_STEPS=()
    for id in "${SELECTED[@]}"; do
        if [[ "${CHAIN_TYPE[$id]}" != "module" ]]; then
            NI_STEPS+=("$id (${CHAIN_OWNER[$id]})")
            continue
        fi
        core_set_phase revalidate "$id"
        # Als achtergrondtaak, zodat 'set -e' binnen de module werkzaam blijft en een
        # mislukking toch kan worden vastgelegd (niet in een conditionele context).
        "mod_${id}_validate" &
        pid=$!
        rc=0
        wait "$pid" || rc=$?
        if [[ $rc -eq 0 ]]; then
            OK_STEPS+=("$id")
        else
            FAILED_STEPS+=("$id")
        fi
    done
    core_set_phase revalidate
    echo "Geslaagd: ${OK_STEPS[*]}"
    [[ ${#FAILED_STEPS[@]} -eq 0 ]] || echo "Mislukt: ${FAILED_STEPS[*]}"
    [[ ${#NI_STEPS[@]} -eq 0 ]] || echo "not_implemented (gepland): ${NI_STEPS[*]}"
    reboot_revalidate_finish "${FAILED_STEPS[*]}" "${NI_STEPS[*]}"
    lock_release primous
    exit "$PRIMOUS_EXIT_OK"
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
# Herstart alleen met --reboot en alleen als modules/reboot.sh dat heeft vastgesteld.
reboot_finalize
