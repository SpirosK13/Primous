#!/usr/bin/env python3
"""Releasegate voor Primous (issue #4, besluiten B2 en B7).

Beslist of exact één commit (SHA) gepubliceerd mag worden. Het script haalt zelf
niets op: de workflow levert de gegevens van de GitHub API als bestanden aan,
zodat de beslisregels los te testen zijn.

Gebruik (vanuit de root van de repository, altijd met python3 -I):

    python3 -I scripts/check_release_gate.py \\
        --config .github/release-gate.json \\
        --sha SHA --main-sha SHA \\
        --check-runs CHECK_RUNS.json --statuses STATUS.json \\
        --changed-files LIJST

Regels:
- De SHA moet de actuele kop van main zijn.
- Iedere vereiste check (check run van GitHub Actions) of commitstatus moet op
  precies deze SHA geslaagd zijn ('success'). Bij meerdere runs met dezelfde
  naam telt de laatste.
- Voorwaardelijke eisen gelden als een gewijzigd bestand sinds de vorige
  release-tag onder een van de opgegeven paden valt (bijv. hardeningwijzigingen
  vereisen een echte CIS-integratietest).

Exitcodes:
    0  release toegestaan
    1  release geweigerd: een vereiste controle is mislukt (of ongeldige invoer)
    2  verkeerd gebruik
    3  nu geen release: SHA is niet (meer) de kop van main, of een vereiste
       controle ontbreekt nog of loopt nog
"""

import argparse
import json
import sys

GITHUB_ACTIONS_APP_ID = 15368
ALLOW, REFUSE, WAIT = 0, 1, 3


def load_json(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def validate_requirement(req):
    keys = set(req) - {"app_id"}
    if keys not in ({"check"}, {"status"}) or not isinstance(next(iter(req[k] for k in keys)), str):
        raise ValueError(f"ongeldige eis in de gateconfiguratie: {req!r}")


def load_config(path):
    config = load_json(path)
    required = config.get("required")
    if not isinstance(required, list) or not required:
        raise ValueError("de gateconfiguratie mist een niet-lege lijst 'required'")
    for req in required:
        validate_requirement(req)
    for cond in config.get("conditional", []):
        if not cond.get("paths") or not cond.get("required"):
            raise ValueError(f"voorwaardelijke eis zonder 'paths' of 'required': {cond!r}")
        for req in cond["required"]:
            validate_requirement(req)
    return config


def path_matches(changed, pattern):
    if pattern.endswith("/"):
        return changed.startswith(pattern)
    return changed == pattern


def latest_check_runs(data):
    runs = data.get("check_runs")
    if not isinstance(runs, list):
        raise ValueError("check-runs-invoer heeft geen lijst 'check_runs'")
    total = data.get("total_count", len(runs))
    if total > len(runs):
        raise ValueError(f"onvolledige check-runs-invoer ({len(runs)} van {total})")
    latest = {}
    for run in runs:
        key = (run.get("name"), (run.get("app") or {}).get("id"))
        if key not in latest or run.get("id", 0) > latest[key].get("id", 0):
            latest[key] = run
    return latest


def evaluate_requirement(req, checks, statuses):
    """Geeft (uitkomst, melding); uitkomst is 'ok', 'failed' of 'missing'."""
    if "check" in req:
        name = req["check"]
        app_id = req.get("app_id", GITHUB_ACTIONS_APP_ID)
        run = checks.get((name, app_id))
        if run is None:
            return "missing", f"check '{name}' ontbreekt op deze commit"
        if run.get("status") != "completed":
            return "missing", f"check '{name}' loopt nog ({run.get('status')})"
        if run.get("conclusion") != "success":
            return "failed", f"check '{name}' is niet geslaagd ({run.get('conclusion')})"
        return "ok", f"check '{name}' geslaagd"
    context = req["status"]
    state = statuses.get(context)
    if state is None:
        return "missing", f"status '{context}' ontbreekt op deze commit"
    if state == "pending":
        return "missing", f"status '{context}' loopt nog"
    if state != "success":
        return "failed", f"status '{context}' is niet geslaagd ({state})"
    return "ok", f"status '{context}' geslaagd"


def decide(config, sha, main_sha, check_runs, status, changed):
    messages = []
    if sha != main_sha:
        return WAIT, [f"commit {sha} is niet de actuele kop van main ({main_sha}); geen release vanaf een verouderde commit."]

    checks = latest_check_runs(check_runs)
    statuses = {s.get("context"): s.get("state") for s in status.get("statuses", [])}

    requirements = list(config["required"])
    for cond in config.get("conditional", []):
        hits = [f for f in changed if any(path_matches(f, p) for p in cond["paths"])]
        if hits:
            messages.append(f"voorwaardelijke eis actief: {cond.get('description', 'zonder beschrijving')} "
                            f"(gewijzigd: {', '.join(hits)})")
            requirements.extend(cond["required"])

    outcome = ALLOW
    for req in requirements:
        result, message = evaluate_requirement(req, checks, statuses)
        messages.append(("OK: " if result == "ok" else "ONTBREEKT: " if result == "missing" else "MISLUKT: ") + message)
        if result == "failed":
            outcome = REFUSE
        elif result == "missing" and outcome == ALLOW:
            outcome = WAIT
    return outcome, messages


def main(argv):
    parser = argparse.ArgumentParser(description="Releasegate voor Primous.")
    parser.add_argument("--config", required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--main-sha", required=True)
    parser.add_argument("--check-runs", required=True)
    parser.add_argument("--statuses", required=True)
    parser.add_argument("--changed-files", required=True)
    args = parser.parse_args(argv)

    try:
        config = load_config(args.config)
        check_runs = load_json(args.check_runs)
        status = load_json(args.statuses)
        with open(args.changed_files, encoding="utf-8") as handle:
            changed = [line.strip() for line in handle if line.strip()]
        outcome, messages = decide(config, args.sha, args.main_sha, check_runs, status, changed)
    except (OSError, ValueError, AttributeError, TypeError) as error:
        print(f"FOUT: {error}")
        return REFUSE

    for message in messages:
        print(message)
    print({ALLOW: "BESLUIT: release toegestaan.",
           REFUSE: "BESLUIT: release geweigerd.",
           WAIT: "BESLUIT: nu geen release."}[outcome])
    return outcome


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
