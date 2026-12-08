"""Statische controle van .github/workflows/acceptance.yml (#13, B1, B7).

Gebruik: ``python3 -I check_workflow.py WORKFLOW.yml`` — exit 0 als alle regels gelden,
anders 1 met per overtreding een melding. Bewust regelgebaseerd (alleen
standaardbibliotheek, geen YAML-parser), zoals tests/vm/lib/check_workflow.py van #25:

- geen ``pull_request_target``; top-level ``permissions: contents: read``; nergens ``write``;
- iedere ``uses:`` vastgepind op een volledige commit-SHA; checkouts zonder credentials;
- ``secrets.`` alleen in jobs met ``environment: ubuntu-pro`` die alleen op main en nooit
  op pull requests draaien, een zichtbare main-controle hebben, in de concurrency-groep
  ``ubuntu-pro-license`` zitten met ``max-parallel: 1`` en alleen na een geslaagde
  geheimcontrole uploaden;
- geen tweede versielijst: geen ``NN.04`` buiten ``runs-on``; de matrix komt uit
  ``tests/vm/lib/support.py matrix policy/ubuntu-support.json supported``;
- de verplichte scenario's komen uit het manifest, de te testen code is ``github.sha``;
- checks ``acceptance (${{ matrix.ubuntu }})`` en ``acceptance`` (verzameljob) bestaan;
- iedere artefactupload met ``retention-days``; de PR-job heeft geen environment en geen
  secrets; de workflow zet ``VM_EXEC_FIREWALL_SAFE`` nooit zelf (poort testkanaal).
"""

import re
import sys

USES_RE = re.compile(r"^\s*(?:-\s+)?uses:\s+[\w.-]+/[\w./-]+@[0-9a-f]{40}(\s+#.*)?$")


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


def job_field(body, field):
    match = re.search(rf"^    {field}:\s*(.+)$", body, re.M)
    return match.group(1).strip() if match else ""


def check(text):
    errors = []
    lines = text.splitlines()
    if "pull_request_target" in text:
        errors.append("pull_request_target is verboden")
    if "VM_EXEC_FIREWALL_SAFE" in text:
        errors.append("VM_EXEC_FIREWALL_SAFE wordt alleen door tests/vm/lib/vm.sh gezet, nooit door de workflow")
    if not re.search(r"^permissions:\n  contents: read\n(?!  )", text + "\n", re.M):
        errors.append("top-level permissions moet exact 'contents: read' zijn")
    if re.search(r":\s*write\b", text):
        errors.append("schrijfrechten zijn niet toegestaan")
    for number, line in enumerate(lines, 1):
        if re.match(r"^\s*(-\s+)?uses:", line) and not USES_RE.match(line):
            errors.append(f"regel {number}: action niet vastgepind op een volledige SHA")
        if re.search(r"\b[0-9]{2}\.04\b", line) and not re.match(r"^\s*runs-on:\s*ubuntu-[0-9]{2}\.04\s*$", line):
            errors.append(f"regel {number}: Ubuntu-versie buiten runs-on (tweede versielijst, B1)")
    checkouts = len(re.findall(r"uses:\s+actions/checkout@", text))
    if checkouts != len(re.findall(r"persist-credentials:\s*false\b", text)) or re.search(
        r"persist-credentials:\s*true", text
    ):
        errors.append("iedere checkout moet persist-credentials: false hebben")
    uploads = len(re.findall(r"uses:\s+actions/upload-artifact@", text))
    if uploads != len(re.findall(r"retention-days:\s*[1-9][0-9]?\b", text)):
        errors.append("iedere artefactupload moet een beperkte retention-days (1-99) hebben")

    jobs = split_jobs(lines)
    names = {job: job_field(body, "name") for job, body in jobs.items()}
    cell = [job for job, name in names.items() if name == "acceptance (${{ matrix.ubuntu }})"]
    aggregate = [job for job, name in names.items() if name == "acceptance"]
    if len(cell) != 1:
        errors.append("precies één job 'acceptance (${{ matrix.ubuntu }})' vereist")
    if len(aggregate) != 1:
        errors.append("precies één verzameljob 'acceptance' vereist")
    if cell and aggregate:
        body = jobs[aggregate[0]]
        if cell[0] not in job_field(body, "needs") or "always()" not in job_field(body, "if"):
            errors.append("verzameljob moet altijd draaien en van de matrixjob afhangen")
        var = re.search(r"(\w+):\s*\$\{\{\s*needs\." + re.escape(cell[0]) + r"\.result\s*\}\}", body)
        if not var or f'"${var.group(1)}" != "success"' not in body:
            errors.append("verzameljob moet falen als de matrixjob niet 'success' is")
    if cell:
        body = jobs[cell[0]]
        if "fromJSON(needs.matrix.outputs.supported)" not in body:
            errors.append("matrix moet uit de job matrix komen")
        if "SHA: ${{ github.sha }}" not in body or '--source-ref "$SHA"' not in body:
            errors.append("de matrixjob moet exact github.sha testen (--source-ref)")
        if "acceptance.py release-scenarios" not in body or "--scenario acceptance" in body:
            errors.append("verplichte scenario's moeten uit het manifest komen")
        if "acceptance.py summarize" not in body:
            errors.append("de matrixjob moet de resultaten samenvatten en beslissen")
    if "matrix" in jobs and "support.py matrix policy/ubuntu-support.json supported" not in jobs["matrix"]:
        errors.append("de matrix moet uit policy/ubuntu-support.json komen (B1)")

    for name, body in jobs.items():
        condition = job_field(body, "if")
        if "environment: ubuntu-pro" in body:
            if "github.ref == 'refs/heads/main'" not in condition or \
                    "github.event_name != 'pull_request'" not in condition:
                errors.append(f"job {name}: Pro-job moet beperkt zijn tot main en geen pull requests")
            if '"$GITHUB_REF" != "refs/heads/main"' not in body:
                errors.append(f"job {name}: zichtbare main-controle ontbreekt")
            if "group: ubuntu-pro-license" not in body or "max-parallel: 1" not in body:
                errors.append(f"job {name}: Pro-gelijktijdigheid niet begrensd")
            if "uses: actions/upload-artifact@" in body and \
                    "steps.geheimcontrole.outcome == 'success'" not in body:
                errors.append(f"job {name}: upload zonder voorafgaande geheimcontrole")
        elif "secrets." in body:
            errors.append(f"job {name}: secrets buiten de environment ubuntu-pro")
        if name == "acceptatie-pr" and ("environment:" in body or "secrets." in body):
            errors.append("de PR-job mag geen environment of secrets gebruiken")
    if "acceptatie-pr" not in jobs:
        errors.append("de PR-job acceptatie-pr ontbreekt")
    return errors


def main(argv):
    if len(argv) != 1:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    with open(argv[0], encoding="utf-8") as handle:
        errors = check(handle.read())
    for error in errors:
        print(f"FOUT: {error}")
    if not errors:
        print("OK: acceptatieworkflow voldoet aan de regels")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
