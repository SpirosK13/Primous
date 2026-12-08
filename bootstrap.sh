#!/usr/bin/env bash
# bootstrap.sh — werkt het systeem bij via apt en past daarna de
# CIS Level 1 Workstation-benchmark toe via de Ubuntu Security Guide (USG).
#
# Gebruik: ./bootstrap.sh [opties]   (vraagt zelf om sudo indien nodig)
#
# Opties:
#   --skip-cis            Alleen apt-updates, geen CIS-hardening
#   --audit-only          Geen hardening: 'usg fix' overslaan, alleen 'usg audit'.
#                         Updates en USG-installatie gebeuren wel.
#   --pro-token-file FILE Ubuntu Pro koppelen met het token uit FILE
#   -y, --yes             Niet om bevestiging vragen voor de CIS-hardening
#   -V, --version         Versie tonen
#   -h, --help            Deze hulp tonen

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# Vast profiel: primous gebruikt altijd CIS Level 1 Workstation, zonder tailoring.
CIS_PROFILE="cis_level1_workstation"
# Ubuntu-versies waarvoor USG het profiel cis_level1_workstation levert.
SUPPORTED_UBUNTU=("20.04" "22.04" "24.04")

# Testhaken: alleen voor de unittests in tests/. Niet afgeschermd: bij een
# standaard sudo-configuratie (env_reset) worden ze gewist, maar dat is niet
# gegarandeerd (directe uitvoering als root, env_keep, SETENV, sudo -E). Voer dit
# script nooit uit met PRIMOUS_TEST_-variabelen; technische isolatie: issue #7.
OS_RELEASE_FILE="${PRIMOUS_TEST_OS_RELEASE:-/etc/os-release}"
REBOOT_REQUIRED_FILE="${PRIMOUS_TEST_REBOOT_REQUIRED:-/var/run/reboot-required}"
USG_RESULTS_DIR="${PRIMOUS_TEST_USG_DIR:-/var/lib/usg}"
NFT_DIR="${PRIMOUS_TEST_NFT_DIR:-/etc}"

# Firewallregels (standaard weigeren) die na usg fix worden geïnstalleerd.
FIREWALL_RULES_SRC="$SCRIPT_DIR/files/nftables/inet-filter.rules"
is_tty() { [[ -n "${PRIMOUS_TEST_TTY:-}" || -t 0 ]]; }

usage() { sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; }

# Versie: in een Git-checkout afgeleid van de release-tags; buiten Git uit het
# VERSION-bestand van het officiële distributiearchief. Alleen een schone checkout
# precies op een tag vX.Y.Z toont X.Y.Z. Schoon betekent: geen gewijzigde of
# gestagede bestanden en geen niet-genegeerde nieuwe (untracked) bestanden;
# anders 'ontwikkelversie (<git describe>[-dirty])'.
version() {
    local describe status
    local -a git_cmd=(git -c safe.directory="$SCRIPT_DIR" -C "$SCRIPT_DIR")
    if [[ -e "$SCRIPT_DIR/.git" ]] && command -v git >/dev/null 2>&1 &&
        describe="$(GIT_OPTIONAL_LOCKS=0 "${git_cmd[@]}" describe --tags --match 'v[0-9]*' --always 2>/dev/null)" &&
        status="$(GIT_OPTIONAL_LOCKS=0 "${git_cmd[@]}" status --porcelain --untracked-files=normal 2>/dev/null)"; then
        [[ -z "$status" ]] || describe="$describe-dirty"
        if [[ "$describe" =~ ^v((0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*))$ ]]; then
            echo "${BASH_REMATCH[1]}"
        else
            echo "ontwikkelversie ($describe)"
        fi
    elif [[ -f "$SCRIPT_DIR/VERSION" ]]; then
        cat "$SCRIPT_DIR/VERSION"
    else
        echo "onbekend"
    fi
}

# --- Opties verwerken (voor sudo, zodat --help en --version geen root vragen)
SKIP_CIS=0
AUDIT_ONLY=0
ASSUME_YES=0
PRO_TOKEN_FILE=""
CIS_APPLIED=0
ORIG_ARGS=("$@")

need_file() {
    [[ $# -ge 2 ]] || {
        echo "Fout: $1 verwacht een bestand." >&2
        exit 2
    }
    [[ -f "$2" ]] || {
        echo "Fout: $2 bestaat niet." >&2
        exit 2
    }
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-cis) SKIP_CIS=1 ;;
        --audit-only) AUDIT_ONLY=1 ;;
        --pro-token-file)
            need_file "$@"
            PRO_TOKEN_FILE="$(realpath -- "$2")"
            shift
            ;;
        -y | --yes) ASSUME_YES=1 ;;
        -V | --version)
            version
            exit 0
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            echo "Onbekende optie: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

# Herstart via sudo als we geen root zijn
if [[ $EUID -ne 0 && -z "${PRIMOUS_TEST_NO_SUDO:-}" ]]; then
    exec sudo -- "$0" "${ORIG_ARGS[@]}"
fi

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*" >&2; }
die() {
    printf '\033[1;31mFout: %s\033[0m\n' "$*" >&2
    exit 1
}

# --- Hulpfuncties voor Ubuntu Pro --------------------------------------------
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

# Koppelt met een token zonder dat het token op de opdrachtregel (ps) verschijnt.
pro_attach_with_token() {
    local token="$1" cfg rc=0
    [[ -n "$token" ]] || die "Leeg Ubuntu Pro-token."
    cfg="$(umask 077 && mktemp)"
    # shellcheck disable=SC2064
    trap "rm -f '$cfg'" EXIT
    printf "token: '%s'\n" "$token" >"$cfg"
    # Let op: deze functie draait binnen een 'if', waar set -e niet werkt.
    # Daarom de foutcode expliciet afhandelen.
    pro attach --attach-config "$cfg" || rc=$?
    rm -f "$cfg"
    trap - EXIT
    [[ $rc -eq 0 ]] || die "Koppelen met Ubuntu Pro is niet gelukt (pro attach gaf code $rc)."
}

# Zorgt dat het systeem aan Ubuntu Pro gekoppeld is. Geeft 1 terug als de
# gebruiker ervoor kiest CIS over te slaan.
ensure_pro_attached() {
    pro_attached && {
        echo "Ubuntu Pro: gekoppeld"
        return 0
    }

    if [[ -n "$PRO_TOKEN_FILE" ]]; then
        echo "Ubuntu Pro koppelen met token uit $PRO_TOKEN_FILE"
        pro_attach_with_token "$(tr -d '[:space:]' <"$PRO_TOKEN_FILE")"
        pro_attached || die "Koppelen met Ubuntu Pro is niet gelukt."
        return 0
    fi

    is_tty || die "Dit systeem is niet aan Ubuntu Pro gekoppeld. Gebruik --pro-token-file FILE, koppel eerst met 'sudo pro attach', of gebruik --skip-cis."

    warn "Dit systeem is niet aan Ubuntu Pro gekoppeld; dat is nodig voor USG."
    echo "Ubuntu Pro is gratis voor persoonlijk gebruik op maximaal 5 machines."
    echo
    echo "  1) Koppelen via de browser (je krijgt een code voor ubuntu.com/pro/attach)"
    echo "  2) Koppelen met een token (van ubuntu.com/pro/dashboard)"
    echo "  3) CIS overslaan, alleen updates uitvoeren"
    echo "  4) Stoppen"
    local choice token
    read -r -p "Keuze [1-4]: " choice
    case "$choice" in
        1) pro attach ;;
        2)
            read -r -s -p "Token (wordt niet getoond): " token
            echo
            pro_attach_with_token "$token"
            ;;
        3) return 1 ;;
        *)
            echo "Gestopt."
            exit 0
            ;;
    esac
    pro_attached || die "Koppelen met Ubuntu Pro is niet gelukt."
}

ubuntu_supported() {
    local v
    for v in "${SUPPORTED_UBUNTU[@]}"; do
        [[ "$1" == "$v" ]] && return 0
    done
    return 1
}

# Leest een XCCDF/ARF-resultaatbestand (OpenSCAP, gebruikt door USG) en
# drukt "pass fail error" af. Faalt als het bestand geen volledige XML is of
# geen uitgevoerde regels bevat.
usg_xml_summary() {
    python3 -I - "$1" <<'PY'
import sys
import xml.etree.ElementTree as ET

try:
    root = ET.parse(sys.argv[1]).getroot()
except (ET.ParseError, OSError) as e:
    sys.exit(f"onleesbaar of onvolledig: {e}")

counts = {}
for el in root.iter():
    if el.tag.rsplit("}", 1)[-1] != "rule-result":
        continue
    res = next((c.text or "" for c in el if c.tag.rsplit("}", 1)[-1] == "result"), "")
    res = res.strip()
    if not res:
        sys.exit("rule-result zonder uitslag")
    counts[res] = counts.get(res, 0) + 1

evaluated = sum(n for r, n in counts.items() if r != "notselected")
if evaluated == 0:
    sys.exit("bevat geen uitgevoerde CIS-regels")
print(counts.get("pass", 0), counts.get("fail", 0), counts.get("error", 0) + counts.get("unknown", 0))
PY
}

# Voert usg audit uit en onderscheidt twee soorten mislukking:
# - de audit is uitgevoerd, maar niet alle regels slagen: waarschuwing;
# - de audit is niet (volledig) uitgevoerd: fatale fout.
# De exitcodes van usg audit zijn niet gedocumenteerd. Daarom moet er een
# nieuw, geldig XML-rapport in $USG_RESULTS_DIR staan met uitgevoerde regels;
# de uitslagen daarin bepalen of er een waarschuwing komt.
run_usg_audit() {
    local marker rc=0 xmls xml summary err pass fail errors
    marker="$(mktemp)"
    usg audit "$@" || rc=$?
    xmls="$(find "$USG_RESULTS_DIR" -maxdepth 1 -type f -name '*.xml' -newer "$marker" 2>/dev/null || true)"
    rm -f "$marker"

    [[ -n "$xmls" ]] ||
        die "usg audit heeft geen nieuw XML-rapport gemaakt in $USG_RESULTS_DIR (exitcode $rc); de audit is niet uitgevoerd."

    while IFS= read -r xml; do
        if summary="$(usg_xml_summary "$xml" 2>&1)"; then
            echo "Rapport: $xml"
            read -r pass fail errors <<<"$summary"
            echo "Uitslag: $pass geslaagd, $fail niet geslaagd, $errors fout/onbekend"
            if [[ $fail -gt 0 || $errors -gt 0 ]]; then
                warn "Niet alle CIS-regels zijn geslaagd; zie het rapport."
            elif [[ $rc -ne 0 ]]; then
                warn "usg audit gaf exitcode $rc, maar het rapport toont geen mislukte regels."
            fi
            return 0
        fi
        err="$summary"
    done <<<"$xmls"

    die "Het auditrapport is ongeldig ($err; exitcode $rc); de audit is niet volledig uitgevoerd."
}

# Firewall: standaard weigeren (CIS nftables_ensure_default_deny_policy).
# USG voert deze regel bewust niet uit, omdat je jezelf op afstand kunt
# buitensluiten. Op een werkstation is het veilig: inkomend alleen antwoorden
# op eigen verbindingen, uitgaand alles toegestaan. Installeert
# files/nftables/inet-filter.rules als $NFT_DIR/inet-filter.rules en maakt
# $NFT_DIR/nftables.conf die alleen dat bestand laadt (idempotent).
apply_firewall_default_deny() {
    local conf="$NFT_DIR/nftables.conf" rules="$NFT_DIR/inet-filter.rules"
    local tmp stamp f hook ruleset

    if ! systemctl is-active --quiet nftables; then
        warn "nftables is niet actief; de firewall voor standaard weigeren is niet ingesteld."
        return 0
    fi
    [[ -f "$FIREWALL_RULES_SRC" ]] || die "Firewallregels ontbreken: $FIREWALL_RULES_SRC"

    # 1. Syntax controleren voordat er iets verandert.
    tmp="$(mktemp -d)"
    cp "$FIREWALL_RULES_SRC" "$tmp/inet-filter.rules"
    nft_conf "$tmp/inet-filter.rules" >"$tmp/nftables.conf"
    if ! nft -c -f "$tmp/nftables.conf"; then
        rm -rf "$tmp"
        die "De firewallregels in $FIREWALL_RULES_SRC zijn ongeldig; er is niets veranderd."
    fi

    # 2. Huidige bestanden bewaren en de nieuwe installeren.
    stamp="$(date +%Y%m%d%H%M%S)"
    for f in "$conf" "$rules"; do
        if [[ -f "$f" ]]; then
            cp -a "$f" "$f.primous-bak-$stamp"
        fi
    done
    cp "$tmp/inet-filter.rules" "$rules"
    chmod 600 "$rules"
    nft_conf "$rules" >"$conf"
    chmod 755 "$conf"
    rm -rf "$tmp"

    # 3. Laden; bij een fout de vorige configuratie terugzetten.
    if ! nft -f "$conf"; then
        warn "Laden van de firewall mislukt; de vorige configuratie wordt teruggezet."
        for f in "$conf" "$rules"; do
            if [[ -f "$f.primous-bak-$stamp" ]]; then
                cp -a "$f.primous-bak-$stamp" "$f"
            else
                rm -f "$f"
            fi
        done
        nft -f "$conf" || warn "Ook de vorige firewallconfiguratie kon niet worden geladen."
        die "De firewall voor standaard weigeren kon niet worden geladen."
    fi

    # 4. Controleren dat policy drop echt actief is.
    ruleset="$(nft list ruleset)"
    for hook in input forward output; do
        grep "hook $hook" <<<"$ruleset" | grep -qw 'policy drop' ||
            die "Firewall: de $hook-chain heeft na het laden geen 'policy drop'."
    done
    echo "Firewall: standaard weigeren actief (input, forward, output); back-up met achtervoegsel .primous-bak-$stamp"
}

# Inhoud van nftables.conf die alleen het opgegeven regelbestand laadt.
nft_conf() {
    printf '#!/usr/sbin/nft -f\n# Beheerd door primous bootstrap.sh; regels staan in %s\n\nflush ruleset\n\ninclude "%s"\n' "$1" "$1"
}

confirm_cis() {
    [[ $ASSUME_YES -eq 1 || $AUDIT_ONLY -eq 1 ]] && return 0
    if ! is_tty; then
        die "CIS-hardening vraagt om bevestiging. Gebruik --yes, --audit-only of --skip-cis."
    fi
    warn "Let op: 'usg fix $CIS_PROFILE' wijzigt systeembrede instellingen"
    warn "(o.a. firewall, SSH, wachtwoordbeleid, auditd, kernelparameters)."
    warn "Er is geen automatische 'ongedaan maken'. Maak eerst een back-up of snapshot."
    local answer
    read -r -p "Doorgaan met CIS Level 1 Workstation? [j/N] " answer
    [[ "$answer" =~ ^[jJyY]$ ]]
}

echo "primous bootstrap $(version)"

# --- 0. Voorbereiding CIS: alles controleren en vragen vóór de updates -------
if [[ $SKIP_CIS -eq 0 ]]; then
    step "Voorbereiding CIS Level 1 Workstation"

    # shellcheck source=/dev/null
    . "$OS_RELEASE_FILE"
    [[ "${ID:-}" == "ubuntu" ]] || die "USG is alleen beschikbaar voor Ubuntu (gevonden: ${ID:-onbekend}). Gebruik --skip-cis."
    ubuntu_supported "${VERSION_ID:-}" ||
        die "Ubuntu ${VERSION_ID:-onbekend} wordt niet ondersteund voor $CIS_PROFILE (wel: ${SUPPORTED_UBUNTU[*]}). Gebruik --skip-cis."
    command -v pro >/dev/null || die "Het commando 'pro' ontbreekt (pakket ubuntu-pro-client). Gebruik --skip-cis."

    if ! ensure_pro_attached; then
        warn "CIS-hardening wordt overgeslagen."
        SKIP_CIS=1
    elif ! confirm_cis; then
        warn "CIS-hardening wordt overgeslagen op verzoek."
        SKIP_CIS=1
    fi
fi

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
if [[ $SKIP_CIS -eq 1 ]]; then
    step "CIS-hardening overgeslagen"
else
    step "CIS Level 1 Workstation (Ubuntu Security Guide)"

    if [[ "$(usg_status)" != "enabled" ]]; then
        echo "USG-dienst inschakelen (pro enable usg)"
        pro enable usg --assume-yes
    fi

    echo "USG installeren of bijwerken"
    apt-get "${APT_OPTS[@]}" install usg

    if [[ $AUDIT_ONLY -eq 0 ]]; then
        echo "Hardening toepassen (usg fix)"
        usg fix "$CIS_PROFILE"
        CIS_APPLIED=1

        echo "Firewall instellen: standaard weigeren (nftables)"
        apply_firewall_default_deny
    fi

    echo "Controle uitvoeren (usg audit)"
    run_usg_audit "$CIS_PROFILE"
fi

# --- Afronden ----------------------------------------------------------------
step "Klaar"
if [[ -f "$REBOOT_REQUIRED_FILE" || $CIS_APPLIED -eq 1 ]]; then
    echo "Let op: een herstart is nodig om alle wijzigingen te laten ingaan."
fi
