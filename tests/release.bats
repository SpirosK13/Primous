#!/usr/bin/env bats
# Unittests voor versiebeheer en releases (issue #4):
# - bootstrap.sh --version in en buiten een Git-checkout;
# - scripts/build-dist.sh (distributiearchief met VERSION);
# - scripts/check_release_gate.py (releasegate);
# - scripts/check_release_policy.py (geen handmatige versies, versie-impact).
# De semantic-release-scenario's staan in release/plugin.test.mjs.

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    WORK="$BATS_TEST_TMPDIR/work"
    mkdir -p "$WORK"
    export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid
    export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
    GATE=(python3 -I "$ROOT/scripts/check_release_gate.py")
    POLICY=(python3 -I "$ROOT/scripts/check_release_policy.py")
}

# Een kleine repository met bootstrap.sh, runtimebestanden en ontwikkeltooling.
make_repo() {
    local repo="$1"
    mkdir -p "$repo/files/nftables" "$repo/tests" "$repo/scripts"
    cp "$ROOT/bootstrap.sh" "$ROOT/.gitattributes" "$ROOT/LICENSE" "$repo/"
    cp "$ROOT/files/nftables/inet-filter.rules" "$repo/files/nftables/"
    cp "$ROOT/scripts/build-dist.sh" "$repo/scripts/"
    printf 'test\n' >"$repo/tests/x.bats"
    git -C "$repo" init -q -b main
    git -C "$repo" add -A
    git -C "$repo" commit -q -m "feat: start"
}

# --- bootstrap.sh --version ---------------------------------------------------

@test "version: schone checkout precies op een release-tag toont de versie" {
    make_repo "$WORK/r"
    git -C "$WORK/r" tag v0.2.0
    run "$WORK/r/bootstrap.sh" --version
    [ "$status" -eq 0 ]
    [ "$output" = "0.2.0" ]
}

@test "version: commit na de tag toont een ontwikkelversie" {
    make_repo "$WORK/r"
    git -C "$WORK/r" tag v0.2.0
    git -C "$WORK/r" commit -q --allow-empty -m "fix: later"
    run "$WORK/r/bootstrap.sh" --version
    [ "$status" -eq 0 ]
    [[ "$output" == "ontwikkelversie (v0.2.0-1-g"* ]]
}

@test "version: lokale wijzigingen op een tag tonen geen releasenummer" {
    make_repo "$WORK/r"
    git -C "$WORK/r" tag v0.2.0
    printf '# wijziging\n' >>"$WORK/r/bootstrap.sh"
    run "$WORK/r/bootstrap.sh" --version
    [ "$status" -eq 0 ]
    [ "$output" = "ontwikkelversie (v0.2.0-dirty)" ]
}

@test "version: checkout zonder tag toont een ontwikkelversie" {
    make_repo "$WORK/r"
    run "$WORK/r/bootstrap.sh" --version
    [ "$status" -eq 0 ]
    [[ "$output" =~ ^ontwikkelversie\ \([0-9a-f]{7,}\)$ ]]
}

@test "version: een tag die geen X.Y.Z is, geldt niet als release" {
    make_repo "$WORK/r"
    git -C "$WORK/r" tag v1.0.0-rc.1
    run "$WORK/r/bootstrap.sh" --version
    [ "$output" = "ontwikkelversie (v1.0.0-rc.1)" ]
}

@test "version: in een checkout wint Git van een los VERSION-bestand" {
    make_repo "$WORK/r"
    git -C "$WORK/r" tag v0.2.0
    printf '9.9.9\n' >"$WORK/r/VERSION"
    run "$WORK/r/bootstrap.sh" --version
    [ "$output" = "0.2.0" ]
}

@test "version: buiten Git zonder VERSION toont 'onbekend'" {
    mkdir -p "$WORK/los"
    cp "$ROOT/bootstrap.sh" "$WORK/los/"
    run "$WORK/los/bootstrap.sh" --version
    [ "$status" -eq 0 ]
    [ "$output" = "onbekend" ]
}

# --- scripts/build-dist.sh ----------------------------------------------------

@test "dist: archief bevat VERSION en runtimebestanden, geen ontwikkeltooling" {
    make_repo "$WORK/r"
    run bash -c "cd '$WORK/r' && scripts/build-dist.sh 0.2.0 '$WORK/out'"
    [ "$status" -eq 0 ]
    [ -f "$WORK/out/primous-0.2.0.tar.gz" ]
    run tar -tzf "$WORK/out/primous-0.2.0.tar.gz"
    [[ "$output" == *"primous-0.2.0/VERSION"* ]]
    [[ "$output" == *"primous-0.2.0/bootstrap.sh"* ]]
    [[ "$output" == *"primous-0.2.0/files/nftables/inet-filter.rules"* ]]
    [[ "$output" != *"tests/"* ]]
    [[ "$output" != *"scripts/"* ]]
    [[ "$output" != *".gitattributes"* ]]
}

@test "dist: --version uit het uitgepakte archief toont de releaseversie, buiten Git" {
    make_repo "$WORK/r"
    (cd "$WORK/r" && scripts/build-dist.sh 0.2.0 "$WORK/out" >/dev/null)
    mkdir -p "$WORK/uit"
    tar -xzf "$WORK/out/primous-0.2.0.tar.gz" -C "$WORK/uit"
    [ ! -e "$WORK/uit/primous-0.2.0/.git" ]
    run "$WORK/uit/primous-0.2.0/bootstrap.sh" --version
    [ "$status" -eq 0 ]
    [ "$output" = "0.2.0" ]
    [ -x "$WORK/uit/primous-0.2.0/bootstrap.sh" ]
}

@test "dist: controlesom klopt en het archief is reproduceerbaar" {
    make_repo "$WORK/r"
    (cd "$WORK/r" && scripts/build-dist.sh 0.2.0 "$WORK/a" >/dev/null)
    sleep 1
    (cd "$WORK/r" && scripts/build-dist.sh 0.2.0 "$WORK/b" >/dev/null)
    (cd "$WORK/a" && sha256sum -c primous-0.2.0.tar.gz.sha256)
    cmp "$WORK/a/primous-0.2.0.tar.gz" "$WORK/b/primous-0.2.0.tar.gz"
}

@test "dist: ongeldige versie wordt geweigerd" {
    make_repo "$WORK/r"
    for v in 1.0 v1.0.0 01.0.0 1.0.0-rc.1 '1.0.0;rm'; do
        run bash -c "cd '$WORK/r' && scripts/build-dist.sh '$v' '$WORK/out'"
        [ "$status" -eq 1 ]
        [[ "$output" == *"ongeldige versie"* ]]
    done
}

@test "dist: een VERSION-bestand in de repository wordt geweigerd" {
    make_repo "$WORK/r"
    printf '0.1.0\n' >"$WORK/r/VERSION"
    git -C "$WORK/r" add -f VERSION
    git -C "$WORK/r" commit -q -m "chore: versie"
    run bash -c "cd '$WORK/r' && scripts/build-dist.sh 0.2.0 '$WORK/out'"
    [ "$status" -eq 1 ]
    [[ "$output" == *"VERSION-bestand"* ]]
}

# --- releasegate ----------------------------------------------------------------

SHA=1111111111111111111111111111111111111111
OLD=2222222222222222222222222222222222222222

write_gate_config() {
    cat >"$WORK/gate.json" <<'EOF'
{
  "required": [{ "check": "bats" }, { "check": "docs" }],
  "conditional": [
    { "description": "CIS", "paths": ["bootstrap.sh", "files/"], "required": [{ "check": "cis (fix)" }] }
  ]
}
EOF
}

# check_run NAAM STATUS CONCLUSIE [ID] [APP]
check_run() {
    printf '{"id": %s, "name": "%s", "status": "%s", "conclusion": %s, "app": {"id": %s}}' \
        "${4:-1}" "$1" "$2" "$( [ "$3" = null ] && echo null || echo "\"$3\"")" "${5:-15368}"
}

write_checks() {
    local IFS=,
    printf '{"total_count": %s, "check_runs": [%s]}\n' "$#" "$*" >"$WORK/checks.json"
}

run_gate() {
    local main="${1:-$SHA}"
    shift || true
    printf '%s\n' "$@" >"$WORK/changed.txt"
    [ -f "$WORK/status.json" ] || printf '{"statuses": []}\n' >"$WORK/status.json"
    run "${GATE[@]}" --config "$WORK/gate.json" --sha "$SHA" --main-sha "$main" \
        --check-runs "$WORK/checks.json" --statuses "$WORK/status.json" --changed-files "$WORK/changed.txt"
}

@test "gate: alle vereiste checks geslaagd geeft een release" {
    write_gate_config
    write_checks "$(check_run bats completed success 1)" "$(check_run docs completed success 2)"
    run_gate "$SHA" README.md
    [ "$status" -eq 0 ]
    [[ "$output" == *"BESLUIT: release toegestaan."* ]]
}

@test "gate: SHA is niet de kop van main geeft geen release" {
    write_gate_config
    write_checks "$(check_run bats completed success 1)" "$(check_run docs completed success 2)"
    run_gate "$OLD" README.md
    [ "$status" -eq 3 ]
    [[ "$output" == *"niet de actuele kop van main"* ]]
}

@test "gate: mislukte check weigert de release" {
    write_gate_config
    write_checks "$(check_run bats completed failure 1)" "$(check_run docs completed success 2)"
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"MISLUKT: check 'bats'"* ]]
}

@test "gate: ontbrekende of lopende check geeft (nog) geen release" {
    write_gate_config
    write_checks "$(check_run bats completed success 1)"
    run_gate "$SHA" README.md
    [ "$status" -eq 3 ]
    [[ "$output" == *"ONTBREEKT: check 'docs' ontbreekt"* ]]
    write_checks "$(check_run bats completed success 1)" "$(check_run docs in_progress null 2)"
    run_gate "$SHA" README.md
    [ "$status" -eq 3 ]
    [[ "$output" == *"loopt nog"* ]]
}

@test "gate: overgeslagen check telt niet als geslaagd" {
    write_gate_config
    write_checks "$(check_run bats completed skipped 1)" "$(check_run docs completed success 2)"
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
}

@test "gate: de laatste run van een check telt" {
    write_gate_config
    write_checks "$(check_run bats completed failure 1)" "$(check_run bats completed success 5)" \
        "$(check_run docs completed success 2)"
    run_gate "$SHA" README.md
    [ "$status" -eq 0 ]
    write_checks "$(check_run bats completed success 1)" "$(check_run bats completed failure 5)" \
        "$(check_run docs completed success 2)"
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
}

@test "gate: check van een andere app telt niet" {
    write_gate_config
    write_checks "$(check_run bats completed success 1 999)" "$(check_run docs completed success 2)"
    run_gate "$SHA" README.md
    [ "$status" -eq 3 ]
}

@test "gate: hardeningwijziging zonder CIS-integratietest geeft geen release" {
    write_gate_config
    write_checks "$(check_run bats completed success 1)" "$(check_run docs completed success 2)"
    run_gate "$SHA" README.md files/nftables/inet-filter.rules
    [ "$status" -eq 3 ]
    [[ "$output" == *"voorwaardelijke eis actief: CIS"* ]]
    [[ "$output" == *"ONTBREEKT: check 'cis (fix)'"* ]]
    write_checks "$(check_run bats completed success 1)" "$(check_run docs completed success 2)" \
        "$(check_run 'cis (audit-only)' completed success 3)"
    run_gate "$SHA" bootstrap.sh
    [ "$status" -eq 3 ]
}

@test "gate: hardeningwijziging met geslaagde CIS-integratietest geeft een release" {
    write_gate_config
    write_checks "$(check_run bats completed success 1)" "$(check_run docs completed success 2)" \
        "$(check_run 'cis (fix)' completed success 3)"
    run_gate "$SHA" bootstrap.sh
    [ "$status" -eq 0 ]
}

@test "gate: mislukte CIS-integratietest weigert de release" {
    write_gate_config
    write_checks "$(check_run bats completed success 1)" "$(check_run docs completed success 2)" \
        "$(check_run 'cis (fix)' completed failure 3)"
    run_gate "$SHA" bootstrap.sh
    [ "$status" -eq 1 ]
}

@test "gate: commitstatussen als generiek mechanisme" {
    cat >"$WORK/gate.json" <<'EOF'
{ "required": [{ "status": "acceptatie/vm" }] }
EOF
    write_checks
    printf '{"statuses": [{"context": "acceptatie/vm", "state": "pending"}]}\n' >"$WORK/status.json"
    run_gate "$SHA" README.md
    [ "$status" -eq 3 ]
    printf '{"statuses": [{"context": "acceptatie/vm", "state": "failure"}]}\n' >"$WORK/status.json"
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
    printf '{"statuses": [{"context": "acceptatie/vm", "state": "success"}]}\n' >"$WORK/status.json"
    run_gate "$SHA" README.md
    [ "$status" -eq 0 ]
}

@test "gate: onvolledige of ongeldige invoer weigert (fail closed)" {
    write_gate_config
    printf '{"total_count": 150, "check_runs": []}\n' >"$WORK/checks.json"
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"onvolledige"* ]]
    printf 'geen json' >"$WORK/checks.json"
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
    printf '{"required": []}\n' >"$WORK/gate.json"
    write_checks
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
}

@test "gate: de eigen configuratie is geldig en vereist de verplichte checks" {
    run python3 -I -c "import json; c = json.load(open('$ROOT/.github/release-gate.json')); print(' '.join(r['check'] for r in c['required']))"
    [ "$status" -eq 0 ]
    for name in shellcheck shfmt bats integration docs release-policy; do
        [[ " $output " == *" $name "* ]]
    done
    grep -q '"cis (fix)"' "$ROOT/.github/release-gate.json"
}

# --- versiebeleid: repo ---------------------------------------------------------

@test "policy repo: slaagt op de eigen repository" {
    run "${POLICY[@]}" --root "$ROOT" repo
    [ "$status" -eq 0 ]
}

@test "policy repo: VERSION, package.json-versie en terugschrijvende plugins worden geweigerd" {
    mkdir -p "$WORK/p"
    printf '0.1.0\n' >"$WORK/p/VERSION"
    printf '{"name": "x", "version": "1.0.0"}\n' >"$WORK/p/package.json"
    printf '{"branches": ["main", "next"], "plugins": ["@semantic-release/git", ["@semantic-release/changelog", {}]]}\n' \
        >"$WORK/p/.releaserc.json"
    run "${POLICY[@]}" --root "$WORK/p" repo
    [ "$status" -eq 1 ]
    [[ "$output" == *"VERSION staat in de repository"* ]]
    [[ "$output" == *"package.json bevat een 'version'"* ]]
    [[ "$output" == *"alleen vanaf main"* ]]
    [[ "$output" == *"@semantic-release/git"* ]]
    [[ "$output" == *"@semantic-release/changelog"* ]]
}

# --- versiebeleid: pr -----------------------------------------------------------

# write_pr_body NONE PATCH MINOR BREAKING  (x of spatie)
write_pr_body() {
    cat >"$WORK/body.md" <<EOF
## Wat verandert er?

Iets.

## Versie-impact

<!-- Kies precies één optie. -->

- [$1] Geen release — docs, test, ci, chore, refactor, build, style
- [$2] Patch — fix, perf, revert
- [$3] Minor — feat
- [$4] Breaking change — \`!\` in de titel

## Checklist

- [x] Getest
EOF
}

run_pr() {
    local title="$1"
    shift
    printf '%s\n' "$@" >"$WORK/changed.txt"
    [ -f "$WORK/changelog.diff" ] || : >"$WORK/changelog.diff"
    run "${POLICY[@]}" pr --title "$title" --body-file "$WORK/body.md" \
        --changed-files "$WORK/changed.txt" --changelog-diff "$WORK/changelog.diff"
}

@test "policy pr: keuze past bij de titel" {
    write_pr_body ' ' ' ' x ' '
    run_pr "feat(dns): nieuw" bootstrap.sh
    [ "$status" -eq 0 ]
    write_pr_body ' ' x ' ' ' '
    run_pr "perf: sneller" bootstrap.sh
    [ "$status" -eq 0 ]
    write_pr_body x ' ' ' ' ' '
    run_pr "chore(deps): bump" package-lock.json
    [ "$status" -eq 0 ]
    write_pr_body ' ' ' ' ' ' x
    run_pr "docs!: herschreven" README.md
    [ "$status" -eq 0 ]
}

@test "policy pr: keuze die niet bij de titel past faalt" {
    write_pr_body ' ' x ' ' ' '
    run_pr "feat: nieuw" bootstrap.sh
    [ "$status" -eq 1 ]
    [[ "$output" == *"'Patch' past niet bij de PR-titel; die geeft 'Minor'"* ]]
    write_pr_body ' ' ' ' x ' '
    run_pr "feat!: breaking" bootstrap.sh
    [ "$status" -eq 1 ]
}

@test "policy pr: geen, meerdere of dubbele keuzes falen" {
    write_pr_body ' ' ' ' ' ' ' '
    run_pr "fix: a" bootstrap.sh
    [ "$status" -eq 1 ]
    [[ "$output" == *"precies één optie"* ]]
    write_pr_body ' ' x x ' '
    run_pr "fix: a" bootstrap.sh
    [ "$status" -eq 1 ]
    write_pr_body ' ' x ' ' ' '
    printf -- '- [ ] Patch\n' >>"$WORK/body.md"
    sed -i 's/^## Checklist$/### Extra/' "$WORK/body.md"
    run_pr "fix: a" bootstrap.sh
    [ "$status" -eq 1 ]
    [[ "$output" == *"komt 2 keer voor"* ]]
}

@test "policy pr: ontbrekende sectie geeft uitleg; commentaar en codeblokken tellen niet" {
    printf '## Wat verandert er?\n\nIets.\n' >"$WORK/body.md"
    run_pr "fix: a" bootstrap.sh
    [ "$status" -eq 1 ]
    [[ "$output" == *"'## Versie-impact'"* ]]
    # shellcheck disable=SC2016 # letterlijke backticks van een codeblok
    printf '<!--\n## Versie-impact\n\n- [x] Patch\n-->\n```\n## Versie-impact\n- [x] Patch\n```\n' >"$WORK/body.md"
    run_pr "fix: a" bootstrap.sh
    [ "$status" -eq 1 ]
    [[ "$output" == *"'## Versie-impact'"* ]]
}

@test "policy pr: ongeldige titel faalt" {
    write_pr_body ' ' x ' ' ' '
    run_pr "Fix: iets" bootstrap.sh
    [ "$status" -eq 1 ]
    [[ "$output" == *"Conventional Commits"* ]]
}

@test "policy pr: VERSION wijzigen faalt" {
    write_pr_body ' ' x ' ' ' '
    run_pr "fix: a" VERSION bootstrap.sh
    [ "$status" -eq 1 ]
    [[ "$output" == *"Handmatige versieverhogingen"* ]]
}

@test "policy pr: releasesectie of versielink in CHANGELOG.md faalt" {
    write_pr_body ' ' x ' ' ' '
    printf -- '--- a/CHANGELOG.md\n+++ b/CHANGELOG.md\n@@ -8,0 +9,2 @@\n+## [0.2.0] - 2026-12-08\n+[0.2.0]: https://example.invalid\n' \
        >"$WORK/changelog.diff"
    run_pr "fix: a" CHANGELOG.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"CHANGELOG.md is bevroren"* ]]
}

@test "policy pr: tekstcorrectie in CHANGELOG.md mag" {
    write_pr_body ' ' x ' ' ' '
    printf -- '--- a/CHANGELOG.md\n+++ b/CHANGELOG.md\n@@ -12 +12 @@\n-- tikfout\n+- typfout\n' >"$WORK/changelog.diff"
    run_pr "fix: a" CHANGELOG.md
    [ "$status" -eq 0 ]
}

@test "policy pr: de eigen PR-template bevat de sectie met alle keuzes" {
    cp "$ROOT/.github/pull_request_template.md" "$WORK/body.md"
    sed -i 's/^- \[ \] Patch/- [x] Patch/' "$WORK/body.md"
    run_pr "fix: a" bootstrap.sh
    [ "$status" -eq 0 ]
}
