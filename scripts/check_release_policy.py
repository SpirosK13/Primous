#!/usr/bin/env python3
"""Controles van het versie- en releasebeleid van Primous (issue #4, besluit B2).

Gebruik (vanuit de root van de repository, altijd met python3 -I):

    python3 -I scripts/check_release_policy.py repo
    python3 -I scripts/check_release_policy.py pr --title TITEL --body-file BODY \\
        --changed-files LIJST --changelog-diff DIFF

Subcommando's:

    repo  De repository bevat geen handmatig versienummer (geen VERSION-bestand,
          geen "version" in package.json) en de semantic-release-configuratie
          bevat geen plugins die naar main terugschrijven.
    pr    De PR-titel volgt Conventional Commits, de sectie Versie-impact in de
          PR-beschrijving heeft precies één keuze die past bij de titel, en de PR
          voegt geen releasesecties toe aan de bevroren CHANGELOG.md.

Exitcode 0 bij succes, 1 bij een gevonden fout, 2 bij verkeerd gebruik.
De PR-titel en -beschrijving zijn onbetrouwbare invoer: ze worden alleen als tekst gelezen.
"""

import argparse
import importlib.util
import json
import os
import re
import sys

# Gedeelde Markdown-hulpfuncties uit check_docs.py (vast pad naast dit script;
# python3 -I zet de scriptmap bewust niet in sys.path). Geen __pycache__ schrijven.
sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location(
    "check_docs", os.path.join(os.path.dirname(os.path.abspath(__file__)), "check_docs.py"))
check_docs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(check_docs)

TITLE_RE = re.compile(
    r"^(feat|fix|docs|chore|refactor|perf|test|ci|build|style|revert)(\([a-z0-9._-]+\))?(!)?: .+")

IMPACT_HEADING = "versie-impact"
OPTION_NONE = "Geen release"
OPTION_PATCH = "Patch"
OPTION_MINOR = "Minor"
OPTION_BREAKING = "Breaking change"
OPTIONS = (OPTION_NONE, OPTION_PATCH, OPTION_MINOR, OPTION_BREAKING)

FORBIDDEN_PLUGINS = {
    "@semantic-release/git": "schrijft commits naar main",
    "@semantic-release/changelog": "schrijft CHANGELOG.md bij en vereist een commit naar main",
    "@semantic-release/npm": "werkt de versie in package.json bij",
    "@semantic-release/exec": "voert willekeurige commando's uit; gebruik release/plugin.mjs",
}

CHANGELOG_RELEASE_LINE = re.compile(r"^\+\s{0,3}(##\s|\[[^\]]+\]:\s)")

MISSING_SECTION_HELP = (
    "de PR-beschrijving mist de sectie '## Versie-impact' uit de PR-template. Voeg die toe "
    "(ook bij automatisch aangemaakte PR's, bijv. van Dependabot: de maintainer vult de sectie "
    "in via 'Edit'); de check draait daarna opnieuw."
)


def fail(messages):
    for message in messages:
        print(f"FOUT: {message}")
    return 1


def expected_option(title):
    match = TITLE_RE.match(title)
    if not match:
        return None
    if match.group(3):
        return OPTION_BREAKING
    if match.group(1) == "feat":
        return OPTION_MINOR
    if match.group(1) in ("fix", "perf", "revert"):
        return OPTION_PATCH
    return OPTION_NONE


# --- repo --------------------------------------------------------------------


def cmd_repo(root):
    errors = []
    if os.path.lexists(os.path.join(root, "VERSION")):
        errors.append("VERSION staat in de repository. Het versienummer komt uit de Git-tags; "
                      "VERSION hoort alleen in het distributiearchief (B2).")
    with open(os.path.join(root, "package.json"), encoding="utf-8") as handle:
        package = json.load(handle)
    if "version" in package:
        errors.append("package.json bevat een 'version'; de releaseversie komt uitsluitend uit de Git-tags.")
    with open(os.path.join(root, ".releaserc.json"), encoding="utf-8") as handle:
        config = json.load(handle)
    if config.get("branches") != ["main"]:
        errors.append(".releaserc.json: releases mogen alleen vanaf main ('branches': ['main']).")
    for plugin in config.get("plugins", []):
        name = plugin[0] if isinstance(plugin, list) else plugin
        if name in FORBIDDEN_PLUGINS:
            errors.append(f".releaserc.json: plugin {name} is niet toegestaan ({FORBIDDEN_PLUGINS[name]}).")
    if errors:
        return fail(errors)
    print("OK: geen handmatig versienummer en geen plugins die naar main schrijven.")
    return 0


# --- pr ----------------------------------------------------------------------


def option_label(text):
    return re.split(r"\s+[—–-]\s+", text, maxsplit=1)[0].strip()


def cmd_pr(title, body_file, changed_file, changelog_diff_file):
    errors = []
    expected = expected_option(title)
    if expected is None:
        return fail([f"PR-titel volgt Conventional Commits niet: '{title}'"])

    with open(body_file, "rb") as handle:
        raw = handle.read(check_docs.MAX_BODY_BYTES + 1)
    if len(raw) > check_docs.MAX_BODY_BYTES:
        return fail(["PR-beschrijving is te groot om te controleren."])
    body = raw.decode("utf-8", errors="replace").replace("\r\n", "\n").replace("\r", "\n")
    lines = check_docs.strip_non_content(body)

    sections = check_docs.impact_sections(lines, IMPACT_HEADING)
    if not sections:
        errors.append(MISSING_SECTION_HELP)
    elif len(sections) > 1:
        errors.append(f"de sectie Versie-impact komt {len(sections)} keer voor; laat er precies één staan.")
    else:
        found = {option: [] for option in OPTIONS}
        for line in sections[0]:
            match = check_docs.OPTION_RE.match(line)
            if match and option_label(match.group(2)) in found:
                found[option_label(match.group(2))].append(match.group(1) in "xX")
        problems = [f"keuze '{o}' ontbreekt in de sectie Versie-impact." for o in OPTIONS if not found[o]]
        problems += [f"keuze '{o}' komt {len(found[o])} keer voor; precies één keer toegestaan."
                     for o in OPTIONS if len(found[o]) > 1]
        if problems:
            errors.extend(problems)
        else:
            checked = [o for o in OPTIONS if found[o][0]]
            if len(checked) != 1:
                errors.append(f"kies precies één optie bij Versie-impact (nu {len(checked)} aangevinkt).")
            elif checked[0] != expected:
                errors.append(f"Versie-impact '{checked[0]}' past niet bij de PR-titel; die geeft "
                              f"'{expected}'. Pas de titel of de keuze aan (zie CONTRIBUTING.md#versiebeheer).")

    with open(changed_file, encoding="utf-8") as handle:
        changed = [line.strip() for line in handle if line.strip()]
    if "VERSION" in changed:
        errors.append("de PR wijzigt VERSION. Handmatige versieverhogingen zijn niet toegestaan; "
                      "het versienummer komt uit de Git-tags (B2).")

    with open(changelog_diff_file, encoding="utf-8", errors="replace") as handle:
        added = [line[1:].strip() for line in handle
                 if CHANGELOG_RELEASE_LINE.match(line) and not line.startswith("+++")]
    if added:
        errors.append("de PR voegt releasesecties of versielinks toe aan CHANGELOG.md (" + "; ".join(added)
                      + "). CHANGELOG.md is bevroren historie; release-informatie komt automatisch in GitHub Releases.")

    if errors:
        return fail(errors)
    print(f"OK: versie-impact '{expected}' past bij de PR-titel; geen handmatige versiewijzigingen.")
    return 0


def main(argv):
    parser = argparse.ArgumentParser(description="Controles van het versie- en releasebeleid.")
    parser.add_argument("--root", default=".", help="root van de repository (standaard: .)")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("repo", help="geen handmatig versienummer in de repository")
    pr = sub.add_parser("pr", help="versie-impact en CHANGELOG-regels van een PR")
    pr.add_argument("--title", required=True, help="titel van de pull request")
    pr.add_argument("--body-file", required=True, help="bestand met de PR-beschrijving")
    pr.add_argument("--changed-files", required=True,
                    help="bestand met toegevoegde of gewijzigde paden (zonder verwijderingen), één per regel")
    pr.add_argument("--changelog-diff", required=True, help="bestand met 'git diff' van CHANGELOG.md")
    args = parser.parse_args(argv)

    if args.command == "repo":
        return cmd_repo(args.root)
    return cmd_pr(args.title, args.body_file, args.changed_files, args.changelog_diff)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
