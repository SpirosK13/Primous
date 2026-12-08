#!/usr/bin/env python3
"""Documentatiecontroles voor Primous (Docs as Code, issue #3).

Gebruik (vanuit de root van de repository, altijd met python3 -I):

    python3 -I scripts/check_docs.py required
    python3 -I scripts/check_docs.py links
    python3 -I scripts/check_docs.py impact --body-file BODY --changed-files LIJST

Subcommando's:

    required  Controleert dat alle verplichte documenten bestaan en niet leeg zijn.
    links     Controleert interne links (relatieve paden en #ankers) in alle
              Markdown-bestanden die Git volgt of die nieuw en niet genegeerd zijn. Externe links (http, https,
              mailto) worden niet gecontroleerd.
    impact    Controleert de documentatie-impactverklaring in een
              PR-beschrijving: precies één keuze, met toelichting. Bij de keuze
              "Documentatie bijgewerkt" moet ten minste één documentatiebestand
              in de PR zijn gewijzigd.

Exitcode 0 bij succes, 1 bij een gevonden fout, 2 bij verkeerd gebruik.
De PR-beschrijving is onbetrouwbare invoer: ze wordt alleen als tekst gelezen.
"""

import argparse
import os
import re
import subprocess
import sys
import unicodedata
from urllib.parse import unquote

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
EXPLANATION_LABEL = "Toelichting:"

MAX_BODY_BYTES = 256 * 1024

LINK_RE = re.compile(r"(?<!!)\[(?:[^\[\]]|\[[^\]]*\])*\]\(\s*<?([^)\s>]+)>?(?:\s+\"[^\"]*\")?\s*\)")
IMAGE_RE = re.compile(r"!\[[^\]]*\]\(\s*<?([^)\s>]+)>?(?:\s+\"[^\"]*\")?\s*\)")
REF_DEF_RE = re.compile(r"^\s{0,3}\[[^\]]+\]:\s*<?(\S+?)>?(?:\s+.*)?$")
HEADING_RE = re.compile(r"^\s{0,3}(#{1,6})\s+(.*?)\s*#*\s*$")
HTML_ANCHOR_RE = re.compile(r"<a\s+(?:name|id)=\"([^\"]+)\"", re.IGNORECASE)
FENCE_RE = re.compile(r"^\s{0,3}(`{3,}|~{3,})")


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


# --- links -------------------------------------------------------------------


def tracked_markdown(root):
    try:
        out = subprocess.run(
            ["git", "-C", root, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "*.md"],
            check=True,
            capture_output=True,
        ).stdout
        files = [f for f in out.decode("utf-8").split("\0") if f]
    except (OSError, subprocess.CalledProcessError):
        files = []
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [d for d in dirnames if d not in (".git", "node_modules")]
            for name in filenames:
                if name.endswith(".md"):
                    files.append(os.path.relpath(os.path.join(dirpath, name), root))
    return sorted(f for f in files if not f.startswith("node_modules/"))


def strip_code(lines):
    """Geeft (regelnummer, tekst) zonder fenced code blocks en inline code."""
    result = []
    fence = None
    for number, line in enumerate(lines, start=1):
        match = FENCE_RE.match(line)
        if fence:
            if match and match.group(1)[0] == fence[0] and len(match.group(1)) >= len(fence):
                fence = None
            continue
        if match:
            fence = match.group(1)
            continue
        result.append((number, re.sub(r"`+[^`]*`+", "", line)))
    return result


def slugify(text):
    """GitHub-compatibele ankernaam voor een kop."""
    text = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", text)  # links -> linktekst
    text = re.sub(r"<[^>]+>", "", text)  # HTML-tags
    text = text.strip().lower()
    chars = []
    for ch in text:
        if ch in (" ", "-", "_") or unicodedata.category(ch)[0] in ("L", "N", "M"):
            chars.append(ch)
    return "".join(chars).replace(" ", "-")


def anchors_for(path, cache):
    if path in cache:
        return cache[path]
    anchors = set()
    counts = {}
    with open(path, encoding="utf-8") as handle:
        lines = handle.read().splitlines()
    for _, line in strip_code(lines):
        heading = HEADING_RE.match(line)
        if heading:
            base = slugify(heading.group(2))
            n = counts.get(base, 0)
            anchors.add(base if n == 0 else f"{base}-{n}")
            counts[base] = n + 1
        for anchor in HTML_ANCHOR_RE.findall(line):
            anchors.add(anchor)
    cache[path] = anchors
    return anchors


def is_external(target):
    return re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*:", target) is not None


def cmd_links(root):
    errors = []
    cache = {}
    files = tracked_markdown(root)
    checked = 0
    root_real = os.path.realpath(root)
    for rel in files:
        path = os.path.join(root, rel)
        if not os.path.isfile(path):
            continue
        with open(path, encoding="utf-8") as handle:
            lines = handle.read().splitlines()
        for number, line in strip_code(lines):
            targets = LINK_RE.findall(line) + IMAGE_RE.findall(line)
            ref = REF_DEF_RE.match(line)
            if ref:
                targets.append(ref.group(1))
            for target in targets:
                if is_external(target):
                    continue
                checked += 1
                target_path, _, anchor = target.partition("#")
                target_path = unquote(target_path)
                if target_path:
                    if target_path.startswith("/"):
                        resolved = os.path.join(root, target_path.lstrip("/"))
                    else:
                        resolved = os.path.join(os.path.dirname(path), target_path)
                    resolved_real = os.path.realpath(resolved)
                    if not (resolved_real == root_real or resolved_real.startswith(root_real + os.sep)):
                        errors.append(f"{rel}:{number}: link wijst buiten de repository: {target}")
                        continue
                    if not os.path.exists(resolved):
                        errors.append(f"{rel}:{number}: link naar niet-bestaand bestand: {target}")
                        continue
                else:
                    resolved = path
                if anchor:
                    if os.path.isfile(resolved) and resolved.endswith(".md"):
                        if unquote(anchor).lower() not in anchors_for(resolved, cache):
                            errors.append(f"{rel}:{number}: anker bestaat niet: {target}")
    if errors:
        return fail(errors)
    print(f"OK: {checked} interne links in {len(files)} Markdown-bestanden zijn geldig.")
    return 0


# --- impact ------------------------------------------------------------------


def is_doc_file(rel):
    rel = rel.strip()
    return rel.endswith(".md") or rel.startswith("docs/")


def impact_section(body):
    """Tekst onder de kop 'Documentatie-impact' tot de volgende kop van gelijk niveau of hoger."""
    lines = body.splitlines()
    start = None
    level = 0
    for i, line in enumerate(lines):
        heading = HEADING_RE.match(line)
        if heading and heading.group(2).strip().lower() == IMPACT_HEADING:
            start = i + 1
            level = len(heading.group(1))
            break
    if start is None:
        return None
    section = []
    for line in lines[start:]:
        heading = HEADING_RE.match(line)
        if heading and len(heading.group(1)) <= level:
            break
        section.append(line)
    return "\n".join(section)


def cmd_impact(body_file, changed_file):
    with open(body_file, "rb") as handle:
        raw = handle.read(MAX_BODY_BYTES + 1)
    if len(raw) > MAX_BODY_BYTES:
        return fail(["PR-beschrijving is te groot om te controleren."])
    body = raw.decode("utf-8", errors="replace").replace("\r\n", "\n")
    body = re.sub(r"<!--.*?-->", "", body, flags=re.DOTALL)  # commentaar telt niet

    section = impact_section(body)
    if section is None:
        return fail(["de PR-beschrijving mist de sectie '## Documentatie-impact' uit de PR-template."])

    def checked(option):
        return re.search(r"^\s*[-*]\s+\[[xX]\]\s+" + re.escape(option) + r"\b", section, re.MULTILINE) is not None

    def present(option):
        return re.search(r"^\s*[-*]\s+\[[ xX]\]\s+" + re.escape(option) + r"\b", section, re.MULTILINE) is not None

    errors = []
    for option in (OPTION_UPDATED, OPTION_NOT_NEEDED):
        if not present(option):
            errors.append(f"keuze '{option}' ontbreekt in de sectie Documentatie-impact.")
    if errors:
        return fail(errors)

    updated = checked(OPTION_UPDATED)
    not_needed = checked(OPTION_NOT_NEEDED)
    if updated == not_needed:
        return fail(["kies precies één optie bij Documentatie-impact (nu "
                     + ("beide" if updated else "geen") + " aangevinkt)."])

    explanation = None
    for line in section.splitlines():
        stripped = line.strip()
        if stripped.startswith(EXPLANATION_LABEL):
            explanation = stripped[len(EXPLANATION_LABEL):].strip()
            break
    if not explanation:
        return fail(["vul na 'Toelichting:' een korte motivering in bij Documentatie-impact."])

    with open(changed_file, encoding="utf-8") as handle:
        changed = [line.strip() for line in handle if line.strip()]
    docs_changed = [f for f in changed if is_doc_file(f)]

    if updated and not docs_changed:
        return fail(["'Documentatie bijgewerkt' is aangevinkt, maar de PR wijzigt geen "
                     "documentatiebestand (*.md of docs/)."])

    choice = OPTION_UPDATED if updated else OPTION_NOT_NEEDED
    print(f"OK: documentatie-impact '{choice}' met toelichting.")
    if updated:
        print("Gewijzigde documentatie: " + ", ".join(docs_changed))
    elif docs_changed:
        print("Let op: de PR wijzigt wel documentatie: " + ", ".join(docs_changed))
    return 0


def main(argv):
    parser = argparse.ArgumentParser(description="Documentatiecontroles voor Primous.")
    parser.add_argument("--root", default=".", help="root van de repository (standaard: .)")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("required", help="verplichte documenten controleren")
    sub.add_parser("links", help="interne links controleren")
    impact = sub.add_parser("impact", help="documentatie-impactverklaring controleren")
    impact.add_argument("--body-file", required=True, help="bestand met de PR-beschrijving")
    impact.add_argument("--changed-files", required=True, help="bestand met gewijzigde paden, één per regel")
    args = parser.parse_args(argv)

    if args.command == "required":
        return cmd_required(args.root)
    if args.command == "links":
        return cmd_links(args.root)
    return cmd_impact(args.body_file, args.changed_files)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
