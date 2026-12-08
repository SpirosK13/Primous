#!/usr/bin/env bash
# build-dist.sh — bouwt het officiële distributiearchief van Primous.
#
# Gebruik: scripts/build-dist.sh VERSIE UITVOERMAP [COMMIT]
#
# Het archief bevat de bestanden van COMMIT (standaard HEAD; lokale wijzigingen
# tellen niet mee), zonder ontwikkeltooling (zie export-ignore in .gitattributes),
# plus een gegenereerd VERSION-bestand met VERSIE. Het archief is reproduceerbaar:
# vaste sortering, eigenaar en tijdstempel (die van de commit).
# Uitvoer: UITVOERMAP/primous-VERSIE.tar.gz en UITVOERMAP/primous-VERSIE.tar.gz.sha256.
#
# Wordt aangeroepen door de releaseplugin (release/plugin.mjs) tijdens een release
# en door release/recover.mjs bij het herstellen van een onvolledige release.

set -euo pipefail

die() {
    echo "Fout: $*" >&2
    exit 1
}

[[ $# -eq 2 || $# -eq 3 ]] || die "gebruik: $0 VERSIE UITVOERMAP [COMMIT]"
version="$1"
outdir="$2"
ref="${3:-HEAD}"

semver_re='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
[[ "$version" =~ $semver_re ]] || die "ongeldige versie '$version' (verwacht MAJOR.MINOR.PATCH)"

root="$(git rev-parse --show-toplevel)"
commit="$(git -C "$root" rev-parse --verify --quiet --end-of-options "$ref^{commit}")" ||
    die "onbekende commit '$ref'"
name="primous-$version"
mtime="$(git -C "$root" log -1 --format=%ct "$commit")"

staging="$(mktemp -d)"
trap 'rm -rf -- "$staging"' EXIT

git -C "$root" archive --format=tar --prefix="$name/" "$commit" | tar -x -C "$staging"
[[ ! -e "$staging/$name/VERSION" ]] || die "de repository bevat een VERSION-bestand; dat hoort alleen in het archief"
printf '%s\n' "$version" >"$staging/$name/VERSION"

mkdir -p -- "$outdir"
outdir="$(cd -- "$outdir" && pwd)"
tar --sort=name --mtime="@$mtime" --owner=0 --group=0 --numeric-owner \
    --mode='u+rwX,go+rX,go-w' --format=gnu -C "$staging" -cf - "$name" |
    gzip -n -9 >"$outdir/$name.tar.gz"
(cd -- "$outdir" && sha256sum "$name.tar.gz" >"$name.tar.gz.sha256")

echo "Distributiearchief: $outdir/$name.tar.gz"
cat "$outdir/$name.tar.gz.sha256"
