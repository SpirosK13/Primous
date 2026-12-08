"""Statische beveiligingscontrole van .github/workflows/vm-acceptance.yml (#25, B7).

Gebruik: ``python3 -I check_workflow.py WORKFLOW.yml`` — exit 0 als alle regels gelden,
anders 1 met per overtreding een melding. Bewust een eenvoudige regelgebaseerde
controle (alleen standaardbibliotheek, geen YAML-parser):

- geen ``pull_request_target``; top-level ``permissions: contents: read``; nergens ``write``;
- iedere ``uses:`` vastgepind op een volledige commit-SHA (beleid #5);
- iedere checkout met ``persist-credentials: false``;
- ``secrets.`` alleen in (a) jobs met ``environment: ubuntu-pro`` die alleen handmatig op
  main draaien, een zichtbare main-controle hebben, in de concurrency-groep
  ``ubuntu-pro-license`` zitten en ``max-parallel: 1`` gebruiken, of (b) de negatieve
  PR-job die geen code uitcheckt en niets uit de repository uitvoert;
- iedere artefactupload met ``retention-days``.
"""

import re
import sys

USES_RE = re.compile(r"^\s*(?:-\s+)?uses:\s+[\w.-]+/[\w./-]+@[0-9a-f]{40}(\s+#.*)?$")
MAIN_IF = "github.ref == 'refs/heads/main'"


def split_jobs(lines):
    jobs, current, inside = {}, None, False
    for line in lines:
        if line.startswith("jobs:"):
            inside = True
            continue
        if inside and re.match(r"^\S", line):
            inside = False
        if not inside:
            continue
        match = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
        if match:
            current = match.group(1)
            jobs[current] = []
        elif current:
            jobs[current].append(line)
    return {name: "\n".join(body) for name, body in jobs.items()}


def check(text):
    errors = []
    lines = text.splitlines()
    if "pull_request_target" in text:
        errors.append("pull_request_target is verboden")
    if not re.search(r"^permissions:\n  contents: read\n(?!  )", text + "\n", re.M):
        errors.append("top-level permissions moet exact 'contents: read' zijn")
    if re.search(r":\s*write\b", text):
        errors.append("schrijfrechten zijn niet toegestaan")
    for number, line in enumerate(lines, 1):
        if re.match(r"^\s*(-\s+)?uses:", line) and not USES_RE.match(line):
            errors.append(f"regel {number}: action niet vastgepind op een volledige SHA")
    checkouts = len(re.findall(r"uses:\s+actions/checkout@", text))
    if checkouts != len(re.findall(r"persist-credentials:\s*false\b", text)) or re.search(
        r"persist-credentials:\s*true", text
    ):
        errors.append("iedere checkout moet persist-credentials: false hebben")
    uploads = len(re.findall(r"uses:\s+actions/upload-artifact@", text))
    if uploads != len(re.findall(r"retention-days:\s*[1-9]", text)):
        errors.append("iedere artefactupload moet een beperkte retention-days hebben")

    for name, body in split_jobs(lines).items():
        uses_secrets = "secrets." in body
        if "environment: ubuntu-pro" in body:
            if_line = re.search(r"^    if:\s*(.+)$", body, re.M)
            condition = if_line.group(1) if if_line else ""
            if MAIN_IF not in condition or "github.event_name == 'workflow_dispatch'" not in condition:
                errors.append(f"job {name}: Pro-job moet beperkt zijn tot handmatig op main")
            if "pull_request" in condition.replace("workflow_dispatch", ""):
                errors.append(f"job {name}: Pro-job mag niet op pull requests draaien")
            if '"$GITHUB_REF" != "refs/heads/main"' not in body:
                errors.append(f"job {name}: zichtbare main-controle ontbreekt")
            if "group: ubuntu-pro-license" not in body or "max-parallel: 1" not in body:
                errors.append(f"job {name}: Pro-gelijktijdigheid niet begrensd")
        elif uses_secrets:
            pr_only = re.search(r"^    if:\s*github\.event_name == 'pull_request'\s*$", body, re.M)
            if not pr_only or "uses:" in body or "tests/" in body or "./" in body:
                errors.append(f"job {name}: secrets buiten de environment ubuntu-pro")
    return errors


def main(argv):
    if len(argv) != 1:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    with open(argv[0], encoding="utf-8") as handle:
        errors = check(handle.read())
    for error in errors:
        print(f"Fout: {error}", file=sys.stderr)
    if not errors:
        print("Workflowcontrole geslaagd.")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
