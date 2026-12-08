"""Leest de centrale lijst ondersteunde Ubuntu-versies (B1) voor de VM-tests (#25).

Gebruik (altijd met ``python3 -I``):

    support.py check BESTAND VERSIE [--candidate]
        Exit 0 en "supported" of "candidate" als de versie getest mag worden.
        Een kandidaat-versie mag alleen met --candidate en telt nooit als acceptatie.
        Exit 2 bij een uitgesloten, onbekende of ongeldige versie.
    support.py matrix BESTAND supported|candidates
        Compacte JSON-lijst voor een GitHub Actions-matrix.
    support.py excluded BESTAND
        De eerste uitgesloten versie (voor de preflight-weigering in de rooktest).

Het bestand ``policy/ubuntu-support.json`` is eigendom van #7 (docs/INTERFACES.md).
Dit programma leest het alleen en weigert alles wat niet exact aan het contract voldoet
(fail closed): onbekende of dubbele sleutels, NaN/Infinity, verkeerde typen, overlap.
"""

import json
import re
import sys

VERSION_RE = re.compile(r"^[0-9]{2}\.(04)$")
KEYS = {"schema_version", "supported", "candidates", "excluded"}


class PolicyError(Exception):
    pass


def _no_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise PolicyError(f"dubbele sleutel '{key}'")
        result[key] = value
    return result


def _reject_constant(name):
    raise PolicyError(f"ongeldige waarde {name}")


def load(path):
    try:
        with open(path, "rb") as handle:
            raw = handle.read(65536 + 1)
    except OSError as exc:
        raise PolicyError(f"kan {path} niet lezen: {exc.strerror}") from None
    if len(raw) > 65536:
        raise PolicyError("bestand is te groot")
    try:
        data = json.loads(
            raw.decode("utf-8"),
            object_pairs_hook=_no_duplicates,
            parse_constant=_reject_constant,
        )
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise PolicyError(f"geen geldige JSON: {exc}") from None
    if not isinstance(data, dict):
        raise PolicyError("verwacht een JSON-object")
    if set(data) != KEYS:
        missing = sorted(KEYS - set(data))
        unknown = sorted(set(data) - KEYS)
        raise PolicyError(f"sleutels wijken af (ontbrekend: {missing}, onbekend: {unknown})")
    if type(data["schema_version"]) is not int or data["schema_version"] != 1:
        raise PolicyError("schema_version moet 1 zijn")
    for name in ("supported", "candidates"):
        values = data[name]
        if not isinstance(values, list) or not all(isinstance(v, str) for v in values):
            raise PolicyError(f"{name} moet een lijst met tekst zijn")
        if len(set(values)) != len(values):
            raise PolicyError(f"{name} bevat dubbele versies")
        for value in values:
            if not VERSION_RE.match(value):
                raise PolicyError(f"ongeldige LTS-versie '{value}' in {name}")
    excluded = data["excluded"]
    if not isinstance(excluded, dict):
        raise PolicyError("excluded moet een object zijn")
    for key, reason in excluded.items():
        if not VERSION_RE.match(key) or not isinstance(reason, str) or not reason.strip():
            raise PolicyError(f"ongeldige uitsluiting '{key}'")
    if not data["supported"]:
        raise PolicyError("supported is leeg")
    sets = [set(data["supported"]), set(data["candidates"]), set(excluded)]
    if sets[0] & sets[1] or sets[0] & sets[2] or sets[1] & sets[2]:
        raise PolicyError("een versie staat in meer dan één categorie")
    return data


def main(argv):
    if len(argv) < 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    command, path, rest = argv[0], argv[1], argv[2:]
    try:
        policy = load(path)
    except PolicyError as exc:
        print(f"Fout: {path}: {exc}", file=sys.stderr)
        return 2
    if command == "check" and rest and rest[0]:
        version = rest[0]
        allow_candidate = rest[1:] == ["--candidate"]
        if len(rest) > 2 or (len(rest) == 2 and not allow_candidate):
            print("Fout: onbekende optie", file=sys.stderr)
            return 2
        if version in policy["supported"]:
            print("supported")
            return 0
        if version in policy["candidates"]:
            if allow_candidate:
                print("candidate")
                return 0
            print(
                f"Fout: Ubuntu {version} is alleen kandidaat; gebruik --candidate "
                "(telt nooit als acceptatie).",
                file=sys.stderr,
            )
            return 2
        if version in policy["excluded"]:
            reason = policy["excluded"][version]
            print(f"Fout: Ubuntu {version} is uitgesloten: {reason}", file=sys.stderr)
            return 2
        print(f"Fout: Ubuntu {version} staat niet in {path}.", file=sys.stderr)
        return 2
    if command == "matrix" and rest in (["supported"], ["candidates"]):
        print(json.dumps(policy[rest[0]], separators=(",", ":")))
        return 0
    if command == "excluded" and not rest:
        if not policy["excluded"]:
            print("Fout: geen uitgesloten versie in het beleid.", file=sys.stderr)
            return 1
        print(sorted(policy["excluded"])[0])
        return 0
    print("Fout: onbekend commando of onjuiste argumenten.", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
