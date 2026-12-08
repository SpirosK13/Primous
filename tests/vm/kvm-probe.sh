#!/usr/bin/env bash
# kvm-probe.sh — KVM-capaciteitsproef voor de VM-acceptatietests (issue #25).
#
# Gebruik: tests/vm/kvm-probe.sh [APPARAAT]   (standaard /dev/kvm)
#
# Controleert zonder rootrechten en zonder iets aan de runner te wijzigen of /dev/kvm
# bestaat en voor de huidige gebruiker bruikbaar is (KVM_GET_API_VERSION). Het
# resultaat (JSON) komt op stdout en, binnen GitHub Actions, in de jobsamenvatting.
# Exit 0 = bruikbaar; exit 6 = infrastructuur niet beschikbaar (fail closed: er is
# geen stille terugval naar TCG-emulatie; zie docs/TESTING.md voor de opties).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
device="${1:-/dev/kvm}"
rc=0
result="$(python3 -I "$SCRIPT_DIR/lib/vmctl.py" kvm-check "$device")" || rc=$?
printf '%s\n' "$result"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
        echo "### KVM-capaciteitsproef"
        echo
        echo '```json'
        printf '%s\n' "$result"
        echo '```'
    } >>"$GITHUB_STEP_SUMMARY"
fi
if [[ $rc -ne 0 ]]; then
    msg="Infrastructuur niet beschikbaar: geen bruikbare KVM op deze runner ($device). VM-acceptatietests kunnen hier niet draaien; zie docs/TESTING.md (KVM-fallback, beslispunt)."
    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        echo "::error title=KVM niet beschikbaar::$msg" >&2
    else
        echo "$msg" >&2
    fi
fi
exit "$rc"
