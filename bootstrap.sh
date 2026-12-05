#!/usr/bin/env bash
# bootstrap.sh — werkt het systeem bij via apt en past daarna de
# CIS Level 1 Workstation-benchmark toe via de Ubuntu Security Guide (USG).
#
# Gebruik: ./bootstrap.sh [opties]   (vraagt zelf om sudo indien nodig)
#
# Opties:
#   --skip-cis            Alleen apt-updates, geen CIS-hardening
#   --audit-only          CIS alleen controleren (usg audit), niets wijzigen
#   --tailoring FILE      USG-tailoringbestand gebruiken (regels aan/uit zetten)
#   -y, --yes             Niet om bevestiging vragen voor de CIS-hardening
#   -V, --version         Versie tonen
#   -h, --help            Deze hulp tonen

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CIS_PROFILE="cis_level1_workstation"

usage() { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; }

version() {
    if [[ -f "$SCRIPT_DIR/VERSION" ]]; then
        cat "$SCRIPT_DIR/VERSION"
    else
        echo "onbekend"
    fi
}

# --- Opties verwerken (voor sudo, zodat --help en --version geen root vragen)
SKIP_CIS=0
AUDIT_ONLY=0
ASSUME_YES=0
TAILORING=""
ORIG_ARGS=("$@")
CIS_APPLIED=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-cis)   SKIP_CIS=1 ;;
        --audit-only) AUDIT_ONLY=1 ;;
        --tailoring)
            [[ $# -ge 2 ]] || { echo "Fout: --tailoring verwacht een bestand." >&2; exit 2; }
            TAILORING="$(realpath -- "$2")"
            [[ -f "$TAILORING" ]] || { echo "Fout: $TAILORING bestaat niet." >&2; exit 2; }
            shift ;;
        -y|--yes)     ASSUME_YES=1 ;;
        -V|--version) version; exit 0 ;;
        -h|--help)    usage; exit 0 ;;
        *) echo "Onbekende optie: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

# Herstart via sudo als we geen root zijn
if [[ $EUID -ne 0 ]]; then
    exec sudo -- "$0" "${ORIG_ARGS[@]}"
fi

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mFout: %s\033[0m\n' "$*" >&2; exit 1; }

echo "primous bootstrap $(version)"

# --- 1. Systeem bijwerken ----------------------------------------------------
step "Pakketlijsten bijwerken (apt update)"
apt-get update

step "Pakketten upgraden (apt upgrade)"
apt-get "${APT_OPTS[@]}" upgrade

step "Distributie-upgrade (apt dist-upgrade)"
apt-get "${APT_OPTS[@]}" dist-upgrade

step "Overbodige pakketten verwijderen (apt autoremove)"
apt-get -y autoremove --purge

# --- 2. CIS Level 1 Workstation via Ubuntu Security Guide --------------------
pro_json() { pro status --format json; }

pro_attached() {
    pro_json | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("attached") else 1)'
}

usg_status() {
    pro_json | python3 -c '
import json, sys
for s in json.load(sys.stdin).get("services", []):
    if s.get("name") == "usg":
        print(s.get("status", "")); break'
}

confirm_cis() {
    [[ $ASSUME_YES -eq 1 || $AUDIT_ONLY -eq 1 ]] && return 0
    if [[ ! -t 0 ]]; then
        die "CIS-hardening vraagt om bevestiging. Gebruik --yes, --audit-only of --skip-cis."
    fi
    warn "Let op: 'usg fix $CIS_PROFILE' wijzigt systeembrede instellingen"
    warn "(o.a. firewall, SSH, wachtwoordbeleid, auditd, kernelparameters)."
    warn "Er is geen automatische 'ongedaan maken'. Maak eerst een back-up of snapshot."
    read -r -p "Doorgaan met CIS Level 1 Workstation? [j/N] " answer
    [[ "$answer" =~ ^[jJyY]$ ]]
}

if [[ $SKIP_CIS -eq 1 ]]; then
    step "CIS-hardening overgeslagen (--skip-cis)"
else
    step "CIS Level 1 Workstation (Ubuntu Security Guide)"

    # shellcheck source=/dev/null
    . /etc/os-release
    [[ "${ID:-}" == "ubuntu" ]] || die "USG is alleen beschikbaar voor Ubuntu (gevonden: ${ID:-onbekend})."
    command -v pro >/dev/null || die "Het commando 'pro' ontbreekt (pakket ubuntu-pro-client)."
    pro_attached || die "Dit systeem is niet aan Ubuntu Pro gekoppeld. Koppel eerst met: sudo pro attach <token>"

    if confirm_cis; then
        if [[ "$(usg_status)" != "enabled" ]]; then
            echo "USG-dienst inschakelen (pro enable usg)"
            pro enable usg --assume-yes
        fi

        echo "USG installeren of bijwerken"
        apt-get "${APT_OPTS[@]}" install usg

        USG_ARGS=()
        if [[ -n "$TAILORING" ]]; then
            echo "Tailoringbestand: $TAILORING"
            USG_ARGS=(--tailoring-file "$TAILORING")
        else
            USG_ARGS=("$CIS_PROFILE")
        fi

        if [[ $AUDIT_ONLY -eq 0 ]]; then
            echo "Hardening toepassen (usg fix)"
            usg fix "${USG_ARGS[@]}"
            CIS_APPLIED=1
        fi

        echo "Controle uitvoeren (usg audit)"
        # Een audit met niet-geslaagde regels geeft een foutcode; dat is geen fout van het script.
        usg audit "${USG_ARGS[@]}" || warn "Niet alle CIS-regels zijn geslaagd; zie het rapport hierboven."
    else
        warn "CIS-hardening overgeslagen op verzoek."
    fi
fi

# --- Afronden ----------------------------------------------------------------
step "Klaar"
if [[ -f /var/run/reboot-required || $CIS_APPLIED -eq 1 ]]; then
    echo "Let op: een herstart is nodig om alle wijzigingen te laten ingaan."
fi
