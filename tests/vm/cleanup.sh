#!/usr/bin/env bash
# cleanup.sh — ruimt een achtergebleven VM-werkmap op (issue #25).
#
# Gebruik: tests/vm/cleanup.sh WERKMAP
#
# Voor een `if: always()`-stap na tests/vm/run.sh, ook als die job is geannuleerd of
# door een timeout is afgebroken: ontkoppelt Ubuntu Pro (als een koppeling is
# geprobeerd), stopt QEMU en wist de werkmap met sleutels, seed, overlay en geheimen.
# Zonder werkmap (run.sh heeft al opgeruimd) doet het niets. Artefacten worden hier
# niet verzameld. Exit 1 als ontkoppelen of stoppen mislukt (met herstelinstructie).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VM_LIB="$SCRIPT_DIR/lib"
# shellcheck source=tests/vm/lib/vm.sh
. "$VM_LIB/vm.sh"

[[ $# -eq 1 && -n "$1" ]] || {
    echo "gebruik: $0 WERKMAP" >&2
    exit 2
}
if [[ ! -d "$1/state" ]]; then
    echo "Geen achtergebleven VM-werkmap in $1; niets op te ruimen."
    exit 0
fi
VM_WORK="$(cd "$1" && pwd)"
VM_PRO_TOKEN_FILE=""
[[ -f "$VM_WORK/pro-token" ]] && VM_PRO_TOKEN_FILE="$VM_WORK/pro-token"
export VM_PRO_TOKEN_FILE
vm_cleanup ""
echo "VM-werkmap opgeruimd (Pro-ontkoppeling: ${VM_CLEANUP_PRO_DETACH:-not_needed})."
