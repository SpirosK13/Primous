#!/usr/bin/env python3
"""Eindvalidatie en deploymentgereedheid van Primous (eigenaar: issue #23, B4).

Altijd uitvoeren met ``python3 -I``; alleen de standaardbibliotheek. Contract:
docs/INTERFACES.md, sectie "Validatie en eindstatus".

Subcommando's:

  policy BESTAND
      Valideert policy/validation.json strikt en drukt een korte samenvatting af.
  timeout BESTAND NAAM
      Drukt een validatietimeout (seconden) uit het beleid af.
  inventory --policy BESTAND [--sysroot MAP]
      Alleen lezen: inventaris van systemd-diensten (actief, ingeschakeld, mislukt),
      luisterende TCP/UDP-poorten en vrije schijfruimte, als JSON op stdout. Exitcode 1
      als de inventaris niet volledig kon worden bepaald.
  evaluate --policy BESTAND --mode full|module|revalidate --run-id ID --state-dir MAP
           [--sysroot MAP] --expect ID:TYPE ... [--report-work BESTAND]
           [--cis-section BESTAND] [--cis-phase final|post-reboot]
      Leest de actuele hercontrole van de keten (stdin: 'ID TYPE EIGENAAR RESULTAAT'
      per regel, door de orchestrator vlak ervoor bepaald), combineert die met de
      criteria uit het beleid, de CIS-uitkomst van #8, de controles van de modules in
      het werkrapport (#11) en de eigen inventaris, en schrijft het resultaat atomair
      naar <state-dir>/runs/<run-id>/validation.json (0600). Exitcode 0: geen kritieke
      fout; 10: uitsluitend kritieke not_implemented-oorzaken (zie M23-1); 1: kritieke
      fout; 2: verkeerd gebruik.
  outcome RESULTAAT
      De uitkomst: validated, failed, reboot_pending (de status zet #24) of
      recheck_passed (hercontrole buiten een volledige uitvoering).
  checks RESULTAAT
      Controles voor het rapport (#11), één per regel: ID<TAB>SEVERITY<TAB>ok|fail<TAB>DETAIL.
  section RESULTAAT system|validation
      De inhoud van sections.system of sections.validation als JSON.
  ready --policy BESTAND --report EINDRAPPORT --recheck RESULTAAT [--sysroot MAP]
      Deploymentpoort: exitcode 0 alleen bij een eindrapport met status validated
      (volledige uitvoering, geen herstart nodig) én een actuele hercontrole zonder
      kritieke fout (zelfde boot, niet ouder dan recheck_max_age_seconds, na het
      eindrapport). Een oud rapport alleen is nooit voldoende. Anders exitcode 1.

Beleid, rapporten en resultaten zijn data: strikt gelezen (geen dubbele sleutels,
geen NaN/Infinity, begrensde omvang), nooit uitgevoerd. Er worden geen secrets
verwerkt; detailteksten bevatten alleen namen, aantallen en uitslagen.
"""

import argparse
import contextlib
import datetime
import ipaddress
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import time

SCHEMA_VERSION = 1
MAX_POLICY_BYTES = 64 * 1024
MAX_INPUT_BYTES = 4 * 1024 * 1024
MAX_DEPTH = 32
MAX_TEXT = 300
MAX_LIST = 2048

ID_RE = re.compile(r"^[a-z0-9_]{1,64}$")
OWNER_RE = re.compile(r"^#[0-9]{1,5}$")
RUN_ID_RE = re.compile(r"^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$")
LTS_RE = re.compile(r"^[0-9]{2}\.04$")
PATH_RE = re.compile(r"^/[A-Za-z0-9._/-]*$")
UNIT_RE = re.compile(r"^[A-Za-z0-9@._:\\-]{1,200}\.service$")
TS_FORMAT = "%Y-%m-%dT%H:%M:%SZ"

MODES = ("full", "module", "revalidate")
RECHECK_RESULTS = ("ok", "failed", "timeout", "not_implemented", "missing")
CHAIN_TYPES = ("module", "gepland")
SOURCES = ("cis", "disk", "services")
TIMEOUT_KEYS = ("module_validate_seconds", "command_seconds", "recheck_max_age_seconds")
CIS_PREVIOUS = {"final": "baseline", "post-reboot": "final"}

EXIT_OK, EXIT_FAIL, EXIT_USAGE, EXIT_NOT_IMPLEMENTED = 0, 1, 2, 10


class ValidationError(Exception):
    """Ongeldig beleid of ongeldige invoer (exitcode 1)."""


# --- strikt JSON en bestanden -----------------------------------------------------


def _pairs(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise ValidationError(f"dubbele sleutel '{key}'")
        obj[key] = value
    return obj


def _constant(name):
    raise ValidationError(f"ongeldige waarde {name}")


def _depth(value, level=1):
    if level > MAX_DEPTH:
        raise ValidationError("te diep genest")
    if isinstance(value, dict):
        for item in value.values():
            _depth(item, level + 1)
    elif isinstance(value, list):
        for item in value:
            _depth(item, level + 1)


def strict_loads(data, what):
    try:
        doc = json.loads(data.decode("utf-8"), object_pairs_hook=_pairs, parse_constant=_constant)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ValidationError(f"{what} is geen geldige JSON: {exc}") from None
    _depth(doc)
    if not isinstance(doc, dict):
        raise ValidationError(f"{what}: verwacht een JSON-object")
    return doc


def read_file(path, limit, private=False):
    """Leest een gewoon bestand zonder symlinks te volgen; privé: eigen en 0600/0400."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    except OSError as exc:
        raise ValidationError(f"{path} is onleesbaar ({exc.strerror})") from None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ValidationError(f"{path} is geen gewoon bestand")
        if private and (st.st_uid != os.geteuid() or stat.S_IMODE(st.st_mode) & 0o077):
            raise ValidationError(f"{path} heeft een onveilige eigenaar of onveilige rechten")
        if st.st_size > limit:
            raise ValidationError(f"{path} is te groot")
        chunks = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
            if sum(len(c) for c in chunks) > limit:
                raise ValidationError(f"{path} is te groot")
        return b"".join(chunks)
    finally:
        os.close(fd)


def load_json(path, limit, what, private=False):
    return strict_loads(read_file(path, limit, private), what)


def secure_dir(path):
    """Map van de uitvoerende gebruiker, geen symlink, modus 0700 (wordt hersteld)."""
    if not os.path.lexists(path):
        old = os.umask(0o077)
        try:
            os.mkdir(path, 0o700)
        except FileExistsError:
            pass
        finally:
            os.umask(old)
    st = os.lstat(path)
    if not stat.S_ISDIR(st.st_mode):
        raise ValidationError(f"{path} is geen gewone map")
    if st.st_uid != os.geteuid():
        raise ValidationError(f"{path} is niet van de uitvoerende gebruiker")
    if stat.S_IMODE(st.st_mode) != 0o700:
        os.chmod(path, 0o700)


def write_atomic(path, data):
    directory = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(prefix="." + os.path.basename(path) + ".tmp-", dir=directory)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp)
        raise
    dfd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def text(value):
    """Eén regel zonder stuurtekens, begrensd (rapportdetail, terminal)."""
    value = re.sub(r"[\x00-\x1f\x7f]", "?", str(value))
    return value if len(value) <= MAX_TEXT else value[: MAX_TEXT - 3] + "..."


def utc_now():
    return time.strftime(TS_FORMAT, time.gmtime())


def parse_ts(value):
    if not isinstance(value, str):
        return None
    try:
        dt = datetime.datetime.strptime(value, TS_FORMAT)
    except ValueError:
        return None
    return dt.replace(tzinfo=datetime.timezone.utc).timestamp()


def sys_path(sysroot, path):
    return f"{sysroot}{path}"


def read_boot_id(sysroot):
    try:
        raw = read_file(sys_path(sysroot, "/proc/sys/kernel/random/boot_id"), 128).decode("ascii").strip()
    except (ValidationError, UnicodeDecodeError):
        return None
    return raw if re.fullmatch(r"[0-9a-f-]{32,36}", raw) else None


def os_version(sysroot):
    try:
        raw = read_file(sys_path(sysroot, "/etc/os-release"), 64 * 1024).decode("utf-8", "replace")
    except ValidationError:
        return None
    for line in raw.splitlines():
        key, _, value = line.partition("=")
        if key.strip() == "VERSION_ID":
            value = value.strip().strip('"').strip("'")
            return value if LTS_RE.match(value) else None
    return None


# --- beleid -------------------------------------------------------------------------


def _keys(doc, required, optional=(), where="beleid"):
    unknown = set(doc) - set(required) - set(optional)
    if unknown:
        raise ValidationError(f"{where}: onbekende sleutel(s): {', '.join(sorted(unknown))}")
    missing = set(required) - set(doc)
    if missing:
        raise ValidationError(f"{where}: ontbrekende sleutel(s): {', '.join(sorted(missing))}")


def _int(value, low, high, where):
    if type(value) is not int or not low <= value <= high:
        raise ValidationError(f"{where} moet een geheel getal van {low} tot {high} zijn")
    return value


def _str(value, where, pattern=None, max_len=200):
    if not isinstance(value, str) or not value.strip() or len(value) > max_len or "\n" in value:
        raise ValidationError(f"{where} moet een niet-lege tekst van één regel zijn")
    if pattern is not None and not pattern.match(value):
        raise ValidationError(f"{where} heeft een ongeldige waarde '{value}'")
    return value


def _unique_list(value, where, pattern):
    if not isinstance(value, list):
        raise ValidationError(f"{where} moet een lijst zijn")
    for item in value:
        _str(item, where, pattern)
    if len(set(value)) != len(value):
        raise ValidationError(f"{where} bevat een waarde dubbel")
    return value


def load_policy(path):
    doc = load_json(path, MAX_POLICY_BYTES, f"beleid {path}")
    if doc.get("schema_version") != SCHEMA_VERSION or type(doc.get("schema_version")) is not int:
        raise ValidationError("schema_version moet 1 zijn")
    _keys(doc, ("schema_version", "provisional", "disk", "essential_services", "conflicting_services",
                "allowed_listeners", "timeouts", "criteria"))
    if not isinstance(doc["provisional"], bool):
        raise ValidationError("'provisional' moet true of false zijn")

    disk = doc["disk"]
    if not isinstance(disk, dict) or not disk:
        raise ValidationError("'disk' moet een niet-leeg object zijn")
    for mount, limits in disk.items():
        if not PATH_RE.match(mount) or "/../" in f"{mount}/" or "//" in mount:
            raise ValidationError(f"disk: ongeldig pad '{mount}'")
        if not isinstance(limits, dict):
            raise ValidationError(f"disk {mount}: verwacht een object")
        _keys(limits, ("critical_min_free_mib", "warning_min_free_mib"), where=f"disk {mount}")
        crit = _int(limits["critical_min_free_mib"], 1, 1024 * 1024, f"disk {mount}: critical_min_free_mib")
        warn = _int(limits["warning_min_free_mib"], 1, 1024 * 1024, f"disk {mount}: warning_min_free_mib")
        if warn < crit:
            raise ValidationError(f"disk {mount}: warning_min_free_mib is kleiner dan critical_min_free_mib")

    essential = doc["essential_services"]
    if not isinstance(essential, dict) or not essential:
        raise ValidationError("'essential_services' moet een niet-leeg object zijn")
    for version, units in essential.items():
        if not LTS_RE.match(version):
            raise ValidationError(f"essential_services: ongeldige versie '{version}'")
        _unique_list(units, f"essential_services {version}", UNIT_RE)
        if not units:
            raise ValidationError(f"essential_services {version} is leeg")
    _unique_list(doc["conflicting_services"], "conflicting_services", UNIT_RE)

    listeners = doc["allowed_listeners"]
    if not isinstance(listeners, list):
        raise ValidationError("'allowed_listeners' moet een lijst zijn")
    seen = set()
    for i, item in enumerate(listeners):
        where = f"allowed_listeners[{i}]"
        if not isinstance(item, dict):
            raise ValidationError(f"{where}: verwacht een object")
        _keys(item, ("protocol", "port", "scope", "purpose"), where=where)
        if item["protocol"] not in ("tcp", "udp"):
            raise ValidationError(f"{where}: protocol moet tcp of udp zijn")
        _int(item["port"], 1, 65535, f"{where}: port")
        if item["scope"] not in ("loopback", "any"):
            raise ValidationError(f"{where}: scope moet loopback of any zijn")
        _str(item["purpose"], f"{where}: purpose")
        key = (item["protocol"], item["port"], item["scope"])
        if key in seen:
            raise ValidationError(f"{where}: dubbele vermelding")
        seen.add(key)

    timeouts = doc["timeouts"]
    if not isinstance(timeouts, dict):
        raise ValidationError("'timeouts' moet een object zijn")
    _keys(timeouts, TIMEOUT_KEYS, where="timeouts")
    _int(timeouts["module_validate_seconds"], 1, 3600, "timeouts.module_validate_seconds")
    _int(timeouts["command_seconds"], 1, 600, "timeouts.command_seconds")
    _int(timeouts["recheck_max_age_seconds"], 60, 86400, "timeouts.recheck_max_age_seconds")

    criteria = doc["criteria"]
    if not isinstance(criteria, list) or not criteria:
        raise ValidationError("'criteria' moet een niet-lege lijst zijn")
    ids = set()
    for i, crit in enumerate(criteria):
        where = f"criteria[{i}]"
        if not isinstance(crit, dict):
            raise ValidationError(f"{where}: verwacht een object")
        _keys(crit, ("id", "description", "modules", "sources"), where=where)
        _str(crit["id"], f"{where}: id", ID_RE)
        if crit["id"] in ids:
            raise ValidationError(f"{where}: dubbel criterium '{crit['id']}'")
        ids.add(crit["id"])
        _str(crit["description"], f"{where}: description")
        _unique_list(crit["modules"], f"{where}: modules", ID_RE)
        _unique_list(crit["sources"], f"{where}: sources", re.compile(r"^[a-z]+$"))
        unknown = set(crit["sources"]) - set(SOURCES)
        if unknown:
            raise ValidationError(f"{where}: onbekende bron(nen) {', '.join(sorted(unknown))}")
        if not crit["modules"] and not crit["sources"]:
            raise ValidationError(f"{where}: een criterium zonder modules en bronnen is niet toetsbaar")
    for source in SOURCES:
        if not any(source in c["sources"] for c in criteria):
            raise ValidationError(f"bron '{source}' hoort bij geen enkel criterium")
    return doc


# --- inventaris (alleen lezen) ---------------------------------------------------------


def run_cmd(argv, timeout):
    """Voert een alleen-lezen commando uit zonder shell; LC_ALL=C voor vaste uitvoer."""
    env = dict(os.environ)
    env["LC_ALL"] = "C"
    env.pop("LANGUAGE", None)
    try:
        proc = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, timeout=timeout, env=env, check=False)
    except subprocess.TimeoutExpired:
        return None, f"{argv[0]}: timeout na {timeout} s"
    except OSError as exc:
        return None, f"{argv[0]}: niet uit te voeren ({exc.strerror})"
    if proc.returncode != 0:
        return None, f"{argv[0]}: exitcode {proc.returncode}"
    out = proc.stdout[:MAX_INPUT_BYTES].decode("utf-8", "replace")
    return out, None


def parse_units(output):
    units, bad = {}, 0
    for line in output.splitlines():
        if not line.strip():
            continue
        parts = line.split(None, 4)
        if len(parts) < 4 or not UNIT_RE.match(parts[0]):
            bad += 1
            continue
        units[parts[0]] = {"load": parts[1], "active": parts[2], "sub": parts[3]}
    return units, bad


def parse_unit_files(output):
    enabled, bad = [], 0
    for line in output.splitlines():
        if not line.strip():
            continue
        parts = line.split()
        if len(parts) < 2 or not UNIT_RE.match(parts[0]):
            bad += 1
            continue
        if parts[1] == "enabled":
            enabled.append(parts[0])
    return sorted(set(enabled)), bad


def _split_addr(local):
    host, sep, port = local.rpartition(":")
    if not sep or not port.isdigit() or not 0 < int(port) <= 65535:
        return None
    host = host.strip("[]").split("%", 1)[0]
    if host == "*":
        return "*", int(port), False
    try:
        addr = ipaddress.ip_address(host)
    except ValueError:
        return None
    return str(addr), int(port), addr.is_loopback


def parse_listeners(output):
    listeners, bad = [], 0
    for line in output.splitlines():
        if not line.strip():
            continue
        parts = line.split()
        if len(parts) < 6 or parts[0] not in ("tcp", "udp"):
            bad += 1
            continue
        addr = _split_addr(parts[4])
        if addr is None:
            bad += 1
            continue
        proc = re.search(r'users:\(\("([^"]{1,64})"', line)
        listeners.append({"protocol": parts[0], "address": addr[0], "port": addr[1],
                          "loopback": addr[2], "process": text(proc.group(1)) if proc else None})
    listeners.sort(key=lambda x: (x["protocol"], x["port"], x["address"]))
    return listeners, bad


def disk_free(sysroot, mount, timeout):
    target = sys_path(sysroot, mount)
    while not os.path.isdir(target) and "/" in target:
        target = target.rsplit("/", 1)[0] or "/"
    if not os.path.isdir(target):
        target = "/"
    out, err = run_cmd(["df", "-Pk", "--", target], timeout)
    if err:
        return None, err
    lines = out.splitlines()
    fields = lines[1].split() if len(lines) >= 2 else []
    if len(fields) < 4 or not fields[3].isdigit():
        return None, f"df: onverwachte uitvoer voor {mount}"
    return int(fields[3]) // 1024, None


def inventory(policy, sysroot):
    """Inventaris; 'errors' bevat iedere reden waarom die niet volledig is."""
    timeout = policy["timeouts"]["command_seconds"]
    errors = []
    out, err = run_cmd(["systemctl", "list-units", "--type=service", "--all", "--plain",
                        "--no-legend", "--no-pager"], timeout)
    units, bad = parse_units(out) if out is not None else ({}, 0)
    if err:
        errors.append(err)
    if bad:
        errors.append(f"systemctl list-units: {bad} onleesbare regel(s)")
    out, err = run_cmd(["systemctl", "list-unit-files", "--type=service", "--state=enabled",
                        "--no-legend", "--no-pager"], timeout)
    enabled, bad = parse_unit_files(out) if out is not None else ([], 0)
    if err:
        errors.append(err)
    if bad:
        errors.append(f"systemctl list-unit-files: {bad} onleesbare regel(s)")
    out, err = run_cmd(["ss", "-H", "-l", "-n", "-t", "-u", "-p"], timeout)
    listeners, bad = parse_listeners(out) if out is not None else ([], 0)
    if err:
        errors.append(err)
    if bad:
        errors.append(f"ss: {bad} onleesbare regel(s)")

    allowed = policy["allowed_listeners"]
    for item in listeners:
        item["expected"] = any(
            a["protocol"] == item["protocol"] and a["port"] == item["port"]
            and (a["scope"] == "any" or item["loopback"]) for a in allowed
        )

    disk = []
    for mount, limits in policy["disk"].items():
        free, err = disk_free(sysroot, mount, timeout)
        if err:
            errors.append(err)
            level = "unknown"
        elif free < limits["critical_min_free_mib"]:
            level = "critical"
        elif free < limits["warning_min_free_mib"]:
            level = "warning"
        else:
            level = "ok"
        disk.append({"path": mount, "free_mib": free, "level": level, **limits})

    active = sorted(u for u, s in units.items() if s["active"] == "active")
    failed = sorted(u for u, s in units.items() if s["active"] == "failed")
    return {
        "schema_version": SCHEMA_VERSION,
        "complete": not errors,
        "errors": [text(e) for e in errors],
        "services": {
            "active": active[:MAX_LIST],
            "enabled": enabled[:MAX_LIST],
            "failed": failed[:MAX_LIST],
            "counts": {"active": len(active), "enabled": len(enabled), "failed": len(failed)},
        },
        "listeners": listeners[:MAX_LIST],
        "disk": disk,
        "_units": units,
    }


# --- beoordeling ------------------------------------------------------------------------


class Checks:
    def __init__(self):
        self.items = []

    def add(self, check_id, severity, ok, detail, category=None):
        if not ok and category is None:
            category = "failed"
        self.items.append({"id": check_id, "severity": severity, "ok": bool(ok),
                           "category": None if ok else category, "detail": text(detail)})
        return ok

    def critical_failures(self):
        return [c for c in self.items if c["severity"] == "critical" and not c["ok"]]

    def warnings(self):
        return [c for c in self.items if c["severity"] == "warning" and not c["ok"]]


def read_recheck(stream, expect):
    """Regels 'ID TYPE EIGENAAR RESULTAAT'; iedere verwachte fase precies één keer."""
    data = stream.buffer.read(MAX_INPUT_BYTES + 1)
    if len(data) > MAX_INPUT_BYTES:
        raise ValidationError("hercontrole: invoer te groot")
    entries, problems = {}, []
    for line in data.decode("utf-8", "replace").splitlines():
        if not line.strip():
            continue
        parts = line.split()
        if (len(parts) != 4 or not ID_RE.match(parts[0]) or parts[1] not in CHAIN_TYPES
                or not OWNER_RE.match(parts[2]) or parts[3] not in RECHECK_RESULTS):
            problems.append(f"ongeldige regel '{text(line)}'")
            continue
        if parts[0] in entries:
            problems.append(f"fase {parts[0]} dubbel")
            continue
        entries[parts[0]] = {"id": parts[0], "type": parts[1], "owner": parts[2], "result": parts[3]}
    for item_id, item_type in expect:
        if item_id not in entries:
            problems.append(f"fase {item_id} ontbreekt in de hercontrole")
        elif entries[item_id]["type"] != item_type:
            problems.append(f"fase {item_id}: type {entries[item_id]['type']}, verwacht {item_type}")
    extra = sorted(set(entries) - {i for i, _ in expect})
    if extra:
        problems.append(f"onverwachte fase(n) in de hercontrole: {', '.join(extra)}")
    return [entries[i] for i, _ in expect if i in entries], problems


def evaluate_cis(checks, path, phase, mode):
    """Consumeert de CIS-uitkomst van #8 (section.json); dupliceert de audit niet.

    Geeft (ok, categorie van de oorzaak)."""
    if mode == "module":
        checks.add("cis_section", "critical", False,
                   "geen CIS-hercontrole buiten een volledige uitvoering of hervalidatie (M23-6)",
                   "not_implemented")
        return False, "not_implemented"
    if path is None or not os.path.lexists(path):
        checks.add("cis_section", "critical", False,
                   "CIS-uitkomst (section.json van #8) ontbreekt", "not_implemented")
        return False, "not_implemented"
    try:
        doc = load_json(path, MAX_INPUT_BYTES, "CIS-sectie", private=True)
        if doc.get("schema_version") != 1 or doc.get("module") != "cis":
            raise ValidationError("onbekende indeling")
        phases = doc.get("phases")
        comparisons = doc.get("comparisons")
        if not isinstance(phases, dict) or not isinstance(comparisons, list):
            raise ValidationError("phases of comparisons ontbreekt")
    except ValidationError as exc:
        checks.add("cis_section", "critical", False, f"CIS-uitkomst ongeldig: {exc}")
        return False, "failed"
    checks.add("cis_section", "critical", True, "CIS-uitkomst van #8 gelezen")

    ok = True
    result = phases.get(phase)
    complete = isinstance(result, dict) and result.get("complete") is True
    if not complete:
        reason = result.get("reason") if isinstance(result, dict) else "ontbreekt"
        ok &= checks.add("cis_audit_complete", "critical", False,
                         f"CIS-audit ({phase}) niet geldig en volledig: {reason}")
    else:
        valid_profile = (result.get("profile") == "cis_level1_workstation"
                         and result.get("tailoring") == "none")
        ok &= checks.add("cis_audit_complete", "critical", valid_profile,
                         f"CIS-audit ({phase}) volledig" if valid_profile
                         else f"CIS-audit ({phase}) met afwijkend profiel of tailoring")
    previous = CIS_PREVIOUS[phase]
    comp = next((c for c in comparisons if isinstance(c, dict) and c.get("from_phase") == previous
                 and c.get("to_phase") == phase), None)
    ok &= checks.add("cis_compared", "critical", comp is not None,
                     f"vergelijking {previous} en {phase} aanwezig" if comp
                     else f"vergelijking {previous} en {phase} ontbreekt")

    deviations = 0
    if complete and isinstance(result.get("totals"), dict):
        deviations = result["totals"].get("deviations", 0)
        deviations = deviations if type(deviations) is int and deviations >= 0 else 0
    checks.add("cis_deviations", "warning", deviations == 0,
               f"{deviations} geldige CIS-afwijking(en) (toegestaan, waarschuwing)")
    regressions = comp.get("regressions", []) if comp else []
    regressions = regressions if isinstance(regressions, list) else []
    checks.add("cis_regressions", "warning", not regressions,
               f"{len(regressions)} regressie(s) {previous} en {phase}"
               + (f": {', '.join(text(r) for r in regressions[:10])}" if regressions else "")
               + " (waarschuwing, M8-6)")
    uncertain = comp.get("uncertain", []) if comp else []
    uncertain = uncertain if isinstance(uncertain, list) else []
    checks.add("cis_uncertain", "warning", not uncertain, f"{len(uncertain)} onzekere regel(s)")
    return ok, None if ok else "failed"


def evaluate_report(checks, path):
    """Controles die modules via report.py (#11) registreerden. Geeft falende modules."""
    failing = set()
    if path is None or not os.path.lexists(path):
        checks.add("report_interface", "critical", False,
                   "rapportinterface (#11) of werkrapport ontbreekt; status niet vast te leggen",
                   "not_implemented")
        return failing, None
    try:
        report = load_json(path, MAX_INPUT_BYTES, "werkrapport", private=True)
        items = report.get("checks")
        reboot = report.get("reboot")
        if not isinstance(items, list) or not isinstance(reboot, dict):
            raise ValidationError("checks of reboot ontbreekt")
    except ValidationError as exc:
        checks.add("report_interface", "critical", False, f"werkrapport onleesbaar: {exc}")
        return failing, None
    checks.add("report_interface", "critical", True, "werkrapport gelezen")
    crit, warn = [], []
    for item in items:
        if not isinstance(item, dict) or item.get("module") == "validation":
            continue
        if item.get("ok") is True:
            continue
        name = f"{text(item.get('module'))}/{text(item.get('id'))}"
        if item.get("severity") == "warning":
            warn.append(name)
        else:
            crit.append(name)
            failing.add(item.get("module"))
    checks.add("module_checks", "critical", not crit,
               "geen mislukte kritieke modulecontroles" if not crit
               else f"mislukte kritieke modulecontrole(s): {', '.join(crit[:10])}")
    checks.add("module_warnings", "warning", not warn,
               f"{len(warn)} modulewaarschuwing(en)" + (f": {', '.join(warn[:10])}" if warn else ""))
    return failing, reboot.get("required") is True


def evaluate_system(checks, inv, policy, version):
    """Eigen controles van #23: inventaris, essentiële diensten, poorten, schijfruimte.

    Geeft per bron (disk, services) of die in orde is."""
    units = inv["_units"]
    complete = not inv["errors"]
    checks.add("inventory", "critical", complete,
               "inventaris volledig" if complete
               else "inventaris van diensten, poorten of schijfruimte onvolledig: " + "; ".join(inv["errors"][:5]))

    essential = policy["essential_services"].get(version or "")
    if essential is None:
        services_ok = checks.add("essential_services", "critical", False,
                                 f"geen lijst essentiële diensten voor Ubuntu {version or 'onbekend'}")
        essential = []
    else:
        bad = [f"{u} ({units[u]['active'] if u in units else 'ontbreekt'})"
               for u in essential if units.get(u, {}).get("active") != "active"]
        if not complete:
            detail = "essentiële diensten niet te bepalen (inventaris onvolledig)"
        elif bad:
            detail = "essentiële dienst(en) niet actief: " + ", ".join(bad)
        else:
            detail = f"essentiële diensten actief ({len(essential)})"
        services_ok = checks.add("essential_services", "critical", complete and not bad, detail)

    other_failed = [u for u in inv["services"]["failed"] if u not in essential]
    checks.add("failed_services", "warning", not other_failed,
               f"{len(other_failed)} overige mislukte dienst(en)"
               + (f": {', '.join(other_failed[:20])}" if other_failed else ""))
    conflicts = sorted(u for u in policy["conflicting_services"]
                       if u in inv["services"]["active"] or u in inv["services"]["enabled"])
    checks.add("conflicting_services", "warning", not conflicts,
               "geen conflicterende diensten" if not conflicts
               else "conflicterende dienst(en) actief of ingeschakeld; niet uitgeschakeld: " + ", ".join(conflicts))
    unexpected = [f"{x['protocol']}/{x['address']}:{x['port']}" + (f" ({x['process']})" if x["process"] else "")
                  for x in inv["listeners"] if not x["expected"]]
    checks.add("unexpected_ports", "warning", not unexpected,
               f"{len(unexpected)} onverwachte luisterende poort(en)"
               + (f": {', '.join(unexpected[:20])}" if unexpected else ""))

    disk_crit = [d for d in inv["disk"] if d["level"] in ("critical", "unknown")]
    disk_warn = [d for d in inv["disk"] if d["level"] == "warning"]
    disk_ok = checks.add(
        "disk_space", "critical", not disk_crit,
        "voldoende schijfruimte" if not disk_crit else "onvoldoende of onbekende schijfruimte: " + ", ".join(
            f"{d['path']} {d['free_mib'] if d['free_mib'] is not None else '?'} MiB vrij "
            f"(minimaal {d['critical_min_free_mib']})" for d in disk_crit))
    checks.add("disk_space_margin", "warning", not disk_warn,
               "ruime marge" if not disk_warn else "beperkte maar voldoende schijfruimte: " + ", ".join(
                   f"{d['path']} {d['free_mib']} MiB vrij (advies {d['warning_min_free_mib']})" for d in disk_warn))
    return {"disk": (disk_ok, None if disk_ok else "failed"),
            "services": (services_ok, None if services_ok else "failed")}


def evaluate(args):
    policy = load_policy(args.policy)
    if not RUN_ID_RE.match(args.run_id):
        raise ValidationError("ongeldig run-ID")
    expect = []
    for item in args.expect:
        item_id, sep, item_type = item.partition(":")
        if not sep or not ID_RE.match(item_id) or item_type not in CHAIN_TYPES:
            raise ValidationError(f"ongeldige --expect '{text(item)}'")
        expect.append((item_id, item_type))
    if not expect:
        raise ValidationError("--expect ontbreekt: de keten is onbekend")
    sysroot = args.sysroot
    checks = Checks()

    # 1. Actuele hercontrole van iedere eerdere fase van de keten (fail closed).
    chain, problems = read_recheck(sys.stdin, expect)
    checks.add("recheck_complete", "critical", not problems,
               "hercontrole van de keten volledig" if not problems else "; ".join(problems[:5]))
    module_ok = {}
    for entry in chain:
        result = entry["result"]
        ok = result == "ok"
        category = "not_implemented" if result == "not_implemented" else "failed"
        detail = {
            "ok": "validate geslaagd",
            "failed": "validate mislukt",
            "timeout": f"validate overschreed {policy['timeouts']['module_validate_seconds']} s",
            "not_implemented": f"nog niet geïntegreerd (gepland in {entry['owner']})",
            "missing": "module ontbreekt",
        }[result]
        checks.add(f"chain_{entry['id']}", "critical", ok, f"{entry['id']} ({entry['owner']}): {detail}", category)
        module_ok[entry["id"]] = (ok, category)

    # 2. Bronnen: CIS (#8), werkrapport (#11) en eigen inventaris.
    cis_phase = args.cis_phase or ("post-reboot" if args.mode == "revalidate" else "final")
    cis = evaluate_cis(checks, args.cis_section, cis_phase, args.mode)
    failing_modules, reboot_required = evaluate_report(checks, args.report_work)
    inv = inventory(policy, sysroot)
    version = os_version(sysroot)
    sources = {"cis": cis, **evaluate_system(checks, inv, policy, version)}

    # 3. Criteria uit het issue: kritiek; een ontbrekende module is kritiek.
    criteria = []
    for crit in policy["criteria"]:
        causes, category = [], "not_implemented"
        for mod in crit["modules"]:
            if mod not in module_ok:
                causes.append(f"{mod} ontbreekt in de keten")
                category = "failed"
                continue
            ok, cat = module_ok[mod]
            if not ok:
                causes.append(f"{mod}: {cat}")
                category = "failed" if cat == "failed" else category
            if mod in failing_modules:
                causes.append(f"{mod}: mislukte kritieke controle")
                category = "failed"
        for source in crit["sources"]:
            ok, cat = sources[source]
            if not ok:
                causes.append(f"bron {source}: {cat}")
                category = "failed" if cat == "failed" else category
        ok = not causes
        checks.add(f"criterion_{crit['id']}", "critical", ok,
                   crit["description"] + ("" if ok else ": " + "; ".join(causes[:6])),
                   None if ok else category)
        criteria.append({"id": crit["id"], "description": crit["description"], "ok": ok,
                         "category": None if ok else category, "causes": causes})

    critical = checks.critical_failures()
    real = [c for c in critical if c["category"] != "not_implemented"]
    if args.mode == "full":
        if critical:
            outcome = "failed"
        elif reboot_required:
            outcome = "reboot_pending"
        else:
            outcome = "validated"
    elif args.mode == "revalidate":
        outcome = "failed" if critical else "validated"
    else:
        outcome = "failed" if critical else "recheck_passed"

    now = utc_now()
    result = {
        "schema_version": SCHEMA_VERSION,
        "run_id": args.run_id,
        "mode": args.mode,
        "generated_at": now,
        "boot_id": read_boot_id(sysroot),
        "ubuntu_version": version,
        "policy_provisional": policy["provisional"],
        "outcome": outcome,
        # Gereedmelding uitsluitend bij validated; deployment vereist daarnaast een
        # actuele hercontrole (subcommando ready).
        "ready_for_deployment": outcome == "validated",
        "counts": {
            "critical_failed": len(critical),
            "critical_not_implemented": len(critical) - len(real),
            "warnings": len(checks.warnings()),
        },
        "criteria": criteria,
        "chain": chain,
        "checks": checks.items,
        "system": {k: v for k, v in inv.items() if not k.startswith("_")},
    }
    run_dir = os.path.join(args.state_dir, "runs", args.run_id)
    os.makedirs(os.path.dirname(args.state_dir.rstrip("/")) or "/", exist_ok=True)
    secure_dir(args.state_dir)
    secure_dir(os.path.join(args.state_dir, "runs"))
    secure_dir(run_dir)
    out = os.path.join(run_dir, "validation.json")
    write_atomic(out, (json.dumps(result, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode("utf-8"))

    for crit in criteria:
        mark = "ok  " if crit["ok"] else ("n.i." if crit["category"] == "not_implemented" else "FOUT")
        print(f"[{mark}] {crit['id']}: {crit['description']}"
              + ("" if crit["ok"] else f" — {'; '.join(crit['causes'][:4])}"))
    for c in checks.items:
        if c["ok"] or c["id"].startswith("criterion_"):
            continue
        if not c["id"].startswith("chain_") or c["category"] == "failed":
            level = "kritiek" if c["severity"] == "critical" else "waarschuwing"
            print(f"{level}: {c['id']}: {c['detail']}")
    print(f"Resultaat: {out}")
    if not critical:
        return EXIT_OK
    return EXIT_FAIL if real else EXIT_NOT_IMPLEMENTED


# --- resultaat lezen en deploymentpoort ---------------------------------------------------


def load_result(path):
    doc = load_json(path, MAX_INPUT_BYTES, "validatieresultaat", private=True)
    if doc.get("schema_version") != SCHEMA_VERSION:
        raise ValidationError("validatieresultaat: onbekende schemaversie")
    for key in ("run_id", "mode", "generated_at", "outcome", "counts", "checks", "criteria", "chain", "system"):
        if key not in doc:
            raise ValidationError(f"validatieresultaat: '{key}' ontbreekt")
    if not isinstance(doc["checks"], list) or not isinstance(doc["counts"], dict):
        raise ValidationError("validatieresultaat: ongeldige indeling")
    return doc


def cmd_checks(path):
    doc = load_result(path)
    for c in doc["checks"]:
        if not isinstance(c, dict) or not ID_RE.match(str(c.get("id"))) or c.get("severity") not in ("critical", "warning"):
            raise ValidationError("validatieresultaat: ongeldige controle")
        print(f"{c['id']}\t{c['severity']}\t{'ok' if c.get('ok') is True else 'fail'}\t{text(c.get('detail', ''))}")
    return EXIT_OK


def cmd_outcome(path):
    print(load_result(path)["outcome"])
    return EXIT_OK


def cmd_section(path, which):
    doc = load_result(path)
    if which == "system":
        section = dict(doc["system"])
        section["schema_version"] = SCHEMA_VERSION
    else:
        section = {k: doc[k] for k in ("schema_version", "run_id", "mode", "generated_at", "outcome",
                                       "counts", "criteria", "chain", "policy_provisional")}
    print(json.dumps(section, ensure_ascii=False, sort_keys=True))
    return EXIT_OK


def cmd_ready(args):
    policy = load_policy(args.policy)
    reasons = []
    try:
        report = load_json(args.report, MAX_INPUT_BYTES, "eindrapport", private=True)
    except ValidationError as exc:
        report = None
        reasons.append(str(exc))
    if report is not None:
        if report.get("status") != "validated":
            reasons.append(f"rapportstatus is {text(report.get('status'))}, vereist: validated")
        if report.get("mode") != "full":
            reasons.append("rapport hoort niet bij een volledige uitvoering")
        if not isinstance(report.get("reboot"), dict) or report["reboot"].get("required") is not False:
            reasons.append("herstart vereist of onbekend")
        if parse_ts(report.get("finished_at")) is None:
            reasons.append("rapport is niet afgerond")
    try:
        recheck = load_result(args.recheck)
    except ValidationError as exc:
        recheck = None
        reasons.append(f"geen geldige actuele hercontrole: {exc}")
    if recheck is not None:
        if recheck["outcome"] not in ("validated", "recheck_passed") or recheck["counts"].get("critical_failed") != 0:
            reasons.append("actuele hercontrole heeft kritieke fouten")
        generated = parse_ts(recheck["generated_at"])
        now = time.time()
        max_age = policy["timeouts"]["recheck_max_age_seconds"]
        if generated is None or generated > now + 60:
            reasons.append("hercontrole heeft een ongeldig tijdstip")
        elif now - generated > max_age:
            reasons.append(f"hercontrole is ouder dan {max_age} s; een oud resultaat is onvoldoende")
        if report is not None and generated is not None and parse_ts(report.get("finished_at")) is not None \
                and generated < parse_ts(report["finished_at"]):
            reasons.append("hercontrole is ouder dan het eindrapport")
        current = read_boot_id(args.sysroot)
        if current is None or recheck.get("boot_id") != current:
            reasons.append("hercontrole hoort niet bij de huidige boot")
    if reasons:
        for reason in reasons:
            print(f"niet gereed: {text(reason)}")
        return EXIT_FAIL
    print("gereed voor deployment: status validated en actuele hercontrole zonder kritieke fouten")
    return EXIT_OK


# --- opdrachtregel ---------------------------------------------------------------------------


class Parser(argparse.ArgumentParser):
    def error(self, message):
        print(f"validation.py: {message}", file=sys.stderr)
        sys.exit(EXIT_USAGE)


def build_parser():
    parser = Parser(prog="validation.py", add_help=False)
    sub = parser.add_subparsers(dest="cmd", required=True, parser_class=Parser)
    p = sub.add_parser("policy", add_help=False)
    p.add_argument("file")
    p = sub.add_parser("timeout", add_help=False)
    p.add_argument("file")
    p.add_argument("name", choices=TIMEOUT_KEYS)
    p = sub.add_parser("inventory", add_help=False)
    p.add_argument("--policy", required=True)
    p.add_argument("--sysroot", default="")
    p = sub.add_parser("evaluate", add_help=False)
    p.add_argument("--policy", required=True)
    p.add_argument("--mode", required=True, choices=MODES)
    p.add_argument("--run-id", required=True)
    p.add_argument("--state-dir", required=True)
    p.add_argument("--sysroot", default="")
    p.add_argument("--expect", action="append", default=[])
    p.add_argument("--report-work")
    p.add_argument("--cis-section")
    p.add_argument("--cis-phase", choices=sorted(CIS_PREVIOUS))
    p = sub.add_parser("checks", add_help=False)
    p.add_argument("file")
    p = sub.add_parser("outcome", add_help=False)
    p.add_argument("file")
    p = sub.add_parser("section", add_help=False)
    p.add_argument("file")
    p.add_argument("which", choices=["system", "validation"])
    p = sub.add_parser("ready", add_help=False)
    p.add_argument("--policy", required=True)
    p.add_argument("--report", required=True)
    p.add_argument("--recheck", required=True)
    p.add_argument("--sysroot", default="")
    return parser


def _sysroot_ok(value):
    return value == "" or (os.path.isabs(value) and value != "/" and not value.endswith("/"))


def main(argv=None):
    args = build_parser().parse_args(argv)
    if not _sysroot_ok(getattr(args, "sysroot", "")):
        print("validation.py: --sysroot moet leeg of een absoluut pad zonder afsluitende / zijn", file=sys.stderr)
        return EXIT_USAGE
    try:
        if args.cmd == "policy":
            policy = load_policy(args.file)
            print(f"criteria: {len(policy['criteria'])}; versies essentiële diensten: "
                  f"{', '.join(sorted(policy['essential_services']))}; voorlopig: "
                  f"{'ja' if policy['provisional'] else 'nee'}")
            return EXIT_OK
        if args.cmd == "timeout":
            print(load_policy(args.file)["timeouts"][args.name])
            return EXIT_OK
        if args.cmd == "inventory":
            inv = inventory(load_policy(args.policy), args.sysroot)
            print(json.dumps({k: v for k, v in inv.items() if not k.startswith("_")},
                             ensure_ascii=False, indent=2, sort_keys=True))
            return EXIT_OK if inv["complete"] else EXIT_FAIL
        if args.cmd == "evaluate":
            if not os.path.isabs(args.state_dir):
                print("validation.py: --state-dir moet een absoluut pad zijn", file=sys.stderr)
                return EXIT_USAGE
            return evaluate(args)
        if args.cmd == "checks":
            return cmd_checks(args.file)
        if args.cmd == "outcome":
            return cmd_outcome(args.file)
        if args.cmd == "section":
            return cmd_section(args.file, args.which)
        if args.cmd == "ready":
            return cmd_ready(args)
    except ValidationError as exc:
        print(f"validation.py: {text(exc)}", file=sys.stderr)
        return EXIT_FAIL
    except OSError as exc:
        print(f"validation.py: {text(exc.strerror or exc)}", file=sys.stderr)
        return EXIT_FAIL
    return EXIT_USAGE


if __name__ == "__main__":
    sys.exit(main())
