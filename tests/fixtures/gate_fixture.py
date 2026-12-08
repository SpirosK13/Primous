#!/usr/bin/env python3
"""Testhulp voor tests/release.bats: schrijft check-runs.json en runs.json.

Gebruik: gate_fixture.py MAP SHA REPOSITORY SPEC...
SPEC = naam:status:conclusie:id[:workflow[:event[:branch[:repo[:app[:sha]]]]]]
Lege velden krijgen een standaardwaarde (zie tests/release.bats).
"""

import json
import sys

DEFAULT_WORKFLOW = {"bats": ".github/workflows/ci.yml", "docs": ".github/workflows/docs.yml"}


def main(argv):
    work, sha, repo, specs = argv[0], argv[1], argv[2], argv[3:]
    checks, runs = [], []
    for spec in specs:
        parts = spec.split(":")
        name, status, conclusion, ident = parts[:4]
        rest = parts[4:] + [""] * 6
        cis = name.startswith("cis")
        workflow = rest[0] or (".github/workflows/integration-cis.yml" if cis
                               else DEFAULT_WORKFLOW.get(name, ".github/workflows/ci.yml"))
        event = rest[1] or ("workflow_dispatch" if cis else "push")
        branch = rest[2] or "main"
        repository = rest[3] or repo
        app = int(rest[4] or 15368)
        head = rest[5] or sha
        suite = 1000 + int(ident)
        checks.append({"id": int(ident), "name": name, "status": status,
                       "conclusion": None if conclusion == "null" else conclusion,
                       "app": {"id": app}, "head_sha": head, "check_suite": {"id": suite}})
        runs.append({"id": 5000 + int(ident), "check_suite_id": suite, "path": workflow, "event": event,
                     "head_branch": branch, "head_sha": head,
                     "head_repository": {"full_name": repository}, "repository": {"full_name": repo}})
    with open(f"{work}/checks.json", "w", encoding="utf-8") as handle:
        json.dump({"total_count": len(checks), "check_runs": checks}, handle)
    with open(f"{work}/runs.json", "w", encoding="utf-8") as handle:
        json.dump({"total_count": len(runs), "workflow_runs": runs}, handle)


if __name__ == "__main__":
    main(sys.argv[1:])
