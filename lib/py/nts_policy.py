#!/usr/bin/env python3
"""NTS en klokvertrouwen (issue #18, besluit B5): providerdata, chrony-configuratie,
klokaannemelijkheid en synchronisatiecriteria.

Altijd aanroepen met ``python3 -I``; alleen de standaardbibliotheek.

Subcommando's (uitvoer op stdout, fouten als ``nts: FOUT: ...`` op stderr):

  check-providers [--file F]             valideert policy/nts-providers.json
  eligible --order IDS [--lines] [--file F]
                                         bruikbare providers in volgorde (JSON of een per regel)
  render-chrony --order IDS --min-sources N [--file F]
                                         volledige /etc/chrony/chrony.conf (alleen NTS-bronnen)
  lint-chrony PAD [--min-sources N] [--file F]
                                         weigert iedere verzwakking of ongeautoriseerde bron
  network-policy [--file F]              genereert policy/network/nts.json
  check-network-policy PAD [--file F]    vergelijkt PAD met de gegenereerde inhoud
  clock-check [--root PREFIX] [--now EPOCH] [--file F]
                                         aannemelijkheid van de systeemklok (JSON, exit 0/1)
  sync-status --tracking PAD --sources PAD --authdata PAD --min-sources N [--file F]
                                         beoordeelt `chronyc -c`-uitvoer (JSON, exit 0/1)
  parse-utc TEKST                        UTC-tijd (JJJJ-MM-DDTUU:MM:SSZ) naar epoch
  set-clock --utc TEKST [--root PREFIX] [--now EPOCH] [--file F]
                                         handmatige correctie van de systeemklok (nooit de RTC)

Exitcodes: 0 gelukt, 1 controle negatief of geweigerd, 2 ongeldig gebruik of invoer.
"""

import argparse
import calendar
import email.utils
import glob
import json
import os
import re
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_FILE = os.path.join(HERE, "..", "..", "policy", "nts-providers.json")
MAX_BYTES = 256 * 1024
EVIDENCE = ("verified", "official", "unconfirmed")
REQUIRED_PROPERTIES = ("nts", "certificate", "chrony_compatible", "privacy", "european_jurisdiction")
ID_RE = re.compile(r"^[a-z][a-z0-9_]{0,31}$")
HOST_RE = re.compile(r"^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")
DECISION_RE = re.compile(r"^M-[A-Z]+[0-9]+$")
UTC_RE = re.compile(r"^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})Z$")
MIN_SOURCES_FLOOR = 3
DAY = 86400
MANAGED_HEADER = "# Beheerd door Primous (#18). Niet handmatig wijzigen; zie docs/NTS.md.\n"


class Invalid(Exception):
    """Ongeldige invoer of geweigerde handeling."""


# --- strikte JSON ------------------------------------------------------------


def _no_dupes(pairs):
    out = {}
    for key, value in pairs:
        if key in out:
            raise Invalid(f"dubbele sleutel: {key!r}")
        out[key] = value
    return out


def _no_constants(name):
    raise Invalid(f"niet toegestaan in JSON: {name}")


def load_json_text(text):
    try:
        return json.loads(text, object_pairs_hook=_no_dupes, parse_constant=_no_constants)
    except ValueError as exc:
        raise Invalid(f"ongeldige JSON: {exc}") from None


def load_json_file(path):
    if os.path.islink(path) or not os.path.isfile(path):
        raise Invalid(f"geen gewoon bestand: {path}")
    if os.path.getsize(path) > MAX_BYTES:
        raise Invalid(f"bestand te groot: {path}")
    with open(path, "rb") as handle:
        raw = handle.read(MAX_BYTES + 1)
    try:
        return load_json_text(raw.decode("utf-8"))
    except UnicodeDecodeError:
        raise Invalid(f"geen UTF-8: {path}") from None


def _keys(obj, where, required):
    if not isinstance(obj, dict):
        raise Invalid(f"{where}: object verwacht")
    unknown = set(obj) - set(required)
    if unknown:
        raise Invalid(f"{where}: onbekende sleutel(s): {', '.join(sorted(unknown))}")
    missing = [k for k in required if k not in obj]
    if missing:
        raise Invalid(f"{where}: ontbrekende sleutel(s): {', '.join(missing)}")


def _text(value, where, maximum=512):
    if not isinstance(value, str) or not value or len(value) > maximum or any(ord(c) < 32 for c in value):
        raise Invalid(f"{where}: niet-lege tekst zonder stuurtekens verwacht")
    return value


def _int(value, where, low, high):
    if isinstance(value, bool) or not isinstance(value, int) or not low <= value <= high:
        raise Invalid(f"{where}: geheel getal {low}-{high} verwacht")
    return value


# --- providerdata ------------------------------------------------------------


def validate_providers(data):
    _keys(data, "providerbestand",
          ("schema_version", "owner", "reference_date", "description", "clock", "sync", "providers"))
    if data["schema_version"] != 1 or isinstance(data["schema_version"], bool):
        raise Invalid("schema_version: 1 verwacht")
    _text(data["owner"], "owner")
    _text(data["description"], "description", 2048)
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", str(data["reference_date"])):
        raise Invalid("reference_date: JJJJ-MM-DD verwacht")
    clock = data["clock"]
    _keys(clock, "clock", ("release_floor", "max_offline_days", "decision"))
    parse_utc(clock["release_floor"])
    _int(clock["max_offline_days"], "clock.max_offline_days", 1, 3650)
    _text(clock["decision"], "clock.decision")
    sync = data["sync"]
    _keys(sync, "sync", ("max_offset_ms", "max_root_distance_ms", "min_providers", "retries",
                         "retry_pause_seconds", "poll_interval_seconds", "decision"))
    _int(sync["max_offset_ms"], "sync.max_offset_ms", 1, 1000)
    _int(sync["max_root_distance_ms"], "sync.max_root_distance_ms", 1, 5000)
    _int(sync["min_providers"], "sync.min_providers", 2, 8)
    _int(sync["retries"], "sync.retries", 0, 10)
    _int(sync["retry_pause_seconds"], "sync.retry_pause_seconds", 0, 600)
    _int(sync["poll_interval_seconds"], "sync.poll_interval_seconds", 1, 60)
    _text(sync["decision"], "sync.decision")
    providers = data["providers"]
    if not isinstance(providers, list) or not 1 <= len(providers) <= 8:
        raise Invalid("providers: 1 tot 8 providers verwacht")
    seen_ids, seen_hosts = set(), set()
    for index, provider in enumerate(providers):
        where = f"providers[{index}]"
        _keys(provider, where, ("id", "name", "jurisdiction", "sources", "properties",
                                "open_decisions", "notes"))
        if not isinstance(provider["id"], str) or not ID_RE.match(provider["id"]) or provider["id"] in seen_ids:
            raise Invalid(f"{where}.id: ongeldig of dubbel")
        seen_ids.add(provider["id"])
        _text(provider["name"], f"{where}.name", 64)
        if not isinstance(provider["jurisdiction"], str) or not re.fullmatch(r"[A-Z]{2}", provider["jurisdiction"]):
            raise Invalid(f"{where}.jurisdiction: landcode verwacht")
        sources = provider["sources"]
        if not isinstance(sources, list) or not 1 <= len(sources) <= 4:
            raise Invalid(f"{where}.sources: 1 tot 4 bronnen verwacht")
        for sindex, entry in enumerate(sources):
            swhere = f"{where}.sources[{sindex}]"
            _keys(entry, swhere, ("host", "evidence", "source"))
            if not isinstance(entry["host"], str) or not HOST_RE.match(entry["host"]):
                raise Invalid(f"{swhere}.host: hostnaam in kleine letters verwacht (geen IP-adres)")
            if entry["host"] in seen_hosts:
                raise Invalid(f"{swhere}.host: dubbel")
            seen_hosts.add(entry["host"])
            if entry["evidence"] not in EVIDENCE:
                raise Invalid(f"{swhere}.evidence: een van {', '.join(EVIDENCE)}")
            _text(entry["source"], f"{swhere}.source")
        props = provider["properties"]
        _keys(props, f"{where}.properties", REQUIRED_PROPERTIES)
        for name in REQUIRED_PROPERTIES:
            pwhere = f"{where}.properties.{name}"
            _keys(props[name], pwhere, ("value", "evidence", "source"))
            if props[name]["value"] not in (True, False, None):
                raise Invalid(f"{pwhere}.value: true, false of null verwacht")
            if props[name]["evidence"] not in EVIDENCE:
                raise Invalid(f"{pwhere}.evidence: ongeldig")
            if props[name]["value"] is None and props[name]["evidence"] == "verified":
                raise Invalid(f"{pwhere}: een geverifieerde eigenschap heeft een waarde")
            _text(props[name]["source"], f"{pwhere}.source")
        if not isinstance(provider["open_decisions"], list) or any(
                not isinstance(d, str) or not DECISION_RE.match(d) for d in provider["open_decisions"]):
            raise Invalid(f"{where}.open_decisions: lijst met beslispunten (M-...) verwacht")
        if not isinstance(provider["notes"], list):
            raise Invalid(f"{where}.notes: lijst verwacht")
        for nindex, note in enumerate(provider["notes"]):
            _text(note, f"{where}.notes[{nindex}]", 1024)
    return data


def load_providers(path):
    return validate_providers(load_json_file(path))


def provider_by_id(data, pid):
    for provider in data["providers"]:
        if provider["id"] == pid:
            return provider
    raise Invalid(f"onbekende provider: {pid}")


def eligibility(provider):
    reasons = []
    for name in REQUIRED_PROPERTIES:
        prop = provider["properties"][name]
        if prop["value"] is not True:
            reasons.append(f"{name}: {'onbekend' if prop['value'] is None else 'voldoet niet'}")
        elif prop["evidence"] != "verified":
            reasons.append(f"{name}: niet geverifieerd ({prop['evidence']})")
    for entry in provider["sources"]:
        if entry["evidence"] != "verified":
            reasons.append(f"bron {entry['host']}: niet geverifieerd ({entry['evidence']})")
    for decision in provider["open_decisions"]:
        reasons.append(f"open beslispunt {decision}")
    return reasons


def parse_order(text, data):
    order = [part for part in text.split(",") if part]
    if not order or len(order) != len(set(order)):
        raise Invalid("--order: niet-lege lijst zonder dubbele providers verwacht")
    for pid in order:
        provider_by_id(data, pid)
    return order


def eligible_ids(data, order):
    return [pid for pid in order if not eligibility(provider_by_id(data, pid))]


def cmd_eligible(args):
    data = load_providers(args.file)
    order = parse_order(args.order, data)
    result = {"eligible": [], "rejected": []}
    for pid in order:
        reasons = eligibility(provider_by_id(data, pid))
        if reasons:
            result["rejected"].append({"id": pid, "reasons": reasons})
        else:
            result["eligible"].append(pid)
    if args.lines:
        for pid in result["eligible"]:
            print(pid)
        for entry in result["rejected"]:
            print(f"# {entry['id']}: {'; '.join(entry['reasons'])}", file=sys.stderr)
        return 0
    print(json.dumps(result, ensure_ascii=False, sort_keys=True))
    return 0


# --- chrony ------------------------------------------------------------------


def _min_sources(text):
    if not re.fullmatch(r"[0-9]{1,2}", str(text)) or int(text) < MIN_SOURCES_FLOOR:
        raise Invalid(f"--min-sources: minimaal {MIN_SOURCES_FLOOR}")
    return int(text)


def render_chrony(data, order, min_sources):
    hosts = []
    for pid in order:
        provider = provider_by_id(data, pid)
        if eligibility(provider):
            raise Invalid(f"provider {pid} is niet bruikbaar")
        hosts.extend(entry["host"] for entry in provider["sources"])
    if len(hosts) < min_sources:
        raise Invalid(f"te weinig bronnen ({len(hosts)}) voor minsources {min_sources}")
    lines = [MANAGED_HEADER.rstrip("\n"),
             "# Alleen NTS-bronnen van goedgekeurde providers; geen pools, geen DHCP-bronnen,",
             "# geen andere configuratiemappen. Certificaatvalidatie blijft altijd aan."]
    lines += [f"server {host} iburst nts" for host in hosts]
    lines += [
        "authselectmode require",
        f"minsources {min_sources}",
        "makestep 1 3",
        "rtcsync",
        "ntsdumpdir /var/lib/chrony",
        "driftfile /var/lib/chrony/chrony.drift",
        "leapsectz right/UTC",
        "cmdport 0",
    ]
    return "\n".join(lines) + "\n"


ALLOWED_DIRECTIVES = {"server", "authselectmode", "minsources", "makestep", "rtcsync",
                      "ntsdumpdir", "driftfile", "leapsectz", "cmdport"}


def lint_chrony(text, data, min_sources):
    errors = []
    allowed_hosts = {}
    for provider in data["providers"]:
        if not eligibility(provider):
            for entry in provider["sources"]:
                allowed_hosts[entry["host"]] = provider["id"]
    seen = {}
    servers = []
    for number, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#") or line.startswith("!") or line.startswith(";"):
            continue
        words = line.split()
        directive = words[0].lower()
        if directive not in ALLOWED_DIRECTIVES:
            errors.append(f"regel {number}: directief {directive} niet toegestaan")
            continue
        if directive == "server":
            if len(words) < 2:
                errors.append(f"regel {number}: server zonder naam")
                continue
            host, options = words[1], words[2:]
            if "nts" not in options:
                errors.append(f"regel {number}: bron {host} zonder nts (geen onbeveiligde NTP)")
            if any(opt not in ("iburst", "nts") for opt in options):
                errors.append(f"regel {number}: niet-toegestane optie bij {host}")
            if host not in allowed_hosts:
                errors.append(f"regel {number}: bron {host} niet goedgekeurd of niet geverifieerd")
            servers.append(host)
            continue
        if directive in seen:
            errors.append(f"regel {number}: {directive} dubbel")
        seen[directive] = words[1:]
    if seen.get("authselectmode") != ["require"]:
        errors.append("authselectmode require ontbreekt")
    value = seen.get("minsources", [""])
    if len(value) != 1 or not value[0].isdigit() or int(value[0]) < min_sources:
        errors.append(f"minsources ontbreekt of is lager dan {min_sources}")
    elif len(servers) < int(value[0]):
        errors.append("minder bronnen dan minsources")
    if len(servers) != len(set(servers)):
        errors.append("dubbele bron")
    if seen.get("cmdport") != ["0"]:
        errors.append("cmdport 0 ontbreekt (geen netwerkbesturing van chronyd)")
    return errors


# --- netwerkbestemmingen (contract #9) ----------------------------------------


def network_policy(data):
    destinations = []
    for provider in data["providers"]:
        hosts = [e["host"] for e in provider["sources"] if e["evidence"] in ("verified", "official")]
        if not hosts:
            continue
        destinations.append({"purpose": f"NTS-KE {provider['name']}", "protocol": "tcp",
                             "port": 4460, "hosts": hosts, "dynamic": True})
        destinations.append({"purpose": f"NTP met NTS {provider['name']}", "protocol": "udp",
                             "port": 123, "hosts": hosts, "dynamic": True})
    return {"schema_version": 1, "module": "nts", "destinations": destinations}


# --- klokaannemelijkheid -------------------------------------------------------


def parse_utc(text):
    match = UTC_RE.match(text) if isinstance(text, str) else None
    if not match:
        raise Invalid("UTC-tijd in de vorm JJJJ-MM-DDTUU:MM:SSZ verwacht")
    try:
        parsed = time.strptime(text, "%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        raise Invalid("ongeldige datum of tijd") from None
    return calendar.timegm(parsed)


def format_utc(epoch):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(epoch))


def floor_sources(root, data):
    """Ondergrenzen voor de systeemtijd: (naam, epoch)."""
    sources = [("release_floor", parse_utc(data["clock"]["release_floor"]))]
    for name, path in (("timesyncd_clock", "/var/lib/systemd/timesync/clock"),
                       ("chrony_drift", "/var/lib/chrony/chrony.drift")):
        full = root + path
        if os.path.isfile(full) and not os.path.islink(full):
            sources.append((name, int(os.stat(full).st_mtime)))
    newest = None
    for path in glob.glob(root + "/var/lib/apt/lists/*InRelease"):
        if os.path.islink(path) or not os.path.isfile(path):
            continue
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            for _ in range(64):
                line = handle.readline()
                if not line:
                    break
                if line.startswith("Date:"):
                    try:
                        stamp = email.utils.parsedate_to_datetime(line[5:].strip()).timestamp()
                    except (TypeError, ValueError):
                        break
                    newest = int(stamp) if newest is None else max(newest, int(stamp))
                    break
    if newest is not None:
        sources.append(("apt_inrelease_date", newest))
    return sources


def clock_check(data, root, now):
    sources = floor_sources(root, data)
    lower_name, lower = max(sources, key=lambda item: item[1])
    upper = lower + data["clock"]["max_offline_days"] * DAY
    result = {"now": format_utc(now), "lower_bound": format_utc(lower), "lower_bound_source": lower_name,
              "upper_bound": format_utc(upper), "plausible": lower <= now <= upper}
    if now < lower:
        result["reason"] = f"systeemtijd ligt vóór de ondergrens ({lower_name})"
    elif now > upper:
        result["reason"] = f"systeemtijd ligt meer dan {data['clock']['max_offline_days']} dagen na de ondergrens"
    return result


def _now(args):
    if args.now is None:
        return int(time.time())
    if not re.fullmatch(r"[0-9]{1,12}", args.now):
        raise Invalid("--now: epoch in seconden verwacht")
    return int(args.now)


def _root(args):
    root = args.root or ""
    if root and (not os.path.isabs(root) or ".." in root.split(os.sep)):
        raise Invalid("--root: absoluut pad zonder .. verwacht")
    return root.rstrip("/")


def cmd_set_clock(args):
    """Handmatige correctie (B5): alleen de systeemklok, nooit de RTC (geen timedatectl,
    geen hwclock). In testcontext (PRIMOUS_TEST_ROOT) wordt alleen vastgelegd."""
    data = load_providers(args.file)
    target = parse_utc(args.utc)
    check = clock_check(data, _root(args), target)
    if not check["plausible"]:
        raise Invalid(f"ingevoerde tijd niet aannemelijk: {check['reason']}")
    before = _now(args)
    test_root = os.environ.get("PRIMOUS_TEST_ROOT", "")
    if test_root:
        with open(os.path.join(test_root, "clock-set"), "a", encoding="utf-8") as handle:
            handle.write(f"{target}\n")
    else:
        time.clock_settime(time.CLOCK_REALTIME, float(target))
    print(json.dumps({"set_to": format_utc(target), "offset_seconds": target - before}, sort_keys=True))
    return 0


# --- synchronisatiestatus (chronyc -c) -----------------------------------------


def _csv(text):
    return [line.split(",") for line in text.splitlines() if line.strip()]


def sync_status(data, tracking, sources, authdata, min_sources):
    """Beoordeelt chronyc -c tracking, -c -N sources en -c -N authdata (B5, M-NTS4)."""
    sync = data["sync"]
    reasons = []
    host_provider = {}
    for provider in data["providers"]:
        for entry in provider["sources"]:
            host_provider[entry["host"]] = provider["id"]
    rows = _csv(tracking)
    if len(rows) != 1 or len(rows[0]) < 14:
        return {"synchronized": False, "reasons": ["tracking-uitvoer onleesbaar"]}
    row = rows[0]
    try:
        stratum = int(row[2])
        offset = abs(float(row[4]))
        root_delay, root_dispersion = float(row[10]), float(row[11])
    except ValueError:
        return {"synchronized": False, "reasons": ["tracking-uitvoer onleesbaar"]}
    if row[13] != "Normal":
        reasons.append(f"leap status {row[13]}")
    if not 1 <= stratum <= 15:
        reasons.append(f"stratum {stratum}")
    if row[0].upper() in ("00000000", "7F7F0101") or row[1] in ("", "127.127.1.1"):
        reasons.append("geen externe referentie")
    if offset * 1000 >= sync["max_offset_ms"]:
        reasons.append(f"offset {offset:.6f} s te groot")
    distance = root_delay / 2 + root_dispersion
    if distance * 1000 >= sync["max_root_distance_ms"]:
        reasons.append(f"root distance {distance:.6f} s te groot")
    selectable, current = [], None
    for fields in _csv(sources):
        if len(fields) < 3 or fields[0] != "^":
            continue
        if fields[2] not in host_provider:
            reasons.append(f"ongeautoriseerde bron {fields[2]}")
            continue
        if fields[1] in ("*", "+"):
            selectable.append(fields[2])
        if fields[1] == "*":
            current = fields[2]
    auth = {}
    for fields in _csv(authdata):
        if len(fields) >= 10:
            auth[fields[0]] = fields
    for host in list(selectable):
        fields = auth.get(host)
        try:
            ok = fields is not None and fields[1] == "NTS" and int(fields[8]) > 0
        except ValueError:
            ok = False
        if not ok:
            reasons.append(f"bron {host} niet via NTS geauthenticeerd")
            selectable.remove(host)
    if current is None or current not in selectable:
        reasons.append("geen geauthenticeerde actuele bron")
    if len(selectable) < min_sources:
        reasons.append(f"{len(selectable)} selecteerbare NTS-bronnen, minimaal {min_sources}")
    providers = sorted({host_provider[h] for h in selectable})
    if len(providers) < sync["min_providers"]:
        reasons.append(f"bronnen van {len(providers)} provider(s), minimaal {sync['min_providers']}")
    return {"synchronized": not reasons, "reasons": reasons, "selectable": len(selectable),
            "providers": providers, "offset_seconds": offset, "root_distance_seconds": distance}


def _read(path):
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        return handle.read(MAX_BYTES)


# --- CLI -----------------------------------------------------------------------


def build_parser():
    parser = argparse.ArgumentParser(prog="nts_policy.py")
    sub = parser.add_subparsers(dest="cmd", required=True)

    def with_file(p):
        p.add_argument("--file", default=DEFAULT_FILE)
        return p

    with_file(sub.add_parser("check-providers"))
    p = with_file(sub.add_parser("eligible"))
    p.add_argument("--order", required=True)
    p.add_argument("--lines", action="store_true")
    p = with_file(sub.add_parser("render-chrony"))
    p.add_argument("--order", required=True)
    p.add_argument("--min-sources", required=True)
    p = with_file(sub.add_parser("lint-chrony"))
    p.add_argument("--min-sources", default=str(MIN_SOURCES_FLOOR))
    p.add_argument("path")
    with_file(sub.add_parser("network-policy"))
    p = with_file(sub.add_parser("check-network-policy"))
    p.add_argument("path")
    p = with_file(sub.add_parser("clock-check"))
    p.add_argument("--root")
    p.add_argument("--now")
    p = with_file(sub.add_parser("sync-status"))
    for name in ("--tracking", "--sources", "--authdata", "--min-sources"):
        p.add_argument(name, required=True)
    p = sub.add_parser("parse-utc")
    p.add_argument("text")
    p = with_file(sub.add_parser("set-clock"))
    p.add_argument("--utc", required=True)
    p.add_argument("--root")
    p.add_argument("--now")
    return parser


def main(argv):
    args = build_parser().parse_args(argv)
    try:
        if args.cmd == "check-providers":
            load_providers(args.file)
            return 0
        if args.cmd == "eligible":
            return cmd_eligible(args)
        if args.cmd == "render-chrony":
            data = load_providers(args.file)
            sys.stdout.write(render_chrony(data, parse_order(args.order, data), _min_sources(args.min_sources)))
            return 0
        if args.cmd == "lint-chrony":
            errors = lint_chrony(_read(args.path), load_providers(args.file), _min_sources(args.min_sources))
            for error in errors:
                print(f"nts: FOUT: {error}", file=sys.stderr)
            return 1 if errors else 0
        if args.cmd == "network-policy":
            print(json.dumps(network_policy(load_providers(args.file)), indent=2, ensure_ascii=False))
            return 0
        if args.cmd == "check-network-policy":
            if load_json_file(args.path) != network_policy(load_providers(args.file)):
                print("nts: FOUT: policy/network/nts.json wijkt af van de providerdata", file=sys.stderr)
                return 1
            return 0
        if args.cmd == "clock-check":
            result = clock_check(load_providers(args.file), _root(args), _now(args))
            print(json.dumps(result, ensure_ascii=False, sort_keys=True))
            return 0 if result["plausible"] else 1
        if args.cmd == "sync-status":
            result = sync_status(load_providers(args.file), _read(args.tracking), _read(args.sources),
                                 _read(args.authdata), _min_sources(args.min_sources))
            print(json.dumps(result, ensure_ascii=False, sort_keys=True))
            return 0 if result["synchronized"] else 1
        if args.cmd == "parse-utc":
            print(parse_utc(args.text))
            return 0
        if args.cmd == "set-clock":
            return cmd_set_clock(args)
    except Invalid as exc:
        print(f"nts: FOUT: {exc}", file=sys.stderr)
        return 2
    except OSError as exc:
        print(f"nts: FOUT: {exc.strerror or exc}", file=sys.stderr)
        return 2
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
