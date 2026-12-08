#!/usr/bin/env bats
# Unittests voor de Rulesets-controle (issue #5): scripts/check_rulesets.py.
#
# De tests gebruiken alleen fixtures (JSON in het formaat van de REST API); er is
# geen netwerk en er wordt niets aan GitHub gewijzigd.

bats_require_minimum_version 1.5.0

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    CHECK=(python3 -I "$ROOT/scripts/check_rulesets.py")
    DESIRED="$ROOT/.github/rulesets"
    FIX="$ROOT/tests/fixtures/rulesets"
    LIVE="$BATS_TEST_TMPDIR/live"
    mkdir -p "$LIVE"
    cp "$FIX/index.json" "$FIX/main.json" "$FIX/tags.json" "$LIVE/"
}

# Past een live fixture aan met een Python-expressie op het object 'd'.
mutate() {
    local file="$1" code="$2"
    python3 -I - "$LIVE/$file" "$code" <<'PY'
import json, sys
path, code = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as fh:
    d = json.load(fh)
exec(code)
with open(path, "w", encoding="utf-8") as fh:
    json.dump(d, fh)
PY
}

run_check() {
    run "${CHECK[@]}" check --desired "${1:-$DESIRED}" --index "$LIVE/index.json" \
        --live "$LIVE/main.json" --live "$LIVE/tags.json"
}

# --- gewenste toestand in de repository ---------------------------------------

@test "gewenste toestand: main vereist PR, squash, actuele branch en alle verplichte checks van GitHub Actions" {
    run python3 -I - "$DESIRED/main.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["bypass_actors"] == [], "geen bypass op main"
rules = {r["type"]: r.get("parameters", {}) for r in d["rules"]}
assert {"deletion", "non_fast_forward", "pull_request", "required_status_checks"} <= set(rules)
assert rules["pull_request"]["allowed_merge_methods"] == ["squash"]
assert rules["pull_request"]["required_approving_review_count"] == 0, "solo-maintainer"
checks = rules["required_status_checks"]
assert checks["strict_required_status_checks_policy"] is True
names = {c["context"] for c in checks["required_status_checks"]}
assert names == {"shellcheck", "shfmt", "bats", "integration", "commitlint", "docs", "release-policy"}, names
assert all(c.get("integration_id") == 15368 for c in checks["required_status_checks"])
PY
    [ "$status" -eq 0 ]
}

@test "gewenste toestand: tags beschermt v* zonder bypass en laat R6 (creation) open" {
    run python3 -I - "$DESIRED/tags.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["conditions"]["ref_name"]["include"] == ["refs/tags/v*"]
assert d["bypass_actors"] == [], "geen bypass op tags"
types = {r["type"] for r in d["rules"]}
assert {"deletion", "update", "non_fast_forward"} <= types
assert "creation" not in types, "creation is een open beslispunt (R6), niet zelf gekozen"
points = d["_primous"]["beslispunten"]
assert [(p["id"], p["regel"], p["status"]) for p in points] == [("R6", "creation", "open")]
PY
    [ "$status" -eq 0 ]
}

# --- positieve scenario's ------------------------------------------------------

@test "conforme live Rulesets: geen afwijking, wel het open beslispunt R6 (exitcode 3)" {
    run_check
    [ "$status" -eq 3 ]
    [[ "$output" != *"AFWIJKING"* ]]
    [[ "$output" == *"BESLISPUNT R6 (regel 'creation', live afwezig)"* ]]
    [[ "$output" == *"RESULTAAT: conform de vastgelegde regels, maar 1 open beslispunt(en)"* ]]
}

@test "volgorde van checks, merge-methoden en refpatronen telt niet" {
    mutate main.json 'r = [x for x in d["rules"] if x["type"] == "required_status_checks"][0]
r["parameters"]["required_status_checks"].reverse()
d["rules"].reverse()'
    run_check
    [ "$status" -eq 3 ]
    [[ "$output" != *"AFWIJKING"* ]]
}

@test "creation live aanwezig zonder bypass: beslispunt blijft gemeld, geen afwijking" {
    mutate tags.json 'd["rules"].append({"type": "creation"})'
    run_check
    [ "$status" -eq 3 ]
    [[ "$output" == *"BESLISPUNT R6 (regel 'creation', live aanwezig)"* ]]
}

@test "zonder open beslispunten en conform: exitcode 0" {
    local want="$BATS_TEST_TMPDIR/desired"
    mkdir -p "$want"
    cp "$DESIRED/main.json" "$want/"
    python3 -I - "$DESIRED/tags.json" "$want/tags.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["_primous"]["beslispunten"] = []
d["rules"].append({"type": "creation"})
json.dump(d, open(sys.argv[2], "w"))
PY
    mutate tags.json 'd["rules"].append({"type": "creation"})'
    run_check "$want"
    [ "$status" -eq 0 ]
    [[ "$output" == *"RESULTAAT: conform"* ]]
}

# --- negatieve scenario's: afwijkingen ----------------------------------------

@test "afwijking: bypass-actor op tags (bijv. GitHub Actions-integratie)" {
    mutate tags.json 'd["bypass_actors"] = [{"actor_id": 15368, "actor_type": "Integration", "bypass_mode": "always"}]'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"ruleset 'tags': onverwachte bypass-actor"*'"Integration"'* ]]
}

@test "afwijking: bypass voor repository-admins op main" {
    mutate main.json 'd["bypass_actors"] = [{"actor_id": 5, "actor_type": "RepositoryRole", "bypass_mode": "always"}]'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"ruleset 'main': onverwachte bypass-actor"* ]]
}

@test "afwijking: verwijderbescherming van main ontbreekt" {
    mutate main.json 'd["rules"] = [r for r in d["rules"] if r["type"] != "deletion"]'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"AFWIJKING: ruleset 'main': regel 'deletion' ontbreekt"* ]]
}

@test "afwijking: tagwijziging (update) niet meer beschermd" {
    mutate tags.json 'd["rules"] = [r for r in d["rules"] if r["type"] != "update"]'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"ruleset 'tags': regel 'update' ontbreekt"* ]]
}

@test "afwijking: verplichte check release-policy ontbreekt" {
    mutate main.json 'r = [x for x in d["rules"] if x["type"] == "required_status_checks"][0]
r["parameters"]["required_status_checks"] = [c for c in r["parameters"]["required_status_checks"] if c["context"] != "release-policy"]'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"parameter 'required_status_checks' wijkt af; ontbreekt: {\"context\": \"release-policy\""* ]]
}

@test "afwijking: verplichte check zonder vaste bron (integration_id)" {
    mutate main.json 'r = [x for x in d["rules"] if x["type"] == "required_status_checks"][0]
r["parameters"]["required_status_checks"][0].pop("integration_id")'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"onverwacht: {\"context\": \"shellcheck\"}"* ]]
}

@test "afwijking: niet-strikte checks (verouderde branch kan worden gemerged)" {
    mutate main.json 'r = [x for x in d["rules"] if x["type"] == "required_status_checks"][0]
r["parameters"]["strict_required_status_checks_policy"] = False'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"parameter 'strict_required_status_checks_policy' wijkt af (verwacht true, live false)"* ]]
}

@test "afwijking: extra merge-methode naast squash" {
    mutate main.json 'r = [x for x in d["rules"] if x["type"] == "pull_request"][0]
r["parameters"]["allowed_merge_methods"].append("merge")'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"parameter 'allowed_merge_methods' wijkt af"* ]]
}

@test "afwijking: verplichte goedkeuring door een tweede persoon (niet gekozen)" {
    mutate main.json 'r = [x for x in d["rules"] if x["type"] == "pull_request"][0]
r["parameters"]["required_approving_review_count"] = 1'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"required_approving_review_count' wijkt af (verwacht 0, live 1)"* ]]
}

@test "afwijking: onbekende nieuwe parameter wordt gemeld" {
    mutate main.json 'r = [x for x in d["rules"] if x["type"] == "pull_request"][0]
r["parameters"]["nieuwe_optie"] = True'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"onverwachte parameter 'nieuwe_optie' = true"* ]]
}

@test "afwijking: ruleset alleen in evaluatiemodus" {
    mutate tags.json 'd["enforcement"] = "evaluate"'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"ruleset 'tags': enforcement is 'evaluate', verwacht 'active'"* ]]
}

@test "afwijking: tagpatroon gewijzigd" {
    mutate tags.json 'd["conditions"]["ref_name"]["include"] = ["refs/tags/release-*"]'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"ruleset 'tags': conditions wijken af"* ]]
}

@test "afwijking: onverwachte extra ruleset" {
    mutate index.json 'd.append({"id": 1, "name": "extra"})'
    printf '{"id": 1, "name": "extra", "target": "branch", "enforcement": "active", "conditions": {}, "bypass_actors": [], "rules": []}\n' >"$LIVE/extra.json"
    run "${CHECK[@]}" check --desired "$DESIRED" --index "$LIVE/index.json" \
        --live "$LIVE/main.json" --live "$LIVE/tags.json" --live "$LIVE/extra.json"
    [ "$status" -eq 1 ]
    [[ "$output" == *"onverwachte ruleset 'extra'"* ]]
}

@test "afwijking: ruleset in de index maar niet als detail aangeleverd" {
    run "${CHECK[@]}" check --desired "$DESIRED" --index "$LIVE/index.json" --live "$LIVE/main.json"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ruleset 'tags' (id 28834459) staat in de index maar is niet als detail aangeleverd"* ]]
    [[ "$output" == *"ruleset 'tags' ontbreekt"* ]]
}

@test "afwijking: onbekend veld in de live gegevens" {
    mutate main.json 'd["nieuw_veld"] = 1'
    run_check
    [ "$status" -eq 1 ]
    [[ "$output" == *"onbekend veld 'nieuw_veld'"* ]]
}

@test "huidige live toestand (2026-12-08): checks zonder vaste bron en zonder release-policy" {
    local snap="$FIX/live-2026-12-08"
    run "${CHECK[@]}" check --desired "$DESIRED" --index "$snap/index.json" \
        --live "$snap/main.json" --live "$snap/tags.json"
    [ "$status" -eq 1 ]
    [[ "$output" == *"\"context\": \"release-policy\", \"integration_id\": 15368"* ]]
    [[ "$output" == *"BESLISPUNT R6 (regel 'creation', live afwezig)"* ]]
    [[ "$output" == *"RESULTAAT: 1 afwijking(en)"* ]]
}

# --- ongeldige invoer (fail closed) -------------------------------------------

@test "ongeldig: bypass_actors ontbreekt (onvoldoende leesrechten) wordt nooit als 'geen bypass' gelezen" {
    mutate tags.json 'd.pop("bypass_actors")'
    run_check
    [ "$status" -eq 2 ]
    [[ "$output" == *"veld 'bypass_actors' ontbreekt"* ]]
}

@test "ongeldig: regels ontbreken (lijst-endpoint in plaats van detail)" {
    run "${CHECK[@]}" check --desired "$DESIRED" --index "$LIVE/index.json" --live "$LIVE/index.json"
    [ "$status" -eq 2 ]
    [[ "$output" == *"ontbreekt"* ]]
}

@test "ongeldig: detail dat niet in de index staat" {
    mutate index.json 'd.pop()'
    run_check
    [ "$status" -eq 2 ]
    [[ "$output" == *"staat niet in de index"* ]]
}

@test "ongeldig: dubbele sleutel in JSON" {
    printf '{"id": 1, "id": 2}\n' >"$LIVE/tags.json"
    run_check
    [ "$status" -eq 2 ]
    [[ "$output" == *"dubbele sleutel 'id'"* ]]
}

@test "ongeldig: NaN in JSON" {
    printf '{"id": NaN}\n' >"$LIVE/tags.json"
    run_check
    [ "$status" -eq 2 ]
    [[ "$output" == *"ongeldige JSON-waarde NaN"* ]]
}

@test "ongeldig: beslispunt voor een regel die ook in de gewenste regels staat" {
    local want="$BATS_TEST_TMPDIR/desired"
    mkdir -p "$want"
    python3 -I - "$DESIRED/tags.json" "$want/tags.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["rules"].append({"type": "creation"})
json.dump(d, open(sys.argv[2], "w"))
PY
    run_check "$want"
    [ "$status" -eq 2 ]
    [[ "$output" == *"staat zowel in de regels als in beslispunt R6"* ]]
}

@test "ongeldig: beslispunt met status 'besloten' hoort in de regels" {
    local want="$BATS_TEST_TMPDIR/desired"
    mkdir -p "$want"
    python3 -I - "$DESIRED/tags.json" "$want/tags.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["_primous"]["beslispunten"][0]["status"] = "besloten"
json.dump(d, open(sys.argv[2], "w"))
PY
    run_check "$want"
    [ "$status" -eq 2 ]
}

@test "ongeldig: lege map met gewenste rulesets" {
    mkdir -p "$BATS_TEST_TMPDIR/leeg"
    run_check "$BATS_TEST_TMPDIR/leeg"
    [ "$status" -eq 2 ]
}

@test "verkeerd gebruik: --index ontbreekt" {
    run "${CHECK[@]}" check --desired "$DESIRED" --live "$LIVE/main.json"
    [ "$status" -eq 2 ]
}

# --- payload voor handmatige toepassing ---------------------------------------

@test "payload: zonder _primous, alleen API-velden, met melding over open beslispunten" {
    run --separate-stderr "${CHECK[@]}" payload "$DESIRED/tags.json"
    [ "$status" -eq 0 ]
    [[ "$stderr" == *"open beslispunten"* ]]
    python3 -I -c 'import json, sys
d = json.loads(sys.argv[1])
assert set(d) == {"name", "target", "enforcement", "conditions", "bypass_actors", "rules"}, d
assert d["bypass_actors"] == []' "$output"
}

@test "payload: main zonder melding" {
    run --separate-stderr "${CHECK[@]}" payload "$DESIRED/main.json"
    [ "$status" -eq 0 ]
    [ -z "$stderr" ]
    [[ "$output" != *"_primous"* ]]
}

@test "het script is alleen-lezen: geen netwerk- of subprocesmodules" {
    run grep -n -E '^(import|from) (urllib|http|socket|subprocess|ssl)' "$ROOT/scripts/check_rulesets.py"
    [ "$status" -eq 1 ]
}

# --- breedte van tagcreatierechten (R6) ----------------------------------------

@test "alleen de jobs release en herstel van de workflow Release krijgen schrijfrechten" {
    # Zonder tagcreatiebeperking kan iedere job met contents: write een v*-tag maken;
    # dit houdt die groep zo klein mogelijk (zie docs/research/release-tagbescherming.md).
    run grep -rn -E '(:[[:space:]]*write([[:space:]]|$)|write-all)' "$ROOT/.github/workflows"
    [ "$status" -eq 0 ]
    local lines
    lines="$(printf '%s\n' "$output" | grep -v -E '^[^:]+:[0-9]+:[[:space:]]*#')"
    [ "$(printf '%s\n' "$lines" | grep -c .)" -eq 2 ]
    [ "$(printf '%s\n' "$lines" | grep -c '/release.yml:[0-9]*:      contents: write$')" -eq 2 ]
}
