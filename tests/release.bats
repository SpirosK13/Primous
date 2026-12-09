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

@test "version: in een checkout wint Git van een (genegeerd) VERSION-bestand" {
    make_repo "$WORK/r"
    printf '/VERSION\n' >"$WORK/r/.gitignore"
    git -C "$WORK/r" add .gitignore
    git -C "$WORK/r" commit -q -m "chore: ignore"
    git -C "$WORK/r" tag v0.2.0
    printf '9.9.9\n' >"$WORK/r/VERSION"
    run "$WORK/r/bootstrap.sh" --version
    [ "$output" = "0.2.0" ]
}

@test "version: een nieuw (untracked) bestand op een tag toont geen releasenummer" {
    make_repo "$WORK/r"
    git -C "$WORK/r" tag v0.2.0
    printf 'x\n' >"$WORK/r/nieuw.txt"
    run "$WORK/r/bootstrap.sh" --version
    [ "$output" = "ontwikkelversie (v0.2.0-dirty)" ]
}

@test "version: een gestagede wijziging op een tag toont geen releasenummer" {
    make_repo "$WORK/r"
    git -C "$WORK/r" tag v0.2.0
    printf 'x\n' >"$WORK/r/nieuw.txt"
    git -C "$WORK/r" add nieuw.txt
    run "$WORK/r/bootstrap.sh" --version
    [ "$output" = "ontwikkelversie (v0.2.0-dirty)" ]
}

@test "version: een genegeerd bestand telt niet als wijziging" {
    make_repo "$WORK/r"
    printf 'node_modules/\n' >"$WORK/r/.gitignore"
    git -C "$WORK/r" add .gitignore
    git -C "$WORK/r" commit -q -m "chore: ignore"
    git -C "$WORK/r" tag v0.2.0
    mkdir -p "$WORK/r/node_modules"
    printf 'x\n' >"$WORK/r/node_modules/a.js"
    run "$WORK/r/bootstrap.sh" --version
    [ "$output" = "0.2.0" ]
}

@test "version: --version schrijft niet in de Git-index" {
    make_repo "$WORK/r"
    git -C "$WORK/r" tag v0.2.0
    touch -d '2000-01-01' "$WORK/r/.git/index"
    before="$(stat -c %Y "$WORK/r/.git/index")"
    run "$WORK/r/bootstrap.sh" --version
    [ "$output" = "0.2.0" ]
    [ "$(stat -c %Y "$WORK/r/.git/index")" = "$before" ]
    [ ! -e "$WORK/r/.git/index.lock" ]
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

@test "dist: bouwt een opgegeven commit, niet HEAD" {
    make_repo "$WORK/r"
    git -C "$WORK/r" tag v0.2.0
    printf '# later\n' >>"$WORK/r/bootstrap.sh"
    git -C "$WORK/r" commit -q -am "fix: later"
    (cd "$WORK/r" && scripts/build-dist.sh 0.2.0 "$WORK/a" v0.2.0 >/dev/null)
    mkdir -p "$WORK/uit"
    tar -xzf "$WORK/a/primous-0.2.0.tar.gz" -C "$WORK/uit"
    git -C "$WORK/r" show v0.2.0:bootstrap.sh >"$WORK/verwacht.sh"
    cmp "$WORK/uit/primous-0.2.0/bootstrap.sh" "$WORK/verwacht.sh"
    run bash -c "cd '$WORK/r' && scripts/build-dist.sh 0.2.0 '$WORK/b' bestaat-niet"
    [ "$status" -eq 1 ]
    [[ "$output" == *"onbekende commit"* ]]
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
REPO=SpirosK13/Primous

write_gate_config() {
    cat >"$WORK/gate.json" <<'EOF'
{
  "checks": [
    { "name": "bats", "workflow": ".github/workflows/ci.yml", "events": ["push"] },
    { "name": "docs", "workflow": ".github/workflows/docs.yml", "events": ["push"] }
  ],
  "conditional": [
    {
      "description": "CIS",
      "paths": ["bootstrap.sh", "files/"],
      "checks": [{ "name": "cis (fix)", "workflow": ".github/workflows/integration-cis.yml", "events": ["workflow_dispatch"] }]
    }
  ]
}
EOF
}

# Schrijft check-runs.json en workflow-runs.json. Elk argument is één check run:
#   naam:status:conclusie:id[:workflow[:event[:branch[:repo[:app[:sha]]]]]]
# Lege velden krijgen de standaard: workflow volgens de naam (bats → ci.yml,
# docs → docs.yml, cis → integration-cis.yml), event push (cis:
# workflow_dispatch), branch main, repository $REPO, app 15368, sha $SHA.
write_checks() {
    python3 -I "$BATS_TEST_DIRNAME/fixtures/gate_fixture.py" "$WORK" "$SHA" "$REPO" "$@"
}

run_gate() {
    local main="${1:-$SHA}"
    shift || true
    printf '%s\n' "$@" >"$WORK/changed.txt"
    [ -f "$WORK/statuses.json" ] || printf '[]\n' >"$WORK/statuses.json"
    run "${GATE[@]}" decide --config "$WORK/gate.json" --repository "$REPO" --sha "$SHA" --main-sha "$main" \
        --check-runs "$WORK/checks.json" --workflow-runs "$WORK/runs.json" \
        --statuses "$WORK/statuses.json" --changed-files "$WORK/changed.txt"
}

@test "gate: alle vereiste checks geslaagd geeft een release" {
    write_gate_config
    write_checks bats:completed:success:1 docs:completed:success:2
    run_gate "$SHA" README.md
    [ "$status" -eq 0 ]
    [[ "$output" == *"BESLUIT: release toegestaan."* ]]
}

@test "gate: SHA is niet de kop van main geeft geen release" {
    write_gate_config
    write_checks bats:completed:success:1 docs:completed:success:2
    run_gate "$OLD" README.md
    [ "$status" -eq 3 ]
    [[ "$output" == *"niet de actuele kop van main"* ]]
}

@test "gate: mislukte check weigert de release" {
    write_gate_config
    write_checks bats:completed:failure:1 docs:completed:success:2
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"MISLUKT: check 'bats'"* ]]
}

@test "gate: ontbrekende of lopende check geeft (nog) geen release" {
    write_gate_config
    write_checks bats:completed:success:1
    run_gate "$SHA" README.md
    [ "$status" -eq 3 ]
    [[ "$output" == *"ONTBREEKT: check 'docs' uit .github/workflows/docs.yml ontbreekt"* ]]
    write_checks bats:completed:success:1 docs:in_progress:null:2
    run_gate "$SHA" README.md
    [ "$status" -eq 3 ]
    [[ "$output" == *"loopt nog"* ]]
}

@test "gate: overgeslagen check telt niet als geslaagd" {
    write_gate_config
    write_checks bats:completed:skipped:1 docs:completed:success:2
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
}

@test "gate: de laatste geldige run van een check telt" {
    write_gate_config
    write_checks bats:completed:failure:1 bats:completed:success:5 docs:completed:success:2
    run_gate "$SHA" README.md
    [ "$status" -eq 0 ]
    write_checks bats:completed:success:1 bats:completed:failure:5 docs:completed:success:2
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
}

@test "gate herkomst: gelijknamige check uit een andere workflow telt niet" {
    write_gate_config
    write_checks bats:completed:success:1:.github/workflows/evil.yml docs:completed:success:2
    run_gate "$SHA" README.md
    [ "$status" -eq 3 ]
    [[ "$output" == *"GENEGEERD: check 'bats' (id 1) met onjuiste herkomst: workflow .github/workflows/evil.yml"* ]]
}

@test "gate herkomst: een vervalste check verandert de uitkomst niet" {
    write_gate_config
    write_checks bats:completed:success:1 bats:completed:failure:9:.github/workflows/evil.yml docs:completed:success:2
    run_gate "$SHA" README.md
    [ "$status" -eq 0 ]
    write_checks bats:completed:failure:1 bats:completed:success:9:.github/workflows/evil.yml docs:completed:success:2
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
}

@test "gate herkomst: verkeerde gebeurtenis, branch, repository, app of SHA telt niet" {
    write_gate_config
    local spec
    for spec in \
        "bats:completed:success:1::pull_request" \
        "bats:completed:success:1:::feature" \
        "bats:completed:success:1::::fork/Primous" \
        "bats:completed:success:1:::::999" \
        "bats:completed:success:1::::::$OLD"; do
        write_checks "$spec" docs:completed:success:2
        run_gate "$SHA" README.md
        [ "$status" -eq 3 ]
        [[ "$output" == *"GENEGEERD: check 'bats'"* ]]
    done
}

@test "gate herkomst: check zonder bijbehorende workflow-run telt niet" {
    write_gate_config
    write_checks bats:completed:success:1 docs:completed:success:2
    python3 -I -c "import json; d = json.load(open('$WORK/runs.json')); d['workflow_runs'] = d['workflow_runs'][1:]; d['total_count'] = 1; json.dump(d, open('$WORK/runs.json', 'w'))"
    run_gate "$SHA" README.md
    [ "$status" -eq 3 ]
    [[ "$output" == *"geen bijbehorende workflow-run"* ]]
}

@test "gate: hardeningwijziging zonder CIS-integratietest geeft geen release" {
    write_gate_config
    write_checks bats:completed:success:1 docs:completed:success:2
    run_gate "$SHA" README.md files/nftables/inet-filter.rules
    [ "$status" -eq 3 ]
    [[ "$output" == *"voorwaardelijke eis actief: CIS"* ]]
    [[ "$output" == *"ONTBREEKT: check 'cis (fix)'"* ]]
    write_checks bats:completed:success:1 docs:completed:success:2 "cis (audit-only):completed:success:3"
    run_gate "$SHA" bootstrap.sh
    [ "$status" -eq 3 ]
}

@test "gate: CIS-integratietest moet via workflow_dispatch op main uit integration-cis.yml komen" {
    write_gate_config
    write_checks bats:completed:success:1 docs:completed:success:2 "cis (fix):completed:success:3::push"
    run_gate "$SHA" bootstrap.sh
    [ "$status" -eq 3 ]
    write_checks bats:completed:success:1 docs:completed:success:2 "cis (fix):completed:success:3:::feature"
    run_gate "$SHA" bootstrap.sh
    [ "$status" -eq 3 ]
    write_checks bats:completed:success:1 docs:completed:success:2 "cis (fix):completed:success:3:.github/workflows/ci.yml"
    run_gate "$SHA" bootstrap.sh
    [ "$status" -eq 3 ]
}

@test "gate: hardeningwijziging met geslaagde CIS-integratietest geeft een release" {
    write_gate_config
    write_checks bats:completed:success:1 docs:completed:success:2 "cis (fix):completed:success:3"
    run_gate "$SHA" bootstrap.sh
    [ "$status" -eq 0 ]
}

@test "gate: mislukte CIS-integratietest weigert de release" {
    write_gate_config
    write_checks bats:completed:success:1 docs:completed:success:2 "cis (fix):completed:failure:3"
    run_gate "$SHA" bootstrap.sh
    [ "$status" -eq 1 ]
}

@test "gate: commitstatussen tellen alleen van de opgegeven afzender" {
    cat >"$WORK/gate.json" <<'EOF'
{
  "checks": [{ "name": "bats", "workflow": ".github/workflows/ci.yml", "events": ["push"] }],
  "statuses": [{ "context": "acceptatie/vm", "creator": "primous-vm[bot]" }]
}
EOF
    write_checks bats:completed:success:1
    printf '[{"id": 1, "context": "acceptatie/vm", "state": "pending", "creator": {"login": "primous-vm[bot]"}}]\n' >"$WORK/statuses.json"
    run_gate "$SHA" README.md
    [ "$status" -eq 3 ]
    printf '[{"id": 1, "context": "acceptatie/vm", "state": "failure", "creator": {"login": "primous-vm[bot]"}}]\n' >"$WORK/statuses.json"
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
    printf '[{"id": 1, "context": "acceptatie/vm", "state": "success", "creator": {"login": "primous-vm[bot]"}}]\n' >"$WORK/statuses.json"
    run_gate "$SHA" README.md
    [ "$status" -eq 0 ]
    printf '[{"id": 1, "context": "acceptatie/vm", "state": "success", "creator": {"login": "iemand"}}]\n' >"$WORK/statuses.json"
    run_gate "$SHA" README.md
    [ "$status" -eq 3 ]
    [[ "$output" == *"GENEGEERD: status 'acceptatie/vm' van afzender iemand"* ]]
}

@test "gate: status-eis zonder afzender is ongeldig" {
    printf '{"checks": [{"name": "bats", "workflow": ".github/workflows/ci.yml", "events": ["push"]}], "statuses": [{"context": "x"}]}\n' >"$WORK/gate.json"
    write_checks bats:completed:success:1
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"context en creator"* ]]
}

@test "gate: onvolledige of ongeldige invoer weigert (fail closed)" {
    write_gate_config
    write_checks bats:completed:success:1 docs:completed:success:2
    printf '{"total_count": 150, "check_runs": []}\n' >"$WORK/checks.json"
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
    [[ "$output" == *"onvolledige"* ]]
    write_checks bats:completed:success:1 docs:completed:success:2
    printf '{"total_count": 150, "workflow_runs": []}\n' >"$WORK/runs.json"
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
    printf 'geen json' >"$WORK/checks.json"
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
    printf '{"checks": []}\n' >"$WORK/gate.json"
    write_checks
    run_gate "$SHA" README.md
    [ "$status" -eq 1 ]
    write_gate_config
    run_gate "niet-een-sha" README.md
    [ "$status" -eq 1 ]
}

@test "gate: de eigen configuratie is geldig en vereist de verplichte checks met herkomst" {
    run python3 -I -c "import json; c = json.load(open('$ROOT/.github/release-gate.json')); print(' '.join(r['name'] + '@' + r['workflow'] for r in c['checks']))"
    [ "$status" -eq 0 ]
    local name
    for name in shellcheck@.github/workflows/ci.yml shfmt@.github/workflows/ci.yml bats@.github/workflows/ci.yml \
        integration@.github/workflows/ci.yml docs@.github/workflows/docs.yml \
        release-policy@.github/workflows/release-policy.yml; do
        [[ " $output " == *" $name "* ]]
        [ -f "$ROOT/${name#*@}" ]
    done
    grep -q '"cis (fix)"' "$ROOT/.github/release-gate.json"
}

@test "gate historisch: getagde commit zonder kopcontrole, met dezelfde eisen" {
    write_gate_config
    write_checks bats:completed:success:1 docs:completed:success:2
    printf 'README.md\n' >"$WORK/changed.txt"
    printf '[]\n' >"$WORK/statuses.json"
    local args=(decide --historical --config "$WORK/gate.json" --repository "$REPO" --sha "$SHA"
        --check-runs "$WORK/checks.json" --workflow-runs "$WORK/runs.json"
        --statuses "$WORK/statuses.json" --changed-files "$WORK/changed.txt")
    run "${GATE[@]}" "${args[@]}"
    [ "$status" -eq 0 ]
    [[ "$output" == *"historische toets"* ]]
    write_checks bats:completed:success:1
    run "${GATE[@]}" "${args[@]}"
    [ "$status" -eq 3 ]
    printf 'bootstrap.sh\n' >"$WORK/changed.txt"
    write_checks bats:completed:success:1 docs:completed:success:2
    run "${GATE[@]}" "${args[@]}"
    [ "$status" -eq 3 ]
    [[ "$output" == *"ONTBREEKT: check 'cis (fix)'"* ]]
}

@test "gate historisch: zonder --historical blijft --main-sha verplicht; samen ongeldig" {
    write_gate_config
    write_checks bats:completed:success:1 docs:completed:success:2
    printf 'README.md\n' >"$WORK/changed.txt"
    printf '[]\n' >"$WORK/statuses.json"
    local args=(--config "$WORK/gate.json" --repository "$REPO" --sha "$SHA"
        --check-runs "$WORK/checks.json" --workflow-runs "$WORK/runs.json"
        --statuses "$WORK/statuses.json" --changed-files "$WORK/changed.txt")
    run "${GATE[@]}" decide "${args[@]}"
    [ "$status" -eq 1 ]
    run "${GATE[@]}" decide --historical --main-sha "$SHA" "${args[@]}"
    [ "$status" -eq 1 ]
    [[ "$output" == *"sluiten elkaar uit"* ]]
}

# --- vorige release-tag (één releasegrens met semantic-release) ----------------

@test "last-tag: hoogste vX.Y.Z volgens SemVer, niet alfabetisch" {
    printf 'v0.9.0\nv0.10.0\nv0.2.1\n' >"$WORK/tags.txt"
    run "${GATE[@]}" last-tag --tags "$WORK/tags.txt"
    [ "$output" = "v0.10.0" ]
}

@test "last-tag: prerelease-, build- en afwijkende tags tellen niet" {
    printf 'v0.2.0\nv0.3.0-rc.1\nv0.4.0+build\nv1.0\nrelease-9.9.9\nv01.5.0\nV0.6.0\nprobe-1\n' >"$WORK/tags.txt"
    run "${GATE[@]}" last-tag --tags "$WORK/tags.txt"
    [ "$output" = "v0.2.0" ]
}

@test "last-tag: geen geldige tag geeft lege uitvoer" {
    printf 'v1.0\nrc\n' >"$WORK/tags.txt"
    run "${GATE[@]}" last-tag --tags "$WORK/tags.txt"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "last-tag: alleen tags in de historie van de commit (git tag --merged)" {
    make_repo "$WORK/r"
    git -C "$WORK/r" tag v0.2.0
    git -C "$WORK/r" checkout -q -b zijtak
    git -C "$WORK/r" commit -q --allow-empty -m "feat: zijtak"
    git -C "$WORK/r" tag v0.9.0
    git -C "$WORK/r" checkout -q main
    git -C "$WORK/r" commit -q --allow-empty -m "fix: main"
    git -C "$WORK/r" tag --merged main >"$WORK/tags.txt"
    run "${GATE[@]}" last-tag --tags "$WORK/tags.txt"
    [ "$output" = "v0.2.0" ]
}

# shellcheck disable=SC2016 # letterlijke workflowtekst met $ en ${{ }}
@test "release-workflow: gate en releasejob gebruiken dezelfde releasegrens" {
    grep -qF 'git tag --merged "$SHA"' "$ROOT/.github/workflows/release.yml"
    grep -qF 'check_release_gate.py last-tag' "$ROOT/.github/workflows/release.yml"
    grep -qF 'PRIMOUS_GATE_LAST_TAG: ${{ needs.gate.outputs.last_tag }}' "$ROOT/.github/workflows/release.yml"
    grep -qF 'PRIMOUS_GATE_SHA: ${{ needs.gate.outputs.sha }}' "$ROOT/.github/workflows/release.yml"
}

# shellcheck disable=SC2016 # letterlijke workflowtekst met $ en ${{ }}
@test "release-workflow: vorige release wordt gecontroleerd en blokkeert vóór semantic-release" {
    local wf="$ROOT/.github/workflows/release.yml" check publish
    check="$(grep -n 'node release/recover.mjs "${args\[@\]}" > "$RUNNER_TEMP/check.txt"' "$wf" | cut -d: -f1)"
    publish="$(grep -n 'npx --no-install semantic-release "${args\[@\]}"' "$wf" | cut -d: -f1)"
    [ -n "$check" ] && [ -n "$publish" ] && [ "$check" -lt "$publish" ]
    grep -qF 'args=(check --tag "$LAST_TAG")' "$wf"
}

# shellcheck disable=SC2016 # letterlijke workflowtekst met $ en ${{ }}
@test "release-workflow: herstel alleen handmatig door de maintainer, op main, met tag en SHA" {
    local wf="$ROOT/.github/workflows/release.yml"
    grep -qF "if: github.event_name == 'workflow_dispatch' && inputs.herstel_tag != ''" "$wf"
    grep -qF '(github.event_name != '"'"'workflow_dispatch'"'"' || inputs.herstel_tag == '"'"''"'"')' "$wf"
    grep -qF 'ACTOR: ${{ github.triggering_actor }}' "$wf"
    grep -qF 'if [ "$ACTOR" != "$OWNER" ]' "$wf"
    grep -qF 'if [ "$GITHUB_REF" != "refs/heads/main" ]' "$wf"
    grep -qF 'args=(recover --tag "$TAG" --sha "$SHA")' "$wf"
    [ "$(grep -cE '^ +ref: main$' "$wf")" -eq 0 ]
    # alleen de jobs release en herstel mogen schrijven
    [ "$(grep -c '^      contents: write$' "$wf")" -eq 2 ]
}

@test "integratie-CIS: alleen op main en via de beschermde environment" {
    grep -qF "if: github.ref == 'refs/heads/main'" "$ROOT/.github/workflows/integration-cis.yml"
    grep -qF 'environment: ubuntu-pro' "$ROOT/.github/workflows/integration-cis.yml"
    # shellcheck disable=SC2016 # letterlijke workflowtekst
    grep -qF '"$GITHUB_REF" != "refs/heads/main"' "$ROOT/.github/workflows/integration-cis.yml"
}

@test "workflows: iedere checkout zonder bewaarde credentials" {
    local file count
    for file in "$ROOT"/.github/workflows/*.yml; do
        count="$(grep -c 'uses: actions/checkout@' "$file" || true)"
        [ "$(grep -c 'persist-credentials: false' "$file" || true)" -ge "$count" ]
    done
}

@test "workflows: minimale rechten, geen OIDC of attestaties, acties op een commit-SHA" {
    local dir="$ROOT/.github/workflows" file writes
    for file in "$dir"/*.yml; do
        grep -qE '^permissions:' "$file"
    done
    # Schrijfrechten (besluit M2.1): alleen contents: write in de jobs release en herstel.
    writes="$(grep -nE '(:[[:space:]]*write([[:space:]]|$)|write-all)' "$dir"/*.yml | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)"
    [ "$(printf '%s\n' "$writes" | grep -c .)" -eq 2 ]
    [ "$(awk '/^  [a-z][a-z-]*:$/ { job = $1 } /^      contents: write$/ { print job }' "$dir/release.yml" | tr '\n' ' ')" = "release: herstel: " ]
    # Geen OIDC en geen attestaties (besluit M4).
    run grep -nE 'id-token|attestations' "$dir"/*.yml
    [ "$status" -eq 1 ]
    # Iedere actie vastgepind op een volledige commit-SHA.
    run bash -c "grep -hE '^[[:space:]-]*uses:' '$dir'/*.yml | grep -vE 'uses: [^@[:space:]]+@[0-9a-f]{40}([[:space:]]|$)'"
    [ "$status" -eq 1 ]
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

# --- scripts/previous-release-tag.sh (vorige release-tag) -----------------------

# Hulpfuncties: lege repository, lege commit met bericht, script uitvoeren in de repository.
prev_repo() {
    git init -q -b main "$1"
}
prev_commit() {
    git -C "$1" commit -q --allow-empty -m "$2"
}
prev_run() {
    run bash -c 'cd "$1" && "$2" "$3"' _ "$1" "$ROOT/scripts/previous-release-tag.sh" "$2"
}

@test "vorige tag: tag op de root-commit geeft lege uitvoer (regressie v0.1.0)" {
    prev_repo "$WORK/r"
    prev_commit "$WORK/r" "feat: start"
    git -C "$WORK/r" tag -a -m "v0.1.0" v0.1.0
    prev_run "$WORK/r" v0.1.0
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "vorige tag: lichte tag op de root-commit geeft ook lege uitvoer" {
    prev_repo "$WORK/r"
    prev_commit "$WORK/r" "feat: start"
    git -C "$WORK/r" tag v0.1.0
    prev_run "$WORK/r" v0.1.0
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "vorige tag: normale voorgaande release-tag" {
    prev_repo "$WORK/r"
    prev_commit "$WORK/r" "feat: start"
    git -C "$WORK/r" tag -a -m "v0.1.0" v0.1.0
    prev_commit "$WORK/r" "feat: meer"
    git -C "$WORK/r" tag -a -m "v0.2.0" v0.2.0
    prev_run "$WORK/r" v0.2.0
    [ "$status" -eq 0 ]
    [ "$output" = "v0.1.0" ]
}

@test "vorige tag: geen eerdere release-tag in de historie geeft lege uitvoer" {
    prev_repo "$WORK/r"
    prev_commit "$WORK/r" "chore: start"
    git -C "$WORK/r" tag niet-een-release
    prev_commit "$WORK/r" "feat: eerste release"
    git -C "$WORK/r" tag v0.1.0
    prev_run "$WORK/r" v0.1.0
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "vorige tag: meerdere tags, hoogste volgens SemVer; prerelease telt niet" {
    prev_repo "$WORK/r"
    prev_commit "$WORK/r" "feat: a"
    git -C "$WORK/r" tag v0.2.0
    prev_commit "$WORK/r" "feat: b"
    git -C "$WORK/r" tag v0.10.0
    git -C "$WORK/r" tag v0.9.0
    git -C "$WORK/r" tag v0.11.0-rc.1
    prev_commit "$WORK/r" "feat: c"
    git -C "$WORK/r" tag v0.11.0
    prev_run "$WORK/r" v0.11.0
    [ "$status" -eq 0 ]
    [ "$output" = "v0.10.0" ]
}

@test "vorige tag: niet-bereikbare tags (zijtak, latere commits) tellen niet" {
    prev_repo "$WORK/r"
    prev_commit "$WORK/r" "feat: start"
    git -C "$WORK/r" tag v0.1.0
    git -C "$WORK/r" checkout -q -b zijtak
    prev_commit "$WORK/r" "feat: zijtak"
    git -C "$WORK/r" tag v0.9.0
    git -C "$WORK/r" checkout -q main
    prev_commit "$WORK/r" "feat: main"
    git -C "$WORK/r" tag v0.2.0
    prev_commit "$WORK/r" "feat: later"
    git -C "$WORK/r" tag v0.3.0
    prev_run "$WORK/r" v0.2.0
    [ "$status" -eq 0 ]
    [ "$output" = "v0.1.0" ]
}

@test "vorige tag: ontbrekende tag is een fout (fail closed)" {
    prev_repo "$WORK/r"
    prev_commit "$WORK/r" "feat: start"
    prev_run "$WORK/r" v9.9.9
    [ "$status" -ne 0 ]
    [[ "$output" == *"FOUT: tag 'v9.9.9' bestaat niet"* ]]
}

@test "vorige tag: tag die niet naar een commit wijst is een fout" {
    prev_repo "$WORK/r"
    prev_commit "$WORK/r" "feat: start"
    git -C "$WORK/r" tag v0.1.0 "$(git -C "$WORK/r" rev-parse 'HEAD^{tree}')"
    prev_run "$WORK/r" v0.1.0
    [ "$status" -ne 0 ]
    [[ "$output" == *"wijst niet naar een commit"* ]]
}

@test "vorige tag: buiten een Git-repository is een fout" {
    mkdir -p "$WORK/leeg"
    prev_run "$WORK/leeg" v0.1.0
    [ "$status" -ne 0 ]
}

@test "vorige tag: shallow clone is een fout, geen schijnbare root-commit" {
    prev_repo "$WORK/r"
    prev_commit "$WORK/r" "feat: start"
    git -C "$WORK/r" tag v0.1.0
    prev_commit "$WORK/r" "feat: meer"
    git -C "$WORK/r" tag v0.2.0
    git clone -q --depth 1 --branch v0.2.0 "file://$WORK/r" "$WORK/shallow" 2>/dev/null
    prev_run "$WORK/shallow" v0.2.0
    [ "$status" -ne 0 ]
    [[ "$output" == *"shallow clone"* ]]
}

@test "vorige tag: beschadigde repository (ontbrekend object) is een fout" {
    prev_repo "$WORK/r"
    prev_commit "$WORK/r" "feat: start"
    prev_commit "$WORK/r" "feat: meer"
    git -C "$WORK/r" tag v0.2.0
    local parent
    parent="$(git -C "$WORK/r" rev-parse HEAD^)"
    rm -f "$WORK/r/.git/objects/${parent:0:2}/${parent:2}"
    prev_run "$WORK/r" v0.2.0
    [ "$status" -ne 0 ]
}

@test "vorige tag: zonder argument gebruiksmelding en exitcode 2" {
    run "$ROOT/scripts/previous-release-tag.sh"
    [ "$status" -eq 2 ]
}

# shellcheck disable=SC2016 # letterlijke workflowtekst met $
@test "release-workflow: release- en herstel-job bepalen de vorige tag met hetzelfde script" {
    local wf="$ROOT/.github/workflows/release.yml"
    [ "$(grep -c 'scripts/previous-release-tag.sh' "$wf")" -eq 2 ]
    grep -qF 'previous="$(scripts/previous-release-tag.sh "$LAST_TAG")"' "$wf"
    grep -qF 'previous="$(scripts/previous-release-tag.sh "$TAG")"' "$wf"
    run grep -cE 'tag --merged "\$(LAST_TAG|TAG)\^"' "$wf"
    [ "$output" = 0 ]
}
