#!/usr/bin/env python3
"""Persistente hervalidatiestatus na herstart van Primous (eigenaar: issue #24).

Altijd uitvoeren met ``python3 -I``; alleen de standaardbibliotheek.

Gebruik (STATEDIR is normaal /var/lib/primous, zie docs/INTERFACES.md):

    revalidation.py --state-dir STATEDIR state
        Drukt de toestand van de marker af: none, pending, running of failed.
    revalidation.py --state-dir STATEDIR gate
        Deploymentblokkade: exitcode 0 alleen als er geen marker is; anders 1 met
        de reden op stderr. Een ongeldige marker blokkeert ook (fail closed).
    revalidation.py --state-dir STATEDIR write --run-id ID --boot-id BOOTID
                    [--reason TEKST]... [--reboot-requested]
        Schrijft een nieuwe marker (status pending, 0 pogingen), atomair, modus 0600.
    revalidation.py --state-dir STATEDIR begin --boot-id BOOTID [--retry]
        Start een hervalidatiepoging. Exitcodes: 0 gestart (het run-ID van de
        oorspronkelijke uitvoering op stdout); 10 geen marker; 11 nog niet herstart
        (zelfde boot-ID); 12 eerdere poging mislukt of onderbroken (lusbeveiliging,
        de marker krijgt status failed). Met --retry (handmatige herstelroute) mag een
        mislukte marker opnieuw worden geprobeerd; ook dan alleen na een herstart.
    revalidation.py --state-dir STATEDIR finish --result validated|failed [--detail TEKST]
        validated: de marker wordt verwijderd. failed: de marker blijft met status
        failed en blokkeert deployment.
    revalidation.py --state-dir STATEDIR clear
        Verwijdert de marker (alleen na een volledige uitvoering zonder herstartbehoefte).
    revalidation.py --state-dir STATEDIR show
        Drukt de marker af als JSON (voor de rapportsectie 'revalidation').
    revalidation.py parse-needrestart
        Leest de uitvoer van 'needrestart -b' van stdin en drukt per regel af:
        'kernel<TAB>KSTA<TAB>KCUR<TAB>KEXP', 'ucode<TAB>UCSTA' en 'svc<TAB>NAAM'.
    revalidation.py kernel-fallback --osrelease BESTAND --boot MAP
        Terugval zonder needrestart: vergelijkt de actieve kernel met de nieuwste
        /boot/vmlinuz-*; drukt 'kernel<TAB>KSTA<TAB>KCUR<TAB>KEXP' af (KSTA 0 onbekend,
        1 actueel, 3 andere kernel geïnstalleerd).
    revalidation.py render-unit --template BESTAND --root MAP --output BESTAND
        Vult @PRIMOUS_ROOT@ in het unitsjabloon in en schrijft de unit atomair (0644).
        MAP moet een absoluut pad zijn met alleen veilige tekens.

De marker bevat uitsluitend niet-vertrouwelijke gegevens (run-ID, tijdstippen, boot-ID,
redenen, pogingen, status). Hij wordt strikt gelezen: geen dubbele of onbekende
sleutels, geen NaN/Infinity, beperkte grootte, juiste eigenaar en rechten, geen symlink.

Exitcodes (tenzij hierboven anders): 0 gelukt, 1 ongeldige marker of map (er is niets
gewijzigd), 2 verkeerd gebruik.
"""

import argparse
import json
import os
import re
import stat
import sys
import tempfile
import time

MARKER = "pending-revalidation"
MAX_BYTES = 64 * 1024
MAX_REASONS = 64
MAX_TEXT = 300
STATUSES = ("pending", "running", "failed")
KEYS = ("schema_version", "run_id", "created_at", "updated_at", "boot_id", "reasons",
        "reboot_requested", "attempts", "status", "detail")
RUN_ID_RE = re.compile(r"^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$")
BOOT_ID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
TIME_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
VERSION_RE = re.compile(r"^[A-Za-z0-9._+~-]{1,128}$")
SERVICE_RE = re.compile(r"^[A-Za-z0-9@._:-]{1,256}$")

STATE_COMMANDS = ("state", "gate", "write", "begin", "finish", "clear", "show")

EXIT_NONE = 10
EXIT_NOT_REBOOTED = 11
EXIT_EXHAUSTED = 12


class MarkerError(Exception):
    pass


def utc_now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def _pairs(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise MarkerError(f"dubbele sleutel '{key}'")
        result[key] = value
    return result


def _constant(name):
    raise MarkerError(f"ongeldige waarde {name}")


def clean_text(value, name):
    if not isinstance(value, str) or not value or len(value) > MAX_TEXT:
        raise MarkerError(f"{name}: tekst van 1 tot {MAX_TEXT} tekens verwacht")
    if any(ord(c) < 32 or ord(c) == 127 for c in value):
        raise MarkerError(f"{name}: stuurtekens zijn niet toegestaan")
    return value


def check_marker(doc):
    if not isinstance(doc, dict):
        raise MarkerError("verwacht een JSON-object")
    unknown = set(doc) - set(KEYS)
    missing = set(KEYS) - set(doc)
    if unknown:
        raise MarkerError(f"onbekende sleutel(s): {', '.join(sorted(unknown))}")
    if missing:
        raise MarkerError(f"ontbrekende sleutel(s): {', '.join(sorted(missing))}")
    if type(doc["schema_version"]) is not int or doc["schema_version"] != 1:
        raise MarkerError("schema_version moet 1 zijn")
    if not isinstance(doc["run_id"], str) or not RUN_ID_RE.match(doc["run_id"]):
        raise MarkerError("ongeldig run_id")
    for key in ("created_at", "updated_at"):
        if not isinstance(doc[key], str) or not TIME_RE.match(doc[key]):
            raise MarkerError(f"ongeldig tijdstip {key}")
    if not isinstance(doc["boot_id"], str) or not BOOT_ID_RE.match(doc["boot_id"]):
        raise MarkerError("ongeldig boot_id")
    reasons = doc["reasons"]
    if not isinstance(reasons, list) or not reasons or len(reasons) > MAX_REASONS:
        raise MarkerError(f"reasons: 1 tot {MAX_REASONS} redenen verwacht")
    for reason in reasons:
        clean_text(reason, "reasons")
    if type(doc["reboot_requested"]) is not bool:
        raise MarkerError("reboot_requested moet true of false zijn")
    if type(doc["attempts"]) is not int or not 0 <= doc["attempts"] <= 100:
        raise MarkerError("ongeldig aantal pogingen")
    if doc["status"] not in STATUSES:
        raise MarkerError("ongeldige status")
    if doc["detail"] is not None:
        clean_text(doc["detail"], "detail")
    return doc


def _owner_ok(st):
    return st.st_uid == os.geteuid() and not st.st_mode & 0o022


def state_dir(path, create):
    if not os.path.isabs(path):
        raise MarkerError("de statusmap moet een absoluut pad zijn")
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        if not create:
            return None
        old = os.umask(0o077)
        try:
            os.makedirs(path, mode=0o700, exist_ok=True)
        finally:
            os.umask(old)
        st = os.lstat(path)
    if not stat.S_ISDIR(st.st_mode) or not _owner_ok(st):
        raise MarkerError(f"{path} is geen veilige map (symlink, eigenaar of rechten)")
    return path


def load(directory):
    if directory is None:
        return None
    path = os.path.join(directory, MARKER)
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(st.st_mode) or not _owner_ok(st) or st.st_mode & 0o077:
        raise MarkerError(f"{path} is geen veilig bestand (symlink, eigenaar of rechten)")
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as fh:
        data = fh.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise MarkerError("marker is te groot")
    try:
        doc = json.loads(data.decode("utf-8"), object_pairs_hook=_pairs, parse_constant=_constant)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise MarkerError(f"geen geldige JSON: {exc}") from None
    return check_marker(doc)


def save(directory, doc):
    check_marker(doc)
    data = (json.dumps(doc, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
    fd, tmp = tempfile.mkstemp(prefix=".marker.", dir=directory)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, os.path.join(directory, MARKER))
    except BaseException:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        raise
    dfd = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def remove(directory):
    try:
        os.unlink(os.path.join(directory, MARKER))
    except FileNotFoundError:
        return
    dfd = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def cmd_state(args):
    doc = load(state_dir(args.state_dir, create=False))
    print("none" if doc is None else doc["status"])
    return 0


def cmd_gate(args):
    try:
        doc = load(state_dir(args.state_dir, create=False))
    except MarkerError as exc:
        print(f"Deployment geblokkeerd: ongeldige hervalidatiemarker ({exc}).", file=sys.stderr)
        return 1
    if doc is None:
        return 0
    if doc["status"] == "failed":
        print("Deployment geblokkeerd: de hervalidatie na herstart is mislukt (failed).",
              file=sys.stderr)
    else:
        print("Deployment geblokkeerd: herstart en hervalidatie staan nog open (reboot_required).",
              file=sys.stderr)
    return 1


def cmd_write(args):
    if not RUN_ID_RE.match(args.run_id):
        raise MarkerError("ongeldig run-ID")
    if not BOOT_ID_RE.match(args.boot_id):
        raise MarkerError("ongeldig boot-ID")
    reasons = []
    for reason in args.reason or []:
        reason = clean_text(reason, "--reason")
        if reason not in reasons:
            reasons.append(reason)
    now = utc_now()
    doc = {"schema_version": 1, "run_id": args.run_id, "created_at": now, "updated_at": now,
           "boot_id": args.boot_id, "reasons": reasons[:MAX_REASONS],
           "reboot_requested": args.reboot_requested, "attempts": 0, "status": "pending",
           "detail": None}
    save(state_dir(args.state_dir, create=True), doc)
    return 0


def cmd_begin(args):
    if not BOOT_ID_RE.match(args.boot_id):
        raise MarkerError("ongeldig boot-ID")
    directory = state_dir(args.state_dir, create=False)
    doc = load(directory)
    if doc is None:
        return EXIT_NONE
    if doc["boot_id"] == args.boot_id:
        return EXIT_NOT_REBOOTED
    retry = args.retry and doc["status"] == "failed"
    if not retry and (doc["status"] != "pending" or doc["attempts"] > 0):
        if doc["status"] != "failed":
            doc.update(status="failed", updated_at=utc_now(),
                       detail="Een eerdere hervalidatiepoging is onderbroken; geen herhaling.")
            save(directory, doc)
        print(doc["detail"] or "Eerdere hervalidatie mislukt.", file=sys.stderr)
        return EXIT_EXHAUSTED
    # Eerst de poging vastleggen, dan pas valideren: een onderbreking telt als poging.
    doc.update(status="running", attempts=doc["attempts"] + 1, updated_at=utc_now(), detail=None)
    save(directory, doc)
    print(doc["run_id"])
    return 0


def cmd_finish(args):
    directory = state_dir(args.state_dir, create=False)
    doc = load(directory)
    if doc is None or doc["status"] != "running":
        raise MarkerError("er loopt geen hervalidatiepoging")
    detail = clean_text(args.detail, "--detail") if args.detail else None
    if args.result == "validated":
        remove(directory)
    else:
        doc.update(status="failed", updated_at=utc_now(), detail=detail or "Hervalidatie mislukt.")
        save(directory, doc)
    if args.print_section:
        # Inhoud van de rapportsectie 'revalidation' (eigenaar inhoud: #24).
        print(json.dumps({"previous_run_id": doc["run_id"], "reasons": doc["reasons"],
                          "attempts": doc["attempts"], "result": args.result,
                          "detail": detail, "finished_at": utc_now()}, ensure_ascii=False))
    return 0


def cmd_clear(args):
    directory = state_dir(args.state_dir, create=False)
    if directory is not None:
        load(directory)  # een ongeldige marker wordt niet stilzwijgend verwijderd
        remove(directory)
    return 0


def cmd_show(args):
    doc = load(state_dir(args.state_dir, create=False))
    print(json.dumps(doc, ensure_ascii=False))
    return 0


def cmd_parse_needrestart(_args):
    fields = {}
    services = []
    for raw in sys.stdin.read(MAX_BYTES).splitlines():
        key, sep, value = raw.partition(":")
        if not sep:
            continue
        key, value = key.strip(), value.strip()
        if key == "NEEDRESTART-SVC":
            if SERVICE_RE.match(value) and value not in services:
                services.append(value)
        elif key in ("NEEDRESTART-KSTA", "NEEDRESTART-KCUR", "NEEDRESTART-KEXP",
                     "NEEDRESTART-UCSTA"):
            fields[key] = value
    ksta = fields.get("NEEDRESTART-KSTA", "")
    ksta = ksta if ksta in ("0", "1", "2", "3") else "0"
    kcur = fields.get("NEEDRESTART-KCUR", "")
    kexp = fields.get("NEEDRESTART-KEXP", "")
    kcur = kcur if VERSION_RE.match(kcur) else "onbekend"
    kexp = kexp if VERSION_RE.match(kexp) else "onbekend"
    print(f"kernel\t{ksta}\t{kcur}\t{kexp}")
    ucsta = fields.get("NEEDRESTART-UCSTA", "")
    print(f"ucode\t{ucsta if ucsta in ('0', '1', '2') else '0'}")
    for name in services[:200]:
        print(f"svc\t{name}")
    return 0


def _version_key(version):
    return [(0, int(part), "") if part.isdigit() else (1, 0, part)
            for part in re.findall(r"[0-9]+|[^0-9]+", version)]


def cmd_kernel_fallback(args):
    running = ""
    try:
        with open(args.osrelease, encoding="utf-8") as fh:
            running = fh.read(256).strip()
    except (OSError, UnicodeDecodeError):
        running = ""
    try:
        names = os.listdir(args.boot)
    except OSError:
        names = []
    versions = [n[len("vmlinuz-"):] for n in names
                if n.startswith("vmlinuz-") and VERSION_RE.match(n[len("vmlinuz-"):])]
    if not VERSION_RE.match(running) or not versions:
        print(f"kernel\t0\t{running if VERSION_RE.match(running) else 'onbekend'}\tonbekend")
        return 0
    newest = max(versions, key=_version_key)
    print(f"kernel\t{1 if newest == running else 3}\t{running}\t{newest}")
    return 0


UNIT_ROOT_RE = re.compile(r"^/[A-Za-z0-9._/-]{1,200}$")


def cmd_render_unit(args):
    root = args.root
    if (not UNIT_ROOT_RE.match(root) or "//" in root or root.endswith("/")
            or any(part in (".", "..") for part in root.split("/")[1:])):
        raise MarkerError("ongeldige installatiemap voor de unit")
    with open(args.template, encoding="utf-8") as fh:
        template = fh.read(MAX_BYTES)
    if template.count("@PRIMOUS_ROOT@") != 1:
        raise MarkerError("unitsjabloon ongeldig")
    data = template.replace("@PRIMOUS_ROOT@", root).encode("utf-8")
    directory = os.path.dirname(args.output)
    fd, tmp = tempfile.mkstemp(prefix=".unit.", dir=directory)
    try:
        os.fchmod(fd, 0o644)
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, args.output)
    except BaseException:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        raise
    return 0


class _Parser(argparse.ArgumentParser):
    def error(self, message):
        print(f"revalidation.py: {message}", file=sys.stderr)
        sys.exit(2)


def main(argv):
    parser = _Parser(prog="revalidation.py", add_help=False)
    parser.add_argument("--state-dir")
    sub = parser.add_subparsers(dest="cmd", required=True, parser_class=_Parser)
    sub.add_parser("state", add_help=False).set_defaults(func=cmd_state)
    sub.add_parser("gate", add_help=False).set_defaults(func=cmd_gate)
    p = sub.add_parser("write", add_help=False)
    p.add_argument("--run-id", required=True)
    p.add_argument("--boot-id", required=True)
    p.add_argument("--reason", action="append")
    p.add_argument("--reboot-requested", action="store_true")
    p.set_defaults(func=cmd_write)
    p = sub.add_parser("begin", add_help=False)
    p.add_argument("--boot-id", required=True)
    p.add_argument("--retry", action="store_true")
    p.set_defaults(func=cmd_begin)
    p = sub.add_parser("finish", add_help=False)
    p.add_argument("--result", required=True, choices=("validated", "failed"))
    p.add_argument("--detail")
    p.add_argument("--print-section", action="store_true")
    p.set_defaults(func=cmd_finish)
    sub.add_parser("clear", add_help=False).set_defaults(func=cmd_clear)
    sub.add_parser("show", add_help=False).set_defaults(func=cmd_show)
    sub.add_parser("parse-needrestart", add_help=False).set_defaults(func=cmd_parse_needrestart)
    p = sub.add_parser("kernel-fallback", add_help=False)
    p.add_argument("--osrelease", required=True)
    p.add_argument("--boot", required=True)
    p.set_defaults(func=cmd_kernel_fallback)
    p = sub.add_parser("render-unit", add_help=False)
    p.add_argument("--template", required=True)
    p.add_argument("--root", required=True)
    p.add_argument("--output", required=True)
    p.set_defaults(func=cmd_render_unit)
    args = parser.parse_args(argv)
    if args.cmd in STATE_COMMANDS and not args.state_dir:
        parser.error("--state-dir is verplicht")
    try:
        return args.func(args)
    except MarkerError as exc:
        print(f"revalidation.py: {exc}", file=sys.stderr)
        return 1
    except OSError as exc:
        print(f"revalidation.py: {exc.strerror or exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
