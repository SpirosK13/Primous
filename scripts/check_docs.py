#!/usr/bin/env python3
"""Documentatiecontroles voor Primous (Docs as Code, issue #3).

Gebruik (vanuit de root van de repository, altijd met python3 -I):

    python3 -I scripts/check_docs.py required
    python3 -I scripts/check_docs.py impact --body-file BODY --changed-files LIJST

Subcommando's:

    required  Controleert dat alle verplichte documenten bestaan en niet leeg zijn.
    impact    Controleert de documentatie-impactverklaring in een
              PR-beschrijving en vergelijkt die met de gewijzigde bestanden.

Interne links worden niet hier gecontroleerd, maar met een echte
Markdown-parser (remark-validate-links) en markdownlint (MD051, MD052);
zie docs/TESTING.md.

Exitcode 0 bij succes, 1 bij een gevonden fout, 2 bij verkeerd gebruik.
De PR-beschrijving is onbetrouwbare invoer: ze wordt alleen als tekst gelezen.
"""

import argparse
import os
import re
import sys

REQUIRED_DOCS = [
    "README.md",
    "CHANGELOG.md",
    "CONTRIBUTING.md",
    "SECURITY.md",
    "AGENTS.md",
    "LICENSE",
    "docs/ARCHITECTURE.md",
    "docs/TESTING.md",
    ".github/pull_request_template.md",
    ".github/ISSUE_TEMPLATE/development.md",
]

IMPACT_HEADING = "documentatie-impact"
OPTION_UPDATED = "Documentatie bijgewerkt"
OPTION_NOT_NEEDED = "Geen documentatiewijziging noodzakelijk"
OPTIONS = (OPTION_UPDATED, OPTION_NOT_NEEDED)
EXPLANATION_LABEL = "Toelichting:"

MAX_BODY_BYTES = 256 * 1024

HEADING_RE = re.compile(r"^\s{0,3}(#{1,6})\s+(.*?)\s*#*\s*$")
FENCE_RE = re.compile(r"^\s{0,3}(`{3,}|~{3,})")
OPTION_RE = re.compile(r"^\s*[-*+]\s+\[([ xX])\]\s+(.+?)\s*$")

MISSING_SECTION_HELP = (
    "de PR-beschrijving mist de sectie '## Documentatie-impact' uit de PR-template. "
    "Voeg die toe (ook bij automatisch aangemaakte PR's, bijv. van Dependabot: de "
    "maintainer vult de sectie in via 'Edit'); de check draait daarna opnieuw."
)


def fail(messages):
    for message in messages:
        print(f"FOUT: {message}")
    return 1


# --- required ----------------------------------------------------------------


def cmd_required(root):
    errors = []
    for rel in REQUIRED_DOCS:
        path = os.path.join(root, rel)
        if not os.path.isfile(path):
            errors.append(f"verplicht document ontbreekt: {rel}")
        elif os.path.getsize(path) == 0:
            errors.append(f"verplicht document is leeg: {rel}")
    if errors:
        return fail(errors)
    print(f"OK: alle {len(REQUIRED_DOCS)} verplichte documenten zijn aanwezig.")
    return 0


# --- impact ------------------------------------------------------------------


def classify(rel):
    """Indeling van een gewijzigd pad.

    'documentatie' : inhoudelijke documentatie (*.md buiten .github/ en behalve
                     CHANGELOG.md, en alles onder docs/).
    'ondersteunend': CHANGELOG.md en Markdown-templates onder .github/; telt niet
                     als inhoudelijke documentatiewijziging.
    None           : geen documentatie.
    """
    rel = rel.strip()
    if rel.startswith("docs/"):
        return "documentatie"
    if not rel.endswith(".md"):
        return None
    if rel == "CHANGELOG.md" or rel.startswith(".github/"):
        return "ondersteunend"
    return "documentatie"


def strip_non_content(text):
    """Verwijdert HTML-commentaar en fenced code blocks; die tellen niet mee."""
    text = re.sub(r"<!--.*?-->", "", text, flags=re.DOTALL)
    kept = []
    fence = None
    for line in text.split("\n"):
        match = FENCE_RE.match(line)
        if fence:
            if match and match.group(1)[0] == fence[0] and len(match.group(1)) >= len(fence):
                fence = None
            continue
        if match:
            fence = match.group(1)
            continue
        kept.append(line)
    return kept


def impact_sections(lines, title=IMPACT_HEADING):
    """Alle secties met kop `title` (hoofdletterongevoelig), zonder de kop zelf."""
    sections = []
    for i, line in enumerate(lines):
        heading = HEADING_RE.match(line)
        if heading and heading.group(2).strip().lower() == title:
            level = len(heading.group(1))
            section = []
            for other in lines[i + 1:]:
                nxt = HEADING_RE.match(other)
                if nxt and len(nxt.group(1)) <= level:
                    break
                section.append(other)
            sections.append(section)
    return sections


def cmd_impact(body_file, changed_file):
    with open(body_file, "rb") as handle:
        raw = handle.read(MAX_BODY_BYTES + 1)
    if len(raw) > MAX_BODY_BYTES:
        return fail(["PR-beschrijving is te groot om te controleren."])
    body = raw.decode("utf-8", errors="replace").replace("\r\n", "\n").replace("\r", "\n")
    lines = strip_non_content(body)

    sections = impact_sections(lines)
    if not sections:
        return fail([MISSING_SECTION_HELP])
    if len(sections) > 1:
        return fail([f"de sectie Documentatie-impact komt {len(sections)} keer voor; laat er precies één staan."])
    section = sections[0]

    errors = []
    found = {option: [] for option in OPTIONS}
    for line in section:
        match = OPTION_RE.match(line)
        if not match:
            continue
        label = match.group(2)
        for option in OPTIONS:
            if label == option:
                found[option].append(match.group(1) in "xX")
    for option in OPTIONS:
        if len(found[option]) == 0:
            errors.append(f"keuze '{option}' ontbreekt in de sectie Documentatie-impact.")
        elif len(found[option]) > 1:
            errors.append(f"keuze '{option}' komt {len(found[option])} keer voor; precies één keer toegestaan.")
    if errors:
        return fail(errors)

    updated = found[OPTION_UPDATED][0]
    not_needed = found[OPTION_NOT_NEEDED][0]
    if updated == not_needed:
        return fail(["kies precies één optie bij Documentatie-impact (nu "
                     + ("beide" if updated else "geen") + " aangevinkt)."])

    explanations = [line.strip()[len(EXPLANATION_LABEL):].strip()
                    for line in section if line.strip().startswith(EXPLANATION_LABEL)]
    if len(explanations) != 1:
        return fail([f"'Toelichting:' moet precies één keer voorkomen (nu {len(explanations)})."])
    if not explanations[0]:
        return fail(["vul na 'Toelichting:' een korte motivering in bij Documentatie-impact."])

    with open(changed_file, encoding="utf-8") as handle:
        changed = [line.strip() for line in handle if line.strip()]
    docs = [f for f in changed if classify(f) == "documentatie"]
    support = [f for f in changed if classify(f) == "ondersteunend"]

    if updated and not docs:
        detail = (" Alleen ondersteunende bestanden gewijzigd (" + ", ".join(support) + ");"
                  " CHANGELOG.md en templates tellen niet als documentatie-update.") if support else ""
        return fail(["'Documentatie bijgewerkt' is aangevinkt, maar de PR wijzigt geen inhoudelijke "
                     "documentatie (*.md buiten .github/ en CHANGELOG.md, of docs/)." + detail])
    if not_needed and docs:
        return fail(["tegenstrijdig: 'Geen documentatiewijziging noodzakelijk' is aangevinkt, maar de PR "
                     "wijzigt documentatie: " + ", ".join(docs) + ". Kies 'Documentatie bijgewerkt'."])

    choice = OPTION_UPDATED if updated else OPTION_NOT_NEEDED
    print(f"OK: documentatie-impact '{choice}' met toelichting.")
    if docs:
        print("Gewijzigde documentatie: " + ", ".join(docs))
    if support:
        print("Gewijzigde ondersteunende bestanden: " + ", ".join(support))
    return 0


def main(argv):
    parser = argparse.ArgumentParser(description="Documentatiecontroles voor Primous.")
    parser.add_argument("--root", default=".", help="root van de repository (standaard: .)")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("required", help="verplichte documenten controleren")
    impact = sub.add_parser("impact", help="documentatie-impactverklaring controleren")
    impact.add_argument("--body-file", required=True, help="bestand met de PR-beschrijving")
    impact.add_argument("--changed-files", required=True, help="bestand met gewijzigde paden, één per regel")
    args = parser.parse_args(argv)

    if args.command == "required":
        return cmd_required(args.root)
    return cmd_impact(args.body_file, args.changed_files)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
