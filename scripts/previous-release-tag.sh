#!/usr/bin/env bash
# Bepaalt de release-tag vóór TAG: de hoogste vMAJOR.MINOR.PATCH in de
# historie van de (eerste) ouder van de commit van TAG.
#
#   scripts/previous-release-tag.sh TAG
#
# Gebruikt door de release-job (controle van de vorige release) en de
# herstel-job in .github/workflows/release.yml. De keuze uit de tags gebeurt
# met dezelfde regel als de releasegate (check_release_gate.py last-tag).
#
# - TAG op een root-commit (geen ouder): er bestaat geen eerdere release;
#   lege uitvoer, exitcode 0. (v0.1.0 van Primous staat op de root-commit.)
# - Geen eerdere release-tag in de historie: lege uitvoer, exitcode 0.
# - Ontbrekende tag, shallow clone of iedere andere Git-fout: melding op stderr
#   en exitcode ongelijk aan 0 (fail closed).
set -euo pipefail

if [[ $# -ne 1 || -z "$1" ]]; then
    echo "Gebruik: $0 TAG" >&2
    exit 2
fi
tag="$1"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! commit="$(git rev-parse --verify --quiet "refs/tags/$tag^{commit}")"; then
    echo "FOUT: tag '$tag' bestaat niet of wijst niet naar een commit." >&2
    exit 1
fi

# In een shallow clone lijkt de oudste opgehaalde commit een root-commit; dan
# zou een eerdere release onterecht ontbreken.
if [[ "$(git rev-parse --is-shallow-repository)" != false ]]; then
    echo "FOUT: shallow clone; de volledige historie is nodig (fetch-depth: 0)." >&2
    exit 1
fi

# Uitvoer: de commit gevolgd door zijn ouders.
parents="$(git rev-list --parents -n 1 "$commit")"
read -r -a ids <<<"$parents"
if [[ ${#ids[@]} -lt 1 || "${ids[0]}" != "$commit" ]]; then
    echo "FOUT: kan de ouders van $commit niet bepalen." >&2
    exit 1
fi
if [[ ${#ids[@]} -eq 1 ]]; then
    exit 0
fi

tags_file="$(mktemp)"
trap 'rm -f "$tags_file"' EXIT
git tag --merged "${ids[1]}" >"$tags_file"
python3 -I "$here/check_release_gate.py" last-tag --tags "$tags_file"
