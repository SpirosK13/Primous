#!/usr/bin/env python3
"""Beveiligde DNS (issue #17, besluit B6): providerdata, configuratie en health.

Altijd aanroepen met ``python3 -I``; alleen de standaardbibliotheek.

Subcommando's (uitvoer op stdout, fouten als ``dns: FOUT: ...`` op stderr):

  check-providers [--file F]          valideert policy/dns-providers.json
  eligible --order IDS [--lines] [--file F]
                                      activeerbare providers in prioriteitsvolgorde (JSON of
                                      een per regel; redenen van afwijzing op stderr)
  resolver definitive|initial         resolverkeuze (definitive: "undecided" zolang M-DNS1 open)
  render-resolved (--provider ID | --none) [--file F]
                                      drop-in voor systemd-resolved (initiele modus)
  render-resolved-stub                drop-in voor resolved als stub voor Unbound (M-DNS1/2)
  render-unbound --provider ID        forward-zone voor Unbound (M-DNS1)
  render-nm                           NetworkManager-drop-in: geen per-link DNS
  render-networkd                     networkd-drop-in: geen DNS uit DHCP/RA (M-DNS6)
  lint-resolved PAD --mode initial|stub [--file F]
  lint-unbound PAD [--file F]
  network-policy [--file F]           genereert policy/network/dns.json
  check-network-policy PAD [--file F] vergelijkt PAD met de gegenereerde inhoud
  probe --provider ID [--timeout S]   DoT-probe met certificaat- en naamcontrole (JSON)
  decide --state PAD --results PAD --order IDS --failover N --failback M
                                      hysterese voor failover/failback (JSON)
  state-write PAD                     schrijft de toestand van stdin atomair (0600)
  check-links                         leest `resolvectl dns` van stdin; geen per-link servers
  check-query --expect authenticated|failed
                                      leest `resolvectl query`-uitvoer van stdin

Exitcodes: 0 gelukt, 1 controle mislukt of geweigerd, 2 ongeldig gebruik of invoer.
Er worden nooit querynamen of antwoorden gelogd (B6); de probe gebruikt alleen de
rootzone.
"""

import argparse
import ipaddress
import json
import os
import re
import secrets
import socket
import ssl
import struct
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_FILE = os.path.join(HERE, "..", "..", "policy", "dns-providers.json")
MAX_BYTES = 256 * 1024
EVIDENCE = ("verified", "official", "unconfirmed")
REQUIRED_PROPERTIES = (
    "dot",
    "certificate_name",
    "dnssec_passthrough",
    "no_filtering",
    "no_ecs",
    "no_query_logging",
    "european_jurisdiction",
)
ID_RE = re.compile(r"^[a-z][a-z0-9_]{0,31}$")
DNSNAME_RE = re.compile(r"^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")
DECISION_RE = re.compile(r"^M-[A-Z]+[0-9]+$")
MANAGED_HEADER = "# Beheerd door Primous (#17). Niet handmatig wijzigen; zie docs/DNS.md.\n"


class Invalid(Exception):
    """Ongeldige invoer of mislukte controle."""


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
    try:
        st = os.lstat(path)
    except OSError as exc:
        raise Invalid(f"kan {path} niet lezen: {exc.strerror}") from None
    if not os.path.isfile(path) or os.path.islink(path):
        raise Invalid(f"geen gewoon bestand: {path}")
    if st.st_size > MAX_BYTES:
        raise Invalid(f"bestand te groot: {path}")
    with open(path, "rb") as handle:
        raw = handle.read(MAX_BYTES + 1)
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise Invalid(f"geen UTF-8: {path}") from None
    return load_json_text(text)


def _keys(obj, where, required, optional=()):
    if not isinstance(obj, dict):
        raise Invalid(f"{where}: object verwacht")
    unknown = set(obj) - set(required) - set(optional)
    if unknown:
        raise Invalid(f"{where}: onbekende sleutel(s): {', '.join(sorted(unknown))}")
    missing = [k for k in required if k not in obj]
    if missing:
        raise Invalid(f"{where}: ontbrekende sleutel(s): {', '.join(missing)}")


def _text(value, where, maximum=512):
    if not isinstance(value, str) or not value or len(value) > maximum:
        raise Invalid(f"{where}: niet-lege tekst verwacht")
    if any(ord(c) < 32 for c in value):
        raise Invalid(f"{where}: stuurtekens niet toegestaan")
    return value


# --- providerdata ------------------------------------------------------------


def validate_providers(data):
    _keys(data, "providerbestand",
          ("schema_version", "owner", "reference_date", "description", "resolver", "health",
           "providers"))
    if data["schema_version"] != 1 or isinstance(data["schema_version"], bool):
        raise Invalid("schema_version: 1 verwacht")
    _text(data["owner"], "owner")
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", str(data["reference_date"])):
        raise Invalid("reference_date: JJJJ-MM-DD verwacht")
    _text(data["description"], "description", 2048)
    resolver = data["resolver"]
    _keys(resolver, "resolver", ("definitive", "definitive_decision", "initial"))
    if resolver["definitive"] not in (None, "systemd-resolved", "unbound"):
        raise Invalid("resolver.definitive: null, systemd-resolved of unbound verwacht")
    if resolver["initial"] != "systemd-resolved":
        raise Invalid("resolver.initial: alleen systemd-resolved (altijd aanwezig)")
    _text(resolver["definitive_decision"], "resolver.definitive_decision")
    health = data["health"]
    _keys(health, "health", ("signed_probe_name", "bogus_test_name", "bogus_test_name_decision"))
    if health["signed_probe_name"] != ".":
        raise Invalid("health.signed_probe_name: alleen de rootzone '.' is toegestaan")
    if health["bogus_test_name"] is not None and not DNSNAME_RE.match(health["bogus_test_name"]):
        raise Invalid("health.bogus_test_name: geldige DNS-naam of null verwacht")
    _text(health["bogus_test_name_decision"], "health.bogus_test_name_decision")
    providers = data["providers"]
    if not isinstance(providers, list) or not 1 <= len(providers) <= 8:
        raise Invalid("providers: lijst met 1 tot 8 providers verwacht")
    seen_ids, seen_addresses = set(), set()
    for index, provider in enumerate(providers):
        where = f"providers[{index}]"
        _keys(provider, where, ("id", "name", "tls_name", "port", "jurisdiction", "addresses",
                                "properties", "open_decisions", "notes"))
        if not isinstance(provider["id"], str) or not ID_RE.match(provider["id"]):
            raise Invalid(f"{where}.id: ongeldig")
        if provider["id"] in seen_ids:
            raise Invalid(f"{where}.id: dubbel")
        seen_ids.add(provider["id"])
        _text(provider["name"], f"{where}.name", 64)
        if not isinstance(provider["tls_name"], str) or not DNSNAME_RE.match(provider["tls_name"]):
            raise Invalid(f"{where}.tls_name: geldige DNS-naam (kleine letters) verwacht")
        if provider["port"] != 853 or isinstance(provider["port"], bool):
            raise Invalid(f"{where}.port: alleen DoT-poort 853 is toegestaan")
        if not isinstance(provider["jurisdiction"], str) or not re.fullmatch(r"[A-Z]{2}", provider["jurisdiction"]):
            raise Invalid(f"{where}.jurisdiction: landcode verwacht")
        addresses = provider["addresses"]
        if not isinstance(addresses, list) or not 1 <= len(addresses) <= 8:
            raise Invalid(f"{where}.addresses: 1 tot 8 adressen verwacht")
        for aindex, entry in enumerate(addresses):
            awhere = f"{where}.addresses[{aindex}]"
            _keys(entry, awhere, ("address", "evidence", "source"))
            try:
                ip = ipaddress.ip_address(entry["address"])
            except (ValueError, TypeError):
                raise Invalid(f"{awhere}.address: ongeldig IP-adres") from None
            if str(ip) != entry["address"]:
                raise Invalid(f"{awhere}.address: niet in canonieke vorm ({ip})")
            if not ip.is_global:
                raise Invalid(f"{awhere}.address: geen publiek adres")
            if entry["address"] in seen_addresses:
                raise Invalid(f"{awhere}.address: dubbel")
            seen_addresses.add(entry["address"])
            if entry["evidence"] not in EVIDENCE:
                raise Invalid(f"{awhere}.evidence: een van {', '.join(EVIDENCE)}")
            _text(entry["source"], f"{awhere}.source")
        props = provider["properties"]
        _keys(props, f"{where}.properties", REQUIRED_PROPERTIES)
        for name in REQUIRED_PROPERTIES:
            pwhere = f"{where}.properties.{name}"
            _keys(props[name], pwhere, ("value", "evidence", "source"))
            if props[name]["value"] not in (True, False, None):
                raise Invalid(f"{pwhere}.value: true, false of null verwacht")
            if props[name]["evidence"] not in EVIDENCE:
                raise Invalid(f"{pwhere}.evidence: een van {', '.join(EVIDENCE)}")
            if props[name]["value"] is None and props[name]["evidence"] == "verified":
                raise Invalid(f"{pwhere}: een geverifieerde eigenschap heeft een waarde")
            _text(props[name]["source"], f"{pwhere}.source")
        decisions = provider["open_decisions"]
        if not isinstance(decisions, list) or any(
                not isinstance(d, str) or not DECISION_RE.match(d) for d in decisions):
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
    """Redenen waarom een provider (nog) niet geactiveerd mag worden; leeg = activeerbaar."""
    reasons = []
    for name in REQUIRED_PROPERTIES:
        prop = provider["properties"][name]
        if prop["value"] is not True:
            state = "onbekend" if prop["value"] is None else "voldoet niet"
            reasons.append(f"{name}: {state}")
        elif prop["evidence"] != "verified":
            reasons.append(f"{name}: niet geverifieerd ({prop['evidence']})")
    if not active_addresses(provider):
        reasons.append("geen geverifieerd adres")
    for decision in provider["open_decisions"]:
        reasons.append(f"open beslispunt {decision}")
    return reasons


def active_addresses(provider):
    return [a["address"] for a in provider["addresses"] if a["evidence"] == "verified"]


def allowlist_addresses(provider):
    return [a["address"] for a in provider["addresses"] if a["evidence"] in ("verified", "official")]


def parse_order(text, data):
    order = [part for part in text.split(",") if part]
    if not order or len(order) != len(set(order)):
        raise Invalid("--order: niet-lege lijst zonder dubbele providers verwacht")
    for pid in order:
        provider_by_id(data, pid)
    return order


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


# --- configuratie genereren ----------------------------------------------------


def resolved_server(address, tls_name):
    return f"{address}#{tls_name}"


def render_resolved(provider):
    if provider is None:
        servers = ""
        comment = "# Geen goedgekeurde provider beschikbaar: geen upstream (fail closed).\n"
    else:
        if eligibility(provider):
            raise Invalid(f"provider {provider['id']} is niet activeerbaar")
        servers = " ".join(resolved_server(a, provider["tls_name"]) for a in active_addresses(provider))
        comment = f"# Actieve provider: {provider['id']}\n"
    return (
        MANAGED_HEADER + comment + "[Resolve]\n"
        f"DNS={servers}\n"
        "FallbackDNS=\n"
        "Domains=~.\n"
        "DNSOverTLS=yes\n"
        "DNSSEC=yes\n"
        "LLMNR=no\n"
        "MulticastDNS=no\n"
        "DNSStubListener=yes\n"
    )


def render_resolved_stub():
    # (M-DNS1/M-DNS2) resolved als stub voor een lokale Unbound; voorzichtigste keuze:
    # resolved valideert DNSSEC ook (tweede laag). Verkeer naar 127.0.0.1 blijft lokaal.
    return (
        MANAGED_HEADER + "# Stubmodus: lokale Unbound op 127.0.0.1 (M-DNS1, M-DNS2).\n"
        "[Resolve]\n"
        "DNS=127.0.0.1\n"
        "FallbackDNS=\n"
        "Domains=~.\n"
        "DNSOverTLS=no\n"
        "DNSSEC=yes\n"
        "LLMNR=no\n"
        "MulticastDNS=no\n"
        "DNSStubListener=yes\n"
    )


def render_unbound(provider):
    if eligibility(provider):
        raise Invalid(f"provider {provider['id']} is niet activeerbaar")
    lines = [
        MANAGED_HEADER.rstrip("\n"),
        f"# Actieve provider: {provider['id']}",
        "server:",
        "    interface: 127.0.0.1",
        "    port: 53",
        "    access-control: 127.0.0.0/8 allow",
        "    harden-dnssec-stripped: yes",
        "    val-permissive-mode: no",
        "    qname-minimisation: yes",
        "    hide-identity: yes",
        "    hide-version: yes",
        "    log-queries: no",
        "    log-replies: no",
        "    log-servfail: no",
        "    val-log-level: 0",
        "    verbosity: 0",
        "    tls-cert-bundle: \"/etc/ssl/certs/ca-certificates.crt\"",
        "forward-zone:",
        "    name: \".\"",
        "    forward-tls-upstream: yes",
        "    forward-first: no",
    ]
    for address in active_addresses(provider):
        lines.append(f"    forward-addr: {address}@853#{provider['tls_name']}")
    return "\n".join(lines) + "\n"


def render_nm():
    return (
        "# Beheerd door Primous (#17). NetworkManager pusht geen DNS-servers of\n"
        "# per-link DNS-instellingen naar systemd-resolved en laat resolv.conf ongemoeid.\n"
        "[main]\n"
        "dns=none\n"
        "rc-manager=unmanaged\n"
    )


def render_networkd():
    # (M-DNS6) voorzichtigste keuze: drop-in naast de door netplan gegenereerde
    # .network-bestanden; netplan zelf blijft ongewijzigd (IP-adressen en routes blijven).
    return (
        MANAGED_HEADER
        + "[Network]\n"
        "LLMNR=no\n"
        "MulticastDNS=no\n"
        "[DHCPv4]\n"
        "UseDNS=no\n"
        "[DHCPv6]\n"
        "UseDNS=no\n"
        "[IPv6AcceptRA]\n"
        "UseDNS=no\n"
    )


# --- configuratie valideren ------------------------------------------------------


def _parse_ini(text, where):
    sections, current = {}, None
    for number, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#") or line.startswith(";"):
            continue
        match = re.fullmatch(r"\[([A-Za-z0-9]+)\]", line)
        if match:
            current = match.group(1)
            if current in sections:
                raise Invalid(f"{where}:{number}: sectie [{current}] dubbel")
            sections[current] = {}
            continue
        if current is None or "=" not in line:
            raise Invalid(f"{where}:{number}: ongeldige regel")
        key, value = (part.strip() for part in line.split("=", 1))
        if key in sections[current]:
            raise Invalid(f"{where}:{number}: sleutel {key} dubbel")
        sections[current][key] = value
    return sections


RESOLVED_KEYS = {"DNS", "FallbackDNS", "Domains", "DNSOverTLS", "DNSSEC", "LLMNR",
                 "MulticastDNS", "DNSStubListener"}


def lint_resolved(text, mode, data):
    errors = []
    sections = _parse_ini(text, "resolved")
    if set(sections) != {"Resolve"}:
        raise Invalid("resolved: precies een sectie [Resolve] verwacht")
    conf = sections["Resolve"]
    unknown = set(conf) - RESOLVED_KEYS
    if unknown:
        errors.append(f"onbekende of niet-toegestane sleutel(s): {', '.join(sorted(unknown))}")
    for key in RESOLVED_KEYS:
        if key not in conf:
            errors.append(f"{key} ontbreekt")
    expect = {"FallbackDNS": "", "Domains": "~.", "DNSSEC": "yes", "LLMNR": "no",
              "MulticastDNS": "no", "DNSStubListener": "yes",
              "DNSOverTLS": "yes" if mode == "initial" else "no"}
    for key, value in expect.items():
        if key in conf and conf[key] != value:
            errors.append(f"{key}={conf[key]} niet toegestaan (verwacht {value or 'leeg'})")
    servers = conf.get("DNS", "").split()
    if mode == "stub":
        if servers != ["127.0.0.1"]:
            errors.append("stubmodus: DNS moet uitsluitend 127.0.0.1 zijn")
    else:
        allowed = {}
        for provider in data["providers"]:
            if not eligibility(provider):
                for address in active_addresses(provider):
                    allowed[address] = (provider["id"], provider["tls_name"])
        used = set()
        for server in servers:
            if "#" not in server:
                errors.append(f"server zonder TLS-naam (#naam): {server}")
                continue
            address, name = server.split("#", 1)
            if address not in allowed:
                errors.append(f"adres niet geverifieerd of niet goedgekeurd: {address}")
                continue
            if allowed[address][1] != name:
                errors.append(f"verkeerde TLS-naam voor {address}: {name}")
            used.add(allowed[address][0])
        if len(used) > 1:
            errors.append("meerdere providers tegelijk actief (prioriteit gaat verloren)")
    return errors


UNBOUND_FORBIDDEN = {
    "val-permissive-mode": lambda v: v != "no",
    "val-override-date": lambda v: True,
    "forward-first": lambda v: v != "no",
    "log-queries": lambda v: v != "no",
    "log-replies": lambda v: v != "no",
    "send-client-subnet": lambda v: True,
    "client-subnet-always-forward": lambda v: True,
    "domain-insecure": lambda v: True,
    "trust-anchor": lambda v: True,
    "trust-anchor-file": lambda v: True,
    "include": lambda v: True,
    "stub-zone": lambda v: True,
    "auth-zone": lambda v: True,
    "local-zone": lambda v: True,
    "module-config": lambda v: "subnetcache" in v,
}


def lint_unbound(text, data):
    errors = []
    section = None
    forward_name = None
    forwards = []
    tls_upstream = False
    cert = False
    for number, raw in enumerate(text.splitlines(), 1):
        line = raw.split("#", 1)[0].strip() if not raw.strip().startswith("forward-addr") else raw.strip()
        if not line or line.startswith("#"):
            continue
        match = re.fullmatch(r"([a-z0-9-]+):\s*(.*)", line)
        if not match:
            errors.append(f"regel {number}: ongeldig")
            continue
        key, value = match.group(1), match.group(2).strip().strip('"')
        if value == "" and key in ("server", "forward-zone", "remote-control"):
            section = key
            continue
        if key in UNBOUND_FORBIDDEN and UNBOUND_FORBIDDEN[key](value):
            errors.append(f"regel {number}: {key} niet toegestaan")
        if section == "server" and key in ("tls-cert-bundle", "tls-system-cert"):
            cert = value not in ("", "no")
        if section == "forward-zone":
            if key == "name":
                if forward_name is not None:
                    errors.append("meer dan een forward-zone")
                forward_name = value
            elif key == "forward-tls-upstream":
                tls_upstream = value == "yes"
            elif key == "forward-addr":
                forwards.append(value)
            elif key == "forward-host":
                errors.append("forward-host niet toegestaan (alleen vaste adressen)")
    if forward_name != ".":
        errors.append("forward-zone met name \".\" ontbreekt")
    if not tls_upstream:
        errors.append("forward-tls-upstream: yes ontbreekt")
    if not cert:
        errors.append("CA-controle ontbreekt (tls-cert-bundle of tls-system-cert)")
    if not forwards:
        errors.append("geen forward-addr")
    allowed = {}
    for provider in data["providers"]:
        if not eligibility(provider):
            for address in active_addresses(provider):
                allowed[address] = (provider["id"], provider["tls_name"])
    used = set()
    for forward in forwards:
        match = re.fullmatch(r"([0-9a-fA-F:.]+)@853#([a-z0-9.-]+)", forward)
        if not match:
            errors.append(f"forward-addr zonder @853#naam: {forward}")
            continue
        address, name = match.groups()
        if address not in allowed:
            errors.append(f"adres niet geverifieerd of niet goedgekeurd: {address}")
        elif allowed[address][1] != name:
            errors.append(f"verkeerde TLS-naam voor {address}: {name}")
        else:
            used.add(allowed[address][0])
    if len(used) > 1:
        errors.append("meerdere providers tegelijk actief (prioriteit gaat verloren)")
    return errors


def _read_text(path):
    with open(path, "r", encoding="utf-8") as handle:
        return handle.read(MAX_BYTES)


def cmd_lint(args, kind):
    data = load_providers(args.file)
    text = _read_text(args.path)
    errors = lint_resolved(text, args.mode, data) if kind == "resolved" else lint_unbound(text, data)
    for error in errors:
        print(f"dns: FOUT: {error}", file=sys.stderr)
    return 1 if errors else 0


# --- netwerkbestemmingen (contract #9) ---------------------------------------------


def network_policy(data):
    destinations = []
    for provider in data["providers"]:
        addresses = allowlist_addresses(provider)
        if not addresses:
            continue
        destinations.append({
            "purpose": f"DoT {provider['name']} ({provider['tls_name']})",
            "protocol": "tcp",
            "port": provider["port"],
            "addresses": addresses,
            "dynamic": False,
        })
    return {"schema_version": 1, "module": "dns", "destinations": destinations}


def cmd_check_network_policy(args):
    expected = network_policy(load_providers(args.file))
    actual = load_json_file(args.path)
    if actual != expected:
        print("dns: FOUT: policy/network/dns.json wijkt af van de providerdata "
              "(genereer opnieuw met network-policy)", file=sys.stderr)
        return 1
    return 0


# --- DoT-probe -----------------------------------------------------------------------


def build_query(qid):
    # Rootzone, type SOA, klasse IN; RD=1; EDNS0 met DO-bit en 1232 bytes buffer.
    header = struct.pack("!HHHHHH", qid, 0x0100, 1, 0, 0, 1)
    question = b"\x00" + struct.pack("!HH", 6, 1)
    opt = b"\x00" + struct.pack("!HHIH", 41, 1232, 0x00008000, 0)
    return header + question + opt


def parse_response(qid, message):
    if len(message) < 12:
        raise Invalid("antwoord te kort")
    rid, flags, qd, an, _ns, _ar = struct.unpack("!HHHHHH", message[:12])
    if rid != qid:
        raise Invalid("antwoord-ID komt niet overeen")
    if not flags & 0x8000:
        raise Invalid("geen antwoord (QR=0)")
    if flags & 0x0200:
        raise Invalid("afgekapt antwoord")
    rcode = flags & 0x000F
    if rcode != 0:
        raise Invalid(f"RCODE {rcode}")
    if qd != 1 or message[12:17] != b"\x00\x00\x06\x00\x01":
        raise Invalid("vraag in het antwoord komt niet overeen")
    if an < 1:
        raise Invalid("geen antwoordrecords")
    return {"authenticated_upstream": bool(flags & 0x0020)}


def _recv_exact(sock, size):
    data = b""
    while len(data) < size:
        chunk = sock.recv(size - len(data))
        if not chunk:
            raise Invalid("verbinding gesloten")
        data += chunk
    return data


def dot_probe(address, tls_name, timeout=5.0, context=None, port=853):
    """Eén DoT-query naar de rootzone. Certificaat en naam worden altijd gecontroleerd."""
    if context is None:
        context = ssl.create_default_context()
    if context.verify_mode != ssl.CERT_REQUIRED or not context.check_hostname:
        raise Invalid("TLS-context zonder certificaat- of naamcontrole geweigerd")
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    qid = secrets.randbelow(65536)
    query = build_query(qid)
    family = socket.AF_INET6 if ":" in address else socket.AF_INET
    with socket.socket(family, socket.SOCK_STREAM) as raw:
        raw.settimeout(timeout)
        raw.connect((address, port))
        with context.wrap_socket(raw, server_hostname=tls_name) as tls:
            tls.sendall(struct.pack("!H", len(query)) + query)
            (length,) = struct.unpack("!H", _recv_exact(tls, 2))
            return parse_response(qid, _recv_exact(tls, length))


def cmd_probe(args):
    data = load_providers(args.file)
    provider = provider_by_id(data, args.provider)
    results = []
    for address in active_addresses(provider):
        entry = {"address": address, "ok": False}
        try:
            entry.update(dot_probe(address, provider["tls_name"], args.timeout))
            entry["ok"] = True
        except ssl.SSLCertVerificationError:
            entry["reason"] = "certificaatfout"
        except (OSError, Invalid) as exc:
            entry["reason"] = type(exc).__name__ if isinstance(exc, OSError) else str(exc)
        results.append(entry)
    ok = any(r["ok"] for r in results)
    print(json.dumps({"provider": provider["id"], "ok": ok, "addresses": results},
                     ensure_ascii=False, sort_keys=True))
    return 0


# --- hysterese -----------------------------------------------------------------------


def empty_state():
    return {"schema_version": 1, "active": None, "counters": {}, "outage": False}


def validate_state(state, known):
    _keys(state, "toestand", ("schema_version", "active", "counters", "outage"))
    if state["schema_version"] != 1:
        raise Invalid("toestand: schema_version 1 verwacht")
    if state["active"] is not None and state["active"] not in known:
        raise Invalid("toestand: onbekende actieve provider")
    if not isinstance(state["outage"], bool):
        raise Invalid("toestand: outage moet boolean zijn")
    if not isinstance(state["counters"], dict):
        raise Invalid("toestand: counters moet een object zijn")
    for pid, counter in state["counters"].items():
        if pid not in known:
            raise Invalid(f"toestand: onbekende provider {pid}")
        _keys(counter, f"toestand.counters.{pid}", ("failures", "successes"))
        for key in ("failures", "successes"):
            value = counter[key]
            if isinstance(value, bool) or not isinstance(value, int) or not 0 <= value <= 10**6:
                raise Invalid(f"toestand: ongeldige teller {pid}.{key}")
    return state


def decide(state, results, order, failover, failback):
    """Pure functie: nieuwe toestand en actie (keep, switch, outage) na een ronde."""
    counters = {pid: dict(state["counters"].get(pid, {"failures": 0, "successes": 0}))
                for pid in order}
    for pid in order:
        if results.get(pid) is True:
            counters[pid]["successes"] += 1
            counters[pid]["failures"] = 0
        else:
            counters[pid]["failures"] += 1
            counters[pid]["successes"] = 0
    active = state["active"]
    healthy = [pid for pid in order if counters[pid]["successes"] > 0]
    action, target, reason = "keep", active, ""
    if active is None or active not in order:
        # Eerste keuze of actieve provider niet meer goedgekeurd: hoogste gezonde provider.
        if healthy:
            action, target = "switch", healthy[0]
            reason = "eerste activering" if active is None else "actieve provider niet meer goedgekeurd"
        else:
            action, target = "outage", None
            reason = "geen goedgekeurde provider beschikbaar"
    else:
        rank = order.index(active)
        better = [pid for pid in order[:rank] if counters[pid]["successes"] >= failback]
        if better:
            action, target, reason = "switch", better[0], f"failback na {failback} successen"
        elif counters[active]["failures"] >= failover:
            others = [pid for pid in healthy if pid != active]
            if others:
                action, target, reason = "switch", others[0], f"failover na {failover} mislukte checks"
            else:
                action, target = "outage", active
                reason = "volledige uitval: configuratie ongewijzigd, resolutie faalt (fail closed)"
    new_state = {"schema_version": 1, "active": target if action == "switch" else active,
                 "counters": counters, "outage": action == "outage"}
    return {"action": action, "target": target, "reason": reason, "state": new_state}


def _positive(text, name):
    if not re.fullmatch(r"[1-9][0-9]{0,2}", text):
        raise Invalid(f"{name}: geheel getal 1-999 verwacht")
    return int(text)


def cmd_decide(args):
    data = load_providers(args.file)
    known = {p["id"] for p in data["providers"]}
    order = parse_order(args.order, data)
    state = validate_state(load_json_file(args.state), known) if os.path.exists(args.state) else empty_state()
    results = load_json_file(args.results)
    if not isinstance(results, dict) or any(k not in known or not isinstance(v, bool)
                                            for k, v in results.items()):
        raise Invalid("resultaten: object provider -> boolean verwacht")
    out = decide(state, results, order, _positive(args.failover, "--failover"),
                 _positive(args.failback, "--failback"))
    print(json.dumps(out, ensure_ascii=False, sort_keys=True))
    return 0


def cmd_state_write(args):
    data = load_providers(args.file)
    state = validate_state(load_json_text(sys.stdin.read(MAX_BYTES)), {p["id"] for p in data["providers"]})
    directory = os.path.dirname(os.path.abspath(args.path))
    if os.path.islink(args.path):
        raise Invalid("toestandsbestand is een symlink")
    fd, tmp = tempfile.mkstemp(prefix=".state.", dir=directory)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(state, handle, sort_keys=True)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, args.path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise
    return 0


# --- runtimecontroles (uitvoer van resolvectl) --------------------------------------


def check_links(text):
    """`resolvectl dns`: alleen Global mag servers hebben."""
    errors = []
    for line in text.splitlines():
        if not line.strip():
            continue
        head, _, rest = line.partition(":")
        if head.strip() == "Global":
            continue
        if rest.strip():
            errors.append(f"per-link DNS-servers actief op {head.strip()}")
    return errors


def check_query(text, expect):
    authenticated = re.search(r"Data is authenticated:\s*yes", text) is not None
    failed = re.search(r"(DNSSEC validation failed|resolve call failed|SERVFAIL|failed)", text, re.I)
    if expect == "authenticated":
        return [] if authenticated and not failed else ["antwoord niet lokaal geauthenticeerd"]
    return [] if failed and not authenticated else ["ongeldig (bogus) antwoord niet geweigerd"]


def cmd_stdin_check(args, kind):
    text = sys.stdin.read(MAX_BYTES)
    errors = check_links(text) if kind == "links" else check_query(text, args.expect)
    for error in errors:
        print(f"dns: FOUT: {error}", file=sys.stderr)
    return 1 if errors else 0


# --- CLI -------------------------------------------------------------------------------


def build_parser():
    parser = argparse.ArgumentParser(prog="dns_policy.py", add_help=True)
    sub = parser.add_subparsers(dest="cmd", required=True)

    def with_file(p):
        p.add_argument("--file", default=DEFAULT_FILE)
        return p

    with_file(sub.add_parser("check-providers"))
    p = with_file(sub.add_parser("eligible"))
    p.add_argument("--order", required=True)
    p.add_argument("--lines", action="store_true")
    p = with_file(sub.add_parser("resolver"))
    p.add_argument("which", choices=("definitive", "initial"))
    p = with_file(sub.add_parser("render-resolved"))
    group = p.add_mutually_exclusive_group(required=True)
    group.add_argument("--provider")
    group.add_argument("--none", action="store_true")
    sub.add_parser("render-resolved-stub")
    p = with_file(sub.add_parser("render-unbound"))
    p.add_argument("--provider", required=True)
    sub.add_parser("render-nm")
    sub.add_parser("render-networkd")
    p = with_file(sub.add_parser("lint-resolved"))
    p.add_argument("path")
    p.add_argument("--mode", choices=("initial", "stub"), required=True)
    p = with_file(sub.add_parser("lint-unbound"))
    p.add_argument("path")
    with_file(sub.add_parser("network-policy"))
    p = with_file(sub.add_parser("check-network-policy"))
    p.add_argument("path")
    p = with_file(sub.add_parser("probe"))
    p.add_argument("--provider", required=True)
    p.add_argument("--timeout", type=float, default=5.0)
    p = with_file(sub.add_parser("decide"))
    for name in ("--state", "--results", "--order", "--failover", "--failback"):
        p.add_argument(name, required=True)
    p = with_file(sub.add_parser("state-write"))
    p.add_argument("path")
    sub.add_parser("check-links")
    p = sub.add_parser("check-query")
    p.add_argument("--expect", choices=("authenticated", "failed"), required=True)
    return parser


def main(argv):
    args = build_parser().parse_args(argv)
    try:
        if args.cmd == "check-providers":
            load_providers(args.file)
            return 0
        if args.cmd == "eligible":
            return cmd_eligible(args)
        if args.cmd == "resolver":
            value = load_providers(args.file)["resolver"][args.which]
            print(value if value is not None else "undecided")
            return 0
        if args.cmd == "render-resolved":
            data = load_providers(args.file)
            provider = None if args.none else provider_by_id(data, args.provider)
            sys.stdout.write(render_resolved(provider))
            return 0
        if args.cmd == "render-resolved-stub":
            sys.stdout.write(render_resolved_stub())
            return 0
        if args.cmd == "render-unbound":
            data = load_providers(args.file)
            sys.stdout.write(render_unbound(provider_by_id(data, args.provider)))
            return 0
        if args.cmd == "render-nm":
            sys.stdout.write(render_nm())
            return 0
        if args.cmd == "render-networkd":
            sys.stdout.write(render_networkd())
            return 0
        if args.cmd in ("lint-resolved", "lint-unbound"):
            return cmd_lint(args, args.cmd.split("-")[1])
        if args.cmd == "network-policy":
            print(json.dumps(network_policy(load_providers(args.file)), indent=2, ensure_ascii=False))
            return 0
        if args.cmd == "check-network-policy":
            return cmd_check_network_policy(args)
        if args.cmd == "probe":
            return cmd_probe(args)
        if args.cmd == "decide":
            return cmd_decide(args)
        if args.cmd == "state-write":
            return cmd_state_write(args)
        if args.cmd == "check-links":
            return cmd_stdin_check(args, "links")
        if args.cmd == "check-query":
            return cmd_stdin_check(args, "query")
    except Invalid as exc:
        print(f"dns: FOUT: {exc}", file=sys.stderr)
        return 2
    except OSError as exc:
        print(f"dns: FOUT: {exc.strerror or exc}", file=sys.stderr)
        return 2
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
