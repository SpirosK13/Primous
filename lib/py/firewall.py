#!/usr/bin/env python3
"""Bouwt de strikte nftables-ruleset uit het netwerkbeleid (issue #9, B8).

Altijd uitvoeren met ``python3 -I``; alleen de standaardbibliotheek. Dit programma
leest uitsluitend bestanden en schrijft naar stdout; het wijzigt nooit de firewall.

Gebruik:

    firewall.py check  [BRONNEN]
        Valideert alle beleidsbestanden en drukt per bestemming één regel af:
        '<module><TAB><protocol>/<poort><TAB><static|dynamic><TAB><verified|unverified>'.
    firewall.py render [BRONNEN] --passwd BESTAND [--os-release BESTAND] [--arch ARCH]
        Drukt de volledige ruleset af (tabel 'inet filter', vervangt alleen die tabel).
    firewall.py dynamic-sets [BRONNEN] [--os-release BESTAND] [--arch ARCH]
        Drukt het manifest van de dynamische sets af als JSON (invoer voor de updater).
    firewall.py elements --manifest BESTAND [--max-elements N]
        Leest regels '<host> <adres> <ttl>' van stdin (opgeloste adressen) en drukt
        nft-opdrachten af die de dynamische sets aanvullen met een timeout.

BRONNEN:
    --policy-dir MAP    Netwerkbeleid van de modules (policy/network, één bestand per module)
    --extra-dir MAP     Deploymentuitbreidingen (/etc/primous/network.d); optioneel
    --extra-owner UID   Vereiste eigenaar van de uitbreidingsbestanden (standaard 0)

Contract: docs/INTERFACES.md, sectie "Netwerkbestemmingen en firewall-allowlist".
Het beleid is data, nooit code: strikte JSON (geen dubbele of onbekende sleutels, geen
NaN/Infinity, beperkte grootte), geen symlinks, alle waarden gevalideerd voordat ze in
de ruleset komen. Fail closed: bij iedere fout geen uitvoer en exitcode 1.

Exitcode 0 bij succes, 1 bij ongeldig beleid of ongeldige invoer, 2 bij verkeerd gebruik.
"""

import hashlib
import ipaddress
import json
import os
import re
import stat
import sys

MAX_BYTES = 64 * 1024
MAX_FILES = 64
MAX_DESTINATIONS = 64
MAX_ITEMS = 32
TABLE = "inet filter"

# Grenzen voor de dynamische sets (M9-6): elementtimeout tussen 15 minuten en 24 uur,
# maximaal 64 elementen per set.
MIN_TIMEOUT = 15 * 60
MAX_TIMEOUT = 24 * 60 * 60
DEFAULT_MAX_ELEMENTS = 64

LOG_RATE = "5/minute"
LOG_BURST = 10

MODULE_RE = re.compile(r"^[a-z][a-z0-9_]{0,23}$")
DEPLOY_RE = re.compile(r"^deploy_[a-z0-9][a-z0-9_]{0,16}$")
USER_RE = re.compile(r"^[a-z_][a-z0-9_-]{0,31}$")
ARCH_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,15}$")
RELEASE_RE = re.compile(r"^[0-9]{2}\.04$")
LABEL_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$")
PURPOSE_RE = re.compile(r"^[^\x00-\x1f\x7f\"\\]{1,120}$")

# Poorten die alleen de DNS-module mag gebruiken (B6): 53 nooit, 853 alleen DoT van #17.
PORT_DNS = 53
PORT_DOT = 853
DNS_MODULE = "dns"

DESTINATION_KEYS = {"purpose", "protocol", "port", "addresses", "hosts", "dynamic"}
DESTINATION_OPTIONAL = {"service_users", "verified", "architectures", "releases"}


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


def _read_regular(path, owner=None):
    """Leest een gewoon bestand zonder symlinks te volgen; controleert eigenaar en rechten."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0))
    except OSError as exc:
        raise PolicyError(f"onleesbaar of symlink: {exc.strerror}") from None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise PolicyError("geen gewoon bestand")
        if owner is not None:
            if st.st_uid != owner:
                raise PolicyError(f"eigenaar moet uid {owner} zijn")
            if st.st_mode & 0o022:
                raise PolicyError("bestand is schrijfbaar voor groep of anderen")
        with os.fdopen(fd, "rb", closefd=False) as fh:
            data = fh.read(MAX_BYTES + 1)
    finally:
        os.close(fd)
    if len(data) > MAX_BYTES:
        raise PolicyError("bestand is te groot")
    return data


def _check_dir(path, owner=None):
    try:
        st = os.lstat(path)
    except OSError as exc:
        raise PolicyError(f"map {path} onleesbaar: {exc.strerror}") from None
    if not stat.S_ISDIR(st.st_mode):
        raise PolicyError(f"{path} is geen map (of een symlink)")
    if owner is not None:
        if st.st_uid != owner:
            raise PolicyError(f"map {path}: eigenaar moet uid {owner} zijn")
        if st.st_mode & 0o022:
            raise PolicyError(f"map {path} is schrijfbaar voor groep of anderen")


def _keys(doc, required, optional, where):
    unknown = set(doc) - set(required) - set(optional)
    if unknown:
        raise PolicyError(f"{where}: onbekende sleutel(s): {', '.join(sorted(unknown))}")
    missing = set(required) - set(doc)
    if missing:
        raise PolicyError(f"{where}: ontbrekende sleutel(s): {', '.join(sorted(missing))}")


def _str_list(value, regex, name, where):
    if not isinstance(value, list) or not value or len(value) > MAX_ITEMS:
        raise PolicyError(f"{where}: '{name}' moet een niet-lege lijst zijn (maximaal {MAX_ITEMS})")
    for item in value:
        if not isinstance(item, str) or not regex.match(item):
            raise PolicyError(f"{where}: ongeldige waarde in '{name}'")
    if len(set(value)) != len(value):
        raise PolicyError(f"{where}: '{name}' bevat een waarde dubbel")
    return list(value)


def _address(text, where):
    if not isinstance(text, str) or "/" in text or "%" in text:
        raise PolicyError(f"{where}: ongeldig adres (alleen losse adressen, geen prefixen)")
    try:
        addr = ipaddress.ip_address(text)
    except ValueError:
        raise PolicyError(f"{where}: ongeldig adres") from None
    if not _is_public(addr):
        raise PolicyError(f"{where}: adres {addr} is geen globaal unicastadres")
    return addr


def _is_public(addr):
    if addr.version == 6 and addr.ipv4_mapped is not None:
        return False
    return addr.is_global and not addr.is_multicast


def _hostname(text, where):
    if not isinstance(text, str) or len(text) > 253 or text.endswith("."):
        raise PolicyError(f"{where}: ongeldige hostnaam")
    labels = text.split(".")
    if len(labels) < 2 or not all(LABEL_RE.match(label) for label in labels):
        raise PolicyError(f"{where}: ongeldige hostnaam (alleen kleine letters, cijfers, '-' en '.')")
    if labels[-1].isdigit():
        raise PolicyError(f"{where}: hostnaam lijkt een adres")
    return text


def _destination(module, idx, entry):
    where = f"{module}: bestemming {idx + 1}"
    if not isinstance(entry, dict):
        raise PolicyError(f"{where}: verwacht een object")
    dynamic = entry.get("dynamic")
    if not isinstance(dynamic, bool):
        raise PolicyError(f"{where}: 'dynamic' moet true of false zijn")
    required = {"purpose", "protocol", "port", "dynamic", "hosts" if dynamic else "addresses"}
    _keys(entry, required, DESTINATION_OPTIONAL, where)
    purpose = entry["purpose"]
    if not isinstance(purpose, str) or not PURPOSE_RE.match(purpose):
        raise PolicyError(f"{where}: ongeldige 'purpose' (1-120 tekens, geen stuurtekens of aanhalingstekens)")
    protocol = entry["protocol"]
    if protocol not in ("tcp", "udp"):
        raise PolicyError(f"{where}: 'protocol' moet tcp of udp zijn")
    port = entry["port"]
    if type(port) is not int or not 1 <= port <= 65535:
        raise PolicyError(f"{where}: 'port' moet een geheel getal 1-65535 zijn")
    if port == PORT_DNS:
        raise PolicyError(f"{where}: poort 53 (onversleutelde DNS) is nooit toegestaan")
    if port == PORT_DOT and module != DNS_MODULE:
        raise PolicyError(f"{where}: poort 853 (DoT) is alleen toegestaan in de module {DNS_MODULE}")
    result = {
        "module": module,
        "index": idx,
        "purpose": purpose,
        "protocol": protocol,
        "port": port,
        "dynamic": dynamic,
        "service_users": None,
        "verified": False,
        "architectures": None,
        "releases": None,
    }
    if dynamic:
        result["hosts"] = [_hostname(h, where) for h in _str_list(entry["hosts"], re.compile(r"^.+$"), "hosts", where)]
    else:
        items = _str_list(entry["addresses"], re.compile(r"^.+$"), "addresses", where)
        addrs = [_address(a, where) for a in items]
        if len(set(addrs)) != len(addrs):
            raise PolicyError(f"{where}: 'addresses' bevat een adres dubbel")
        result["addresses"] = addrs
    if "service_users" in entry:
        result["service_users"] = _str_list(entry["service_users"], USER_RE, "service_users", where)
    if "verified" in entry:
        if not isinstance(entry["verified"], bool):
            raise PolicyError(f"{where}: 'verified' moet true of false zijn")
        result["verified"] = entry["verified"]
    if "architectures" in entry:
        result["architectures"] = _str_list(entry["architectures"], ARCH_RE, "architectures", where)
    if "releases" in entry:
        result["releases"] = _str_list(entry["releases"], RELEASE_RE, "releases", where)
    return result


def load_file(path, expect_deploy, owner):
    name = os.path.basename(path)
    if not name.endswith(".json"):
        raise PolicyError(f"{name}: verwacht de extensie .json")
    stem = name[: -len(".json")]
    data = _read_regular(path, owner)
    try:
        doc = json.loads(data.decode("utf-8"), object_pairs_hook=_pairs, parse_constant=_constant)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise PolicyError(f"{name}: geen geldige JSON: {exc}") from None
    except PolicyError as exc:
        raise PolicyError(f"{name}: {exc}") from None
    if not isinstance(doc, dict):
        raise PolicyError(f"{name}: verwacht een JSON-object")
    _keys(doc, ("schema_version", "module", "destinations"), (), name)
    if type(doc["schema_version"]) is not int or doc["schema_version"] != 1:
        raise PolicyError(f"{name}: schema_version moet 1 zijn")
    module = doc["module"]
    if not isinstance(module, str) or module != stem:
        raise PolicyError(f"{name}: 'module' moet gelijk zijn aan de bestandsnaam ({stem})")
    if expect_deploy:
        if not DEPLOY_RE.match(module):
            raise PolicyError(f"{name}: een deploymentuitbreiding heet deploy_<naam> (kleine letters, cijfers, _)")
    elif not MODULE_RE.match(module) or module.startswith("deploy_"):
        raise PolicyError(f"{name}: ongeldige modulenaam (deploy_ is voorbehouden aan uitbreidingen)")
    dests = doc["destinations"]
    if not isinstance(dests, list) or not dests or len(dests) > MAX_DESTINATIONS:
        raise PolicyError(f"{name}: 'destinations' moet een niet-lege lijst zijn (maximaal {MAX_DESTINATIONS})")
    return {
        "module": module,
        "deploy": expect_deploy,
        "sha256": hashlib.sha256(data).hexdigest(),
        "file": name,
        "destinations": [_destination(module, i, d) for i, d in enumerate(dests)],
    }


def _list_dir(path, owner):
    _check_dir(path, owner)
    names = sorted(n for n in os.listdir(path) if not n.startswith("."))
    if len(names) > MAX_FILES:
        raise PolicyError(f"{path}: te veel bestanden (maximaal {MAX_FILES})")
    for n in names:
        if not n.endswith(".json"):
            raise PolicyError(f"{path}: onverwacht bestand '{n}' (alleen *.json)")
    return [os.path.join(path, n) for n in names]


def load_sources(policy_dir, extra_dir, extra_owner):
    """Laadt het modulebeleid en (optioneel) de deploymentuitbreidingen, gesorteerd."""
    if policy_dir is None:
        raise PolicyError("--policy-dir ontbreekt")
    sources = [load_file(p, False, None) for p in _list_dir(policy_dir, None)]
    if extra_dir is not None and os.path.lexists(extra_dir):
        sources += [load_file(p, True, extra_owner) for p in _list_dir(extra_dir, extra_owner)]
    return sources


def read_release(path):
    """Leest VERSION_ID uit os-release als data."""
    data = _read_regular(path).decode("utf-8", "replace")
    for line in data.splitlines():
        if line.startswith("VERSION_ID="):
            value = line.split("=", 1)[1].strip().strip('"').strip("'")
            if not RELEASE_RE.match(value):
                raise PolicyError(f"onverwachte VERSION_ID '{value}'")
            return value
    raise PolicyError("VERSION_ID ontbreekt in os-release")


def read_passwd(path):
    """Leest gebruikersnaam -> uid uit een passwd-bestand (nooit via NSS)."""
    users = {}
    data = _read_regular(path).decode("utf-8", "replace")
    for line in data.splitlines():
        parts = line.split(":")
        if len(parts) < 4 or not USER_RE.match(parts[0]) or not parts[2].isdigit():
            continue
        users.setdefault(parts[0], int(parts[2]))
    return users


def applicable(dest, release, arch):
    """True als de bestemming geldt voor deze release en architectuur (fail closed)."""
    if dest["releases"] is not None:
        if release is None:
            raise PolicyError(f"{dest['module']}: bestemming {dest['index'] + 1} heeft releasevoorwaarden; --os-release ontbreekt")
        if release not in dest["releases"]:
            return False
    if dest["architectures"] is not None:
        if arch is None:
            raise PolicyError(f"{dest['module']}: bestemming {dest['index'] + 1} heeft architectuurvoorwaarden; --arch ontbreekt")
        if arch not in dest["architectures"]:
            return False
    return True


def set_name(dest, family):
    return f"{dest['module']}_{dest['index'] + 1}_{family}"


def _uids(dest, users):
    if dest["service_users"] is None:
        return None
    uids = sorted({users[u] for u in dest["service_users"] if u in users})
    if not uids:
        raise PolicyError(
            f"{dest['module']}: bestemming {dest['index'] + 1}: geen van de dienstgebruikers "
            f"({', '.join(dest['service_users'])}) bestaat; niets toegestaan (fail closed)"
        )
    return uids


def _uid_match(uids):
    if uids is None:
        return ""
    if len(uids) == 1:
        return f"meta skuid {uids[0]} "
    return "meta skuid { " + ", ".join(str(u) for u in uids) + " } "


def render(sources, users, release, arch):
    out = []
    w = out.append
    w("#!/usr/sbin/nft -f")
    w("# Gegenereerd door lib/py/firewall.py (Primous, issue #9). Niet handmatig wijzigen:")
    w("# wijzig het netwerkbeleid (policy/network/*.json) of een deploymentuitbreiding.")
    w("# Vervangt alleen de tabel 'inet filter'; andere tabellen blijven ongemoeid.")
    for src in sources:
        w(f"# bron: {'uitbreiding' if src['deploy'] else 'module'} {src['module']} sha256={src['sha256']}")
    w("")
    w(f"table {TABLE}")
    w(f"delete table {TABLE}")
    w("")
    w(f"table {TABLE} {{")

    rules = {"base": [], "deploy": []}
    for src in sources:
        group = "deploy" if src["deploy"] else "base"
        for dest in src["destinations"]:
            if not applicable(dest, release, arch):
                continue
            uid = _uid_match(_uids(dest, users))
            l4 = f"{dest['protocol']} dport {dest['port']}"
            for family, key in (("v4", "ip"), ("v6", "ip6")):
                name = set_name(dest, family)
                if dest["dynamic"]:
                    w(f"\tset {name} {{")
                    w(f"\t\ttype {'ipv4_addr' if family == 'v4' else 'ipv6_addr'}")
                    w(f"\t\tflags timeout")
                    w(f"\t\tsize {DEFAULT_MAX_ELEMENTS}")
                    w("\t}")
                else:
                    addrs = [a for a in dest["addresses"] if a.version == (4 if family == "v4" else 6)]
                    if not addrs:
                        continue
                    w(f"\tset {name} {{")
                    w(f"\t\ttype {'ipv4_addr' if family == 'v4' else 'ipv6_addr'}")
                    w("\t\telements = { " + ", ".join(str(a) for a in addrs) + " }")
                    w("\t}")
                rules[group].append(f"\t\t# {src['module']}: {dest['purpose']}")
                rules[group].append(f"\t\t{uid}{key} daddr @{name} {l4} accept")
    w("")

    # Input: loopback eerst (CIS set_nftables_loopback_traffic leest tot de eerste '}').
    w("\tchain input {")
    w("\t\ttype filter hook input priority filter; policy drop;")
    w('\t\tiif "lo" accept')
    w("\t\tip saddr 127.0.0.0/8 counter drop")
    w("\t\tip6 saddr ::1 counter drop")
    w("\t\tct state invalid drop")
    w("\t\tct state established,related accept")
    w("\t\t# ICMPv6 neighbor discovery en MLD alleen op de link (RFC 4890)")
    w("\t\ticmpv6 type { nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } ip6 hoplimit 255 accept")
    w("\t\ticmpv6 type mld-listener-query ip6 saddr fe80::/10 accept")
    w("\t\t# ICMP-foutmeldingen (PMTU-discovery); echo bewust niet (M9-4)")
    w("\t\ticmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem } accept")
    w("\t\ticmp type { destination-unreachable, time-exceeded, parameter-problem } accept")
    w("\t\t# DHCP-antwoorden (M9-7)")
    w("\t\tudp sport 67 udp dport 68 accept")
    w("\t\tip6 saddr fe80::/10 udp sport 547 udp dport 546 accept")
    w(f'\t\tlimit rate {LOG_RATE} burst {LOG_BURST} packets log prefix "primous-drop-in: " level info')
    w("\t}")
    w("")
    w("\tchain forward {")
    w("\t\ttype filter hook forward priority filter; policy drop;")
    w(f'\t\tlimit rate {LOG_RATE} burst {LOG_BURST} packets log prefix "primous-drop-fwd: " level info')
    w("\t}")
    w("")
    w("\tchain output {")
    w("\t\ttype filter hook output priority filter; policy drop;")
    w('\t\toif "lo" accept')
    w("\t\tct state invalid drop")
    w("\t\tct state established,related accept")
    w("\t\t# ICMPv6 neighbor discovery en MLDv2 alleen op de link (RFC 4890)")
    w("\t\ticmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert } ip6 hoplimit 255 accept")
    w("\t\ticmpv6 type mld2-listener-report ip6 hoplimit 1 accept")
    w("\t\t# DHCP-aanvragen (M9-7)")
    w("\t\tudp sport 68 udp dport 67 accept")
    w("\t\tip6 daddr ff02::1:2 udp sport 546 udp dport 547 accept")
    w("\t\t# Modulebestemmingen (policy/network)")
    out.extend(rules["base"])
    w("\t\t# Externe DNS buiten de DNS-module en ongeautoriseerde DoT: altijd weigeren (B6)")
    w(f'\t\tmeta l4proto {{ tcp, udp }} th dport {{ {PORT_DNS}, {PORT_DOT} }} limit rate {LOG_RATE} burst {LOG_BURST} packets log prefix "primous-drop-dns: " level info')
    w(f"\t\tmeta l4proto {{ tcp, udp }} th dport {{ {PORT_DNS}, {PORT_DOT} }} drop")
    w("\t\t# Deploymentuitbreidingen (/etc/primous/network.d)")
    out.extend(rules["deploy"])
    w(f'\t\tlimit rate {LOG_RATE} burst {LOG_BURST} packets log prefix "primous-drop-out: " level info')
    w("\t}")
    w("}")
    return "\n".join(out) + "\n"


def dynamic_sets(sources, release, arch):
    manifest = []
    for src in sources:
        for dest in src["destinations"]:
            if not dest["dynamic"] or not applicable(dest, release, arch):
                continue
            for family in ("v4", "v6"):
                manifest.append(
                    {
                        "set": set_name(dest, family),
                        "family": "ipv4" if family == "v4" else "ipv6",
                        "module": src["module"],
                        "hosts": dest["hosts"],
                    }
                )
    return {"schema_version": 1, "table": TABLE, "sets": manifest}


def load_manifest(path):
    data = _read_regular(path)
    try:
        doc = json.loads(data.decode("utf-8"), object_pairs_hook=_pairs, parse_constant=_constant)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise PolicyError(f"manifest: geen geldige JSON: {exc}") from None
    if not isinstance(doc, dict):
        raise PolicyError("manifest: verwacht een JSON-object")
    _keys(doc, ("schema_version", "table", "sets"), (), "manifest")
    if doc["schema_version"] != 1 or type(doc["schema_version"]) is not int or doc["table"] != TABLE:
        raise PolicyError("manifest: onbekende versie of tabel")
    by_host = {}
    if not isinstance(doc["sets"], list):
        raise PolicyError("manifest: 'sets' moet een lijst zijn")
    for entry in doc["sets"]:
        if not isinstance(entry, dict):
            raise PolicyError("manifest: ongeldige set")
        _keys(entry, ("set", "family", "module", "hosts"), (), "manifest")
        if not isinstance(entry["set"], str) or not re.match(r"^[a-z][a-z0-9_]{0,47}$", entry["set"]):
            raise PolicyError("manifest: ongeldige setnaam")
        if entry["family"] not in ("ipv4", "ipv6"):
            raise PolicyError("manifest: ongeldige familie")
        for host in _str_list(entry["hosts"], re.compile(r"^.+$"), "hosts", "manifest"):
            by_host.setdefault(_hostname(host, "manifest"), []).append((entry["set"], entry["family"]))
    return by_host


def elements(by_host, lines, max_elements):
    """Zet opgeloste adressen om in nft-opdrachten. Geweigerde adressen gaan naar stderr."""
    per_set = {}
    rejected = 0
    for n, line in enumerate(lines, 1):
        line = line.strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) != 3 or not parts[2].isdigit():
            raise PolicyError(f"invoerregel {n}: verwacht '<host> <adres> <ttl>'")
        host, text, ttl = parts[0], parts[1], int(parts[2])
        if host not in by_host:
            raise PolicyError(f"invoerregel {n}: host staat niet in het manifest")
        try:
            addr = ipaddress.ip_address(text)
        except ValueError:
            raise PolicyError(f"invoerregel {n}: ongeldig adres") from None
        if not _is_public(addr):
            # Bescherming tegen DNS-rebinding: nooit lokale of niet-globale adressen.
            print(f"geweigerd: niet-globaal adres voor {host}", file=sys.stderr)
            rejected += 1
            continue
        timeout = min(max(ttl, MIN_TIMEOUT), MAX_TIMEOUT)
        family = "ipv4" if addr.version == 4 else "ipv6"
        for name, fam in by_host[host]:
            if fam != family:
                continue
            current = per_set.setdefault(name, {})
            current[str(addr)] = max(timeout, current.get(str(addr), 0))
    out = []
    for name in sorted(per_set):
        items = sorted(per_set[name].items())
        if len(items) > max_elements:
            print(f"begrensd: set {name} krijgt {max_elements} van {len(items)} adressen", file=sys.stderr)
            items = items[:max_elements]
        joined = ", ".join(f"{a} timeout {t}s" for a, t in items)
        out.append(f"add element {TABLE} {name} {{ {joined} }}")
    return out, rejected


def _parse(argv, allowed):
    opts = {}
    it = iter(argv)
    for arg in it:
        if arg not in allowed:
            raise ValueError(arg)
        try:
            opts[arg] = next(it)
        except StopIteration:
            raise ValueError(arg) from None
    return opts


SOURCE_OPTS = ("--policy-dir", "--extra-dir", "--extra-owner")


def _sources(opts):
    owner = opts.get("--extra-owner", "0")
    if not owner.isdigit():
        raise PolicyError("--extra-owner moet een uid zijn")
    return load_sources(opts.get("--policy-dir"), opts.get("--extra-dir"), int(owner))


def _target(opts):
    release = read_release(opts["--os-release"]) if "--os-release" in opts else None
    arch = opts.get("--arch")
    if arch is not None and not ARCH_RE.match(arch):
        raise PolicyError("ongeldige --arch")
    return release, arch


def main(argv):
    if not argv:
        print(__doc__, file=sys.stderr)
        return 2
    cmd, rest = argv[0], argv[1:]
    try:
        if cmd == "check":
            opts = _parse(rest, SOURCE_OPTS)
            for src in _sources(opts):
                for d in src["destinations"]:
                    kind = "dynamic" if d["dynamic"] else "static"
                    ver = "verified" if d["verified"] else "unverified"
                    print(f"{src['module']}\t{d['protocol']}/{d['port']}\t{kind}\t{ver}")
        elif cmd == "render":
            opts = _parse(rest, SOURCE_OPTS + ("--passwd", "--os-release", "--arch"))
            if "--passwd" not in opts:
                raise ValueError("--passwd")
            sources = _sources(opts)
            release, arch = _target(opts)
            sys.stdout.write(render(sources, read_passwd(opts["--passwd"]), release, arch))
        elif cmd == "dynamic-sets":
            opts = _parse(rest, SOURCE_OPTS + ("--os-release", "--arch"))
            sources = _sources(opts)
            release, arch = _target(opts)
            print(json.dumps(dynamic_sets(sources, release, arch), indent=2, sort_keys=True))
        elif cmd == "elements":
            opts = _parse(rest, ("--manifest", "--max-elements"))
            if "--manifest" not in opts:
                raise ValueError("--manifest")
            limit = opts.get("--max-elements", str(DEFAULT_MAX_ELEMENTS))
            if not limit.isdigit() or not 1 <= int(limit) <= DEFAULT_MAX_ELEMENTS:
                raise PolicyError(f"--max-elements moet 1-{DEFAULT_MAX_ELEMENTS} zijn")
            lines = sys.stdin.read(MAX_BYTES + 1)
            if len(lines) > MAX_BYTES:
                raise PolicyError("invoer is te groot")
            out, _ = elements(load_manifest(opts["--manifest"]), lines.splitlines(), int(limit))
            for line in out:
                print(line)
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except ValueError as exc:
        print(f"Verkeerd gebruik: {exc}", file=sys.stderr)
        return 2
    except PolicyError as exc:
        print(f"Ongeldig netwerkbeleid: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
