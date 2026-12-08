#!/usr/bin/env bats
# Unittests voor de documentatiecontroles (issue #3): scripts/check_docs.py
# en de linkcontrole met remark-validate-links en markdownlint.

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

# --- links (remark-validate-links en markdownlint) -----------------------------

# Maakt een fixture-repository die de echte configuratie en tooling gebruikt.
make_link_repo() {
    if [[ ! -x "$ROOT/node_modules/.bin/remark" || ! -x "$ROOT/node_modules/.bin/markdownlint-cli2" ]]; then
        echo "Node-tooling ontbreekt: voer 'npm ci' uit in $ROOT" >&2
        return 1
    fi
    make_docs_repo
    cp "$ROOT/.remarkrc.json" "$ROOT/.markdownlint-cli2.jsonc" "$WORK/"
    ln -s "$ROOT/node_modules" "$WORK/node_modules"
    printf '# Mijn handleiding\n\n## Kop – één\n' >"$WORK/docs/Mijn handleiding.md"
}

run_remark() {
    run bash -c 'cd "$1" && ./node_modules/.bin/remark --frail --quiet --no-stdout --no-color . 2>&1' _ "$1"
}

run_mdlint() {
    run bash -c 'cd "$1" && ./node_modules/.bin/markdownlint-cli2 README.md 2>&1' _ "$WORK"
}

@test "links: de eigen repository is geldig" {
    run_remark "$ROOT"
    [ "$status" -eq 0 ]
}

@test "links: geldige bestanden, ankers, spaties, referenties en externe links worden geaccepteerd" {
    make_link_repo
    cat >"$WORK/README.md" <<'MD'
# Titel

## Een kop – met streepje

Zie [docs](docs/TESTING.md), [kop](#een-kop--met-streepje),
[handleiding](<docs/Mijn handleiding.md>), [anker](<docs/Mijn handleiding.md#kop--één>),
[gecodeerd](docs/Mijn%20handleiding.md) en [extern](https://example.org/x).

Zie ook [referentie][def].

[def]: docs/ARCHITECTURE.md

```text
[in code](bestaat-niet.md)
```
MD
    run_remark "$WORK"
    [ "$status" -eq 0 ]
    run_mdlint
    [ "$status" -eq 0 ]
}

@test "links: faalt bij een link naar een niet-bestaand bestand" {
    make_link_repo
    printf '# Titel\n\n[weg](docs/BESTAAT-NIET.md)\n' >"$WORK/README.md"
    run_remark "$WORK"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Cannot find file"* ]]
}

@test "links: faalt bij een niet-bestaand bestand met spaties tussen punthaken" {
    make_link_repo
    printf '# Titel\n\n[weg](<docs/Bestaat niet.md>)\n' >"$WORK/README.md"
    run_remark "$WORK"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Bestaat niet.md"* ]]
}

@test "links: faalt bij een niet-bestaand anker in een ander bestand" {
    make_link_repo
    printf '# Titel\n\n[anker](<docs/Mijn handleiding.md#geen-kop>)\n' >"$WORK/README.md"
    run_remark "$WORK"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Cannot find heading"* ]]
}

@test "links: faalt bij een niet-bestaand anker in hetzelfde bestand" {
    make_link_repo
    printf '# Titel\n\n[anker](#bestaat-niet)\n' >"$WORK/README.md"
    run_remark "$WORK"
    [ "$status" -ne 0 ]
    run_mdlint
    [ "$status" -ne 0 ]
    [[ "$output" == *"MD051"* ]]
}

@test "links: faalt bij een ontbrekende referentiedefinitie" {
    make_link_repo
    printf '# Titel\n\n[tekst][ontbreekt]\n' >"$WORK/README.md"
    run_mdlint
    [ "$status" -ne 0 ]
    [[ "$output" == *"MD052"* ]]
}

# --- impact: basis --------------------------------------------------------------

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
    [[ "$output" == *"wijzigt geen inhoudelijke documentatie"* ]]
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
    cat >"$WORK/body.md" <<'MD'
## Documentatie-impact

<!--
- [x] Documentatie bijgewerkt
-->
- [ ] Documentatie bijgewerkt
- [ ] Geen documentatiewijziging noodzakelijk

Toelichting: iets
MD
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
    cat >"$WORK/body.md" <<'MD'
## Documentatie-impact

- [ ] Documentatie bijgewerkt
- [ ] Geen documentatiewijziging noodzakelijk

Toelichting: iets

## Checklist

- [x] Documentatie bijgewerkt
MD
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

# --- impact: proportionele classificatie (review R1) ----------------------------

@test "impact: niet noodzakelijk terwijl documentatie wijzigt is tegenstrijdig" {
    write_body " " x "Niets nodig."
    run_impact bootstrap.sh README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"tegenstrijdig"*"README.md"* ]]
}

@test "impact: niet noodzakelijk terwijl docs/ wijzigt is tegenstrijdig" {
    write_body " " x "Niets nodig."
    run_impact docs/TESTING.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"tegenstrijdig"* ]]
}

@test "impact: niet noodzakelijk met alleen CHANGELOG of template slaagt met melding" {
    write_body " " x "Alleen changelog."
    run_impact bootstrap.sh CHANGELOG.md .github/pull_request_template.md
    [ "$status" -eq 0 ]
    [[ "$output" == *"ondersteunende bestanden: CHANGELOG.md, .github/pull_request_template.md"* ]]
}

@test "impact: bijgewerkt met alleen CHANGELOG telt niet" {
    write_body x " " "Changelog aangevuld."
    run_impact bootstrap.sh CHANGELOG.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"tellen niet als documentatie-update"* ]]
}

@test "impact: bijgewerkt met alleen een template telt niet" {
    write_body x " " "Template aangepast."
    run_impact .github/ISSUE_TEMPLATE/development.md
    [ "$status" -eq 1 ]
}

# --- impact: unieke keuzes en codeblokken (review R2) ---------------------------

@test "impact: dubbele sectie faalt" {
    write_body x " " "README aangevuld."
    cat "$WORK/body.md" "$WORK/body.md" >"$WORK/dubbel.md"
    mv "$WORK/dubbel.md" "$WORK/body.md"
    run_impact README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"2 keer voor"* ]]
}

@test "impact: dubbele keuze binnen de sectie faalt" {
    cat >"$WORK/body.md" <<'MD'
## Documentatie-impact

- [x] Documentatie bijgewerkt
- [ ] Documentatie bijgewerkt
- [ ] Geen documentatiewijziging noodzakelijk

Toelichting: iets
MD
    run_impact README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"2 keer voor"* ]]
}

@test "impact: ingevuld voorbeeld in een codeblok telt niet" {
    cat >"$WORK/body.md" <<'MD'
Voorbeeld:

```markdown
## Documentatie-impact

- [x] Documentatie bijgewerkt
- [ ] Geen documentatiewijziging noodzakelijk

Toelichting: voorbeeld
```
MD
    run_impact README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"mist de sectie"* ]]
}

@test "impact: aangevinkte keuze in een codeblok binnen de sectie telt niet" {
    cat >"$WORK/body.md" <<'MD'
## Documentatie-impact

- [ ] Documentatie bijgewerkt
- [ ] Geen documentatiewijziging noodzakelijk

~~~text
- [x] Documentatie bijgewerkt
~~~

Toelichting: iets
MD
    run_impact README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"geen aangevinkt"* ]]
}

@test "impact: tweede toelichting faalt" {
    cat >"$WORK/body.md" <<'MD'
## Documentatie-impact

- [x] Documentatie bijgewerkt
- [ ] Geen documentatiewijziging noodzakelijk

Toelichting: README aangevuld.
Toelichting: nog een
MD
    run_impact README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"precies één keer"* ]]
}

# --- impact: automatisch aangemaakte PR's (review R4) ---------------------------

@test "impact: Dependabot-PR zonder sectie faalt met uitleg voor de maintainer" {
    cat >"$WORK/body.md" <<'MD'
Bumps [markdownlint-cli2](https://github.com/DavidAnson/markdownlint-cli2) from 0.24.2 to 0.25.0.

Dependabot will resolve any conflicts with this PR as long as you don't alter it yourself.
MD
    run_impact package.json package-lock.json
    [ "$status" -eq 1 ]
    [[ "$output" == *"Dependabot"*"maintainer"* ]]
}

@test "impact: Dependabot-PR slaagt nadat de maintainer de sectie invult" {
    cat >"$WORK/body.md" <<'MD'
Bumps markdownlint-cli2 from 0.24.2 to 0.25.0.

## Documentatie-impact

- [ ] Documentatie bijgewerkt
- [x] Geen documentatiewijziging noodzakelijk

Toelichting: alleen een versie-update van ontwikkeltooling.
MD
    run_impact package.json package-lock.json
    [ "$status" -eq 0 ]
}
