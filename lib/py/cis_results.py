#!/usr/bin/env python3
"""Validatie en vergelijking van CIS-auditresultaten van USG (issue #8, B10).

Altijd uitvoeren met ``python3 -I``; alleen de standaardbibliotheek.

De exitcodes van ``usg fix`` en ``usg audit`` zeggen niets over de uitkomst van de
afzonderlijke regels (zie docs/ARCHITECTURE.md, "USG-invloed"). Dit programma bepaalt
daarom zelf uit het XCCDF-resultaatbestand of een audit geldig en volledig is, en
vergelijkt audits van dezelfde uitvoering per regel.

Gebruik:

    cis_results.py policy BELEID
        Valideert policy/cis.json strikt en drukt af:
        '<profiel><TAB><tailoring><TAB><max_error_unknown>'.
    cis_results.py summarize --policy BELEID --results XML --run-id ID --phase FASE
                             --not-before EPOCH [--not-after EPOCH] [--hostname NAAM]
                             --owner-uid UID --out SAMENVATTING.json
        Valideert het resultaatbestand volgens de volledigheidscriteria (zie
        docs/INTERFACES.md, "CIS-audit") en schrijft een samenvatting (JSON, 0600).
        Drukt '<pass> <fail> <notapplicable> <onzeker> <informatief>' af.
    cis_results.py compare --policy BELEID --before SAMENVATTING --after SAMENVATTING
                           --out VERGELIJKING.json
        Vergelijkt twee samenvattingen van dezelfde uitvoering per regel. Drukt
        '<regressies> <verbeteringen> <bestaand> <bewust> <onzeker>' af.
    cis_results.py section --run-dir MAP --out SECTIE.json
        Stelt uit de samenvattingen en vergelijkingen in MAP de rapportsectie 'cis'
        samen (integratiepunt voor het JSON-rapport van #11).

Exitcode 0: geldig en volledig (summarize), vergelijkbaar (compare) of geschreven
(section). Exitcode 1: ongeldig, onvolledig of niet vergelijkbaar; de reden staat op
stderr. Exitcode 2: verkeerd gebruik.
"""

import argparse
import datetime
import hashlib
import json
import os
import re
import socket
import stat
import sys
import xml.etree.ElementTree as ET

# Gedeelde strikte JSON-lezer van lib/py/policy.py (#7); geen bytecode in de installatiemap.
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from policy import PolicyError, _keys, load  # noqa: E402  (eigen map, geen externe module)

XCCDF_NS = "http://checklists.nist.gov/xccdf/1.2"
RULE_PREFIX = "xccdf_org.ssgproject.content_rule_"
PROFILE_PREFIX = "xccdf_org.ssgproject.content_profile_"
FIXED_PROFILE = "cis_level1_workstation"
PHASES = ("baseline", "final", "post-reboot", "diagnostic")
MAX_RESULTS_BYTES = 256 * 1024 * 1024
MAX_SUMMARY_BYTES = 32 * 1024 * 1024
RULE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,199}$")
RUN_ID_RE = re.compile(r"^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$")
OWNER_RE = re.compile(r"^#[1-9][0-9]{0,5}$")

# XCCDF 1.2-resultaattypen en hun betekenis voor Primous.
COMPLIANT = ("pass", "fixed")  # daadwerkelijk beoordeeld, voldoet
DEVIATION = ("fail",)  # daadwerkelijk beoordeeld, afwijking
UNASSESSED = ("error", "unknown", "notchecked")  # niet beoordeeld: onzekerheid
NOT_APPLICABLE = ("notapplicable",)
INFORMATIONAL = ("informational",)
NOT_SELECTED = ("notselected",)
RESULT_TYPES = COMPLIANT + DEVIATION + UNASSESSED + NOT_APPLICABLE + INFORMATIONAL + NOT_SELECTED


class AuditError(Exception):
    """Het rapport is ongeldig, onvolledig of niet vergelijkbaar."""


def _tag(el):
    return el.tag.rsplit("}", 1)[-1]


def _x(name):
    return f"{{{XCCDF_NS}}}{name}"


# --- Beleid ---------------------------------------------------------------------


def cis_policy(path):
    """Leest policy/cis.json strikt. Het profiel ligt vast (Epic #6); tailoring is uitgesloten."""
    doc = load(path)
    _keys(doc, ("schema_version", "profile", "tailoring", "completeness", "deliberate_deviations"))
    if doc["profile"] != FIXED_PROFILE:
        raise PolicyError(f"'profile' moet '{FIXED_PROFILE}' zijn (vast profiel, besluit in Epic #6)")
    if doc["tailoring"] != "none":
        raise PolicyError("'tailoring' moet 'none' zijn (geen tailoring, besluit in Epic #6)")
    comp = doc["completeness"]
    if not isinstance(comp, dict):
        raise PolicyError("'completeness' moet een object zijn")
    _keys(comp, ("max_error_unknown",))
    if type(comp["max_error_unknown"]) is not int or not 0 <= comp["max_error_unknown"] <= 10000:
        raise PolicyError("'completeness.max_error_unknown' moet een geheel getal >= 0 zijn")
    devs = doc["deliberate_deviations"]
    if not isinstance(devs, list):
        raise PolicyError("'deliberate_deviations' moet een lijst zijn")
    seen = set()
    for dev in devs:
        if not isinstance(dev, dict):
            raise PolicyError("iedere bewuste afwijking moet een object zijn")
        _keys(dev, ("rule", "owner", "status", "reason", "evidence"))
        if not isinstance(dev["rule"], str) or not RULE_RE.match(dev["rule"]):
            raise PolicyError(f"ongeldige regelnaam {dev['rule']!r}")
        if dev["rule"] in seen:
            raise PolicyError(f"regel {dev['rule']} staat dubbel in 'deliberate_deviations'")
        seen.add(dev["rule"])
        if not isinstance(dev["owner"], str) or not OWNER_RE.match(dev["owner"]):
            raise PolicyError(f"ongeldige eigenaar voor {dev['rule']} (verwacht '#<issue>')")
        if dev["status"] not in ("proposed", "approved"):
            raise PolicyError(f"status van {dev['rule']} moet 'proposed' of 'approved' zijn")
        if dev["evidence"] not in ("BEWEZEN", "AANNAME", "NOG TE TESTEN"):
            raise PolicyError(f"bewijsniveau van {dev['rule']} moet BEWEZEN, AANNAME of NOG TE TESTEN zijn")
        for key in ("reason",):
            if not isinstance(dev[key], str) or not dev[key].strip() or len(dev[key]) > 500 or "\n" in dev[key]:
                raise PolicyError(f"ongeldige '{key}' voor {dev['rule']}")
    return doc


# --- Resultaatbestand -------------------------------------------------------------


def _check_file(path, owner_uid, not_before):
    try:
        st = os.lstat(path)
    except OSError:
        raise AuditError(f"resultaatbestand {path} ontbreekt") from None
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        raise AuditError(f"resultaatbestand {path} is geen gewoon bestand (of is een symlink)")
    if st.st_uid != owner_uid:
        raise AuditError(f"resultaatbestand {path} is niet van uid {owner_uid}")
    if st.st_mode & 0o077:
        raise AuditError(f"resultaatbestand {path} is leesbaar of schrijfbaar voor groep of anderen")
    if st.st_mtime < not_before:
        raise AuditError("resultaatbestand is ouder dan het begin van deze auditfase (oud rapport)")
    if st.st_size == 0:
        raise AuditError("resultaatbestand is leeg")
    if st.st_size > MAX_RESULTS_BYTES:
        raise AuditError("resultaatbestand is te groot")


def _parse_time(value, name):
    if not value:
        raise AuditError(f"TestResult mist {name}")
    if value.endswith("Z"):
        value = value[:-1] + "+00:00"  # Python 3.10 (Ubuntu 22.04) kent 'Z' niet
    try:
        dt = datetime.datetime.fromisoformat(value)
    except ValueError:
        raise AuditError(f"ongeldige {name} '{value}'") from None
    if dt.tzinfo is None:
        # AANNAME: oscap schrijft lokale tijd met offset; zonder offset geldt de lokale tijd.
        dt = dt.astimezone()
    return dt.timestamp(), dt.astimezone(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _read_xml(path):
    with open(path, "rb") as fh:
        data = fh.read(MAX_RESULTS_BYTES + 1)
    # Geen DTD's of entiteiten (geen defusedxml in de standaardbibliotheek): weigeren.
    if b"<!DOCTYPE" in data or b"<!ENTITY" in data:
        raise AuditError("resultaatbestand bevat een DOCTYPE of ENTITY; geweigerd")
    try:
        return ET.fromstring(data), hashlib.sha256(data).hexdigest()
    except ET.ParseError as exc:
        raise AuditError(f"onleesbaar of onvolledig XML ({exc})") from None


def summarize(args, policy):
    if args.phase not in PHASES:
        raise AuditError(f"onbekende fase '{args.phase}'")
    if not RUN_ID_RE.match(args.run_id):
        raise AuditError(f"ongeldig uitvoerings-ID '{args.run_id}'")
    _check_file(args.results, args.owner_uid, args.not_before)
    root, digest = _read_xml(args.results)

    # C3: structuur, profiel, tailoring, tijdvenster en systeem.
    if root.tag != _x("Benchmark"):
        raise AuditError(f"root-element is {root.tag}, verwacht XCCDF 1.2 Benchmark")
    benchmark_id = root.get("id") or ""
    version_el = root.find(_x("version"))
    benchmark_version = (version_el.text or "").strip() if version_el is not None else ""
    if not benchmark_id or not benchmark_version:
        raise AuditError("Benchmark mist id of version")
    tests = root.findall(_x("TestResult"))
    if len(tests) != 1:
        raise AuditError(f"verwacht precies één TestResult, gevonden: {len(tests)}")
    tr = tests[0]
    for el in root.iter():
        if "tailoring" in _tag(el).lower():
            raise AuditError("resultaat bevat tailoring; Primous gebruikt geen tailoring")
    prof = tr.find(_x("profile"))
    profile_idref = prof.get("idref", "") if prof is not None else ""
    expected = PROFILE_PREFIX + policy["profile"]
    if profile_idref.endswith("_customized") or "tailor" in profile_idref:
        raise AuditError(f"profiel '{profile_idref}' is een tailoringprofiel; geweigerd")
    if profile_idref != expected:
        raise AuditError(f"profiel is '{profile_idref or 'onbekend'}', verwacht '{expected}'")
    start_ts, start_utc = _parse_time(tr.get("start-time"), "start-time")
    end_ts, end_utc = _parse_time(tr.get("end-time"), "end-time")
    if end_ts < start_ts:
        raise AuditError("end-time ligt vóór start-time")
    if start_ts < args.not_before:
        raise AuditError("audit is gestart vóór deze auditfase (oud of verkeerd rapport)")
    not_after = args.not_after if args.not_after is not None else datetime.datetime.now().timestamp()
    if end_ts > not_after + 1:
        raise AuditError("audit eindigt na het controlemoment (tijd klopt niet)")
    targets = [(t.text or "").strip() for t in tr.findall(_x("target"))]
    hostname = args.hostname if args.hostname is not None else socket.gethostname()
    if hostname not in targets:
        raise AuditError(f"rapport hoort niet bij dit systeem (target {targets or 'ontbreekt'}, verwacht {hostname})")

    # C4: iedere regel precies één geldige uitslag; iedere uitslag hoort bij een regel.
    rule_ids = {el.get("id") for el in root.iter(_x("Rule"))}
    rule_ids.discard(None)
    if not rule_ids:
        raise AuditError("Benchmark bevat geen regels")
    results = {}
    for rr in tr.findall(_x("rule-result")):
        idref = rr.get("idref") or ""
        if idref not in rule_ids:
            raise AuditError(f"uitslag voor onbekende regel '{idref}'")
        if idref in results:
            raise AuditError(f"regel '{idref}' heeft meer dan één uitslag")
        res = rr.findall(_x("result"))
        if len(res) != 1 or (res[0].text or "").strip() not in RESULT_TYPES:
            raise AuditError(f"regel '{idref}' heeft geen geldige uitslag")
        results[idref] = res[0].text.strip()
    missing = rule_ids - set(results)
    if missing:
        raise AuditError(f"{len(missing)} regel(s) zonder uitslag (afgebroken audit), o.a. {sorted(missing)[0]}")

    counts = dict.fromkeys(RESULT_TYPES, 0)
    for value in results.values():
        counts[value] += 1
    selected = len(results) - counts["notselected"]
    assessed = sum(counts[r] for r in COMPLIANT + DEVIATION)
    error_unknown = counts["error"] + counts["unknown"]
    # C5–C7: volledigheid.
    if selected == 0:
        raise AuditError("bevat geen geselecteerde CIS-regels")
    if assessed == 0:
        raise AuditError("bevat uitsluitend niet-beoordeelde of niet-toepasselijke regels")
    limit = policy["completeness"]["max_error_unknown"]
    if error_unknown > limit:
        raise AuditError(f"{error_unknown} regel(s) met uitslag error/unknown (toegestaan: {limit}); audit onvolledig")

    short = {_short(k): v for k, v in results.items() if v != "notselected"}
    return {
        "schema_version": 1,
        "run_id": args.run_id,
        "phase": args.phase,
        "profile": policy["profile"],
        "profile_idref": profile_idref,
        "tailoring": "none",
        "benchmark": {"id": benchmark_id, "version": benchmark_version},
        "target": hostname,
        "started_at": start_utc,
        "finished_at": end_utc,
        "results_file": os.path.abspath(args.results),
        "results_sha256": digest,
        "complete": True,
        "counts": {k: counts[k] for k in RESULT_TYPES},
        "totals": {
            "selected": selected,
            "assessed": assessed,
            "deviations": counts["fail"],
            "not_applicable": counts["notapplicable"],
            "unassessed": sum(counts[r] for r in UNASSESSED),
            "informational": counts["informational"],
        },
        "rules": dict(sorted(short.items())),
    }


def _short(rule_id):
    return rule_id[len(RULE_PREFIX):] if rule_id.startswith(RULE_PREFIX) else rule_id


# --- Vergelijking -----------------------------------------------------------------


def _read_json(path):
    try:
        if os.path.islink(path) or not os.path.isfile(path):
            raise AuditError(f"{path} ontbreekt of is geen gewoon bestand")
        with open(path, "rb") as fh:
            data = fh.read(MAX_SUMMARY_BYTES + 1)
        if len(data) > MAX_SUMMARY_BYTES:
            raise AuditError(f"{path} is te groot")
        doc = json.loads(data.decode("utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise AuditError(f"{path} is onleesbaar ({exc})") from None
    if not isinstance(doc, dict):
        raise AuditError(f"{path} is geen JSON-object")
    return doc


def _load_summary(path):
    doc = _read_json(path)
    if not isinstance(doc, dict) or doc.get("schema_version") != 1 or doc.get("complete") is not True:
        raise AuditError(f"samenvatting {path} is ongeldig of onvolledig")
    if not isinstance(doc.get("rules"), dict) or doc.get("phase") not in PHASES:
        raise AuditError(f"samenvatting {path} is ongeldig")
    return doc


def compare(before, after, policy):
    for key in ("run_id", "profile", "benchmark"):
        if before.get(key) != after.get(key):
            raise AuditError(f"audits zijn niet vergelijkbaar: '{key}' verschilt")
    b_rules, a_rules = before["rules"], after["rules"]
    removed = sorted(set(b_rules) - set(a_rules))
    added = sorted(set(a_rules) - set(b_rules))
    if removed or added:
        raise AuditError(
            f"audits zijn niet vergelijkbaar: andere regelset ({len(removed)} verdwenen, {len(added)} nieuw)"
        )
    approved = {d["rule"] for d in policy["deliberate_deviations"] if d["status"] == "approved"}
    proposed = {d["rule"] for d in policy["deliberate_deviations"] if d["status"] == "proposed"}
    cats = {k: [] for k in ("regressions", "improvements", "existing", "deliberate", "uncertain", "changed_other")}
    for rule in sorted(a_rules):
        b, a = b_rules[rule], a_rules[rule]
        if a in DEVIATION and rule in approved:
            cats["deliberate"].append({"rule": rule, "before": b, "after": a})
        elif a in DEVIATION and b in DEVIATION:
            cats["existing"].append({"rule": rule, "before": b, "after": a})
        elif a in DEVIATION:
            entry = {"rule": rule, "before": b, "after": a}
            if rule in proposed:
                entry["note"] = "voorgestelde bewuste afwijking, nog niet goedgekeurd"
            cats["regressions"].append(entry)
        elif a in COMPLIANT and b not in COMPLIANT:
            cats["improvements"].append({"rule": rule, "before": b, "after": a})
        elif a in UNASSESSED:
            cats["uncertain"].append({"rule": rule, "before": b, "after": a})
        elif a != b:
            cats["changed_other"].append({"rule": rule, "before": b, "after": a})
    return {
        "schema_version": 1,
        "run_id": after["run_id"],
        "from_phase": before["phase"],
        "to_phase": after["phase"],
        "from_sha256": before.get("results_sha256"),
        "to_sha256": after.get("results_sha256"),
        "comparable": True,
        "counts": {k: len(v) for k, v in cats.items()},
        **cats,
    }


# --- Rapportsectie ------------------------------------------------------------------


def section(run_dir):
    phases = {}
    for phase in PHASES:
        path = os.path.join(run_dir, phase, "summary.json")
        if os.path.lexists(path):
            raw = _read_json(path)
            if raw.get("complete") is False:
                phases[phase] = {"complete": False, "reason": str(raw.get("reason", ""))}
                continue
            doc = _load_summary(path)
            keys = ("started_at", "finished_at", "results_sha256", "totals", "counts")
            phases[phase] = {"complete": True} | {k: doc[k] for k in keys}
            phases[phase]["results_file"] = doc["results_file"]
            phases[phase]["benchmark"] = doc["benchmark"]
            phases[phase]["profile"] = doc["profile"]
            phases[phase]["tailoring"] = doc["tailoring"]
    comparisons = []
    for name in sorted(os.listdir(run_dir)):
        if name.startswith("compare-") and name.endswith(".json"):
            path = os.path.join(run_dir, name)
            doc = _read_json(path)
            comparisons.append({k: doc[k] for k in ("from_phase", "to_phase", "counts")} | {
                "regressions": [e["rule"] for e in doc["regressions"]],
                "uncertain": [e["rule"] for e in doc["uncertain"]],
            })
    if not phases:
        raise AuditError(f"geen auditsamenvattingen in {run_dir}")
    return {
        "schema_version": 1,
        "module": "cis",
        "phases": phases,
        "comparisons": comparisons,
        # Integratiepunt #11: deze inhoud wordt 'sections.cis' van het JSON-rapport.
        "report_integration": "not_implemented",
    }


# --- Uitvoer ------------------------------------------------------------------------


def write_json(path, doc):
    tmp = f"{path}.tmp-{os.getpid()}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(doc, fh, indent=2, sort_keys=True)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except BaseException:
        if os.path.lexists(tmp):
            os.unlink(tmp)
        raise


def _parser():
    p = argparse.ArgumentParser(prog="cis_results.py", add_help=False)
    sub = p.add_subparsers(dest="cmd")
    pol = sub.add_parser("policy", add_help=False)
    pol.add_argument("policy")
    s = sub.add_parser("summarize", add_help=False)
    s.add_argument("--policy", required=True)
    s.add_argument("--results", required=True)
    s.add_argument("--run-id", required=True)
    s.add_argument("--phase", required=True)
    s.add_argument("--not-before", required=True, type=int)
    s.add_argument("--not-after", type=int)
    s.add_argument("--hostname")
    s.add_argument("--owner-uid", required=True, type=int)
    s.add_argument("--out", required=True)
    c = sub.add_parser("compare", add_help=False)
    c.add_argument("--policy", required=True)
    c.add_argument("--before", required=True)
    c.add_argument("--after", required=True)
    c.add_argument("--out", required=True)
    sec = sub.add_parser("section", add_help=False)
    sec.add_argument("--run-dir", required=True)
    sec.add_argument("--out", required=True)
    return p


class _Usage(Exception):
    pass


def main(argv):
    parser = _parser()
    parser.error = lambda msg: (_ for _ in ()).throw(_Usage(msg))
    try:
        args = parser.parse_args(argv)
        if args.cmd is None:
            raise _Usage("subcommando ontbreekt")
    except _Usage as exc:
        print(f"{exc}\n{__doc__}", file=sys.stderr)
        return 2
    try:
        if args.cmd == "policy":
            doc = cis_policy(args.policy)
            print(f"{doc['profile']}\t{doc['tailoring']}\t{doc['completeness']['max_error_unknown']}")
        elif args.cmd == "summarize":
            policy = cis_policy(args.policy)
            try:
                summary = summarize(args, policy)
            except AuditError as exc:
                # Onvolledige audit ook vastleggen (reden), zodat het rapport het toont.
                write_json(args.out, {"schema_version": 1, "run_id": args.run_id, "phase": args.phase,
                                      "complete": False, "reason": str(exc)})
                raise
            write_json(args.out, summary)
            t = summary["totals"]
            print(t["assessed"] - t["deviations"], t["deviations"], t["not_applicable"], t["unassessed"],
                  t["informational"])
        elif args.cmd == "compare":
            policy = cis_policy(args.policy)
            result = compare(_load_summary(args.before), _load_summary(args.after), policy)
            write_json(args.out, result)
            n = result["counts"]
            print(n["regressions"], n["improvements"], n["existing"], n["deliberate"], n["uncertain"])
            for entry in result["regressions"]:
                print(f"regressie\t{entry['rule']}\t{entry['before']}->{entry['after']}\t{entry.get('note', '')}")
        elif args.cmd == "section":
            write_json(args.out, section(args.run_dir))
    except PolicyError as exc:
        print(f"Ongeldig CIS-beleid: {exc}", file=sys.stderr)
        return 1
    except AuditError as exc:
        print(str(exc), file=sys.stderr)
        return 1
    except OSError as exc:
        print(f"bestandsfout: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
