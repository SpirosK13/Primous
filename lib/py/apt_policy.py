#!/usr/bin/env python3
"""Pakketbronbeleid van Primous (issue #21, pakketvertrouwen, B4).

Altijd uitvoeren met ``python3 -I``; alleen de standaardbibliotheek. Dit programma
leest uitsluitend bestanden en schrijft alleen naar stdout/stderr: het wijzigt nooit
APT-configuratie. Wijzigingen voert ``modules/apt_sources.sh`` uit via de herstelinterface
van #10.

Beleid: ``<PRIMOUS_ROOT>/policy/apt-sources.json`` (centraal, in Git).

Subcommando's (zie docs/INTERFACES.md, sectie "Pakketvertrouwen"):

    audit     --arch ARCH [--phase initial|pro|final] [--format json|text]
    plan      --arch ARCH [--format json|nul|text]
    content   --arch ARCH --path PAD
    render    --arch ARCH
    check-file --arch ARCH [--target PAD] BESTAND
    drift     --arch ARCH
    endpoints
    check-endpoint HOST [ADRES...]
    managed-paths --arch ARCH
    policy-check

Gemeenschappelijke opties: ``--root PAD`` (standaard ``/``; tests gebruiken een
tijdelijke map), ``--policy PAD`` en ``--release VERSIE`` (standaard uit
``<root>/etc/os-release``).

Exitcodes: 0 = conform / geen drift; 1 = kritieke bevinding of drift; 2 = ongeldige
invoer, ongeldig beleid of niet-ondersteunde release/architectuur.

Testcontext: alleen als PRIMOUS_TEST_ROOT gezet is en het proces niet als root
draait, wordt eigendom van sleutelbestanden gecontroleerd tegen de huidige gebruiker
in plaats van root.
"""

import argparse
import hashlib
import ipaddress
import json
import os
import re
import stat
import sys
from urllib.parse import urlsplit

EXIT_OK = 0
EXIT_FINDING = 1
EXIT_INVALID = 2

MAX_FILE_BYTES = 1024 * 1024
MAX_POLICY_BYTES = 256 * 1024

CRITICAL = "critical"
WARNING = "warning"

SOURCE_NAME_RE = re.compile(r"^[A-Za-z0-9_.-]+\.(list|sources)$")
APT_CONF_NAME_RE = re.compile(r"^[A-Za-z0-9_.-]+$")
KEYRING_NAME_RE = re.compile(r"^[A-Za-z0-9_.-]+\.(gpg|asc)$")
RELEASE_RE = re.compile(r"^[0-9]{2}\.[0-9]{2}$")
ARCH_RE = re.compile(r"^[a-z0-9]+$")
HOST_RE = re.compile(r"^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")

MANAGED_HEADER = (
    "# Beheerd door Primous (issue #21, pakketbronbeleid).\n"
    "# Handmatige wijzigingen worden bij de volgende uitvoering gecorrigeerd;\n"
    "# het origineel staat in de back-up van de uitvoering (#10).\n"
)
DISABLED_PREFIX = "# primous-uitgeschakeld: "

# Bronopties (one-line-namen, kleine letters) en de waarde die de beveiliging
# verzwakt. deb822-veldnamen worden naar dezelfde namen genormaliseerd.
UNSAFE_SOURCE_OPTIONS = {
    "trusted": "yes",
    "allow-insecure": "yes",
    "allow-weak": "yes",
    "allow-downgrade-to-insecure": "yes",
    "check-valid-until": "no",
    "check-date": "no",
}
KNOWN_SOURCE_OPTIONS = set(UNSAFE_SOURCE_OPTIONS) | {
    "signed-by",
    "arch",
    "architectures",
    "lang",
    "languages",
    "target",
    "targets",
    "pdiffs",
    "by-hash",
    "valid-until-min",
    "valid-until-max",
    "date-max-future",
    "inrelease-path",
    "snapshot",
}
DEB822_STRUCTURAL = {"types", "uris", "suites", "components", "enabled"}

BOOL_TRUE = {"yes", "true", "1", "on", "with", "enable"}
BOOL_FALSE = {"no", "false", "0", "off", "without", "disable"}

# APT-configuratieopties die het pakketvertrouwen verzwakken. Waarde ``True``
# betekent: kritiek als de optie waar is; ``False``: kritiek als onwaar;
# ``None``: iedere waarde is kritiek (omleiding van vertrouwen of bronnen).
UNSAFE_APT_OPTIONS = {
    "acquire::allowinsecurerepositories": True,
    "acquire::allowweakrepositories": True,
    "acquire::allowdowngradetoinsecurerepositories": True,
    "apt::get::allowunauthenticated": True,
    "apt::authentication::trustcdrom": True,
    "acquire::check-valid-until": False,
    "acquire::check-date": False,
    "acquire::https::verify-peer": False,
    "acquire::https::verify-host": False,
    "acquire::https::cainfo": None,
    "acquire::https::capath": None,
    "acquire::gpgv::options": None,
    "dir::etc::trusted": None,
    "dir::etc::trustedparts": None,
    "dir::etc::sourcelist": None,
    "dir::etc::sourceparts": None,
    "dir::etc::main": None,
    "dir::etc::parts": None,
}
HOST_SCOPED_APT_OPTIONS = {"verify-peer": False, "verify-host": False}


class PolicyError(Exception):
    """Ongeldige invoer of ongeldig beleid (exitcode 2)."""


# --- Strikte JSON -----------------------------------------------------------------


def _reject_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise PolicyError(f"dubbele sleutel in JSON: {key}")
        result[key] = value
    return result


def _reject_constant(name):
    raise PolicyError(f"ongeldige JSON-waarde: {name}")


def load_json_strict(path, limit=MAX_POLICY_BYTES):
    data = read_limited(path, limit)
    try:
        return json.loads(
            data,
            object_pairs_hook=_reject_duplicates,
            parse_constant=_reject_constant,
            parse_float=lambda s: _reject_constant(f"drijvende komma {s}"),
        )
    except json.JSONDecodeError as exc:
        raise PolicyError(f"ongeldige JSON in {path}: {exc}") from exc


def read_limited(path, limit=MAX_FILE_BYTES):
    try:
        with open(path, "rb") as handle:
            data = handle.read(limit + 1)
    except OSError as exc:
        raise PolicyError(f"kan {path} niet lezen: {exc.strerror}") from exc
    if len(data) > limit:
        raise PolicyError(f"{path} is groter dan {limit} bytes")
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise PolicyError(f"{path} is geen geldige UTF-8") from exc


# --- Beleid -----------------------------------------------------------------------


def _expect_keys(obj, required, where, optional=()):
    if not isinstance(obj, dict):
        raise PolicyError(f"{where}: object verwacht")
    missing = [k for k in required if k not in obj]
    unknown = [k for k in obj if k not in required and k not in optional]
    if missing:
        raise PolicyError(f"{where}: ontbrekende sleutels {missing}")
    if unknown:
        raise PolicyError(f"{where}: onbekende sleutels {unknown}")


def _expect_str_list(value, where, pattern=None, allow_empty=True):
    if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
        raise PolicyError(f"{where}: lijst met tekst verwacht")
    if not allow_empty and not value:
        raise PolicyError(f"{where}: mag niet leeg zijn")
    if len(set(value)) != len(value):
        raise PolicyError(f"{where}: dubbele waarden")
    if pattern is not None:
        for item in value:
            if not pattern.match(item):
                raise PolicyError(f"{where}: ongeldige waarde {item!r}")


def _expect_https_uri(uri, where):
    if not isinstance(uri, str):
        raise PolicyError(f"{where}: URI verwacht")
    parts = urlsplit(uri)
    if parts.scheme != "https" or not parts.hostname or parts.username or parts.password:
        raise PolicyError(f"{where}: alleen https-URI's zonder inloggegevens: {uri}")
    if parts.port is not None or parts.query or parts.fragment:
        raise PolicyError(f"{where}: geen poort, query of fragment toegestaan: {uri}")
    if not HOST_RE.match(parts.hostname):
        raise PolicyError(f"{where}: ongeldige hostnaam in {uri}")


def _expect_abs_path(path, where):
    if not isinstance(path, str) or not path.startswith("/") or "/../" in path + "/":
        raise PolicyError(f"{where}: absoluut pad zonder '..' verwacht")


def validate_policy(policy):
    _expect_keys(
        policy,
        [
            "schema_version",
            "releases",
            "architectures",
            "official",
            "pro",
            "canonical_endpoints",
            "trusted_parts_tolerated",
            "deployment_keyring_dirs",
            "deployment_sources",
        ],
        "beleid",
    )
    if policy["schema_version"] != 1:
        raise PolicyError("beleid: schema_version 1 verwacht")
    releases = policy["releases"]
    if not isinstance(releases, dict) or not releases:
        raise PolicyError("beleid: releases mag niet leeg zijn")
    for version, info in releases.items():
        if not RELEASE_RE.match(version):
            raise PolicyError(f"beleid: ongeldige release {version!r}")
        _expect_keys(info, ["codename"], f"releases.{version}")
        if not isinstance(info["codename"], str) or not re.match(r"^[a-z]+$", info["codename"]):
            raise PolicyError(f"releases.{version}: ongeldige codenaam")
    _expect_str_list(policy["architectures"], "architectures", ARCH_RE, allow_empty=False)

    official = policy["official"]
    _expect_keys(
        official,
        ["keyring", "components", "sources_file", "legacy_file", "repositories"],
        "official",
    )
    _expect_abs_path(official["keyring"], "official.keyring")
    _expect_abs_path(official["sources_file"], "official.sources_file")
    _expect_abs_path(official["legacy_file"], "official.legacy_file")
    _expect_str_list(official["components"], "official.components", allow_empty=False)
    if not isinstance(official["repositories"], list) or not official["repositories"]:
        raise PolicyError("official.repositories mag niet leeg zijn")
    for i, repo in enumerate(official["repositories"]):
        where = f"official.repositories[{i}]"
        _expect_keys(repo, ["id", "uri", "suites", "tolerated_suites"], where)
        _expect_https_uri(repo["uri"], where)
        _expect_str_list(repo["suites"], where + ".suites", allow_empty=False)
        _expect_str_list(repo["tolerated_suites"], where + ".tolerated_suites")

    pro = policy["pro"]
    _expect_keys(pro, ["expected_services", "services"], "pro")
    ids = []
    for i, svc in enumerate(pro["services"]):
        where = f"pro.services[{i}]"
        _expect_keys(svc, ["id", "uri", "suites", "components", "keyring", "releases"], where)
        _expect_https_uri(svc["uri"], where)
        _expect_str_list(svc["suites"], where + ".suites", allow_empty=False)
        _expect_str_list(svc["components"], where + ".components", allow_empty=False)
        _expect_str_list(svc["releases"], where + ".releases", RELEASE_RE)
        _expect_abs_path(svc["keyring"], where + ".keyring")
        ids.append(svc["id"])
    _expect_str_list(pro["expected_services"], "pro.expected_services")
    for svc_id in pro["expected_services"]:
        if svc_id not in ids:
            raise PolicyError(f"pro.expected_services: onbekende dienst {svc_id}")

    for i, ep in enumerate(policy["canonical_endpoints"]):
        _expect_keys(ep, ["host", "purpose"], f"canonical_endpoints[{i}]")
        if not isinstance(ep["host"], str) or not HOST_RE.match(ep["host"]):
            raise PolicyError(f"canonical_endpoints[{i}]: ongeldige host")

    _expect_str_list(policy["trusted_parts_tolerated"], "trusted_parts_tolerated", KEYRING_NAME_RE)
    _expect_str_list(policy["deployment_keyring_dirs"], "deployment_keyring_dirs", allow_empty=False)
    for path in policy["deployment_keyring_dirs"]:
        _expect_abs_path(path, "deployment_keyring_dirs")

    reserved = {official["keyring"]} | {svc["keyring"] for svc in pro["services"]}
    used = set()
    for i, dep in enumerate(policy["deployment_sources"]):
        where = f"deployment_sources[{i}]"
        _expect_keys(
            dep,
            ["id", "uris", "suites", "components", "signed_by", "signed_by_sha256"],
            where,
            optional=("description",),
        )
        if not isinstance(dep["uris"], list) or not dep["uris"]:
            raise PolicyError(f"{where}.uris mag niet leeg zijn")
        for uri in dep["uris"]:
            _expect_https_uri(uri, where + ".uris")
        _expect_str_list(dep["suites"], where + ".suites", allow_empty=False)
        _expect_str_list(dep["components"], where + ".components")
        _expect_abs_path(dep["signed_by"], where + ".signed_by")
        if os.path.dirname(dep["signed_by"]) not in policy["deployment_keyring_dirs"]:
            raise PolicyError(f"{where}.signed_by: sleutel buiten deployment_keyring_dirs")
        if dep["signed_by"] in reserved or dep["signed_by"] in used:
            raise PolicyError(f"{where}.signed_by: iedere deploymentbron vereist een eigen sleutel")
        used.add(dep["signed_by"])
        if not isinstance(dep["signed_by_sha256"], str) or not SHA256_RE.match(dep["signed_by_sha256"]):
            raise PolicyError(f"{where}.signed_by_sha256: sha256 (64 hex, kleine letters) verwacht")
    return policy


class Context:
    """Beleid toegepast op één release en architectuur."""

    def __init__(self, policy, root, release, arch, expected_uid):
        self.policy = policy
        self.root = root
        self.release = release
        self.arch = arch
        self.expected_uid = expected_uid
        self.codename = policy["releases"][release]["codename"]

    def expand(self, suites):
        return [s.replace("{codename}", self.codename) for s in suites]

    def host_path(self, path):
        return os.path.join(self.root, path.lstrip("/"))


def default_policy_path():
    here = os.path.dirname(os.path.abspath(__file__))
    return os.path.normpath(os.path.join(here, "..", "..", "policy", "apt-sources.json"))


def detect_release(root):
    path = os.path.join(root, "etc/os-release")
    values = {}
    for line in read_limited(path, 64 * 1024).splitlines():
        if "=" not in line or line.startswith("#"):
            continue
        key, _, value = line.partition("=")
        values[key.strip()] = value.strip().strip('"').strip("'")
    if values.get("ID") != "ubuntu":
        raise PolicyError("geen Ubuntu-systeem volgens os-release")
    return values.get("VERSION_ID", "")


def expected_owner_uid():
    if os.environ.get("PRIMOUS_TEST_ROOT") and os.geteuid() != 0:
        return os.geteuid()
    return 0


def make_context(args):
    policy = validate_policy(load_json_strict(args.policy or default_policy_path()))
    root = args.root
    if not os.path.isdir(root):
        raise PolicyError(f"root {root} is geen map")
    release = args.release or detect_release(root)
    if release not in policy["releases"]:
        raise PolicyError(f"Ubuntu {release} staat niet in het pakketbronbeleid")
    arch = getattr(args, "arch", None)
    if arch is not None and arch not in policy["architectures"]:
        raise PolicyError(f"architectuur {arch} staat niet in het pakketbronbeleid")
    return Context(policy, root, release, arch, expected_owner_uid())


# --- Bronbestanden lezen ----------------------------------------------------------


class Entry:
    """Eén actieve bronregel (one-line) of stanza (deb822)."""

    def __init__(self, path, index, fmt, types, uris, suites, components, options, raw_signed_by):
        self.path = path
        self.index = index
        self.fmt = fmt
        self.types = types
        self.uris = uris
        self.suites = suites
        self.components = components
        self.options = options
        self.raw_signed_by = raw_signed_by
        self.findings = []
        self.category = None


def parse_one_line(text, path):
    """Parseert het one-line-formaat. Geeft (entries, regels) terug."""
    entries = []
    lines = text.split("\n")
    for number, line in enumerate(lines):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        stripped = stripped.split("#", 1)[0].strip()
        options = {}
        raw_signed_by = None
        match = re.match(r"^(deb|deb-src)\s+(.*)$", stripped)
        if not match:
            raise PolicyError(f"{path}:{number + 1}: onbekend brontype")
        kind, rest = match.group(1), match.group(2)
        if rest.startswith("["):
            end = rest.find("]")
            if end < 0:
                raise PolicyError(f"{path}:{number + 1}: niet-afgesloten opties")
            for item in rest[1:end].split():
                key, sep, value = item.partition("=")
                if not sep:
                    raise PolicyError(f"{path}:{number + 1}: ongeldige optie {item}")
                key = key.lower().rstrip("+-")
                options[key] = value
                if key == "signed-by":
                    raw_signed_by = value
            rest = rest[end + 1 :].strip()
        words = rest.split()
        if len(words) < 2:
            raise PolicyError(f"{path}:{number + 1}: URI en suite verwacht")
        entries.append(
            Entry(path, number, "list", [kind], [words[0]], [words[1]], words[2:], options, raw_signed_by)
        )
    return entries, lines


def parse_deb822(text, path):
    """Parseert deb822. Geeft (entries, stanzas) terug; stanzas = lijst regellijsten."""
    stanzas = []
    current = []
    for line in text.split("\n"):
        if line.strip() == "":
            if current:
                stanzas.append(current)
                current = []
            continue
        current.append(line)
    if current:
        stanzas.append(current)

    entries = []
    for index, stanza in enumerate(stanzas):
        fields = {}
        last = None
        for line in stanza:
            if line.startswith("#"):
                continue
            if line[:1] in (" ", "\t"):
                if last is None:
                    raise PolicyError(f"{path}: vervolgregel zonder veld")
                fields[last] += "\n" + line.strip()
                continue
            key, sep, value = line.partition(":")
            if not sep or not key.strip() or " " in key.strip():
                raise PolicyError(f"{path}: ongeldige regel in stanza {index + 1}")
            last = key.strip().lower()
            if last in fields:
                raise PolicyError(f"{path}: dubbel veld {key.strip()} in stanza {index + 1}")
            fields[last] = value.strip()
        if not fields:
            continue
        enabled = fields.get("enabled", "yes").strip().lower()
        if enabled in BOOL_FALSE:
            continue
        if enabled not in BOOL_TRUE:
            raise PolicyError(f"{path}: ongeldige waarde voor Enabled in stanza {index + 1}")
        for required in ("types", "uris", "suites"):
            if required not in fields:
                raise PolicyError(f"{path}: veld {required} ontbreekt in stanza {index + 1}")
        options = {}
        for key, value in fields.items():
            if key not in DEB822_STRUCTURAL:
                options[key] = value
        entries.append(
            Entry(
                path,
                index,
                "sources",
                fields["types"].split(),
                fields["uris"].split(),
                fields["suites"].split(),
                fields.get("components", "").split(),
                options,
                fields.get("signed-by"),
            )
        )
    return entries, stanzas


def list_source_files(ctx):
    """Geeft (relatief pad, absoluut pad) van alle bronbestanden die APT leest."""
    result = []
    legacy = ctx.policy["official"]["legacy_file"]
    if os.path.lexists(ctx.host_path(legacy)):
        result.append(legacy)
    parts = "/etc/apt/sources.list.d"
    host_parts = ctx.host_path(parts)
    if os.path.isdir(host_parts):
        for name in sorted(os.listdir(host_parts)):
            if SOURCE_NAME_RE.match(name):
                result.append(f"{parts}/{name}")
    return result


# --- Controles --------------------------------------------------------------------


def finding(code, severity, path, detail, drift=True):
    return {"id": code, "severity": severity, "path": path, "detail": detail, "drift": drift}


def normalize_uri(uri):
    parts = urlsplit(uri)
    host = (parts.hostname or "").lower()
    path = parts.path.rstrip("/")
    return parts, host, path


def check_keyring(ctx, path, expected_sha256=None):
    """Controleert een sleutelbestand; geeft een lijst foutteksten terug."""
    problems = []
    host = ctx.host_path(path)
    try:
        info = os.lstat(host)
    except FileNotFoundError:
        return [f"sleutelbestand {path} ontbreekt"]
    except OSError as exc:
        return [f"sleutelbestand {path} niet leesbaar: {exc.strerror}"]
    if stat.S_ISLNK(info.st_mode):
        return [f"sleutelbestand {path} is een symbolische link"]
    if not stat.S_ISREG(info.st_mode):
        return [f"sleutelbestand {path} is geen gewoon bestand"]
    if info.st_uid != ctx.expected_uid:
        problems.append(f"sleutelbestand {path} heeft een onverwachte eigenaar")
    if info.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
        problems.append(f"sleutelbestand {path} is schrijfbaar voor groep of anderen")
    if expected_sha256 is not None:
        digest = hashlib.sha256()
        with open(host, "rb") as handle:
            for block in iter(lambda: handle.read(65536), b""):
                digest.update(block)
        if digest.hexdigest() != expected_sha256:
            problems.append(f"sleutelbestand {path} wijkt af van de goedgekeurde checksum")
    return problems


def classify_entry(ctx, entry, phase):
    """Vult entry.findings en entry.category ('official', 'pro', 'deployment', 'invalid')."""
    findings = entry.findings
    where = f"{entry.path} ({'stanza' if entry.fmt == 'sources' else 'regel'} {entry.index + 1})"

    for key, value in entry.options.items():
        if key in UNSAFE_SOURCE_OPTIONS and value.strip().lower() in (
            {UNSAFE_SOURCE_OPTIONS[key]} | (BOOL_TRUE if UNSAFE_SOURCE_OPTIONS[key] == "yes" else BOOL_FALSE)
        ):
            findings.append(finding("unsafe-source-option", CRITICAL, entry.path, f"{where}: onveilige optie {key}={value}"))
        elif key not in KNOWN_SOURCE_OPTIONS and not key.startswith("x-"):
            findings.append(finding("unknown-source-option", CRITICAL, entry.path, f"{where}: onbekende optie {key}"))

    for kind in entry.types:
        if kind not in ("deb", "deb-src"):
            findings.append(finding("invalid-type", CRITICAL, entry.path, f"{where}: onbekend type {kind}"))

    signed_by = entry.raw_signed_by
    if signed_by is None or not signed_by.strip():
        findings.append(finding("signed-by-missing", CRITICAL, entry.path, f"{where}: Signed-By ontbreekt"))
        signed_by = None
    elif "BEGIN PGP" in signed_by or "\n" in signed_by.strip():
        findings.append(finding("signed-by-embedded", CRITICAL, entry.path, f"{where}: ingesloten sleutel niet toegestaan; gebruik een afzonderlijk sleutelbestand"))
        signed_by = None
    elif "," in signed_by or " " in signed_by.strip() or not signed_by.startswith("/"):
        findings.append(finding("signed-by-invalid", CRITICAL, entry.path, f"{where}: Signed-By moet precies één absoluut pad naar een sleutelbestand zijn"))
        signed_by = None

    categories = set()
    for uri in entry.uris:
        parts, host, path = normalize_uri(uri)
        if parts.scheme != "https":
            findings.append(finding("insecure-transport", CRITICAL, entry.path, f"{where}: {parts.scheme or 'onbekend'}-transport niet toegestaan ({host or uri})"))
            categories.add("invalid")
            continue
        if parts.username or parts.password:
            findings.append(finding("credentials-in-uri", CRITICAL, entry.path, f"{where}: inloggegevens in de URI zijn niet toegestaan"))
            categories.add("invalid")
            continue
        if parts.port is not None or parts.query or parts.fragment:
            findings.append(finding("uri-not-allowed", CRITICAL, entry.path, f"{where}: poort, query of fragment niet toegestaan ({host})"))
            categories.add("invalid")
            continue
        norm = f"https://{host}{path}"
        categories.add(_classify_uri(ctx, entry, norm, host, signed_by, where, phase))

    if "invalid" in categories or len(categories) != 1:
        entry.category = "invalid"
        if len(categories) > 1 and "invalid" not in categories:
            findings.append(finding("mixed-source", CRITICAL, entry.path, f"{where}: bronnen van verschillende soorten in één stanza"))
    else:
        entry.category = categories.pop()
    if any(f["severity"] == CRITICAL for f in findings):
        entry.category = "invalid"


def _classify_uri(ctx, entry, norm, host, signed_by, where, phase):
    findings = entry.findings
    official = ctx.policy["official"]
    for repo in official["repositories"]:
        if norm == repo["uri"]:
            allowed = set(ctx.expand(repo["suites"]))
            tolerated = set(ctx.expand(repo["tolerated_suites"]))
            for suite in entry.suites:
                if suite in allowed:
                    continue
                if suite in tolerated:
                    findings.append(finding("official-suite-outside-policy", WARNING, entry.path, f"{where}: officiële suite {suite} valt buiten de gewenste toestand"))
                    continue
                findings.append(finding("suite-not-allowed", CRITICAL, entry.path, f"{where}: suite {suite} is niet toegestaan voor {repo['id']}"))
            bad = [c for c in entry.components if c not in official["components"]]
            if bad or not entry.components:
                findings.append(finding("component-not-allowed", CRITICAL, entry.path, f"{where}: componenten {bad or '(geen)'} niet toegestaan"))
            if signed_by is not None and signed_by != official["keyring"]:
                findings.append(finding("signed-by-mismatch", CRITICAL, entry.path, f"{where}: officiële bron moet {official['keyring']} gebruiken"))
            elif signed_by is not None:
                for problem in check_keyring(ctx, signed_by):
                    findings.append(finding("keyring-invalid", CRITICAL, entry.path, f"{where}: {problem}"))
            return "official"

    for svc in ctx.policy["pro"]["services"]:
        if norm == svc["uri"]:
            if ctx.release not in svc["releases"]:
                findings.append(finding("pro-service-unavailable", CRITICAL, entry.path, f"{where}: Pro-dienst {svc['id']} is niet goedgekeurd voor Ubuntu {ctx.release}"))
                return "invalid"
            allowed = set(ctx.expand(svc["suites"]))
            for suite in entry.suites:
                if suite not in allowed:
                    findings.append(finding("suite-not-allowed", CRITICAL, entry.path, f"{where}: suite {suite} is niet toegestaan voor {svc['id']}"))
            bad = [c for c in entry.components if c not in svc["components"]]
            if bad or not entry.components:
                findings.append(finding("component-not-allowed", CRITICAL, entry.path, f"{where}: componenten {bad or '(geen)'} niet toegestaan"))
            if signed_by is not None and signed_by != svc["keyring"]:
                findings.append(finding("signed-by-mismatch", CRITICAL, entry.path, f"{where}: Pro-dienst {svc['id']} moet {svc['keyring']} gebruiken"))
            elif signed_by is not None:
                for problem in check_keyring(ctx, signed_by):
                    findings.append(finding("keyring-invalid", CRITICAL, entry.path, f"{where}: {problem}"))
            return "pro:" + svc["id"]

    for dep in ctx.policy["deployment_sources"]:
        if norm in [u.rstrip("/") for u in dep["uris"]]:
            if phase == "pro":
                findings.append(finding("unexpected-source", CRITICAL, entry.path, f"{where}: deploymentbron in de Pro-controle"))
                return "invalid"
            for suite in entry.suites:
                if suite not in dep["suites"]:
                    findings.append(finding("suite-not-allowed", CRITICAL, entry.path, f"{where}: suite {suite} is niet goedgekeurd voor {dep['id']}"))
            bad = [c for c in entry.components if c not in dep["components"]]
            if bad:
                findings.append(finding("component-not-allowed", CRITICAL, entry.path, f"{where}: componenten {bad} niet goedgekeurd voor {dep['id']}"))
            if signed_by is not None and signed_by != dep["signed_by"]:
                findings.append(finding("signed-by-mismatch", CRITICAL, entry.path, f"{where}: deploymentbron {dep['id']} moet {dep['signed_by']} gebruiken"))
            elif signed_by is not None:
                for problem in check_keyring(ctx, signed_by, dep["signed_by_sha256"]):
                    findings.append(finding("keyring-invalid", CRITICAL, entry.path, f"{where}: {problem}"))
            return "deployment:" + dep["id"]

    if host in ("ppa.launchpad.net", "ppa.launchpadcontent.net", "private-ppa.launchpadcontent.net"):
        detail = f"{where}: ongeautoriseerde PPA ({norm})"
    else:
        detail = f"{where}: bron niet goedgekeurd ({norm})"
    findings.append(finding("unauthorized-source", CRITICAL, entry.path, detail))
    return "invalid"


def read_source_file(ctx, rel):
    host = ctx.host_path(rel)
    if os.path.islink(host):
        return None, [finding("source-symlink", CRITICAL, rel, f"{rel} is een symbolische link")], None
    if not os.path.isfile(host):
        return None, [finding("source-not-regular", CRITICAL, rel, f"{rel} is geen gewoon bestand")], None
    text = read_limited(host)
    try:
        if rel.endswith(".sources"):
            entries, units = parse_deb822(text, rel)
        else:
            entries, units = parse_one_line(text, rel)
    except PolicyError as exc:
        return None, [finding("source-unparseable", CRITICAL, rel, str(exc))], None
    return entries, [], (text, units)


# --- APT-configuratie -------------------------------------------------------------


def tokenize_apt_conf(text, path):
    tokens = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch in " \t\r\n":
            i += 1
        elif text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            if j < 0:
                raise PolicyError(f"{path}: niet-afgesloten commentaar")
            i = j + 2
        elif ch == "#":
            j = text.find("\n", i)
            line = text[i : n if j < 0 else j]
            word = line.split(None, 1)[0] if line.split() else "#"
            if word in ("#clear", "#include"):
                tokens.append(("directive", line.strip()))
            i = n if j < 0 else j
        elif ch in "{};":
            tokens.append((ch, ch))
            i += 1
        elif ch == '"':
            j = text.find('"', i + 1)
            if j < 0:
                raise PolicyError(f"{path}: niet-afgesloten tekenreeks")
            tokens.append(("string", text[i + 1 : j]))
            i = j + 1
        else:
            j = i
            while j < n and text[j] not in ' \t\r\n{};"':
                j += 1
            tokens.append(("word", text[i:j]))
            i = j
    return tokens


def parse_apt_conf(text, path):
    """Geeft een lijst (sleutel, waarde of None, soort) terug; sleutels in kleine letters."""
    tokens = tokenize_apt_conf(text, path)
    stack = []
    items = []
    i = 0
    while i < len(tokens):
        kind, value = tokens[i]
        if kind == "directive":
            items.append((value.split(None, 1)[0], value, "directive"))
            i += 1
            continue
        if kind == "}":
            if not stack:
                raise PolicyError(f"{path}: onverwachte '}}'")
            stack.pop()
            i += 1
            if i < len(tokens) and tokens[i][0] == ";":
                i += 1
            continue
        if kind == ";":
            i += 1
            continue
        if kind == "string":
            # Lijstelement binnen een blok: "waarde";
            key = "::".join(stack) + "::" if stack else ""
            items.append((key.lower(), value, "value"))
            i += 1
            continue
        if kind != "word":
            raise PolicyError(f"{path}: onverwacht teken {value!r}")
        key = value
        i += 1
        if i < len(tokens) and tokens[i][0] == "{":
            stack.append(key)
            i += 1
            continue
        full = "::".join(stack + [key]) if stack else key
        if i < len(tokens) and tokens[i][0] in ("string", "word"):
            items.append((full.lower(), tokens[i][1], "value"))
            i += 1
        else:
            items.append((full.lower(), None, "value"))
        if i < len(tokens) and tokens[i][0] == ";":
            i += 1
        else:
            raise PolicyError(f"{path}: ';' verwacht na {full}")
    if stack:
        raise PolicyError(f"{path}: niet-afgesloten blok {'::'.join(stack)}")
    return items


def _bool_value(value):
    if value is None:
        return None
    low = value.strip().lower()
    if low in BOOL_TRUE:
        return True
    if low in BOOL_FALSE:
        return False
    return None


def audit_apt_conf(ctx):
    findings = []
    files = []
    main = "/etc/apt/apt.conf"
    if os.path.lexists(ctx.host_path(main)):
        files.append(main)
    parts = "/etc/apt/apt.conf.d"
    if os.path.isdir(ctx.host_path(parts)):
        for name in sorted(os.listdir(ctx.host_path(parts))):
            if APT_CONF_NAME_RE.match(name) and (name.endswith(".conf") or "." not in name):
                files.append(f"{parts}/{name}")
    for rel in files:
        host = ctx.host_path(rel)
        if os.path.islink(host) or not os.path.isfile(host):
            findings.append(finding("apt-conf-not-regular", CRITICAL, rel, f"{rel} is geen gewoon bestand", drift=False))
            continue
        try:
            items = parse_apt_conf(read_limited(host), rel)
        except PolicyError as exc:
            findings.append(finding("apt-conf-unparseable", CRITICAL, rel, str(exc), drift=False))
            continue
        for key, value, kind in items:
            if kind == "directive":
                if key == "#include":
                    findings.append(finding("apt-conf-include", CRITICAL, rel, f"{rel}: #include is niet controleerbaar", drift=False))
                continue
            rule_key = key.rstrip(":")
            if rule_key in UNSAFE_APT_OPTIONS:
                rule = UNSAFE_APT_OPTIONS[rule_key]
                flag = _bool_value(value)
                if rule is None or flag is None or flag == rule:
                    findings.append(finding("unsafe-apt-option", CRITICAL, rel, f"{rel}: onveilige APT-optie {rule_key}={value}", drift=False))
                continue
            parts_key = rule_key.split("::")
            if len(parts_key) == 4 and parts_key[0] == "acquire" and parts_key[1] == "https" and parts_key[3] in HOST_SCOPED_APT_OPTIONS:
                flag = _bool_value(value)
                if flag is None or flag == HOST_SCOPED_APT_OPTIONS[parts_key[3]]:
                    findings.append(finding("unsafe-apt-option", CRITICAL, rel, f"{rel}: onveilige APT-optie {rule_key}={value}", drift=False))
    return findings


# --- Globale sleutels -------------------------------------------------------------


def audit_trusted(ctx):
    findings = []
    actions = []
    trusted = "/etc/apt/trusted.gpg"
    if os.path.lexists(ctx.host_path(trusted)):
        findings.append(finding("global-keyring", CRITICAL, trusted, f"{trusted}: algemeen vertrouwde sleutelbos niet toegestaan"))
        actions.append(("remove", trusted, "algemeen vertrouwde sleutelbos"))
    parts = "/etc/apt/trusted.gpg.d"
    host = ctx.host_path(parts)
    if os.path.isdir(host):
        for name in sorted(os.listdir(host)):
            rel = f"{parts}/{name}"
            if not KEYRING_NAME_RE.match(name):
                continue  # APT leest alleen *.gpg en *.asc
            if name in ctx.policy["trusted_parts_tolerated"]:
                info = os.lstat(ctx.host_path(rel))
                if stat.S_ISREG(info.st_mode) and info.st_uid == ctx.expected_uid and not info.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
                    continue
                findings.append(finding("global-keyring", CRITICAL, rel, f"{rel}: getolereerde Ubuntu-sleutel heeft onverwachte eigenschappen"))
                actions.append(("manual", rel, "getolereerde sleutel met onverwachte eigenschappen"))
                continue
            findings.append(finding("global-keyring", CRITICAL, rel, f"{rel}: algemeen vertrouwde sleutel niet toegestaan"))
            actions.append(("remove", rel, "algemeen vertrouwde sleutel"))
    return findings, actions


# --- Gewenste toestand ------------------------------------------------------------


def render_official(ctx):
    official = ctx.policy["official"]
    blocks = [MANAGED_HEADER.rstrip("\n")]
    for repo in official["repositories"]:
        blocks.append(
            "\n".join(
                [
                    "Types: deb",
                    f"URIs: {repo['uri']}",
                    "Suites: " + " ".join(ctx.expand(repo["suites"])),
                    "Components: " + " ".join(official["components"]),
                    f"Signed-By: {official['keyring']}",
                ]
            )
        )
    return "\n\n".join(blocks) + "\n"


def render_disabled(ctx, rel, text, units, bad_indexes):
    """Schakelt alleen de ongeldige regels/stanzas uit; geldige blijven behouden."""
    if rel.endswith(".sources"):
        out = []
        for index, stanza in enumerate(units):
            if index in bad_indexes:
                out.append("\n".join(DISABLED_PREFIX + line if not line.startswith("#") else line for line in stanza))
            else:
                out.append("\n".join(stanza))
        return "\n\n".join(out) + "\n"
    lines = list(units)
    for index in bad_indexes:
        lines[index] = DISABLED_PREFIX + lines[index]
    result = "\n".join(lines)
    return result if result.endswith("\n") else result + "\n"


def analyse(ctx, phase):
    """Analyseert de huidige toestand. Geeft (findings, plan, contents) terug."""
    findings = []
    plan = []
    contents = {}
    official = ctx.policy["official"]
    desired_official = render_official(ctx)
    pro_seen = set()

    for rel in list_source_files(ctx):
        entries, errors, raw = read_source_file(ctx, rel)
        findings.extend(errors)
        if entries is None:
            plan.append(("manual", rel, "bronbestand niet automatisch te corrigeren"))
            continue
        bad = set()
        file_categories = set()
        for entry in entries:
            classify_entry(ctx, entry, phase)
            findings.extend(entry.findings)
            if entry.category == "invalid":
                bad.add(entry.index)
            else:
                file_categories.add(entry.category.split(":")[0])
                if entry.category.startswith("pro:"):
                    pro_seen.add(entry.category[4:])
        if rel == official["sources_file"]:
            if file_categories - {"official"}:
                findings.append(finding("foreign-entries-in-managed-file", CRITICAL, rel, f"{rel} bevat niet-officiële bronnen; verplaats ze naar een eigen bestand"))
                plan.append(("manual", rel, "beheerd bestand bevat niet-officiële bronnen"))
            continue
        if "official" in file_categories:
            code = "legacy-sources-list" if rel == official["legacy_file"] else "official-outside-managed-file"
            findings.append(finding(code, WARNING, rel, f"{rel}: officiële bron buiten {official['sources_file']}"))
        if "pro" in file_categories and bad:
            plan.append(("manual", rel, "door Ubuntu Pro beheerd bestand met ongeldige bron; herstel via de Pro-client"))
            continue
        if bad or "official" in file_categories:
            disable = set(bad)
            if "official" in file_categories:
                disable |= {e.index for e in entries if e.category == "official"}
            plan.append(("disable", rel, "ongeldige of dubbele bronnen uitschakelen"))
            contents[rel] = render_disabled(ctx, rel, raw[0], raw[1], disable)
        elif file_categories:
            plan.append(("keep", rel, "geldige " + "/".join(sorted(file_categories)) + "-bronnen behouden"))
        else:
            plan.append(("keep", rel, "geen actieve bronnen"))

    # Officieel bronbestand: exact de gewenste inhoud.
    src = official["sources_file"]
    host = ctx.host_path(src)
    current = None
    if os.path.isfile(host) and not os.path.islink(host):
        current = read_limited(host)
    if current != desired_official:
        sev = WARNING if phase == "initial" else CRITICAL
        findings.append(finding("official-sources-drift", sev, src, f"{src} wijkt af van de gewenste officiële bronnen"))
        plan.append(("write", src, "officiële bronnen (HTTPS, Signed-By) schrijven"))
        contents[src] = desired_official
    else:
        plan.append(("keep", src, "officiële bronnen zijn conform"))

    trust_findings, trust_actions = audit_trusted(ctx)
    findings.extend(trust_findings)
    plan.extend(trust_actions)

    conf_findings = audit_apt_conf(ctx)
    findings.extend(conf_findings)
    for item in conf_findings:
        plan.append(("manual", item["path"], "onveilige APT-optie; geen automatische correctie (M-APT12)"))

    if phase in ("pro", "final"):
        for svc_id in ctx.policy["pro"]["expected_services"]:
            if svc_id not in pro_seen:
                findings.append(finding("pro-service-missing", WARNING, "/etc/apt/sources.list.d", f"Ubuntu Pro-bron {svc_id} niet gevonden (activering: Pro-stap van #7)", drift=False))
    return findings, plan, contents


def dedupe_plan(plan):
    seen = {}
    order = []
    rank = {"manual": 4, "remove": 3, "write": 2, "disable": 2, "keep": 1}
    for action, path, reason in plan:
        if path not in seen:
            order.append(path)
            seen[path] = (action, path, reason)
        elif rank[action] > rank[seen[path][0]]:
            seen[path] = (action, path, reason)
    return [seen[p] for p in order]


# --- Subcommando's ----------------------------------------------------------------


def critical_count(findings):
    return sum(1 for f in findings if f["severity"] == CRITICAL)


def cmd_audit(args):
    ctx = make_context(args)
    findings, _plan, _contents = analyse(ctx, args.phase)
    if args.phase == "pro":
        findings = [f for f in findings if f["id"] not in ("official-sources-drift", "legacy-sources-list")]
    result = {
        "schema_version": 1,
        "module": "apt_sources",
        "phase": args.phase,
        "release": ctx.release,
        "ok": critical_count(findings) == 0,
        "findings": findings,
    }
    emit(result, args.format)
    return EXIT_OK if result["ok"] else EXIT_FINDING


def cmd_plan(args):
    ctx = make_context(args)
    _findings, plan, _contents = analyse(ctx, "final")
    plan = dedupe_plan(plan)
    if args.format == "nul":
        out = sys.stdout
        for action, path, _reason in plan:
            out.write(f"{action}\0{path}\0")
        return EXIT_OK
    if args.format == "text":
        for action, path, reason in plan:
            print(f"{action:8} {path}: {reason}")
        return EXIT_OK
    emit({"schema_version": 1, "module": "apt_sources", "actions": [{"action": a, "path": p, "reason": r} for a, p, r in plan]}, "json")
    return EXIT_OK


def cmd_content(args):
    ctx = make_context(args)
    _findings, plan, contents = analyse(ctx, "final")
    if args.path not in contents:
        raise PolicyError(f"geen gewenste inhoud voor {args.path}")
    sys.stdout.write(contents[args.path])
    return EXIT_OK


def cmd_render(args):
    ctx = make_context(args)
    sys.stdout.write(render_official(ctx))
    return EXIT_OK


def cmd_check_file(args):
    """Valideert een kandidaatbestand (validatiecommando voor atomic_write van #10)."""
    ctx = make_context(args)
    target = args.target or args.file
    name = os.path.basename(target)
    if not SOURCE_NAME_RE.match(name):
        raise PolicyError(f"{target}: geen bronbestandsnaam (.list of .sources)")
    text = read_limited(args.file)
    try:
        if target.endswith(".sources"):
            entries, _units = parse_deb822(text, target)
        else:
            entries, _units = parse_one_line(text, target)
    except PolicyError as exc:
        print(f"ongeldig: {exc}", file=sys.stderr)
        return EXIT_FINDING
    findings = []
    for entry in entries:
        classify_entry(ctx, entry, "final")
        findings.extend(f for f in entry.findings if f["severity"] == CRITICAL)
    for item in findings:
        print(f"ongeldig: {item['detail']}", file=sys.stderr)
    return EXIT_FINDING if findings else EXIT_OK


def cmd_drift(args):
    ctx = make_context(args)
    findings, _plan, _contents = analyse(ctx, "final")
    drift = [f for f in findings if f["drift"]]
    emit({"schema_version": 1, "module": "apt_sources", "drift": bool(drift), "findings": drift}, "json")
    return EXIT_FINDING if drift else EXIT_OK


def endpoint_list(policy):
    seen = []
    result = []
    for repo in policy["official"]["repositories"]:
        host = urlsplit(repo["uri"]).hostname
        if host not in seen:
            seen.append(host)
            result.append({"host": host, "port": 443, "protocol": "tcp", "purpose": f"officiële Ubuntu-bron ({repo['id']})"})
    for svc in policy["pro"]["services"]:
        host = urlsplit(svc["uri"]).hostname
        if host not in seen:
            seen.append(host)
            result.append({"host": host, "port": 443, "protocol": "tcp", "purpose": "Ubuntu Pro ESM/USG"})
    for ep in policy["canonical_endpoints"]:
        if ep["host"] not in seen:
            seen.append(ep["host"])
            result.append({"host": ep["host"], "port": 443, "protocol": "tcp", "purpose": ep["purpose"]})
    return result


def cmd_endpoints(args):
    policy = validate_policy(load_json_strict(args.policy or default_policy_path()))
    emit({"schema_version": 1, "module": "apt_sources", "endpoints": endpoint_list(policy)}, "json")
    return EXIT_OK


def cmd_check_endpoint(args):
    """Dynamische endpointvalidatie: host uit beleid, adressen alleen globaal unicast."""
    policy = validate_policy(load_json_strict(args.policy or default_policy_path()))
    hosts = {e["host"] for e in endpoint_list(policy)}
    host = args.host.lower().rstrip(".")
    problems = []
    if host not in hosts:
        problems.append(f"host {host} staat niet in het pakketbronbeleid")
    for raw in args.addresses:
        try:
            addr = ipaddress.ip_address(raw)
        except ValueError:
            problems.append(f"ongeldig adres {raw}")
            continue
        if not addr.is_global or addr.is_multicast or addr.is_reserved or addr.is_unspecified:
            problems.append(f"adres {raw} is geen globaal unicastadres")
        if isinstance(addr, ipaddress.IPv6Address) and addr.ipv4_mapped is not None:
            problems.append(f"adres {raw} is een IPv4-mapped adres")
    for problem in problems:
        print(f"geweigerd: {problem}", file=sys.stderr)
    return EXIT_FINDING if problems else EXIT_OK


def cmd_managed_paths(args):
    ctx = make_context(args)
    _findings, plan, _contents = analyse(ctx, "final")
    paths = [p for a, p, _r in dedupe_plan(plan) if a in ("write", "disable", "remove")]
    for path in paths:
        sys.stdout.write(path + "\0")
    return EXIT_OK


def cmd_policy_check(args):
    policy = validate_policy(load_json_strict(args.policy or default_policy_path()))
    if args.network:
        network = load_json_strict(args.network)
        _expect_keys(network, ["schema_version", "module", "destinations"], "netwerkbeleid")
        hosts = set()
        for dest in network["destinations"]:
            if dest.get("protocol") != "tcp" or dest.get("port") != 443 or dest.get("dynamic") is not True:
                raise PolicyError("netwerkbeleid: alleen dynamische TCP 443-bestemmingen verwacht")
            hosts.update(dest.get("hosts", []))
        expected = {e["host"] for e in endpoint_list(policy)}
        if hosts != expected:
            raise PolicyError(f"netwerkbeleid wijkt af van het pakketbronbeleid: {sorted(hosts ^ expected)}")
    print("OK: pakketbronbeleid is geldig.")
    return EXIT_OK


def emit(result, fmt):
    if fmt == "text":
        for item in result.get("findings", []):
            print(f"{item['severity'].upper():8} {item['id']}: {item['detail']}")
        if "ok" in result:
            print("conform" if result["ok"] else "niet conform")
        return
    json.dump(result, sys.stdout, ensure_ascii=False, indent=2, sort_keys=True)
    sys.stdout.write("\n")


def build_parser():
    parser = argparse.ArgumentParser(prog="apt_policy.py", description="Pakketbronbeleid van Primous (#21)")
    parser.add_argument("--root", default="/", help="systeemroot (tests: tijdelijke map)")
    parser.add_argument("--policy", help="pad naar apt-sources.json")
    parser.add_argument("--release", help="Ubuntu-versie, bijv. 24.04 (standaard uit os-release)")
    sub = parser.add_subparsers(dest="command", required=True)

    def with_arch(p):
        p.add_argument("--arch", required=True)
        return p

    p = with_arch(sub.add_parser("audit"))
    p.add_argument("--phase", choices=["initial", "pro", "final"], default="final")
    p.add_argument("--format", choices=["json", "text"], default="json")
    p.set_defaults(func=cmd_audit)

    p = with_arch(sub.add_parser("plan"))
    p.add_argument("--format", choices=["json", "nul", "text"], default="json")
    p.set_defaults(func=cmd_plan)

    p = with_arch(sub.add_parser("content"))
    p.add_argument("--path", required=True)
    p.set_defaults(func=cmd_content)

    with_arch(sub.add_parser("render")).set_defaults(func=cmd_render)

    p = with_arch(sub.add_parser("check-file"))
    p.add_argument("--target", help="doelpad (bepaalt het formaat)")
    p.add_argument("file")
    p.set_defaults(func=cmd_check_file)

    with_arch(sub.add_parser("drift")).set_defaults(func=cmd_drift)
    sub.add_parser("endpoints").set_defaults(func=cmd_endpoints)

    p = sub.add_parser("check-endpoint")
    p.add_argument("host")
    p.add_argument("addresses", nargs="*")
    p.set_defaults(func=cmd_check_endpoint)

    with_arch(sub.add_parser("managed-paths")).set_defaults(func=cmd_managed_paths)

    p = sub.add_parser("policy-check")
    p.add_argument("--network", help="pad naar policy/network/apt_sources.json")
    p.set_defaults(func=cmd_policy_check)
    return parser


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except PolicyError as exc:
        print(f"fout: {exc}", file=sys.stderr)
        return EXIT_INVALID


if __name__ == "__main__":
    sys.exit(main())
