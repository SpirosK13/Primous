#!/usr/bin/env python3
"""Leest het centrale Primous-beleid in policy/ (issue #7, besluit B1).

Altijd uitvoeren met ``python3 -I``; alleen de standaardbibliotheek.

Gebruik:

    policy.py ubuntu-status BESTAND VERSIE
        Drukt de status van een Ubuntu-versie af volgens policy/ubuntu-support.json:
        'supported', 'candidate', 'excluded<TAB><reden>' of 'unknown'.
    policy.py ubuntu-list BESTAND [supported|candidates|excluded]
        Drukt de versies uit die lijst af, één per regel (standaard: supported).
        Bedoeld voor bootstrap.sh, de VM-tests (#25) en de acceptatie (#13).
    policy.py disk-limits BESTAND
        Drukt de preflight-grenswaarden voor vrije schijfruimte uit
        policy/preflight.json af als '<pad><TAB><MiB>', één per regel.

Het beleid is data, nooit code: de JSON wordt strikt gelezen (geen dubbele of
onbekende sleutels, geen NaN/Infinity, beperkte grootte) en volledig gevalideerd.
Kandidaat-versies gelden nooit als ondersteund.

Exitcode 0 bij succes, 1 bij een ongeldig beleidsbestand, 2 bij verkeerd gebruik.
"""

import json
import os
import re
import sys

MAX_BYTES = 64 * 1024
LTS_RE = re.compile(r"^[0-9]{2}\.04$")
PATH_RE = re.compile(r"^/[A-Za-z0-9._/-]*$")


class PolicyError(Exception):
    pass


def _pairs(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise PolicyError(f"dubbele sleutel '{key}'")
        result[key] = value
    return result


def _constant(name):
    raise PolicyError(f"ongeldige waarde {name}")


def load(path):
    try:
        if os.path.islink(path) or not os.path.isfile(path):
            raise PolicyError("geen gewoon bestand")
        with open(path, "rb") as fh:
            data = fh.read(MAX_BYTES + 1)
    except OSError as exc:
        raise PolicyError(f"onleesbaar: {exc.strerror}") from None
    if len(data) > MAX_BYTES:
        raise PolicyError("bestand is te groot")
    try:
        doc = json.loads(data.decode("utf-8"), object_pairs_hook=_pairs, parse_constant=_constant)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise PolicyError(f"geen geldige JSON: {exc}") from None
    if not isinstance(doc, dict):
        raise PolicyError("verwacht een JSON-object")
    if doc.get("schema_version") != 1 or type(doc.get("schema_version")) is not int:
        raise PolicyError("schema_version moet 1 zijn")
    return doc


def _keys(doc, required, optional=()):
    unknown = set(doc) - set(required) - set(optional)
    if unknown:
        raise PolicyError(f"onbekende sleutel(s): {', '.join(sorted(unknown))}")
    missing = set(required) - set(doc)
    if missing:
        raise PolicyError(f"ontbrekende sleutel(s): {', '.join(sorted(missing))}")


def _versions(value, name):
    if not isinstance(value, list) or not all(isinstance(v, str) and LTS_RE.match(v) for v in value):
        raise PolicyError(f"'{name}' moet een lijst van LTS-versies (JJ.04) zijn")
    if len(set(value)) != len(value):
        raise PolicyError(f"'{name}' bevat een versie dubbel")
    return value


def ubuntu_policy(path):
    doc = load(path)
    _keys(doc, ("schema_version", "supported", "candidates", "excluded"))
    supported = _versions(doc["supported"], "supported")
    candidates = _versions(doc["candidates"], "candidates")
    excluded = doc["excluded"]
    if not isinstance(excluded, dict):
        raise PolicyError("'excluded' moet een object zijn")
    _versions(list(excluded), "excluded")
    for version, reason in excluded.items():
        if not isinstance(reason, str) or not reason.strip() or len(reason) > 200 or "\n" in reason:
            raise PolicyError(f"ongeldige reden voor uitgesloten versie {version}")
    seen = {}
    for name, versions in (("supported", supported), ("candidates", candidates), ("excluded", list(excluded))):
        for version in versions:
            if version in seen:
                raise PolicyError(f"versie {version} staat zowel in '{seen[version]}' als in '{name}'")
            seen[version] = name
    if not supported:
        raise PolicyError("'supported' is leeg")
    return supported, candidates, excluded


def disk_limits(path):
    doc = load(path)
    _keys(doc, ("schema_version", "min_free_mib"), ("provisional",))
    if "provisional" in doc and not isinstance(doc["provisional"], bool):
        raise PolicyError("'provisional' moet true of false zijn")
    limits = doc["min_free_mib"]
    if not isinstance(limits, dict) or not limits:
        raise PolicyError("'min_free_mib' moet een niet-leeg object zijn")
    for mount, mib in limits.items():
        if not PATH_RE.match(mount) or "/../" in f"{mount}/" or "//" in mount:
            raise PolicyError(f"ongeldig pad '{mount}'")
        if type(mib) is not int or not 1 <= mib <= 1024 * 1024:
            raise PolicyError(f"ongeldige grenswaarde voor {mount}")
    return limits


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    cmd, path, rest = argv[0], argv[1], argv[2:]
    try:
        if cmd == "ubuntu-status" and len(rest) == 1:
            supported, candidates, excluded = ubuntu_policy(path)
            version = rest[0]
            if version in supported:
                print("supported")
            elif version in candidates:
                print("candidate")
            elif version in excluded:
                print(f"excluded\t{excluded[version]}")
            else:
                print("unknown")
        elif cmd == "ubuntu-list" and len(rest) <= 1:
            supported, candidates, excluded = ubuntu_policy(path)
            which = rest[0] if rest else "supported"
            lists = {"supported": supported, "candidates": candidates, "excluded": list(excluded)}
            if which not in lists:
                print(f"onbekende lijst '{which}'", file=sys.stderr)
                return 2
            for version in lists[which]:
                print(version)
        elif cmd == "disk-limits" and not rest:
            for mount, mib in disk_limits(path).items():
                print(f"{mount}\t{mib}")
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except PolicyError as exc:
        print(f"Ongeldig beleidsbestand {path}: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
