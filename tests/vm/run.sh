#!/usr/bin/env bash
# run.sh — voert één VM-acceptatiescenario uit in een tijdelijke VM (issue #25).
#
# Gebruik: tests/vm/run.sh --ubuntu VERSIE --scenario NAAM [opties]
#
#   --ubuntu VERSIE          Ubuntu LTS-versie uit policy/ubuntu-support.json (supported)
#   --scenario NAAM          tests/vm/scenarios/NAAM.sh
#   --candidate              Kandidaat-versie toestaan; telt nooit als acceptatie (B1)
#   --policy BESTAND         Versiebeleid (standaard: policy/ubuntu-support.json)
#   --source-ref REF         Te testen commit (git archive, standaard HEAD)
#   --dist-archive BESTAND   Te testen distributiearchief (met BESTAND.sha256)
#   --artifacts MAP          Geschoonde artefacten (nieuw of leeg; standaard ./vm-artifacts)
#   --workdir MAP            Werkmap (nieuw of leeg; standaard een tijdelijke map)
#   --image-cache MAP        Cache voor geverifieerde images (wordt altijd opnieuw geverifieerd)
#   --pro-token-file BESTAND Ubuntu Pro-token (modus 0600/0400); alleen op main (B7)
#   --luks                   LUKS-testvolume voorbereiden (loopbackbestand in de VM)
#   --timeout MINUTEN        Totale timeout (standaard 120)
#   --print-requirements     Vereisten van het scenario tonen (pro, luks) en stoppen
#   -h, --help               Deze hulp tonen
#
# Exitcodes: 0 passed, 1 failed (ook timeout of mislukte opruiming), 2 ongeldig gebruik
# of niet toegestane versie, 5 not_run (bijv. geen Pro-token), 6 infra_unavailable
# (geen bruikbare KVM), 7 not_implemented (integratie nog niet beschikbaar).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
VM_LIB="$SCRIPT_DIR/lib"
# shellcheck source=tests/vm/lib/vm.sh
. "$VM_LIB/vm.sh"
# shellcheck source=tests/vm/lib/image.sh
. "$VM_LIB/image.sh"

usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; }
die_usage() {
    echo "Fout: $*" >&2
    exit 2
}

UBUNTU="" SCENARIO="" CANDIDATE=0 POLICY="$ROOT/policy/ubuntu-support.json"
SOURCE_REF="HEAD" DIST_ARCHIVE="" ARTIFACTS="" WORKDIR="" IMAGE_CACHE=""
PRO_TOKEN_FILE="" WANT_LUKS=0 TIMEOUT_MIN=120 PRINT_REQ=0

need_arg() { [[ $# -ge 2 && -n "$2" ]] || die_usage "$1 verwacht een waarde"; }
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ubuntu) need_arg "$@" && UBUNTU="$2" && shift ;;
        --scenario) need_arg "$@" && SCENARIO="$2" && shift ;;
        --candidate) CANDIDATE=1 ;;
        --policy) need_arg "$@" && POLICY="$2" && shift ;;
        --source-ref) need_arg "$@" && SOURCE_REF="$2" && shift ;;
        --dist-archive) need_arg "$@" && DIST_ARCHIVE="$2" && shift ;;
        --artifacts) need_arg "$@" && ARTIFACTS="$2" && shift ;;
        --workdir) need_arg "$@" && WORKDIR="$2" && shift ;;
        --image-cache) need_arg "$@" && IMAGE_CACHE="$2" && shift ;;
        --pro-token-file) need_arg "$@" && PRO_TOKEN_FILE="$2" && shift ;;
        --luks) WANT_LUKS=1 ;;
        --timeout) need_arg "$@" && TIMEOUT_MIN="$2" && shift ;;
        --print-requirements) PRINT_REQ=1 ;;
        -h | --help)
            usage
            exit 0
            ;;
        *) die_usage "onbekende optie '$1' (zie --help)" ;;
    esac
    shift
done

# --- Scenario ---------------------------------------------------------------------
[[ -n "$SCENARIO" ]] || die_usage "--scenario ontbreekt"
[[ "$SCENARIO" =~ ^[a-z0-9][a-z0-9-]{0,40}$ ]] || die_usage "ongeldige scenarionaam '$SCENARIO'"
SCENARIO_FILE="$SCRIPT_DIR/scenarios/$SCENARIO.sh"
[[ -f "$SCENARIO_FILE" && ! -L "$SCENARIO_FILE" ]] || die_usage "scenario '$SCENARIO' bestaat niet ($SCENARIO_FILE)"

# Vereisten lezen zonder het scenario uit te voeren (alleen variabelen en functies).
read_requirements() {
    (
        SCENARIO_REQUIRES=()
        # shellcheck source=/dev/null
        . "$SCENARIO_FILE"
        declare -F scenario_main >/dev/null || exit 3
        for r in "${SCENARIO_REQUIRES[@]}"; do
            case "$r" in pro | luks) printf '%s\n' "$r" ;; *) exit 4 ;; esac
        done
    )
}
REQUIRES="$(read_requirements)" || die_usage "scenario '$SCENARIO' is ongeldig (scenario_main of SCENARIO_REQUIRES)"
if [[ $PRINT_REQ -eq 1 ]]; then
    printf '%s\n' "$REQUIRES" | sed '/^$/d'
    exit 0
fi
requires() { grep -qx "$1" <<<"$REQUIRES"; }
requires luks && WANT_LUKS=1

# --- Overige argumenten ------------------------------------------------------------
[[ -n "$UBUNTU" ]] || die_usage "--ubuntu ontbreekt"
[[ "$TIMEOUT_MIN" =~ ^[1-9][0-9]{0,3}$ && "$TIMEOUT_MIN" -le 360 ]] || die_usage "--timeout moet 1–360 minuten zijn"
[[ -f "$POLICY" ]] || die_usage "versiebeleid $POLICY ontbreekt (policy/ubuntu-support.json, eigenaar #7)"
check_args=(check "$POLICY" "$UBUNTU")
[[ $CANDIDATE -eq 1 ]] && check_args+=(--candidate)
SUPPORT="$(python3 -I "$VM_LIB/support.py" "${check_args[@]}")" || exit 2
if [[ $CANDIDATE -eq 1 && "$SUPPORT" != "candidate" ]]; then
    die_usage "--candidate is alleen voor kandidaat-versies; Ubuntu $UBUNTU is $SUPPORT"
fi
EXCLUDED_VERSION="$(python3 -I "$VM_LIB/support.py" excluded "$POLICY" 2>/dev/null || true)"

if [[ -n "$DIST_ARCHIVE" && "$SOURCE_REF" != "HEAD" ]]; then
    die_usage "--source-ref en --dist-archive sluiten elkaar uit"
fi
COMMIT=""
if [[ -n "$DIST_ARCHIVE" ]]; then
    [[ -f "$DIST_ARCHIVE" && -f "$DIST_ARCHIVE.sha256" ]] || die_usage "distributiearchief of .sha256 ontbreekt"
else
    COMMIT="$(git -C "$ROOT" rev-parse --verify --quiet --end-of-options "$SOURCE_REF^{commit}")" ||
        die_usage "onbekende commit '$SOURCE_REF'"
fi

if [[ -n "$PRO_TOKEN_FILE" ]]; then
    # Zelfde regels als docs/INTERFACES.md#secrets: gewoon bestand, eigenaar, 0600/0400.
    [[ -f "$PRO_TOKEN_FILE" && ! -L "$PRO_TOKEN_FILE" ]] || die_usage "Pro-tokenbestand is geen gewoon bestand"
    [[ "$(stat -c '%u' "$PRO_TOKEN_FILE")" == "$(id -u)" ]] || die_usage "Pro-tokenbestand heeft een andere eigenaar"
    case "$(stat -c '%a' "$PRO_TOKEN_FILE")" in
        600 | 400) ;;
        *) die_usage "Pro-tokenbestand moet modus 0600 of 0400 hebben" ;;
    esac
fi

ARTIFACTS="${ARTIFACTS:-$PWD/vm-artifacts}"
if [[ -e "$ARTIFACTS" && -n "$(ls -A "$ARTIFACTS" 2>/dev/null)" ]]; then
    die_usage "artefactmap $ARTIFACTS is niet leeg"
fi
mkdir -p "$ARTIFACTS"
ARTIFACTS="$(cd "$ARTIFACTS" && pwd)"

VM_RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
STARTED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
STATUS="" REASON="" SOURCE_DESC="" IMAGE_SHA256="" SCENARIO_RC=1 WATCHDOG=""
SCENARIO_PID="" PHASE="voorbereiding" CLEANUP_STATUS=ok

# result.json schrijven zonder geheimen; STATUS leeg = bepalen uit de controles.
# shellcheck disable=SC2317 # finish, on_signal en write_result lopen via trap
write_result() {
    local meta rc=0 pro=0
    meta="$(mktemp)"
    requires pro && pro=1
    python3 -I "$VM_LIB/vmctl.py" meta "$meta" "$VM_RUN_ID" "$UBUNTU" "$SCENARIO" "$SUPPORT" \
        "$STARTED" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$SOURCE_DESC" "$IMAGE_SHA256" "$STATUS" \
        "$REASON" "${VM_CLEANUP_PRO_DETACH:-not_needed}" "${CLEANUP_STATUS:-ok}" "$pro" || rc=$?
    if [[ $rc -eq 0 ]]; then
        python3 -I "$VM_LIB/vmctl.py" result "${CHECKS_COPY:-/dev/null}" "$meta" "$SCENARIO_RC" \
            >"$ARTIFACTS/result.json" || rc=$?
    fi
    rm -f -- "$meta" "${CHECKS_COPY:-}"
    return "$rc"
}

# shellcheck disable=SC2317
finish() {
    local rc=$? final=0
    trap - EXIT INT TERM HUP
    [[ -n "$WATCHDOG" ]] && vm__kill_tree "$WATCHDOG"
    if [[ -n "$SCENARIO_PID" ]] && kill -0 "$SCENARIO_PID" 2>/dev/null; then
        vm__kill_tree "$SCENARIO_PID"
    fi
    if [[ -n "${VM_WORK:-}" && -d "$VM_WORK" ]]; then
        # Buiten de artefactmap: die moet leeg zijn voor de redactie.
        CHECKS_COPY="$(mktemp)"
        cp "$VM_WORK/checks.jsonl" "$CHECKS_COPY" 2>/dev/null || :
        if [[ -e "$VM_WORK/state/timeout" ]]; then
            STATUS="failed" REASON="timeout na $TIMEOUT_MIN minuten"
        fi
        vm_cleanup "$ARTIFACTS" || CLEANUP_STATUS=failed
    fi
    if [[ -z "$STATUS" && "$PHASE" != "klaar" ]]; then
        STATUS="failed"
        REASON="${REASON:-afgebroken in fase $PHASE (exitcode $rc)}"
    fi
    write_result || final=$?
    case "$STATUS" in
        "") ;;
        not_run) final=5 ;;
        infra_unavailable) final=6 ;;
        *) final=1 ;;
    esac
    [[ "$CLEANUP_STATUS" == ok ]] || final=1
    echo "VM-run $VM_RUN_ID: $(python3 -I "$VM_LIB/vmctl.py" status "$ARTIFACTS/result.json" 2>/dev/null || echo onbekend) (artefacten: $ARTIFACTS)" >&2
    exit "$final"
}
# shellcheck disable=SC2317
on_signal() {
    STATUS="${STATUS:-failed}"
    REASON="${REASON:-afgebroken door signaal $1}"
    exit 1
}
trap finish EXIT
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM
trap 'on_signal HUP' HUP

# --- Vóór de VM: Pro, KVM -----------------------------------------------------------
if requires pro && [[ -z "$PRO_TOKEN_FILE" ]]; then
    STATUS="not_run" REASON="geen Pro-token"
    echo "Scenario '$SCENARIO' vereist Ubuntu Pro; zonder token niet uitgevoerd (not_run, telt nooit als geslaagd)." >&2
    exit 5
fi
if [[ "${PRIMOUS_VM_TEST_MODE:-}" == "1" && -n "${PRIMOUS_VM_TEST_KVM:-}" ]]; then
    kvm_ok=0
    [[ "$PRIMOUS_VM_TEST_KVM" == "ok" ]] || kvm_ok=1
else
    kvm_ok=0
    python3 -I "$VM_LIB/vmctl.py" kvm-check >&2 || kvm_ok=$?
fi
if [[ $kvm_ok -ne 0 ]]; then
    STATUS="infra_unavailable" REASON="geen bruikbare KVM (/dev/kvm); zie docs/TESTING.md"
    vm__annotate error "Infrastructuur niet beschikbaar: geen bruikbare KVM op deze runner. Geen terugval naar TCG (fail closed)."
    exit 6
fi

# --- Werkmap en geheimen ------------------------------------------------------------
if [[ -z "$WORKDIR" ]]; then
    WORKDIR="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/primous-vm.XXXXXXXX")"
fi
mkdir -p "$(dirname "$WORKDIR")"
WORKDIR="$(cd "$(dirname "$WORKDIR")" && pwd)/$(basename "$WORKDIR")"
vm_prepare_workdir "$WORKDIR" || exit 2

if [[ -n "$PRO_TOKEN_FILE" ]]; then
    # Kopie in de werkmap (0600), zodat ook cleanup.sh na een afbreking kan ontkoppelen.
    (umask 077 && cp -- "$PRO_TOKEN_FILE" "$VM_WORK/pro-token")
    VM_PRO_TOKEN_FILE="$VM_WORK/pro-token"
    { IFS= read -r line <"$VM_PRO_TOKEN_FILE" || true; } && printf '%s' "$line" | vm__register_secret_stdin
    unset line
fi
if [[ $WANT_LUKS -eq 1 ]]; then
    # Testpassphrase per run, uitsluitend voor tests; nooit in Git, argv of artefacten.
    (umask 077 && head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32 >"$VM_WORK/luks-pass")
    vm__register_secret_stdin <"$VM_WORK/luks-pass"
fi

# Watchdog: na de timeout TERM naar dit proces; de trap ruimt op.
timeout_s=$((TIMEOUT_MIN * 60))
if [[ "${PRIMOUS_VM_TEST_MODE:-}" == "1" && "${PRIMOUS_VM_TEST_TIMEOUT_SECONDS:-}" =~ ^[1-9][0-9]*$ ]]; then
    timeout_s="$PRIMOUS_VM_TEST_TIMEOUT_SECONDS"
fi
(
    sleep "$timeout_s"
    : >"$VM_WORK/state/timeout"
    kill -TERM "$$" 2>/dev/null
) </dev/null >/dev/null 2>&1 &
WATCHDOG=$!

# --- Te testen Primous-tree ---------------------------------------------------------
mkdir -p "$VM_WORK/tree"
if [[ -n "$DIST_ARCHIVE" ]]; then
    expected="$(cut -d' ' -f1 "$DIST_ARCHIVE.sha256")"
    image_verify_file "$DIST_ARCHIVE" "$expected" || exit 1
    tar -C "$VM_WORK/tree" --strip-components=1 --no-same-owner -xzf "$DIST_ARCHIVE"
    SOURCE_DESC="dist:$(basename "$DIST_ARCHIVE"):sha256:$expected"
else
    # git archive volgt export-ignore: dezelfde inhoud als het distributiearchief, zonder tests/.
    git -C "$ROOT" archive --format=tar "$COMMIT" | tar -C "$VM_WORK/tree" -xf -
    SOURCE_DESC="git:$COMMIT"
fi

# --- Image en VM ------------------------------------------------------------------
PHASE="image"
mapfile -t img < <(image_fetch "$UBUNTU" "$VM_WORK/image" "$IMAGE_CACHE") || true
if [[ ${#img[@]} -ne 2 ]]; then
    STATUS="failed" REASON="image ophalen of verifiëren mislukt"
    exit 1
fi
IMAGE_SHA256="${img[1]}"
PHASE="vm-start"
vm_start "${img[0]}" || {
    STATUS="failed" REASON="VM starten mislukt (zie console.log)"
    exit 1
}
VM_PRIMOUS_DIR="/home/$VM_USER/primous"
PHASE="kopiëren"
vm_copy_to "$VM_WORK/tree" "$VM_PRIMOUS_DIR"

# --- Scenario -----------------------------------------------------------------------
PHASE="scenario"
export VM_UBUNTU="$UBUNTU" VM_PRIMOUS_DIR EXCLUDED_VERSION SOURCE_DESC
(
    # shellcheck source=/dev/null
    . "$SCENARIO_FILE"
    scenario_main
) </dev/null > >(tee -a "$VM_WORK/scenario.log") 2>&1 &
SCENARIO_PID=$!
SCENARIO_RC=0
wait "$SCENARIO_PID" || SCENARIO_RC=$?
SCENARIO_PID=""
PHASE="klaar"
exit 0
