"""Hulpprogramma voor de driftorkestratie (eigenaar #12).

Altijd aanroepen met `python3 -I`; alleen de standaardbibliotheek. Contract:
docs/INTERFACES.md, sectie "Drift en idempotentie (eigenaar #12)".

Subcommando's:
  marker-write BESTAND RUN_ID MODUS  schrijft de markering "uitvoering bezig" atomair
  marker-read BESTAND                 drukt `run_id<TAB>modus<TAB>start` af (leeg: geen
                                      markering); exitcode 1 bij een ongeldige markering
  marker-clear BESTAND RUN_ID         verwijdert de markering van deze uitvoering
  snapshot ROOT PATROON...            toestand van behouden paden (TSV, gesorteerd)
  render RECORDS UITVOER              zet de driftregistraties om naar JSON (atomair)

Exitcodes: 0 gelukt, 1 ongeldige invoer of toestand, 2 verkeerd gebruik.
"""

import datetime
import fnmatch
import hashlib
import json
import os
import re
import stat
import sys

RUN_ID_RE = re.compile(r"^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$")
MODE_RE = re.compile(r"^(full|module|audit-only)$")
STAMP_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
ID_RE = re.compile(r"^[a-z0-9_]{1,64}$")
# Logisch absoluut pad; alleen in de laatste component mag '*' staan (behouden paden).
PATH_COMPONENT_RE = re.compile(r"^[A-Za-z0-9._@+-]+$")
LAST_COMPONENT_RE = re.compile(r"^[A-Za-z0-9._@+*-]+$")
MAX_MARKER = 4096
MAX_RECORDS = 1024 * 1024
MAX_DETAIL = 500

BEFORE = {"none", "drift", "unknown", "unsupported"}
ACTION = {"skipped", "corrected", "applied", "failed"}
AFTER = {"none", "drift", "unknown", "n/a"}
KINDS = {"drift", "conflict"}
PREVIOUS = {"none", "restored", "restore_failed", "unknown", "invalid"}


class Invalid(Exception):
    pass


def fail(msg):
    print(f"drift: FOUT: {msg}", file=sys.stderr)


def check_private_dir(path):
    st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        raise Invalid(f"{path} is geen map (of is een symlink)")
    if st.st_uid != os.geteuid():
        raise Invalid(f"{path} is niet van de uitvoerende gebruiker")
    if st.st_mode & 0o077:
        raise Invalid(f"{path} is toegankelijk voor groep of anderen")


def atomic_write(path, text):
    directory = os.path.dirname(path)
    check_private_dir(directory)
    if os.path.lexists(path):
        st = os.lstat(path)
        if not stat.S_ISREG(st.st_mode):
            raise Invalid(f"{path} is geen gewoon bestand")
    tmp = os.path.join(directory, f".{os.path.basename(path)}.tmp-{os.getpid()}")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, path)
    except BaseException:
        if os.path.lexists(tmp):
            os.unlink(tmp)
        raise
    dfd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def read_small(path, limit):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as handle:
        st = os.fstat(handle.fileno())
        if not stat.S_ISREG(st.st_mode):
            raise Invalid(f"{path} is geen gewoon bestand")
        data = handle.read(limit + 1)
    if len(data) > limit:
        raise Invalid(f"{path} is te groot")
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise Invalid(f"{path} is geen UTF-8") from exc


def utc_now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# --- Markering "uitvoering bezig" ---------------------------------------------------


def cmd_marker_write(args):
    path, run_id, mode = args
    if not RUN_ID_RE.match(run_id) or not MODE_RE.match(mode):
        raise Invalid("ongeldige run-ID of modus")
    atomic_write(path, f"run_id={run_id}\nmode={mode}\nstarted={utc_now()}\n")
    return 0


def parse_marker(path):
    text = read_small(path, MAX_MARKER)
    values = {}
    for line in text.splitlines():
        key, sep, value = line.partition("=")
        if not sep or key in values or key not in ("run_id", "mode", "started"):
            raise Invalid("ongeldige markering")
        values[key] = value
    if (
        set(values) != {"run_id", "mode", "started"}
        or not RUN_ID_RE.match(values["run_id"])
        or not MODE_RE.match(values["mode"])
        or not STAMP_RE.match(values["started"])
    ):
        raise Invalid("ongeldige markering")
    return values


def cmd_marker_read(args):
    (path,) = args
    if not os.path.lexists(path):
        return 0
    values = parse_marker(path)
    print(f"{values['run_id']}\t{values['mode']}\t{values['started']}")
    return 0


def cmd_marker_clear(args):
    path, run_id = args
    if not os.path.lexists(path):
        return 0
    if parse_marker(path)["run_id"] != run_id:
        raise Invalid("de markering is van een andere uitvoering")
    os.unlink(path)
    return 0


# --- Momentopname van behouden paden --------------------------------------------------


def check_pattern(pattern):
    if not pattern.startswith("/") or pattern.endswith("/"):
        raise Invalid(f"ongeldig pad: {pattern!r}")
    parts = pattern[1:].split("/")
    for index, part in enumerate(parts):
        regex = LAST_COMPONENT_RE if index == len(parts) - 1 else PATH_COMPONENT_RE
        if part in ("", ".", "..") or not regex.match(part):
            raise Invalid(f"ongeldig pad: {pattern!r}")
    return parts


def describe(full):
    st = os.lstat(full)
    if stat.S_ISLNK(st.st_mode):
        return "symlink", hashlib.sha256(os.readlink(full).encode()).hexdigest(), st
    if stat.S_ISREG(st.st_mode):
        digest = hashlib.sha256()
        fd = os.open(full, os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(fd, "rb") as handle:
            for block in iter(lambda: handle.read(65536), b""):
                digest.update(block)
        return "file", digest.hexdigest(), st
    return "other", "-", st


def cmd_snapshot(args):
    root, *patterns = args
    if root != "" and (not root.startswith("/") or ".." in root.split("/")):
        raise Invalid("ongeldige testmap")
    rows = []
    for pattern in patterns:
        parts = check_pattern(pattern)
        parent_logical = "/" + "/".join(parts[:-1]) if len(parts) > 1 else ""
        parent = root + parent_logical
        if not os.path.isdir(parent) or os.path.islink(parent):
            continue
        for name in sorted(os.listdir(parent)):
            if not fnmatch.fnmatchcase(name, parts[-1]):
                continue
            logical = f"{parent_logical}/{name}"
            kind, digest, st = describe(root + logical)
            rows.append(f"{logical}\t{kind}\t{digest}\t{stat.S_IMODE(st.st_mode):o}\t{st.st_uid}\t{st.st_gid}")
    for row in sorted(set(rows)):
        print(row)
    return 0


# --- Rapport ------------------------------------------------------------------------


def clean_detail(value):
    if len(value) > MAX_DETAIL or any(ord(c) < 32 or ord(c) == 127 for c in value):
        raise Invalid("ongeldig detail")
    return value


def cmd_render(args):
    records, output = args
    run_id = os.environ.get("PRIMOUS_RUN_ID", "")
    mode = os.environ.get("PRIMOUS_MODE", "")
    if not RUN_ID_RE.match(run_id) or not MODE_RE.match(mode):
        raise Invalid("PRIMOUS_RUN_ID of PRIMOUS_MODE ontbreekt of is ongeldig")
    modules = {}
    order = []
    previous = None
    text = read_small(records, MAX_RECORDS) if os.path.lexists(records) else ""
    for line in text.splitlines():
        fields = line.split("\t")
        if fields[0] == "P" and len(fields) == 3 and previous is None:
            prev_id, status = fields[1], fields[2]
            if (prev_id != "-" and not RUN_ID_RE.match(prev_id)) or status not in PREVIOUS:
                raise Invalid("ongeldige registratie (P)")
            previous = {"run_id": None if prev_id == "-" else prev_id, "recovery": status}
        elif fields[0] == "M" and len(fields) == 5:
            _, mod, before, action, after = fields
            if not ID_RE.match(mod) or before not in BEFORE or action not in ACTION or after not in AFTER:
                raise Invalid("ongeldige registratie (M)")
            if mod not in modules:
                order.append(mod)
                modules[mod] = {"module": mod, "findings": []}
            modules[mod].update({"before": before, "action": action, "after": after})
        elif fields[0] == "F" and len(fields) == 5:
            _, mod, kind, check, detail = fields
            if not ID_RE.match(mod) or kind not in KINDS or not ID_RE.match(check):
                raise Invalid("ongeldige registratie (F)")
            if mod not in modules:
                order.append(mod)
                modules[mod] = {"module": mod, "findings": []}
            modules[mod]["findings"].append({"kind": kind, "check": check, "detail": clean_detail(detail)})
        else:
            raise Invalid("ongeldige registratie")
    for mod in order:
        if "action" not in modules[mod]:
            raise Invalid(f"registratie van {mod} is onvolledig")
    doc = {
        "schema_version": 1,
        "run_id": run_id,
        "mode": mode,
        "generated_at": utc_now(),
        "report_integration": "not_implemented",
        "previous_run": previous,
        "modules": [modules[m] for m in order],
    }
    atomic_write(output, json.dumps(doc, ensure_ascii=True, indent=2, sort_keys=True) + "\n")
    return 0


COMMANDS = {
    "marker-write": (cmd_marker_write, 3, 3),
    "marker-read": (cmd_marker_read, 1, 1),
    "marker-clear": (cmd_marker_clear, 2, 2),
    "snapshot": (cmd_snapshot, 1, None),
    "render": (cmd_render, 2, 2),
}


def main(argv):
    if not argv or argv[0] not in COMMANDS:
        fail("gebruik: drift.py " + "|".join(COMMANDS) + " ...")
        return 2
    func, low, high = COMMANDS[argv[0]]
    args = argv[1:]
    if len(args) < low or (high is not None and len(args) > high):
        fail(f"verkeerd aantal argumenten voor {argv[0]}")
        return 2
    try:
        return func(args)
    except (Invalid, OSError) as exc:
        fail(str(exc))
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
