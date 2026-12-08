#!/usr/bin/env python3
"""Releasegate voor Primous (issue #4, besluiten B2 en B7).

Beslist of exact één commit (SHA) gepubliceerd mag worden. Het script haalt zelf
niets op: de workflow levert de gegevens van Git en de GitHub API als bestanden
aan, zodat de beslisregels los te testen zijn.

Gebruik (vanuit de root van de repository, altijd met python3 -I):

    python3 -I scripts/check_release_gate.py last-tag --tags TAGS.txt
    python3 -I scripts/check_release_gate.py decide \\
        --config .github/release-gate.json --repository EIGENAAR/REPO \\
        --sha SHA --main-sha SHA \\
        --check-runs CHECK_RUNS.json --workflow-runs WORKFLOW_RUNS.json \\
        --statuses STATUSES.json --changed-files LIJST
    python3 -I scripts/check_release_gate.py decide --historical \
        --config CONFIG.json --repository EIGENAAR/REPO --sha SHA ... (zonder --main-sha)

last-tag
    Kiest de vorige release-tag uit de tags die in de commit zijn opgenomen
    (`git tag --merged SHA`): de hoogste `vMAJOR.MINOR.PATCH` volgens Semantic
    Versioning, zonder prerelease of build-metadata. semantic-release kiest zijn
    vorige release op dezelfde manier; de releaseplugin weigert de release als de
    twee toch verschillen (fail closed). Geen geldige tag: lege uitvoer.

decide
    - De SHA moet de actuele kop van main zijn.
    - Iedere vereiste check moet precies op die SHA geslaagd zijn ('success') en
      aantoonbaar afkomstig zijn uit de verwachte workflow van deze repository:
      check run van de GitHub Actions-app, gekoppeld (check suite) aan een
      workflow-run met het verwachte workflowbestand, een toegestane gebeurtenis,
      branch main, deze repository en exact deze SHA. Gelijknamige checks met een
      andere herkomst tellen niet. Bij meerdere geldige runs telt de laatste.
    - Commitstatussen tellen alleen als ze zijn gezet door de in de configuratie
      opgegeven afzender (creator). Bij meerdere telt de laatste van die afzender.
    - Voorwaardelijke eisen gelden als een gewijzigd bestand sinds de vorige
      release-tag onder een van de opgegeven paden valt (bijv. hardeningwijzigingen
      vereisen een echte CIS-integratietest).
    - Met --historical wordt een al getagde commit getoetst (herstel van een
      onvolledige release, release/recover.mjs): dezelfde eisen, maar zonder de
      kopcontrole, omdat main na de tag verder kan zijn gegaan. De aanroeper levert
      de configuratie uit de getagde commit en de wijzigingen sinds de vorige tag.

Exitcodes:
    0  release toegestaan
    1  release geweigerd: een vereiste controle is mislukt (of ongeldige invoer)
    2  verkeerd gebruik
    3  nu geen release: SHA is niet (meer) de kop van main, of een vereiste
       controle ontbreekt nog of loopt nog
"""

import argparse
import json
import re
import sys

GITHUB_ACTIONS_APP_ID = 15368
ALLOW, REFUSE, WAIT = 0, 1, 3
RELEASE_TAG_RE = re.compile(r"^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
SHA_RE = re.compile(r"^[0-9a-f]{40}$")


def load_json(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


# --- last-tag ------------------------------------------------------------------


def last_release_tag(tags):
    best = None
    for tag in tags:
        match = RELEASE_TAG_RE.match(tag.strip())
        if match:
            key = tuple(int(part) for part in match.groups())
            if best is None or key > best[0]:
                best = (key, tag.strip())
    return best[1] if best else ""


def cmd_last_tag(tags_file):
    with open(tags_file, encoding="utf-8") as handle:
        print(last_release_tag(handle.read().splitlines()))
    return 0


# --- decide --------------------------------------------------------------------


def validate_check(req):
    if set(req) - {"name", "workflow", "events"} or not isinstance(req.get("name"), str) \
            or not isinstance(req.get("workflow"), str) or not req["workflow"].startswith(".github/workflows/") \
            or not isinstance(req.get("events"), list) or not req["events"] \
            or not all(isinstance(e, str) for e in req["events"]):
        raise ValueError(f"ongeldige check-eis (vereist: name, workflow, events): {req!r}")


def validate_status(req):
    if set(req) != {"context", "creator"} or not all(isinstance(req[k], str) and req[k] for k in req):
        raise ValueError(f"ongeldige status-eis (vereist: context en creator): {req!r}")


def load_config(path):
    config = load_json(path)
    if set(config) - {"checks", "statuses", "conditional"}:
        raise ValueError("onbekende sleutel in de gateconfiguratie")
    if not isinstance(config.get("checks"), list) or not config["checks"]:
        raise ValueError("de gateconfiguratie mist een niet-lege lijst 'checks'")
    for req in config["checks"]:
        validate_check(req)
    for req in config.get("statuses", []):
        validate_status(req)
    for cond in config.get("conditional", []):
        if not cond.get("paths") or not (cond.get("checks") or cond.get("statuses")):
            raise ValueError(f"voorwaardelijke eis zonder 'paths' of eisen: {cond!r}")
        for req in cond.get("checks", []):
            validate_check(req)
        for req in cond.get("statuses", []):
            validate_status(req)
    return config


def path_matches(changed, pattern):
    if pattern.endswith("/"):
        return changed.startswith(pattern)
    return changed == pattern


def complete_list(data, key):
    items = data.get(key)
    if not isinstance(items, list):
        raise ValueError(f"invoer heeft geen lijst '{key}'")
    total = data.get("total_count", len(items))
    if total > len(items):
        raise ValueError(f"onvolledige invoer voor '{key}' ({len(items)} van {total})")
    return items


class Evidence:
    def __init__(self, repository, sha, check_runs, workflow_runs, statuses):
        self.repository = repository
        self.sha = sha
        self.check_runs = complete_list(check_runs, "check_runs")
        runs = complete_list(workflow_runs, "workflow_runs")
        self.runs_by_suite = {run.get("check_suite_id"): run for run in runs}
        if not isinstance(statuses, list):
            raise ValueError("statusinvoer moet een lijst zijn")
        if len(statuses) >= 100:
            raise ValueError("mogelijk onvolledige statusinvoer (100 of meer statussen)")
        self.statuses = statuses

    def provenance_problem(self, check_run, req):
        """Geeft None als de check run uit de verwachte workflow komt, anders de reden."""
        if (check_run.get("app") or {}).get("id") != GITHUB_ACTIONS_APP_ID:
            return "niet van de GitHub Actions-app"
        if check_run.get("head_sha") != self.sha:
            return "andere commit"
        run = self.runs_by_suite.get((check_run.get("check_suite") or {}).get("id"))
        if run is None:
            return "geen bijbehorende workflow-run"
        if run.get("path") != req["workflow"]:
            return f"workflow {run.get('path')}"
        if run.get("event") not in req["events"]:
            return f"gebeurtenis {run.get('event')}"
        if run.get("head_branch") != "main":
            return f"branch {run.get('head_branch')}"
        if run.get("head_sha") != self.sha:
            return "workflow-run op een andere commit"
        if (run.get("head_repository") or {}).get("full_name") != self.repository \
                or (run.get("repository") or {}).get("full_name") != self.repository:
            return "andere repository"
        return None

    def check(self, req):
        """Geeft (uitkomst, meldingen); uitkomst is 'ok', 'failed' of 'missing'."""
        name = req["name"]
        notes = []
        valid = []
        for check_run in self.check_runs:
            if check_run.get("name") != name:
                continue
            problem = self.provenance_problem(check_run, req)
            if problem:
                notes.append(f"GENEGEERD: check '{name}' (id {check_run.get('id')}) met onjuiste herkomst: {problem}")
            else:
                valid.append(check_run)
        if not valid:
            return "missing", notes + [f"ONTBREEKT: check '{name}' uit {req['workflow']} ontbreekt op deze commit"]
        latest = max(valid, key=lambda run: run.get("id", 0))
        if latest.get("status") != "completed":
            return "missing", notes + [f"ONTBREEKT: check '{name}' loopt nog ({latest.get('status')})"]
        if latest.get("conclusion") != "success":
            return "failed", notes + [f"MISLUKT: check '{name}' is niet geslaagd ({latest.get('conclusion')})"]
        return "ok", notes + [f"OK: check '{name}' geslaagd ({req['workflow']}, {latest.get('id')})"]

    def status(self, req):
        context, creator = req["context"], req["creator"]
        trusted = [s for s in self.statuses
                   if s.get("context") == context and (s.get("creator") or {}).get("login") == creator]
        others = [s for s in self.statuses if s.get("context") == context and s not in trusted]
        notes = [f"GENEGEERD: status '{context}' van afzender {(s.get('creator') or {}).get('login')}" for s in others]
        if not trusted:
            return "missing", notes + [f"ONTBREEKT: status '{context}' van {creator} ontbreekt op deze commit"]
        state = max(trusted, key=lambda s: s.get("id", 0)).get("state")
        if state == "pending":
            return "missing", notes + [f"ONTBREEKT: status '{context}' loopt nog"]
        if state != "success":
            return "failed", notes + [f"MISLUKT: status '{context}' is niet geslaagd ({state})"]
        return "ok", notes + [f"OK: status '{context}' geslaagd ({creator})"]


def decide(config, repository, sha, main_sha, evidence_inputs, changed, historical=False):
    if not SHA_RE.match(sha) or (not historical and not SHA_RE.match(main_sha or "")):
        raise ValueError("ongeldige SHA")
    if historical and main_sha is not None:
        raise ValueError("--historical en --main-sha sluiten elkaar uit")
    if not historical and sha != main_sha:
        return WAIT, [f"commit {sha} is niet de actuele kop van main ({main_sha}); geen release vanaf een verouderde commit."]

    evidence = Evidence(repository, sha, *evidence_inputs)
    checks = list(config["checks"])
    statuses = list(config.get("statuses", []))
    messages = [f"historische toets van {sha}: kopcontrole niet van toepassing"] if historical else []
    for cond in config.get("conditional", []):
        hits = [f for f in changed if any(path_matches(f, p) for p in cond["paths"])]
        if hits:
            messages.append(f"voorwaardelijke eis actief: {cond.get('description', 'zonder beschrijving')} "
                            f"(gewijzigd: {', '.join(hits)})")
            checks.extend(cond.get("checks", []))
            statuses.extend(cond.get("statuses", []))

    outcome = ALLOW
    results = [evidence.check(req) for req in checks] + [evidence.status(req) for req in statuses]
    for result, notes in results:
        messages.extend(notes)
        if result == "failed":
            outcome = REFUSE
        elif result == "missing" and outcome == ALLOW:
            outcome = WAIT
    return outcome, messages


def cmd_decide(args):
    try:
        if not re.match(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", args.repository):
            raise ValueError("ongeldige repository")
        config = load_config(args.config)
        inputs = (load_json(args.check_runs), load_json(args.workflow_runs), load_json(args.statuses))
        with open(args.changed_files, encoding="utf-8") as handle:
            changed = [line.strip() for line in handle if line.strip()]
        outcome, messages = decide(config, args.repository, args.sha, args.main_sha, inputs, changed,
                                   historical=args.historical)
    except (OSError, ValueError, AttributeError, TypeError) as error:
        print(f"FOUT: {error}")
        print("BESLUIT: release geweigerd.")
        return REFUSE

    for message in messages:
        print(message)
    print({ALLOW: "BESLUIT: release toegestaan.",
           REFUSE: "BESLUIT: release geweigerd.",
           WAIT: "BESLUIT: nu geen release."}[outcome])
    return outcome


def main(argv):
    parser = argparse.ArgumentParser(description="Releasegate voor Primous.")
    sub = parser.add_subparsers(dest="command", required=True)
    last = sub.add_parser("last-tag", help="vorige release-tag kiezen")
    last.add_argument("--tags", required=True, help="bestand met tags (git tag --merged SHA), één per regel")
    dec = sub.add_parser("decide", help="releasegate toepassen")
    for option in ("--config", "--repository", "--sha", "--check-runs",
                   "--workflow-runs", "--statuses", "--changed-files"):
        dec.add_argument(option, required=True)
    dec.add_argument("--main-sha", help="actuele kop van main (verplicht, behalve met --historical)")
    dec.add_argument("--historical", action="store_true",
                     help="getagde commit toetsen zonder kopcontrole (herstel van een release)")
    args = parser.parse_args(argv)
    if args.command == "last-tag":
        return cmd_last_tag(args.tags)
    return cmd_decide(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
