#!/usr/bin/env python3
"""Automatische beveiligingsupdates van Primous (issue #22, B4).

Altijd uitvoeren met ``python3 -I``; alleen de standaardbibliotheek. Dit programma
leest uitsluitend bestanden en schrijft alleen naar stdout/stderr: het wijzigt nooit
APT- of systemd-configuratie. Wijzigingen voert ``modules/auto_updates.sh`` uit via de
herstelinterface van #10.

Beleid: ``<PRIMOUS_ROOT>/policy/unattended-upgrades.json`` (centraal, in Git). De
toegestane hosts en suites komen uit het pakketbronbeleid van #21
(``policy/apt-sources.json``); ontbreekt dat, dan is de controle kritiek
(``not_implemented``).

Subcommando's (zie docs/INTERFACES.md, sectie "Automatische beveiligingsupdates"):

    managed-paths | timers | package       (NUL-gescheiden, voor bash)
    content --path PAD
    check-file --target PAD BESTAND
    audit [--dump BESTAND|-] [--apt-policy PAD] [--format json|text]
    drift
    policy-check [--network PAD] [--apt-policy PAD]

Gemeenschappelijke opties: ``--root PAD`` (standaard ``/``), ``--policy PAD`` en
``--release VERSIE`` (standaard uit ``<root>/etc/os-release``).

Exitcodes: 0 = conform; 1 = kritieke bevinding of drift; 2 = ongeldige invoer,
ongeldig beleid of niet-ondersteunde release.
"""

import argparse
import json
import os
import re
import sys
from urllib.parse import urlsplit

EXIT_OK = 0
EXIT_FINDING = 1
EXIT_INVALID = 2

MAX_FILE_BYTES = 1024 * 1024
CRITICAL = "critical"
WARNING = "warning"

RELEASE_RE = re.compile(r"^[0-9]{2}\.[0-9]{2}$")
HOST_RE = re.compile(r"^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")
VALUE_RE = re.compile(r"^[A-Za-z0-9.{}_-]+$")
UNIT_RE = re.compile(r"^[a-z0-9-]+\.(service|timer)$")
DUMP_LINE_RE = re.compile(r'^(\S+) "(.*)";$')

# Sleutels die unattended-upgrades in Origins-Pattern kent (unattended-upgrade,
# match_whitelist_string; upstream commit 67e4294).
PATTERN_KEYS = {"o", "origin", "l", "label", "a", "suite", "archive", "c", "component", "site", "n", "codename"}

HEADER = (
    "// Beheerd door Primous (issue #22, automatische beveiligingsupdates).\n"
    "// Handmatige wijzigingen worden bij de volgende uitvoering gecorrigeerd;\n"
    "// het origineel staat in de back-up van de uitvoering (#10).\n"
)

BOOL_TRUE = {"yes", "true", "1", "on", "with", "enable"}


class PolicyError(Exception):
    """Ongeldige invoer of ongeldig beleid (exitcode 2)."""


def _reject_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise PolicyError(f"dubbele sleutel in JSON: {key}")
        result[key] = value
    return result


def _reject_constant(name):
    raise PolicyError(f"ongeldige JSON-waarde: {name}")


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


def load_json_strict(path):
    try:
        return json.loads(
            read_limited(path, 256 * 1024),
            object_pairs_hook=_reject_duplicates,
            parse_constant=_reject_constant,
            parse_float=lambda s: _reject_constant(f"drijvende komma {s}"),
        )
    except json.JSONDecodeError as exc:
        raise PolicyError(f"ongeldige JSON in {path}: {exc}") from exc


def _expect_keys(obj, keys, where):
    if not isinstance(obj, dict):
        raise PolicyError(f"{where}: object verwacht")
    missing = [k for k in keys if k not in obj]
    unknown = [k for k in obj if k not in keys]
    if missing or unknown:
        raise PolicyError(f"{where}: ontbrekende {missing} of onbekende {unknown} sleutels")


def _expect_abs(path, where):
    if not isinstance(path, str) or not path.startswith("/") or "/../" in path + "/":
        raise PolicyError(f"{where}: absoluut pad zonder '..' verwacht")


def validate_policy(policy):
    _expect_keys(
        policy,
        [
            "schema_version",
            "releases",
            "origins",
            "uu_file",
            "periodic_file",
            "lock_units",
            "lock_dropin_name",
            "lock_path",
            "timers",
            "package",
        ],
        "beleid",
    )
    if policy["schema_version"] != 1:
        raise PolicyError("beleid: schema_version 1 verwacht")
    if not isinstance(policy["releases"], dict) or not policy["releases"]:
        raise PolicyError("beleid: releases mag niet leeg zijn")
    for version, info in policy["releases"].items():
        if not RELEASE_RE.match(version):
            raise PolicyError(f"beleid: ongeldige release {version!r}")
        _expect_keys(info, ["codename"], f"releases.{version}")
        if not isinstance(info["codename"], str) or not re.match(r"^[a-z]+$", info["codename"]):
            raise PolicyError(f"releases.{version}: ongeldige codenaam")
    if not isinstance(policy["origins"], list) or not policy["origins"]:
        raise PolicyError("beleid: origins mag niet leeg zijn")
    ids = set()
    for i, origin in enumerate(policy["origins"]):
        where = f"origins[{i}]"
        _expect_keys(origin, ["id", "origin", "label", "archive", "site"], where)
        for key in ("origin", "label", "archive"):
            if not isinstance(origin[key], str) or not VALUE_RE.match(origin[key]):
                raise PolicyError(f"{where}.{key}: ongeldige waarde")
        if "*" in origin["archive"] or not origin["archive"].endswith("-security"):
            raise PolicyError(f"{where}.archive: alleen beveiligingspockets (*-security) toegestaan")
        if not isinstance(origin["site"], str) or not HOST_RE.match(origin["site"]):
            raise PolicyError(f"{where}.site: ongeldige host")
        if origin["id"] in ids:
            raise PolicyError(f"{where}: dubbele id")
        ids.add(origin["id"])
    for key in ("uu_file", "periodic_file", "lock_path"):
        _expect_abs(policy[key], key)
    for key in ("uu_file", "periodic_file"):
        if not policy[key].startswith("/etc/apt/apt.conf.d/") or "." in os.path.basename(policy[key]):
            raise PolicyError(f"{key}: bestand in /etc/apt/apt.conf.d zonder extensie verwacht")
    if not isinstance(policy["lock_units"], list) or not all(isinstance(u, str) and UNIT_RE.match(u) for u in policy["lock_units"]):
        raise PolicyError("lock_units: lijst met .service-units verwacht")
    if not isinstance(policy["timers"], list) or not all(isinstance(u, str) and UNIT_RE.match(u) for u in policy["timers"]):
        raise PolicyError("timers: lijst met .timer-units verwacht")
    if not isinstance(policy["lock_dropin_name"], str) or not re.match(r"^[a-z0-9-]+\.conf$", policy["lock_dropin_name"]):
        raise PolicyError("lock_dropin_name: ongeldige naam")
    if not isinstance(policy["package"], str) or not re.match(r"^[a-z0-9.+-]+$", policy["package"]):
        raise PolicyError("package: ongeldige pakketnaam")
    return policy


def default_policy_path(name="unattended-upgrades.json"):
    here = os.path.dirname(os.path.abspath(__file__))
    return os.path.normpath(os.path.join(here, "..", "..", "policy", name))


def detect_release(root):
    values = {}
    for line in read_limited(os.path.join(root, "etc/os-release"), 64 * 1024).splitlines():
        if "=" in line and not line.startswith("#"):
            key, _, value = line.partition("=")
            values[key.strip()] = value.strip().strip('"').strip("'")
    if values.get("ID") != "ubuntu":
        raise PolicyError("geen Ubuntu-systeem volgens os-release")
    return values.get("VERSION_ID", "")


class Context:
    def __init__(self, args):
        self.policy = validate_policy(load_json_strict(args.policy or default_policy_path()))
        self.root = args.root
        if not os.path.isdir(self.root):
            raise PolicyError(f"root {self.root} is geen map")
        self.release = args.release or detect_release(self.root)
        if self.release not in self.policy["releases"]:
            raise PolicyError(f"Ubuntu {self.release} staat niet in het updatebeleid")
        self.codename = self.policy["releases"][self.release]["codename"]

    def host_path(self, path):
        return os.path.join(self.root, path.lstrip("/"))

    def patterns(self):
        result = []
        for origin in self.policy["origins"]:
            archive = origin["archive"].replace("{codename}", self.codename)
            result.append(f"origin={origin['origin']},label={origin['label']},archive={archive},site={origin['site']}")
        return result

    def lock_dropins(self):
        name = self.policy["lock_dropin_name"]
        return [f"/etc/systemd/system/{unit}.d/{name}" for unit in self.policy["lock_units"]]


# --- Gewenste inhoud --------------------------------------------------------------


def render_uu(ctx):
    lines = [HEADER.rstrip("\n"), "", "// Alleen beveiligingsupdates uit Ubuntu en Ubuntu Pro (ESM); geen reguliere,"]
    lines.append("// release- of deploymentbronnen (#22, pakketbronbeleid #21).")
    lines.append("#clear Unattended-Upgrade::Allowed-Origins;")
    lines.append("#clear Unattended-Upgrade::Origins-Pattern;")
    lines.append("Unattended-Upgrade::Origins-Pattern {")
    for pattern in ctx.patterns():
        lines.append(f'    "{pattern}";')
    lines.append("};")
    lines += [
        "",
        "// Nooit automatisch herstarten; herstartbeheer is eigendom van #24.",
        'Unattended-Upgrade::Automatic-Reboot "false";',
        'Unattended-Upgrade::Automatic-Reboot-WithUsers "false";',
        'Unattended-Upgrade::InstallOnShutdown "false";',
        'Unattended-Upgrade::DevRelease "false";',
        'Unattended-Upgrade::Allow-downgrade "false";',
        "",
        "// Volledige opruiming (autoremove --purge) blijft bij de bootstrap.",
        'Unattended-Upgrade::Remove-Unused-Dependencies "false";',
        'Unattended-Upgrade::Remove-New-Unused-Dependencies "false";',
        "",
        "// Successen en fouten ook in de journal; logbestanden in /var/log/unattended-upgrades.",
        'Unattended-Upgrade::SyslogEnable "true";',
    ]
    return "\n".join(lines) + "\n"


def render_periodic(_ctx):
    return (
        HEADER
        + "\n"
        + "// Dagelijks pakketlijsten verversen en beveiligingsupdates installeren.\n"
        + 'APT::Periodic::Enable "1";\n'
        + 'APT::Periodic::Update-Package-Lists "1";\n'
        + 'APT::Periodic::Unattended-Upgrade "1";\n'
    )


def render_lock_dropin(ctx):
    lock = ctx.policy["lock_path"]
    # ExecCondition: exitcode 1-254 slaat de unit over zonder fout (systemd.service(5)).
    # Bezette lock → flock geeft 75 → ronde overgeslagen; geen lockbestand → doorgaan.
    return (
        "# Beheerd door Primous (issue #22): sla deze ronde over zolang een Primous-\n"
        "# uitvoering de lock 'primous' vasthoudt (docs/INTERFACES.md, Locking).\n"
        "# Handmatige wijzigingen worden bij de volgende uitvoering gecorrigeerd.\n"
        "[Service]\n"
        f"ExecCondition=/bin/sh -c 'test ! -e {lock} || exec /usr/bin/flock --nonblock "
        f"--conflict-exit-code 75 {lock} /usr/bin/true'\n"
    )


def desired_contents(ctx):
    contents = {
        ctx.policy["uu_file"]: render_uu(ctx),
        ctx.policy["periodic_file"]: render_periodic(ctx),
    }
    for path in ctx.lock_dropins():
        contents[path] = render_lock_dropin(ctx)
    return contents


# --- Controles --------------------------------------------------------------------


def finding(code, severity, path, detail, drift=True):
    return {"id": code, "severity": severity, "path": path, "detail": detail, "drift": drift}


def parse_dump(text):
    """Parseert `apt-config dump`. Geeft {sleutel: [waarden]} terug (sleutels in kleine letters)."""
    values = {}
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip():
            continue
        match = DUMP_LINE_RE.match(line)
        if not match:
            raise PolicyError(f"apt-config dump regel {number}: onverwacht formaat")
        values.setdefault(match.group(1).lower(), []).append(match.group(2))
    return values


def check_pattern_syntax(pattern):
    for token in pattern.split(","):
        key, sep, value = token.partition("=")
        if not sep or key.strip() not in PATTERN_KEYS or not value.strip():
            return False
    return True


def audit_effective(ctx, dump):
    findings = []
    expected = set(ctx.patterns())

    def get(key):
        return dump.get(key.lower(), [])

    legacy = [v for v in get("Unattended-Upgrade::Allowed-Origins::") if v]
    for value in legacy:
        findings.append(finding("origin-not-allowed", CRITICAL, "apt-config", f"Allowed-Origins bevat {value}; alleen Origins-Pattern uit het beleid is toegestaan", drift=True))
    patterns = [v for v in get("Unattended-Upgrade::Origins-Pattern::") if v]
    for value in patterns:
        if value not in expected:
            findings.append(finding("origin-not-allowed", CRITICAL, "apt-config", f"niet toegestane origin in Origins-Pattern: {value}"))
        elif not check_pattern_syntax(value):
            findings.append(finding("origin-pattern-invalid", CRITICAL, "apt-config", f"ongeldig patroon: {value}"))
    for value in sorted(expected - set(patterns)):
        findings.append(finding("origin-missing", CRITICAL, "apt-config", f"origin ontbreekt in Origins-Pattern: {value}"))

    def flag(key):
        vals = get(key)
        return vals[-1].strip().lower() if vals else None

    for key in ("Unattended-Upgrade::Automatic-Reboot", "Unattended-Upgrade::InstallOnShutdown",
                "Unattended-Upgrade::DevRelease", "Unattended-Upgrade::Allow-downgrade"):
        value = flag(key)
        if value is not None and (value in BOOL_TRUE or value == "auto"):
            sev_id = "automatic-reboot" if "Reboot" in key or "Shutdown" in key else "unsafe-uu-option"
            findings.append(finding(sev_id, CRITICAL, "apt-config", f"{key} staat op {value}"))
    if flag("Unattended-Upgrade::Automatic-Reboot") is None:
        findings.append(finding("automatic-reboot-unset", CRITICAL, "apt-config", "Unattended-Upgrade::Automatic-Reboot is niet expliciet false"))
    for key in ("APT::Periodic::Update-Package-Lists", "APT::Periodic::Unattended-Upgrade"):
        if flag(key) != "1":
            findings.append(finding("periodic-not-daily", CRITICAL, "apt-config", f"{key} moet \"1\" (dagelijks) zijn, is {flag(key)!r}"))
    if flag("APT::Periodic::Enable") == "0":
        findings.append(finding("periodic-disabled", CRITICAL, "apt-config", "APT::Periodic::Enable staat op 0"))
    return findings


def audit_apt_policy(ctx, apt_policy_path):
    """Controleert de origins tegen het pakketbronbeleid van #21."""
    if not apt_policy_path or not os.path.isfile(apt_policy_path):
        return [finding("apt-policy-missing", CRITICAL, "policy/apt-sources.json", "not_implemented: pakketbronbeleid van #21 ontbreekt; origins niet te verifiëren", drift=False)]
    try:
        apt = load_json_strict(apt_policy_path)
        allowed = {}
        for repo in apt["official"]["repositories"]:
            host = urlsplit(repo["uri"]).hostname
            allowed.setdefault(host, set()).update(s.replace("{codename}", ctx.codename) for s in repo["suites"])
        for svc in apt["pro"]["services"]:
            if ctx.release in svc["releases"]:
                host = urlsplit(svc["uri"]).hostname
                allowed.setdefault(host, set()).update(s.replace("{codename}", ctx.codename) for s in svc["suites"])
        if ctx.release not in apt["releases"]:
            return [finding("apt-policy-release", CRITICAL, "policy/apt-sources.json", f"Ubuntu {ctx.release} ontbreekt in het pakketbronbeleid", drift=False)]
    except (KeyError, TypeError, AttributeError) as exc:
        raise PolicyError(f"pakketbronbeleid heeft een onverwachte structuur: {exc}") from exc
    findings = []
    for origin in ctx.policy["origins"]:
        archive = origin["archive"].replace("{codename}", ctx.codename)
        if archive not in allowed.get(origin["site"], set()):
            findings.append(finding("origin-outside-apt-policy", CRITICAL, "policy/unattended-upgrades.json", f"{origin['id']}: {origin['site']} {archive} staat niet in het pakketbronbeleid (#21)", drift=False))
    return findings


def audit_files(ctx):
    findings = []
    for path, content in desired_contents(ctx).items():
        host = ctx.host_path(path)
        if os.path.islink(host) or (os.path.exists(host) and not os.path.isfile(host)):
            findings.append(finding("managed-file-invalid", CRITICAL, path, f"{path} is geen gewoon bestand"))
            continue
        current = read_limited(host) if os.path.isfile(host) else None
        if current != content:
            findings.append(finding("managed-file-drift", CRITICAL, path, f"{path} ontbreekt of wijkt af van de gewenste inhoud"))
    return findings


def run_audit(ctx, args):
    findings = audit_files(ctx)
    if args.dump is None:
        findings.append(finding("effective-config-unchecked", CRITICAL, "apt-config", "effectieve APT-configuratie niet aangeleverd", drift=False))
    else:
        text = sys.stdin.read(MAX_FILE_BYTES + 1) if args.dump == "-" else read_limited(args.dump)
        if len(text) > MAX_FILE_BYTES:
            raise PolicyError("apt-config dump is te groot")
        findings.extend(audit_effective(ctx, parse_dump(text)))
    findings.extend(audit_apt_policy(ctx, args.apt_policy or default_policy_path("apt-sources.json")))
    return findings


# --- Subcommando's ----------------------------------------------------------------


def emit(result, fmt):
    if fmt == "text":
        for item in result.get("findings", []):
            print(f"{item['severity'].upper():8} {item['id']}: {item['detail']}")
        if "ok" in result:
            print("conform" if result["ok"] else "niet conform")
        return
    json.dump(result, sys.stdout, ensure_ascii=False, indent=2, sort_keys=True)
    sys.stdout.write("\n")


def cmd_managed_paths(args):
    ctx = Context(args)
    for path in desired_contents(ctx):
        sys.stdout.write(path + "\0")
    return EXIT_OK


def cmd_timers(args):
    policy = validate_policy(load_json_strict(args.policy or default_policy_path()))
    for unit in policy["timers"]:
        sys.stdout.write(unit + "\0")
    return EXIT_OK


def cmd_package(args):
    policy = validate_policy(load_json_strict(args.policy or default_policy_path()))
    sys.stdout.write(policy["package"] + "\0")
    return EXIT_OK


def cmd_content(args):
    ctx = Context(args)
    contents = desired_contents(ctx)
    if args.path not in contents:
        raise PolicyError(f"{args.path} is geen beheerd bestand")
    sys.stdout.write(contents[args.path])
    return EXIT_OK


def cmd_check_file(args):
    ctx = Context(args)
    contents = desired_contents(ctx)
    if args.target not in contents:
        print(f"ongeldig: {args.target} is geen beheerd bestand", file=sys.stderr)
        return EXIT_FINDING
    if read_limited(args.file) != contents[args.target]:
        print(f"ongeldig: inhoud wijkt af van het beleid voor {args.target}", file=sys.stderr)
        return EXIT_FINDING
    return EXIT_OK


def cmd_audit(args):
    ctx = Context(args)
    findings = run_audit(ctx, args)
    ok = not any(f["severity"] == CRITICAL for f in findings)
    emit({"schema_version": 1, "module": "auto_updates", "release": ctx.release, "ok": ok, "findings": findings}, args.format)
    return EXIT_OK if ok else EXIT_FINDING


def cmd_drift(args):
    ctx = Context(args)
    drift = [f for f in audit_files(ctx) if f["drift"]]
    emit({"schema_version": 1, "module": "auto_updates", "drift": bool(drift), "findings": drift}, "json")
    return EXIT_FINDING if drift else EXIT_OK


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
        missing = {o["site"] for o in policy["origins"]} - hosts
        if missing:
            raise PolicyError(f"netwerkbeleid mist bestemmingen voor origins: {sorted(missing)}")
    print("OK: updatebeleid is geldig.")
    return EXIT_OK


def build_parser():
    parser = argparse.ArgumentParser(prog="updates_policy.py", description="Automatische beveiligingsupdates (#22)")
    parser.add_argument("--root", default="/")
    parser.add_argument("--policy")
    parser.add_argument("--release")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("managed-paths").set_defaults(func=cmd_managed_paths)
    sub.add_parser("timers").set_defaults(func=cmd_timers)
    sub.add_parser("package").set_defaults(func=cmd_package)
    p = sub.add_parser("content")
    p.add_argument("--path", required=True)
    p.set_defaults(func=cmd_content)
    p = sub.add_parser("check-file")
    p.add_argument("--target", required=True)
    p.add_argument("file")
    p.set_defaults(func=cmd_check_file)
    p = sub.add_parser("audit")
    p.add_argument("--dump", help="uitvoer van `apt-config dump` (bestand of -)")
    p.add_argument("--apt-policy", help="pakketbronbeleid van #21")
    p.add_argument("--format", choices=["json", "text"], default="json")
    p.set_defaults(func=cmd_audit)
    sub.add_parser("drift").set_defaults(func=cmd_drift)
    p = sub.add_parser("policy-check")
    p.add_argument("--network")
    p.set_defaults(func=cmd_policy_check)
    return parser


def main(argv=None):
    args = build_parser().parse_args(argv)
    try:
        return args.func(args)
    except PolicyError as exc:
        print(f"fout: {exc}", file=sys.stderr)
        return EXIT_INVALID


if __name__ == "__main__":
    sys.exit(main())
