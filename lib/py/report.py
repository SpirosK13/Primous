#!/usr/bin/env python3
"""JSON-uitvoeringsrapport van Primous (eigenaar schema en hulpprogramma: issue #11).

Altijd aanroepen met ``python3 -I``; alleen de standaardbibliotheek.

Subcommando's (contract: docs/INTERFACES.md, sectie "JSON-rapport"):

  init --version V --mode full|module|audit-only [--module ID]
  step --id ID (--start | --status STATUS) [--message TEKST]
  check --module M --id ID --severity critical|warning (--ok | --fail) [DETAIL]
  section --module ID            (JSON-object op stdin; vervangt de sectie)
  recovery --module M --action TEKST --result ok|failed [--detail TEKST]
  reboot --reason TEKST
  clock --trust unconfirmed|manual|nts [--offset-seconds N] [--detail TEKST]
  status validated|reboot_required|failed|completed [--reason TEKST]
  finalize                       (schrijft het eindrapport, ook na fouten)
  validate BESTAND [--stage work|final]
  path (--work | --final)

Het uitvoerings-ID komt uit PRIMOUS_RUN_ID. Paden worden alleen voor tests omgeleid,
uitsluitend via PRIMOUS_TEST_ROOT (afscherming bij echte rootuitvoering: #7).

Exitcodes: 0 gelukt; 1 geweigerd of ongeldig (er is niets gewijzigd), bij ``finalize``:
eindrapport geschreven met status failed; 2 ongeldig gebruik; 3 ``finalize`` kon geen
rapport schrijven.

Geef nooit secrets mee: argumenten zijn zichtbaar in de proceslijst en het rapport is
geen geheime opslag.
"""

import argparse
import contextlib
import datetime
import fcntl
import json
import math
import os
import re
import stat
import sys
import tempfile
import time

SCHEMA_VERSION = 1
RUN_ID_RE = re.compile(r"^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$")
MODULE_RE = re.compile(r"^[a-z0-9_]{1,64}$")
OS_VALUE_RE = re.compile(r"^[0-9A-Za-z._-]{1,32}$")

MAX_FILE_BYTES = 4 * 1024 * 1024
MAX_SECTION_BYTES = 1024 * 1024
MAX_DEPTH = 32
MAX_TEXT = 4096

FINAL_STATUSES = ("validated", "reboot_required", "failed")
INTERNAL_STATUSES = ("running", "completed")
STEP_STATUSES = ("ok", "warning", "failed", "skipped", "not_run", "not_implemented")
BLOCKING_STEP_STATUSES = ("failed", "not_implemented", "not_run")
CLOCK_TRUST = ("unconfirmed", "manual", "nts")

# Sleutelnamen die nergens in een sectie mogen voorkomen (privacy, B6). Waarden
# kunnen niet worden herkend; namen wel. Zie docs/INTERFACES.md.
FORBIDDEN_KEY_RE = re.compile(
    r"^(password|passwords|passphrase|passphrases|secret|secrets|token|tokens|"
    r"pro_token|private_key|luks_header|header_dump|"
    r"query|queries|query_log|query_history|dns_queries)$",
    re.IGNORECASE,
)

SCHEMA_PATH = os.path.join(
    os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))),
    "policy",
    "report.schema.json",
)


class ReportError(Exception):
    """Geweigerde of ongeldige bewerking (exitcode 1)."""


class UsageError(Exception):
    """Ongeldig gebruik (exitcode 2)."""


# --- tijd --------------------------------------------------------------------


def utc_now():
    """UTC ISO 8601 in hele seconden, onafhankelijk van TZ en locale."""
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def parse_ts(value):
    if value is None:
        return None
    try:
        dt = datetime.datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        return None
    return dt.replace(tzinfo=datetime.timezone.utc).timestamp()


def boot_id():
    try:
        with open("/proc/sys/kernel/random/boot_id", encoding="ascii") as fh:
            return fh.read().strip()[:64]
    except OSError:
        return None


# --- strikt JSON -------------------------------------------------------------


def _reject_constant(name):
    raise ValueError(f"niet-standaard JSON-waarde {name}")


def _no_duplicates(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise ValueError(f"dubbele sleutel {key!r}")
        obj[key] = value
    return obj


def _depth(value, level=1):
    if level > MAX_DEPTH:
        raise ValueError(f"te diep genest (meer dan {MAX_DEPTH} niveaus)")
    if isinstance(value, dict):
        for item in value.values():
            _depth(item, level + 1)
    elif isinstance(value, list):
        for item in value:
            _depth(item, level + 1)


def strict_loads(data, limit):
    """Strikte JSON: geen dubbele sleutels, geen NaN/Infinity, begrensd in omvang en diepte."""
    if len(data) > limit:
        raise ValueError(f"invoer groter dan {limit} bytes")
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise ValueError("geen geldige UTF-8") from exc
    try:
        value = json.loads(
            text, object_pairs_hook=_no_duplicates, parse_constant=_reject_constant
        )
    except RecursionError as exc:
        raise ValueError("te diep genest") from exc
    _depth(value)
    return value


def dumps(value):
    return (json.dumps(value, ensure_ascii=False, allow_nan=False, indent=2) + "\n").encode(
        "utf-8"
    )


# --- schemavalidatie (kleine subset van JSON Schema 2020-12) ------------------

_ANNOTATIONS = {"$schema", "$id", "$comment", "$defs", "title", "description"}
_KEYWORDS = _ANNOTATIONS | {
    "$ref",
    "type",
    "enum",
    "const",
    "properties",
    "required",
    "additionalProperties",
    "patternProperties",
    "items",
    "minItems",
    "maxItems",
    "minLength",
    "maxLength",
    "pattern",
    "minimum",
    "maximum",
}


class SchemaError(Exception):
    """Het schema zelf gebruikt iets wat deze validator niet ondersteunt."""


def _type_ok(value, name):
    if name == "object":
        return isinstance(value, dict)
    if name == "array":
        return isinstance(value, list)
    if name == "string":
        return isinstance(value, str)
    if name == "boolean":
        return isinstance(value, bool)
    if name == "null":
        return value is None
    if name == "integer":
        return isinstance(value, int) and not isinstance(value, bool)
    if name == "number":
        return (
            isinstance(value, (int, float))
            and not isinstance(value, bool)
            and math.isfinite(value)
        )
    raise SchemaError(f"onbekend type {name!r}")


def _json_equal(a, b):
    if isinstance(a, bool) or isinstance(b, bool):
        return type(a) is type(b) and a == b
    return a == b


def _pattern_ok(pattern, value):
    match = re.search(pattern, value)
    if match is None:
        return False
    # '$' in Python accepteert een afsluitende newline; JSON Schema (ECMA) niet.
    return not pattern.endswith("$") or match.end() == len(value)


class Validator:
    def __init__(self, schema):
        self.root = schema
        self._check_schema(schema, "#")

    def _check_schema(self, schema, where):
        if isinstance(schema, bool):
            return
        if not isinstance(schema, dict):
            raise SchemaError(f"{where}: schema moet een object zijn")
        for key in schema:
            if key not in _KEYWORDS:
                raise SchemaError(f"{where}: niet-ondersteund sleutelwoord {key!r}")
        for key in ("properties", "patternProperties", "$defs"):
            for name, sub in schema.get(key, {}).items():
                if key == "patternProperties":
                    re.compile(name)
                self._check_schema(sub, f"{where}/{key}/{name}")
        for key in ("items", "additionalProperties"):
            if key in schema:
                self._check_schema(schema[key], f"{where}/{key}")
        if "pattern" in schema:
            re.compile(schema["pattern"])
        if "$ref" in schema:
            self._resolve(schema["$ref"])

    def _resolve(self, ref):
        if not ref.startswith("#/"):
            raise SchemaError(f"alleen lokale $ref ondersteund: {ref!r}")
        node = self.root
        for part in ref[2:].split("/"):
            if not isinstance(node, dict) or part not in node:
                raise SchemaError(f"$ref niet gevonden: {ref!r}")
            node = node[part]
        return node

    def errors(self, value):
        out = []
        self._validate(value, self.root, "$", out)
        return out

    def _validate(self, value, schema, path, out):
        if schema is True:
            return
        if schema is False:
            out.append(f"{path}: niet toegestaan")
            return
        if "$ref" in schema:
            self._validate(value, self._resolve(schema["$ref"]), path, out)
        if "type" in schema:
            types = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
            if not any(_type_ok(value, t) for t in types):
                out.append(f"{path}: verwacht type {'/'.join(types)}")
                return
        if "const" in schema and not _json_equal(value, schema["const"]):
            out.append(f"{path}: verwacht {schema['const']!r}")
        if "enum" in schema and not any(_json_equal(value, e) for e in schema["enum"]):
            out.append(f"{path}: waarde niet toegestaan")
        if isinstance(value, str):
            if "minLength" in schema and len(value) < schema["minLength"]:
                out.append(f"{path}: te kort")
            if "maxLength" in schema and len(value) > schema["maxLength"]:
                out.append(f"{path}: te lang")
            if "pattern" in schema and not _pattern_ok(schema["pattern"], value):
                out.append(f"{path}: voldoet niet aan het patroon")
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            if not math.isfinite(value):
                out.append(f"{path}: NaN/Infinity niet toegestaan")
                return
            if "minimum" in schema and value < schema["minimum"]:
                out.append(f"{path}: kleiner dan {schema['minimum']}")
            if "maximum" in schema and value > schema["maximum"]:
                out.append(f"{path}: groter dan {schema['maximum']}")
        if isinstance(value, list):
            if "minItems" in schema and len(value) < schema["minItems"]:
                out.append(f"{path}: te weinig elementen")
            if "maxItems" in schema and len(value) > schema["maxItems"]:
                out.append(f"{path}: te veel elementen")
            if "items" in schema:
                for i, item in enumerate(value):
                    self._validate(item, schema["items"], f"{path}[{i}]", out)
        if isinstance(value, dict):
            props = schema.get("properties", {})
            patterns = schema.get("patternProperties", {})
            for name in schema.get("required", []):
                if name not in value:
                    out.append(f"{path}: verplicht veld {name!r} ontbreekt")
            for key, item in value.items():
                sub = f"{path}.{key}"
                matched = False
                if key in props:
                    matched = True
                    self._validate(item, props[key], sub, out)
                for pat, pschema in patterns.items():
                    if _pattern_ok(pat, key):
                        matched = True
                        self._validate(item, pschema, sub, out)
                if not matched and "additionalProperties" in schema:
                    self._validate(item, schema["additionalProperties"], sub, out)


def load_schema():
    with open(SCHEMA_PATH, "rb") as fh:
        schema = strict_loads(fh.read(), MAX_FILE_BYTES)
    return Validator(schema)


# --- semantische regels -----------------------------------------------------


def _forbidden_keys(value, path, out):
    if isinstance(value, dict):
        for key, item in value.items():
            if FORBIDDEN_KEY_RE.match(key):
                out.append(f"{path}.{key}: veldnaam niet toegestaan (secret of DNS-query)")
            _forbidden_keys(item, f"{path}.{key}", out)
    elif isinstance(value, list):
        for i, item in enumerate(value):
            _forbidden_keys(item, f"{path}[{i}]", out)


def blocking_reasons(report):
    """Redenen waarom validated/reboot_required niet mag (kritieke fouten)."""
    reasons = []
    for check in report.get("checks", []):
        if check.get("severity") == "critical" and check.get("ok") is not True:
            reasons.append(f"kritieke controle {check.get('module')}/{check.get('id')} mislukt")
    for step in report.get("steps", []):
        if step.get("status") in BLOCKING_STEP_STATUSES or step.get("status") == "running":
            reasons.append(f"stap {step.get('id')} heeft status {step.get('status')}")
    for rec in report.get("recovery", []):
        if rec.get("result") != "ok":
            reasons.append(f"herstel door {rec.get('module')} mislukt")
    return reasons


def semantic_errors(report, stage):
    out = []
    if not isinstance(report, dict):
        return out
    seen = set()
    for step in report.get("steps", []):
        if isinstance(step, dict):
            if step.get("id") in seen:
                out.append(f"$.steps: dubbele stap {step.get('id')!r}")
            seen.add(step.get("id"))
    seen = set()
    for check in report.get("checks", []):
        if isinstance(check, dict):
            key = (check.get("module"), check.get("id"))
            if key in seen:
                out.append(f"$.checks: dubbele controle {key[0]}/{key[1]}")
            seen.add(key)
    sections = report.get("sections", {})
    if isinstance(sections, dict):
        # De sectienamen zelf zijn module-ID's; alleen de inhoud wordt gecontroleerd.
        for name, content in sections.items():
            _forbidden_keys(content, f"$.sections.{name}", out)
    status = report.get("status")
    if report.get("mode") == "module" and not report.get("module"):
        out.append("$.module: verplicht bij mode=module")
    if report.get("mode") != "module" and report.get("module") is not None:
        out.append("$.module: alleen bij mode=module")
    if status == "validated" and report.get("mode") != "full":
        out.append("$.status: validated alleen bij een volledige uitvoering (mode=full)")
    if stage == "final":
        # In het werkbestand mag een kritieke fout altijd worden vastgelegd, ook na
        # validated; finalize maakt de status dan failed (fail closed).
        if status in ("validated", "reboot_required"):
            for reason in blocking_reasons(report):
                out.append(f"$.status: {status} niet toegestaan: {reason}")
        if status in INTERNAL_STATUSES:
            out.append(f"$.status: {status} is alleen intern toegestaan")
        if any(isinstance(s, dict) and s.get("status") == "running" for s in report.get("steps", [])):
            out.append("$.steps: status running is alleen intern toegestaan")
        if report.get("finished_at") is None:
            out.append("$.finished_at: verplicht in het eindrapport")
        reboot = report.get("reboot", {})
        if status == "validated" and reboot.get("required") is not False:
            out.append("$.status: validated vereist reboot.required=false")
        if status == "reboot_required" and reboot.get("required") is not True:
            out.append("$.status: reboot_required vereist reboot.required=true")
    return out


def validate_report(report, stage, validator=None):
    validator = validator or load_schema()
    return validator.errors(report) + semantic_errors(report, stage)


# --- bestanden en rechten -----------------------------------------------------


def run_id():
    value = os.environ.get("PRIMOUS_RUN_ID", "")
    if not RUN_ID_RE.match(value) or value.endswith("\n"):
        raise UsageError("PRIMOUS_RUN_ID ontbreekt of is ongeldig")
    return value


def base_dir():
    root = os.environ.get("PRIMOUS_TEST_ROOT")
    if root:
        if not os.path.isabs(root) or root == "/" or os.path.islink(root) or not os.path.isdir(root):
            raise UsageError("PRIMOUS_TEST_ROOT moet een bestaande absolute testmap zijn")
        return root.rstrip("/")
    if os.geteuid() != 0:
        raise ReportError("rootrechten vereist")
    return ""


def paths():
    base = base_dir()
    rid = run_id()
    state = f"{base}/var/lib/primous"
    runs = f"{state}/runs"
    run_dir = f"{runs}/{rid}"
    log_dir = f"{base}/var/log/primous"
    return {
        "base": base,
        "state": state,
        "runs": runs,
        "run_dir": run_dir,
        "work": f"{run_dir}/report.json",
        "clock": f"{run_dir}/clock.json",
        "lock": f"{run_dir}/.lock",
        "log_dir": log_dir,
        "final": f"{log_dir}/{rid}.json",
    }


def secure_dir(path, create=True):
    """Map van de huidige gebruiker, geen symlink, modus 0700 (wordt hersteld)."""
    if create and not os.path.lexists(path):
        old = os.umask(0o077)
        try:
            os.mkdir(path, 0o700)
        except FileExistsError:
            pass
        finally:
            os.umask(old)
    st = os.lstat(path)
    if not stat.S_ISDIR(st.st_mode):
        raise ReportError(f"{path} is geen gewone map")
    if st.st_uid != os.geteuid():
        raise ReportError(f"{path} is niet van de uitvoerende gebruiker")
    if stat.S_IMODE(st.st_mode) != 0o700:
        os.chmod(path, 0o700)


def prepare_dirs(p, run_dir=True):
    if p["base"]:
        os.makedirs(f"{p['base']}/var/lib", exist_ok=True)
        os.makedirs(f"{p['base']}/var/log", exist_ok=True)
    secure_dir(p["state"])
    secure_dir(p["runs"])
    if run_dir:
        secure_dir(p["run_dir"])


def read_private(path, limit):
    """Leest een root-only bestand: geen symlink, gewoon bestand, eigen, geen groeps-/andere rechten."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ReportError(f"{path} is geen gewoon bestand")
        if st.st_uid != os.geteuid() or stat.S_IMODE(st.st_mode) & 0o077:
            raise ReportError(f"{path} heeft onveilige eigenaar of rechten")
        if st.st_size > limit:
            raise ReportError(f"{path} is te groot")
        chunks = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        return b"".join(chunks)
    finally:
        os.close(fd)


def write_atomic(path, data):
    """Schrijft atomair (tijdelijk bestand in dezelfde map, fsync, rename), modus 0600."""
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


@contextlib.contextmanager
def locked(p):
    fd = os.open(p["lock"], os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def load_work(p):
    try:
        data = read_private(p["work"], MAX_FILE_BYTES)
    except FileNotFoundError as exc:
        raise ReportError("werkbestand ontbreekt (eerst 'init')") from exc
    except OSError as exc:
        raise ReportError(f"werkbestand onleesbaar ({exc.strerror})") from exc
    try:
        report = strict_loads(data, MAX_FILE_BYTES)
    except ValueError as exc:
        raise ReportError(f"werkbestand is geen geldige JSON ({exc})") from exc
    errors = validate_report(report, "work")
    if errors:
        raise ReportError("werkbestand voldoet niet aan het schema: " + "; ".join(errors[:5]))
    if report.get("run_id") != run_id():
        raise ReportError("werkbestand hoort bij een andere uitvoering")
    return report


def save_work(p, report):
    errors = validate_report(report, "work")
    if errors:
        raise ReportError("geweigerd, resultaat voldoet niet aan het schema: " + "; ".join(errors[:5]))
    write_atomic(p["work"], dumps(report))


def mutate(func):
    p = paths()
    prepare_dirs(p)
    with locked(p):
        report = load_work(p)
        func(report)
        save_work(p, report)


def text_arg(value, name, required=False):
    if value is None:
        if required:
            raise UsageError(f"{name} is verplicht")
        return None
    if len(value) > MAX_TEXT:
        raise UsageError(f"{name} is te lang (maximaal {MAX_TEXT} tekens)")
    if required and not value:
        raise UsageError(f"{name} mag niet leeg zijn")
    return value


def module_arg(value, name="--module"):
    if not MODULE_RE.match(value or "") or value.endswith("\n"):
        raise UsageError(f"{name} moet bestaan uit kleine letters, cijfers en _")
    return value


# --- subcommando's ----------------------------------------------------------


def read_os_release(base):
    result = {"id": None, "version_id": None}
    for candidate in (f"{base}/etc/os-release", f"{base}/usr/lib/os-release"):
        try:
            with open(candidate, encoding="utf-8", errors="replace") as fh:
                lines = fh.read(65536).splitlines()
        except OSError:
            continue
        for line in lines:
            key, sep, value = line.partition("=")
            if not sep or key not in ("ID", "VERSION_ID"):
                continue
            value = value.strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            if OS_VALUE_RE.match(value) and not value.endswith("\n"):
                result["id" if key == "ID" else "version_id"] = value
        break
    return result


def new_report(version, mode, module, os_info, started_at):
    return {
        "schema_version": SCHEMA_VERSION,
        "run_id": run_id(),
        "primous_version": version,
        "mode": mode,
        "module": module,
        "os": os_info,
        "started_at": started_at,
        "finished_at": None,
        "duration_seconds": None,
        "clock": {
            "trust_at_start": "unconfirmed",
            "trust": "unconfirmed",
            "changes": [],
            "duration_source": None,
        },
        "status": "running",
        "status_reason": None,
        "steps": [],
        "checks": [],
        "recovery": [],
        "reboot": {"required": False, "reasons": []},
        "sections": {},
    }


def cmd_init(args):
    if args.mode == "module":
        module = module_arg(args.module)
    elif args.module is not None:
        raise UsageError("--module alleen bij --mode module")
    else:
        module = None
    p = paths()
    prepare_dirs(p)
    with locked(p):
        if os.path.lexists(p["work"]):
            raise ReportError("werkbestand bestaat al voor deze uitvoering")
        report = new_report(
            args.version, args.mode, module, read_os_release(p["base"]), utc_now()
        )
        errors = validate_report(report, "work")
        if errors:
            raise UsageError("; ".join(errors[:5]))
        write_atomic(
            p["clock"],
            dumps({"boot_id": boot_id(), "monotonic_start": time.monotonic()}),
        )
        write_atomic(p["work"], dumps(report))
    return 0


def _find(items, pred):
    for item in items:
        if pred(item):
            return item
    return None


def cmd_step(args):
    step_id = module_arg(args.id, "--id")
    message = text_arg(args.message, "--message")
    if args.start == (args.status is not None):
        raise UsageError("geef precies één van --start of --status")

    def apply(report):
        step = _find(report["steps"], lambda s: s["id"] == step_id)
        now = utc_now()
        if step is None:
            step = {"id": step_id, "status": "running", "started_at": None,
                    "finished_at": None, "message": None}
            report["steps"].append(step)
        if args.start:
            step.update(status="running", started_at=now, finished_at=None)
        else:
            step.update(status=args.status, finished_at=now)
        if message is not None:
            step["message"] = message

    mutate(apply)
    return 0


def cmd_check(args):
    module = module_arg(args.module)
    check_id = module_arg(args.id, "--id")
    detail = text_arg(args.detail, "DETAIL")

    def apply(report):
        entry = {"module": module, "id": check_id, "severity": args.severity,
                 "ok": bool(args.ok), "detail": detail, "at": utc_now()}
        report["checks"] = [
            c for c in report["checks"] if not (c["module"] == module and c["id"] == check_id)
        ]
        report["checks"].append(entry)

    mutate(apply)
    return 0


def cmd_section(args):
    module = module_arg(args.module)
    data = sys.stdin.buffer.read(MAX_SECTION_BYTES + 1)
    try:
        value = strict_loads(data, MAX_SECTION_BYTES)
    except ValueError as exc:
        raise ReportError(f"sectie is geen geldige JSON ({exc})") from exc
    if not isinstance(value, dict):
        raise ReportError("sectie moet een JSON-object zijn")

    def apply(report):
        report["sections"][module] = value

    mutate(apply)
    return 0


def cmd_recovery(args):
    module = module_arg(args.module)
    action = text_arg(args.action, "--action", required=True)
    detail = text_arg(args.detail, "--detail")

    def apply(report):
        report["recovery"].append({"module": module, "action": action,
                                   "result": args.result, "detail": detail, "at": utc_now()})

    mutate(apply)
    return 0


def cmd_reboot(args):
    reason = text_arg(args.reason, "--reason", required=True)

    def apply(report):
        report["reboot"]["required"] = True
        if reason not in report["reboot"]["reasons"]:
            report["reboot"]["reasons"].append(reason)

    mutate(apply)
    return 0


def cmd_clock(args):
    detail = text_arg(args.detail, "--detail")

    def apply(report):
        report["clock"]["trust"] = args.trust
        report["clock"]["changes"].append({"at": utc_now(), "trust": args.trust,
                                           "offset_seconds": args.offset_seconds,
                                           "detail": detail})

    mutate(apply)
    return 0


def cmd_status(args):
    reason = text_arg(args.reason, "--reason")

    def apply(report):
        current = report["status"]
        new = args.value
        if current == "failed" and new != "failed":
            raise ReportError("status failed is definitief binnen een uitvoering")
        if new in ("validated", "reboot_required"):
            if report["mode"] != "full" and new == "validated":
                raise ReportError("validated alleen bij een volledige uitvoering (mode=full)")
            blocking = blocking_reasons(report)
            if blocking:
                raise ReportError(f"{new} geweigerd: " + "; ".join(blocking[:5]))
        if new == "reboot_required" and report["reboot"]["required"] is not True:
            raise ReportError("reboot_required vereist een geregistreerde herstartbehoefte")
        report["status"] = new
        report["status_reason"] = reason

    mutate(apply)
    return 0


def _emergency_report(rid, reason):
    now = utc_now()
    report = new_report("onbekend", None, None, {"id": None, "version_id": None}, None)
    report["run_id"] = rid
    report.update(
        finished_at=now,
        status="failed",
        status_reason="Werkbestand ontbreekt of is ongeldig; noodrapport.",
    )
    report["reboot"]["required"] = None
    report["checks"].append({"module": "report", "id": "workfile_valid",
                             "severity": "critical", "ok": False,
                             "detail": reason[:MAX_TEXT], "at": now})
    return report


def _duration(report, p):
    start_wall = parse_ts(report.get("started_at"))
    end_wall = parse_ts(report.get("finished_at"))
    try:
        info = strict_loads(read_private(p["clock"], 65536), 65536)
        same_boot = info.get("boot_id") is not None and info.get("boot_id") == boot_id()
        mono = info.get("monotonic_start")
        if same_boot and isinstance(mono, (int, float)) and not isinstance(mono, bool):
            elapsed = time.monotonic() - mono
            if elapsed >= 0:
                return int(round(elapsed)), "monotonic"
    except (OSError, ValueError, ReportError, AttributeError):
        pass
    if start_wall is not None and end_wall is not None and end_wall >= start_wall:
        return int(end_wall - start_wall), "wall_clock"
    return None, None


def finalize_report(report, p):
    """Maakt van het werkbestand een eindrapport; fail closed."""
    report["finished_at"] = utc_now()
    duration, source = _duration(report, p)
    report["duration_seconds"] = duration
    report["clock"]["duration_source"] = source
    for step in report["steps"]:
        if step["status"] == "running":
            step["status"] = "failed"
            step["finished_at"] = report["finished_at"]
            step["message"] = (step["message"] or "") + " [onderbroken: niet afgerond]"
            step["message"] = step["message"].strip()[:MAX_TEXT]
    if report["status"] in INTERNAL_STATUSES:
        report["status"] = "failed"
        report["status_reason"] = (
            "Eindstatus niet bepaald door de eindvalidatie (#23); fail closed."
        )
        report["checks"] = [
            c for c in report["checks"]
            if not (c["module"] == "report" and c["id"] == "final_status_determined")
        ]
        report["checks"].append({"module": "report", "id": "final_status_determined",
                                 "severity": "critical", "ok": False,
                                 "detail": "Geen eindstatus gezet.",
                                 "at": report["finished_at"]})
    problems = semantic_errors(report, "final")
    if problems and report["status"] != "failed":
        report["status"] = "failed"
        report["status_reason"] = ("Inconsistent met kritieke resultaten: "
                                   + "; ".join(problems[:3]))[:MAX_TEXT]
    return report


def cmd_finalize(_args):
    rid = run_id()
    p = paths()
    try:
        prepare_dirs(p)
        secure_dir(p["log_dir"])
    except (OSError, ReportError) as exc:
        print(f"report.py: fout: mappen niet bruikbaar ({exc})", file=sys.stderr)
        return 3
    validator = load_schema()
    exit_code = 0
    with locked(p):
        try:
            report = finalize_report(load_work(p), p)
            errors = validate_report(report, "final", validator)
            if errors:
                raise ReportError("eindrapport ongeldig: " + "; ".join(errors[:5]))
        except ReportError as exc:
            print(f"report.py: fout: {exc}", file=sys.stderr)
            report = _emergency_report(rid, str(exc))
            exit_code = 1
        errors = validate_report(report, "final", validator)
        if errors:
            print("report.py: fout: noodrapport ongeldig: " + "; ".join(errors[:5]),
                  file=sys.stderr)
            return 3
        try:
            write_atomic(p["final"], dumps(report))
        except OSError as exc:
            print(f"report.py: fout: eindrapport niet geschreven ({exc.strerror})",
                  file=sys.stderr)
            return 3
    print(report["status"])
    if report["status"] == "failed":
        exit_code = 1
    return exit_code


def cmd_validate(args):
    stage = args.stage
    try:
        with open(args.file, "rb") as fh:
            data = fh.read(MAX_FILE_BYTES + 1)
        report = strict_loads(data, MAX_FILE_BYTES)
    except (OSError, ValueError) as exc:
        print(f"report.py: ongeldig: {exc}", file=sys.stderr)
        return 1
    errors = validate_report(report, stage)
    for err in errors:
        print(f"report.py: ongeldig: {err}", file=sys.stderr)
    return 1 if errors else 0


def cmd_path(args):
    p = paths()
    print(p["work"] if args.work else p["final"])
    return 0


# --- CLI --------------------------------------------------------------------


class _Parser(argparse.ArgumentParser):
    def error(self, message):
        raise UsageError(message)


def build_parser():
    parser = _Parser(prog="report.py", description="Primous-uitvoeringsrapport (#11)")
    sub = parser.add_subparsers(dest="command", required=True, parser_class=_Parser)

    p = sub.add_parser("init")
    p.add_argument("--version", required=True)
    p.add_argument("--mode", required=True, choices=["full", "module", "audit-only"])
    p.add_argument("--module")
    p.set_defaults(func=cmd_init)

    p = sub.add_parser("step")
    p.add_argument("--id", required=True)
    p.add_argument("--start", action="store_true")
    p.add_argument("--status", choices=STEP_STATUSES)
    p.add_argument("--message")
    p.set_defaults(func=cmd_step)

    p = sub.add_parser("check")
    p.add_argument("--module", required=True)
    p.add_argument("--id", required=True)
    p.add_argument("--severity", required=True, choices=["critical", "warning"])
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("--ok", action="store_true")
    g.add_argument("--fail", action="store_true")
    p.add_argument("detail", nargs="?")
    p.set_defaults(func=cmd_check)

    p = sub.add_parser("section")
    p.add_argument("--module", required=True)
    p.set_defaults(func=cmd_section)

    p = sub.add_parser("recovery")
    p.add_argument("--module", required=True)
    p.add_argument("--action", required=True)
    p.add_argument("--result", required=True, choices=["ok", "failed"])
    p.add_argument("--detail")
    p.set_defaults(func=cmd_recovery)

    p = sub.add_parser("reboot")
    p.add_argument("--reason", required=True)
    p.set_defaults(func=cmd_reboot)

    p = sub.add_parser("clock")
    p.add_argument("--trust", required=True, choices=CLOCK_TRUST)
    p.add_argument("--offset-seconds", type=int)
    p.add_argument("--detail")
    p.set_defaults(func=cmd_clock)

    p = sub.add_parser("status")
    p.add_argument("value", choices=["validated", "reboot_required", "failed", "completed"])
    p.add_argument("--reason")
    p.set_defaults(func=cmd_status)

    p = sub.add_parser("finalize")
    p.set_defaults(func=cmd_finalize)

    p = sub.add_parser("validate")
    p.add_argument("file")
    p.add_argument("--stage", choices=["work", "final"], default="final")
    p.set_defaults(func=cmd_validate)

    p = sub.add_parser("path")
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("--work", action="store_true")
    g.add_argument("--final", action="store_true")
    p.set_defaults(func=cmd_path)
    return parser


def main(argv=None):
    os.umask(0o077)
    try:
        args = build_parser().parse_args(argv)
        return args.func(args)
    except UsageError as exc:
        print(f"report.py: ongeldig gebruik: {exc}", file=sys.stderr)
        return 2
    except ReportError as exc:
        print(f"report.py: fout: {exc}", file=sys.stderr)
        return 1
    except SchemaError as exc:
        print(f"report.py: fout in schema: {exc}", file=sys.stderr)
        return 1
    except OSError as exc:
        print(f"report.py: fout: {exc.strerror or exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
