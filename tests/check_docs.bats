#!/usr/bin/env bats
# Unittests voor scripts/check_docs.py (documentatiecontroles, issue #3).

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    CHECK=(python3 -I "$ROOT/scripts/check_docs.py")
    WORK="$BATS_TEST_TMPDIR/work"
    mkdir -p "$WORK"
}

# Maakt een minimale repository met alle verplichte documenten.
make_docs_repo() {
    local f
    for f in README.md CHANGELOG.md CONTRIBUTING.md SECURITY.md AGENTS.md LICENSE \
        docs/ARCHITECTURE.md docs/TESTING.md \
        .github/pull_request_template.md .github/ISSUE_TEMPLATE/development.md; do
        mkdir -p "$WORK/$(dirname "$f")"
        printf '# Titel\n' >"$WORK/$f"
    done
    git -C "$WORK" init -q
    git -C "$WORK" add -A
}

# Schrijft een PR-beschrijving met de opgegeven vinkjes en toelichting.
write_body() {
    local updated="$1" not_needed="$2" explanation="$3"
    cat >"$WORK/body.md" <<EOF
## Wat verandert er?

Iets.

## Documentatie-impact

<!-- Kies precies één optie. -->

- [$updated] Documentatie bijgewerkt
- [$not_needed] Geen documentatiewijziging noodzakelijk

Toelichting: $explanation

## Checklist

- [x] Getest
EOF
}

run_impact() {
    printf '%s\n' "$@" >"$WORK/changed.txt"
    run "${CHECK[@]}" impact --body-file "$WORK/body.md" --changed-files "$WORK/changed.txt"
}

# --- required ------------------------------------------------------------------

@test "required: slaagt op de eigen repository" {
    run "${CHECK[@]}" --root "$ROOT" required
    [ "$status" -eq 0 ]
}

@test "required: slaagt als alle documenten aanwezig zijn" {
    make_docs_repo
    run "${CHECK[@]}" --root "$WORK" required
    [ "$status" -eq 0 ]
}

@test "required: faalt bij een ontbrekend document" {
    make_docs_repo
    rm "$WORK/SECURITY.md"
    run "${CHECK[@]}" --root "$WORK" required
    [ "$status" -eq 1 ]
    [[ "$output" == *"ontbreekt: SECURITY.md"* ]]
}

@test "required: faalt bij een leeg document" {
    make_docs_repo
    : >"$WORK/docs/TESTING.md"
    run "${CHECK[@]}" --root "$WORK" required
    [ "$status" -eq 1 ]
    [[ "$output" == *"leeg: docs/TESTING.md"* ]]
}

# --- links ---------------------------------------------------------------------

@test "links: slaagt op de eigen repository" {
    run "${CHECK[@]}" --root "$ROOT" links
    [ "$status" -eq 0 ]
}

@test "links: geldige bestanden, ankers en externe links worden geaccepteerd" {
    make_docs_repo
    cat >"$WORK/README.md" <<'EOF'
# Titel

## Een kop – met streepje

Zie [docs](docs/TESTING.md), [kop](#een-kop--met-streepje),
[ander anker](docs/ARCHITECTURE.md#titel) en [extern](https://example.org/x).

```text
[in code](bestaat-niet.md)
```

Inline `[ook code](bestaat-niet.md)`.
EOF
    run "${CHECK[@]}" --root "$WORK" links
    [ "$status" -eq 0 ]
}

@test "links: faalt bij een link naar een niet-bestaand bestand" {
    make_docs_repo
    printf '# Titel\n\n[weg](docs/BESTAAT-NIET.md)\n' >"$WORK/README.md"
    run "${CHECK[@]}" --root "$WORK" links
    [ "$status" -eq 1 ]
    [[ "$output" == *"README.md:3: link naar niet-bestaand bestand"* ]]
}

@test "links: faalt bij een niet-bestaand anker" {
    make_docs_repo
    printf '# Titel\n\n[anker](docs/TESTING.md#geen-kop)\n' >"$WORK/README.md"
    run "${CHECK[@]}" --root "$WORK" links
    [ "$status" -eq 1 ]
    [[ "$output" == *"anker bestaat niet"* ]]
}

@test "links: faalt bij een link buiten de repository" {
    make_docs_repo
    printf '# Titel\n\n[buiten](../../etc/passwd)\n' >"$WORK/README.md"
    run "${CHECK[@]}" --root "$WORK" links
    [ "$status" -eq 1 ]
    [[ "$output" == *"buiten de repository"* ]]
}

# --- impact --------------------------------------------------------------------

@test "impact: bijgewerkt met gewijzigde documentatie slaagt" {
    write_body x " " "README aangevuld."
    run_impact bootstrap.sh README.md
    [ "$status" -eq 0 ]
    [[ "$output" == *"Gewijzigde documentatie: README.md"* ]]
}

@test "impact: bijgewerkt met wijziging onder docs/ slaagt" {
    write_body X " " "Architectuur bijgewerkt."
    run_impact docs/ARCHITECTURE.md
    [ "$status" -eq 0 ]
}

@test "impact: niet noodzakelijk met toelichting slaagt" {
    write_body " " x "Alleen een interne refactoring zonder gedragswijziging."
    run_impact bootstrap.sh
    [ "$status" -eq 0 ]
}

@test "impact: bijgewerkt zonder gewijzigde documentatie faalt" {
    write_body x " " "Zou bijgewerkt zijn."
    run_impact bootstrap.sh tests/bootstrap.bats
    [ "$status" -eq 1 ]
    [[ "$output" == *"wijzigt geen documentatiebestand"* ]]
}

@test "impact: geen keuze faalt" {
    write_body " " " " "Iets."
    run_impact README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"precies één optie"*"geen"* ]]
}

@test "impact: beide keuzes faalt" {
    write_body x x "Iets."
    run_impact README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"precies één optie"*"beide"* ]]
}

@test "impact: ontbrekende toelichting faalt" {
    write_body " " x ""
    run_impact bootstrap.sh
    [ "$status" -eq 1 ]
    [[ "$output" == *"Toelichting"* ]]
}

@test "impact: toelichting alleen als HTML-commentaar telt niet" {
    write_body " " x "<!-- vul in -->"
    run_impact bootstrap.sh
    [ "$status" -eq 1 ]
}

@test "impact: vinkje in commentaar telt niet" {
    cat >"$WORK/body.md" <<'EOF'
## Documentatie-impact

<!--
- [x] Documentatie bijgewerkt
-->
- [ ] Documentatie bijgewerkt
- [ ] Geen documentatiewijziging noodzakelijk

Toelichting: iets
EOF
    run_impact README.md
    [ "$status" -eq 1 ]
}

@test "impact: ontbrekende sectie faalt" {
    printf '## Wat verandert er?\n\nIets.\n' >"$WORK/body.md"
    run_impact README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"mist de sectie"* ]]
}

@test "impact: lege PR-beschrijving faalt" {
    : >"$WORK/body.md"
    run_impact README.md
    [ "$status" -eq 1 ]
}

@test "impact: keuze buiten de sectie telt niet" {
    cat >"$WORK/body.md" <<'EOF'
## Documentatie-impact

- [ ] Documentatie bijgewerkt
- [ ] Geen documentatiewijziging noodzakelijk

Toelichting: iets

## Checklist

- [x] Documentatie bijgewerkt
EOF
    run_impact README.md
    [ "$status" -eq 1 ]
}

@test "impact: shell-metatekens in de beschrijving worden niet uitgevoerd" {
    write_body " " x "\$(touch $WORK/pwned) \`touch $WORK/pwned\`; rm -rf /"
    run_impact bootstrap.sh
    [ "$status" -eq 0 ]
    [ ! -e "$WORK/pwned" ]
}

@test "impact: Windows-regeleinden worden geaccepteerd" {
    write_body x " " "README aangevuld."
    sed -i 's/$/\r/' "$WORK/body.md"
    run_impact README.md
    [ "$status" -eq 0 ]
}

@test "impact: de eigen PR-template faalt zolang er niets is ingevuld" {
    cp "$ROOT/.github/pull_request_template.md" "$WORK/body.md"
    run_impact README.md
    [ "$status" -eq 1 ]
}

@test "impact: de eigen PR-template slaagt na invullen" {
    sed -e 's/^- \[ \] Geen documentatiewijziging noodzakelijk/- [x] Geen documentatiewijziging noodzakelijk/' \
        -e 's/^Toelichting:$/Toelichting: geen gedragswijziging./' \
        "$ROOT/.github/pull_request_template.md" >"$WORK/body.md"
    run_impact bootstrap.sh
    [ "$status" -eq 0 ]
}
