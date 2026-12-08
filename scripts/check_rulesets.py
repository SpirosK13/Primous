#!/usr/bin/env python3
"""Controle van de GitHub Rulesets tegen de gewenste toestand (issue #5).

De gewenste toestand staat als code in `.github/rulesets/*.json`, in het
exportformaat van de REST API. Dit script vergelijkt die met de live Rulesets en
rapporteert iedere afwijking. Het is alleen-lezen: het haalt zelf niets op, gebruikt
geen netwerk en geen credentials, en wijzigt niets. De maintainer levert de JSON van
de API aan als bestanden (zie CONTRIBUTING.md, sectie GitHub-instellingen).

Gebruik (vanuit de root van de repository, altijd met python3 -I):

    python3 -I scripts/check_rulesets.py check --desired .github/rulesets \\
        --index LIJST.json --live RULESET.json [--live RULESET.json ...]
    python3 -I scripts/check_rulesets.py payload .github/rulesets/main.json

check
    --index is de uitvoer van `GET /repos/EIGENAAR/REPO/rulesets` (lijst zonder
    regels); --live is de uitvoer van `GET /repos/EIGENAAR/REPO/rulesets/ID` (één
    ruleset of een lijst daarvan). Ieder id in de index moet als detail zijn
    aangeleverd en omgekeerd. Vergeleken worden naam, target, enforcement,
    conditions, bypass_actors en regels (inclusief alle parameters). Ontbrekende,
    extra of afwijkende regels, extra bypass-actoren, extra of ontbrekende Rulesets
    en onbekende velden zijn afwijkingen. Ontbreekt `bypass_actors` in de live
    gegevens (bijvoorbeeld omdat de lezer onvoldoende rechten had), dan is de
    invoer ongeldig: het script neemt nooit aan dat er geen bypass is.

    Beslispunten: `_primous.beslispunten` in een gewenst bestand noemt regels
    waarover de maintainer nog moet beslissen (status "open"). Voor zo'n regel is
    aanwezigheid of afwezigheid in de live Ruleset geen afwijking, maar het
    beslispunt wordt altijd gemeld en de uitkomst is niet "conform".

payload
    Schrijft het gewenste bestand zonder `_primous` naar stdout, als invoer voor
    `gh api --method PUT repos/EIGENAAR/REPO/rulesets/ID --input -` (handmatig door
    de maintainer; dit script stuurt zelf niets).

Exitcodes:
    0  conform, geen open beslispunten
    1  afwijkingen gevonden
    2  verkeerd gebruik of ongeldige invoer
    3  conform, maar er zijn open beslispunten
"""

import argparse
import json
import os
import sys

CONFORM, DRIFT, INVALID, OPEN = 0, 1, 2, 3

# Velden die GitHub zelf toevoegt en die niets zeggen over de bescherming.
SERVER_FIELDS = {
    "id", "node_id", "source", "source_type", "created_at", "updated_at",
    "_links", "current_user_can_bypass",
}
COMPARED_FIELDS = ("name", "target", "enforcement", "conditions", "bypass_actors", "rules")
DESIRED_FIELDS = set(COMPARED_FIELDS) | {"_primous"}
BESLISPUNT_FIELDS = {"id", "regel", "status", "omschrijving"}
BESLISPUNT_STATUS = {"open"}

# Lijsten waarvan de volgorde voor GitHub geen betekenis heeft.
UNORDERED_LISTS = {
    "include", "exclude", "allowed_merge_methods", "required_status_checks",
    "required_reviewers", "required_deployment_environments", "workflows",
    "code_scanning_tools", "restricted_file_extensions", "restricted_file_paths",
}


class InvalidInput(Exception):
    pass


def _reject_constant(value):
    raise InvalidInput(f"ongeldige JSON-waarde {value}")


def _no_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise InvalidInput(f"dubbele sleutel '{key}'")
        result[key] = value
    return result


def load_json(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle, object_pairs_hook=_no_duplicates, parse_constant=_reject_constant)
    except OSError as exc:
        raise InvalidInput(f"{path}: kan niet worden gelezen ({exc.strerror})") from exc
    except json.JSONDecodeError as exc:
        raise InvalidInput(f"{path}: geen geldige JSON ({exc.msg}, regel {exc.lineno})") from exc
    except InvalidInput as exc:
        raise InvalidInput(f"{path}: {exc}") from exc


def canonical(value, key=None):
    """Normaliseert een JSON-waarde; lijsten zonder betekenisvolle volgorde worden gesorteerd."""
    if isinstance(value, dict):
        return {k: canonical(v, k) for k, v in sorted(value.items())}
    if isinstance(value, list):
        items = [canonical(v) for v in value]
        if key in UNORDERED_LISTS:
            items.sort(key=lambda item: json.dumps(item, sort_keys=True))
        return items
    return value


def dump(value):
    return json.dumps(value, sort_keys=True, ensure_ascii=False)


def validate_ruleset_shape(data, where):
    if not isinstance(data, dict):
        raise InvalidInput(f"{where}: een ruleset moet een JSON-object zijn")
    for field in ("name", "target", "enforcement"):
        if not isinstance(data.get(field), str) or not data[field]:
            raise InvalidInput(f"{where}: veld '{field}' ontbreekt of is leeg")
    for field in ("conditions", "bypass_actors", "rules"):
        if field not in data:
            raise InvalidInput(
                f"{where}: veld '{field}' ontbreekt; lever de volledige ruleset van het detail-endpoint, "
                "gelezen met voldoende rechten (er wordt nooit aangenomen dat er geen bypass is)"
            )
    if not isinstance(data["conditions"], dict):
        raise InvalidInput(f"{where}: 'conditions' moet een object zijn")
    if not isinstance(data["bypass_actors"], list):
        raise InvalidInput(f"{where}: 'bypass_actors' moet een lijst zijn")
    if not isinstance(data["rules"], list):
        raise InvalidInput(f"{where}: 'rules' moet een lijst zijn")
    for rule in data["rules"]:
        if not isinstance(rule, dict) or not isinstance(rule.get("type"), str) or not rule["type"]:
            raise InvalidInput(f"{where}: iedere regel moet een object met een 'type' zijn")
        if set(rule) - {"type", "parameters"}:
            raise InvalidInput(f"{where}: regel '{rule['type']}' heeft onbekende velden")


def load_desired(directory):
    try:
        names = sorted(n for n in os.listdir(directory) if n.endswith(".json"))
    except OSError as exc:
        raise InvalidInput(f"{directory}: kan niet worden gelezen ({exc.strerror})") from exc
    if not names:
        raise InvalidInput(f"{directory}: geen gewenste rulesets (*.json) gevonden")
    desired = {}
    for name in names:
        path = os.path.join(directory, name)
        data = load_json(path)
        validate_desired(data, path)
        if data["name"] in desired:
            raise InvalidInput(f"{path}: ruleset '{data['name']}' is dubbel gedefinieerd")
        desired[data["name"]] = data
    return desired


def validate_desired(data, where):
    validate_ruleset_shape(data, where)
    unknown = set(data) - DESIRED_FIELDS
    if unknown:
        raise InvalidInput(f"{where}: onbekende velden {sorted(unknown)}")
    meta = data.get("_primous", {})
    if not isinstance(meta, dict) or set(meta) - {"beschrijving", "beslispunten"}:
        raise InvalidInput(f"{where}: '_primous' mag alleen 'beschrijving' en 'beslispunten' bevatten")
    points = meta.get("beslispunten", [])
    if not isinstance(points, list):
        raise InvalidInput(f"{where}: 'beslispunten' moet een lijst zijn")
    types = [rule["type"] for rule in data["rules"]]
    seen = set()
    for point in points:
        if not isinstance(point, dict) or set(point) != BESLISPUNT_FIELDS \
                or not all(isinstance(point[k], str) and point[k] for k in BESLISPUNT_FIELDS):
            raise InvalidInput(f"{where}: beslispunt vereist precies {sorted(BESLISPUNT_FIELDS)}")
        if point["status"] not in BESLISPUNT_STATUS:
            raise InvalidInput(
                f"{where}: beslispunt {point['id']} heeft status '{point['status']}'; een genomen besluit "
                "hoort in de regels zelf te staan, niet als beslispunt"
            )
        if point["regel"] in types:
            raise InvalidInput(
                f"{where}: regel '{point['regel']}' staat zowel in de regels als in beslispunt {point['id']}"
            )
        if point["regel"] in seen:
            raise InvalidInput(f"{where}: regel '{point['regel']}' staat in meer dan één beslispunt")
        seen.add(point["regel"])


def load_live(paths):
    live = {}
    for path in paths:
        data = load_json(path)
        items = data if isinstance(data, list) else [data]
        for item in items:
            validate_ruleset_shape(item, path)
            if not isinstance(item.get("id"), int):
                raise InvalidInput(f"{path}: live ruleset '{item['name']}' heeft geen numeriek 'id'")
            if item["id"] in live:
                raise InvalidInput(f"{path}: ruleset-id {item['id']} is dubbel aangeleverd")
            live[item["id"]] = item
    return live


def load_index(path):
    data = load_json(path)
    if not isinstance(data, list):
        raise InvalidInput(f"{path}: de index moet de lijst van GET /repos/EIGENAAR/REPO/rulesets zijn")
    index = {}
    for item in data:
        if not isinstance(item, dict) or not isinstance(item.get("id"), int) or not isinstance(item.get("name"), str):
            raise InvalidInput(f"{path}: ieder item in de index heeft een numeriek 'id' en een 'name'")
        if item["id"] in index:
            raise InvalidInput(f"{path}: ruleset-id {item['id']} staat dubbel in de index")
        index[item["id"]] = item["name"]
    return index


def rules_by_type(rules):
    grouped = {}
    for rule in rules:
        grouped.setdefault(rule["type"], []).append(canonical(rule))
    return grouped


def compare_parameters(prefix, want, got, findings):
    want_params = want.get("parameters", {})
    got_params = got.get("parameters", {})
    for key in sorted(set(want_params) | set(got_params)):
        if key not in got_params:
            findings.append(f"{prefix}: parameter '{key}' ontbreekt (verwacht {dump(want_params[key])})")
        elif key not in want_params:
            findings.append(f"{prefix}: onverwachte parameter '{key}' = {dump(got_params[key])}")
        elif want_params[key] != got_params[key]:
            if isinstance(want_params[key], list) and isinstance(got_params[key], list):
                missing = [dump(v) for v in want_params[key] if v not in got_params[key]]
                extra = [dump(v) for v in got_params[key] if v not in want_params[key]]
                findings.append(
                    f"{prefix}: parameter '{key}' wijkt af; ontbreekt: {', '.join(missing) or '-'}; "
                    f"onverwacht: {', '.join(extra) or '-'}"
                )
            else:
                findings.append(
                    f"{prefix}: parameter '{key}' wijkt af (verwacht {dump(want_params[key])}, "
                    f"live {dump(got_params[key])})"
                )


def compare_ruleset(want, got):
    """Geeft (afwijkingen, beslispuntmeldingen) voor één ruleset."""
    name = want["name"]
    findings = []
    unknown = set(got) - SERVER_FIELDS - set(COMPARED_FIELDS)
    for field in sorted(unknown):
        findings.append(f"ruleset '{name}': onbekend veld '{field}' in de live gegevens = {dump(got[field])}")
    for field in ("target", "enforcement"):
        if want[field] != got[field]:
            findings.append(f"ruleset '{name}': {field} is '{got[field]}', verwacht '{want[field]}'")
    if canonical(want["conditions"]) != canonical(got["conditions"]):
        findings.append(
            f"ruleset '{name}': conditions wijken af (verwacht {dump(canonical(want['conditions']))}, "
            f"live {dump(canonical(got['conditions']))})"
        )
    want_bypass = sorted(dump(canonical(a)) for a in want["bypass_actors"])
    got_bypass = sorted(dump(canonical(a)) for a in got["bypass_actors"])
    for actor in got_bypass:
        if actor not in want_bypass:
            findings.append(f"ruleset '{name}': onverwachte bypass-actor {actor}")
    for actor in want_bypass:
        if actor not in got_bypass:
            findings.append(f"ruleset '{name}': bypass-actor ontbreekt {actor}")

    open_points = {p["regel"]: p for p in want.get("_primous", {}).get("beslispunten", [])}
    want_rules = rules_by_type(want["rules"])
    got_rules = rules_by_type(got["rules"])
    notes = []
    for rule_type in sorted(set(want_rules) | set(got_rules)):
        prefix = f"ruleset '{name}': regel '{rule_type}'"
        if rule_type in open_points:
            point = open_points[rule_type]
            state = "aanwezig" if rule_type in got_rules else "afwezig"
            notes.append(f"ruleset '{name}': BESLISPUNT {point['id']} (regel '{rule_type}', live {state}): "
                         f"{point['omschrijving']}")
            continue
        wanted = want_rules.get(rule_type, [])
        present = got_rules.get(rule_type, [])
        if not present:
            findings.append(f"{prefix} ontbreekt")
        elif not wanted:
            findings.append(f"{prefix} is onverwacht aanwezig: {dump(present)}")
        elif len(wanted) == 1 and len(present) == 1:
            compare_parameters(prefix, wanted[0], present[0], findings)
        elif sorted(map(dump, wanted)) != sorted(map(dump, present)):
            findings.append(f"{prefix} wijkt af (verwacht {dump(wanted)}, live {dump(present)})")
    # Open beslispunten waarvan de regel ook live ontbreekt, zijn hierboven niet langsgekomen.
    for rule_type in sorted(open_points):
        if rule_type not in got_rules:
            point = open_points[rule_type]
            notes.append(f"ruleset '{name}': BESLISPUNT {point['id']} (regel '{rule_type}', live afwezig): "
                         f"{point['omschrijving']}")
    return findings, notes


def cmd_check(args):
    desired = load_desired(args.desired)
    live = load_live(args.live)
    index = load_index(args.index)
    findings = []
    notes = []

    for ruleset_id, name in sorted(index.items()):
        if ruleset_id not in live:
            findings.append(f"ruleset '{name}' (id {ruleset_id}) staat in de index maar is niet als detail aangeleverd")
    for ruleset_id, item in sorted(live.items()):
        if ruleset_id not in index:
            raise InvalidInput(f"ruleset-id {ruleset_id} ('{item['name']}') is aangeleverd maar staat niet in de index")
        if index[ruleset_id] != item["name"]:
            raise InvalidInput(f"ruleset-id {ruleset_id}: naam in index '{index[ruleset_id]}' wijkt af van detail '{item['name']}'")

    live_by_name = {}
    for item in live.values():
        live_by_name.setdefault(item["name"], []).append(item)
    for name, want in sorted(desired.items()):
        matches = live_by_name.get(name, [])
        if not matches:
            findings.append(f"ruleset '{name}' ontbreekt")
            continue
        if len(matches) > 1:
            findings.append(f"ruleset '{name}' bestaat {len(matches)} keer")
            continue
        more, open_notes = compare_ruleset(want, matches[0])
        findings.extend(more)
        notes.extend(open_notes)
    for name in sorted(set(live_by_name) - set(desired)):
        findings.append(f"onverwachte ruleset '{name}' (niet vastgelegd in {args.desired})")

    for line in findings:
        print(f"AFWIJKING: {line}")
    for line in notes:
        print(line)
    if findings:
        print(f"RESULTAAT: {len(findings)} afwijking(en) van de gewenste toestand")
        return DRIFT
    if notes:
        print(f"RESULTAAT: conform de vastgelegde regels, maar {len(notes)} open beslispunt(en)")
        return OPEN
    print("RESULTAAT: conform")
    return CONFORM


def cmd_payload(args):
    data = load_json(args.file)
    validate_desired(data, args.file)
    if data.get("_primous", {}).get("beslispunten"):
        print(
            f"Let op: {args.file} bevat open beslispunten; de payload legt alleen de besloten regels vast.",
            file=sys.stderr,
        )
    payload = {field: data[field] for field in COMPARED_FIELDS}
    json.dump(payload, sys.stdout, indent=2, ensure_ascii=False)
    sys.stdout.write("\n")
    return CONFORM


def main(argv=None):
    parser = argparse.ArgumentParser(description="Vergelijk GitHub Rulesets met de gewenste toestand (alleen-lezen).")
    sub = parser.add_subparsers(dest="command", required=True)
    check = sub.add_parser("check", help="vergelijk live Rulesets met .github/rulesets")
    check.add_argument("--desired", required=True, help="map met gewenste rulesets (*.json)")
    check.add_argument("--index", required=True, help="uitvoer van GET /repos/EIGENAAR/REPO/rulesets")
    check.add_argument("--live", required=True, action="append", help="uitvoer van GET .../rulesets/ID")
    payload = sub.add_parser("payload", help="gewenste ruleset zonder _primous, voor handmatige toepassing")
    payload.add_argument("file")
    args = parser.parse_args(argv)
    try:
        if args.command == "check":
            return cmd_check(args)
        return cmd_payload(args)
    except InvalidInput as exc:
        print(f"ONGELDIGE INVOER: {exc}", file=sys.stderr)
        return INVALID


if __name__ == "__main__":
    sys.exit(main())
