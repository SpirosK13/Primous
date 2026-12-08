#!/usr/bin/env python3
"""FQDN en systeemidentiteit (issue #16): validatie, /etc/hosts en controles.

Altijd uitvoeren met `python3 -I`; alleen de standaardbibliotheek. Dit programma
schrijft zelf niets: de module schrijft /etc/hosts via `atomic_write` (#10) en de
hostname via `hostnamectl`. Systeembestanden worden als data gelezen.

Gebruik (paden relatief aan --root, standaard /):

    fqdn.py validate --fqdn F
    fqdn.py render   --what hosts|hostname --fqdn F [--root R]
    fqdn.py verify   --what hosts|hostname --fqdn F [--root R] BESTAND
    fqdn.py check    --fqdn F [--root R] [--static-only] [--kernel-hostname H]
                     [--hostname-f N] [--getent-fqdn REGEL] [--getent-short REGEL]
                     [--format json|tsv]
    fqdn.py paths

Exitcodes: 0 gelukt, 1 verificatie mislukt, 2 ongeldige FQDN of ongeldig gebruik,
3 bestaande toestand onveilig, onleesbaar of conflicterend (niets wijzigen).

De statische hostname is het eerste label (Debian-conventie); de FQDN staat in
/etc/hosts op 127.0.1.1 als `<fqdn> <hostname>`, zodat `hostname -f` en lokale
resolutie de gewenste identiteit geven zonder DNS. Geen externe DNS-records en geen
machine-ID-beheer.
"""

import argparse
import ipaddress
import json
import os
import re
import stat
import sys

MANAGED_ADDR = "127.0.1.1"
MARKER = "# Beheerd door Primous (issue #16): FQDN en hostname; wijzig via /etc/primous/bootstrap.json."
LABEL_RE = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")
# Gereserveerde of misleidende domeinen (RFC 6761, RFC 6762) en Debian-plaatshouders.
REJECTED_SUFFIXES = ("localhost", "invalid", "local", "localdomain")
MAX_FILE = 256 * 1024

PATHS = {
    "hostname": "etc/hostname",
    "hosts": "etc/hosts",
    "cloud_cfg": "etc/cloud/cloud.cfg",
    "cloud_cfg_d": "etc/cloud/cloud.cfg.d",
}


class Unsafe(Exception):
    """Bestaande toestand onleesbaar, onveilig of conflicterend (exit 3)."""


class Invalid(Exception):
    """Ongeldige FQDN of ongeldig gebruik (exit 2)."""


def esc(text):
    return json.dumps(str(text), ensure_ascii=True)


def path_of(root, key):
    return os.path.join(root, PATHS[key])


def read_text(path, missing_ok=True):
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        if missing_ok:
            return None
        raise Unsafe(f"{esc(path)} ontbreekt")
    except OSError as exc:
        raise Unsafe(f"{esc(path)} niet leesbaar: {exc.strerror}")
    if not stat.S_ISREG(st.st_mode):
        raise Unsafe(f"{esc(path)} is geen gewoon bestand")
    if st.st_size > MAX_FILE:
        raise Unsafe(f"{esc(path)} is te groot")
    try:
        with open(path, "rb") as handle:
            raw = handle.read(MAX_FILE + 1)
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        raise Unsafe(f"{esc(path)} is geen geldige UTF-8")
    except OSError as exc:
        raise Unsafe(f"{esc(path)} niet leesbaar: {exc.strerror}")


def validate_fqdn(fqdn):
    """Strikte FQDN-regels; geeft het hostnamelabel terug."""
    if not isinstance(fqdn, str) or not fqdn:
        raise Invalid("FQDN ontbreekt (verplicht bij de eerste uitvoering)")
    if not fqdn.isascii() or fqdn != fqdn.lower():
        raise Invalid(f"FQDN {esc(fqdn)}: alleen kleine letters, cijfers, '-' en '.' (ASCII)")
    if len(fqdn) > 253 or fqdn.endswith("."):
        raise Invalid(f"FQDN {esc(fqdn)}: te lang of afsluitende punt")
    labels = fqdn.split(".")
    if len(labels) < 2:
        raise Invalid(f"FQDN {esc(fqdn)}: hostname én domein vereist (minimaal twee labels)")
    for label in labels:
        if not LABEL_RE.fullmatch(label):
            raise Invalid(f"FQDN {esc(fqdn)}: ongeldig label {esc(label)} (1-63 tekens, geen '-' aan begin of eind)")
        if label[2:4] == "--" and not label.startswith("xn--"):
            raise Invalid(f"FQDN {esc(fqdn)}: label {esc(label)} met '--' op positie 3-4 is gereserveerd")
    if labels[-1].isdigit():
        raise Invalid(f"FQDN {esc(fqdn)}: topniveaudomein mag niet numeriek zijn")
    if labels[0] == "localhost":
        raise Invalid("hostname 'localhost' is niet toegestaan")
    if labels[-1] in REJECTED_SUFFIXES:
        raise Invalid(f"FQDN {esc(fqdn)}: domein '.{labels[-1]}' is gereserveerd of niet bedoeld voor een vaste identiteit")
    return labels[0]


# --- /etc/hosts ---------------------------------------------------------------


def split_hosts_line(line):
    """(adres, namen) van een hosts-regel, of None voor commentaar/leeg."""
    content = line.split("#", 1)[0]
    tokens = content.split()
    if not tokens:
        return None
    return tokens[0], tokens[1:]


def parse_hosts(text, path):
    entries = []
    for number, line in enumerate(text.splitlines(), 1):
        if any(ord(ch) < 32 and ch != "\t" for ch in line):
            raise Unsafe(f"{esc(path)} regel {number}: stuurteken")
        parsed = split_hosts_line(line)
        if parsed is not None:
            addr, names = parsed
            try:
                ipaddress.ip_address(addr.split("%", 1)[0])
            except ValueError:
                raise Unsafe(f"{esc(path)} regel {number}: {esc(addr)} is geen IP-adres")
            if not names:
                raise Unsafe(f"{esc(path)} regel {number}: adres zonder naam")
        entries.append((number, line, parsed))
    return entries


def hosts_conflicts(entries, fqdn, short):
    """Regels buiten 127.0.1.1 die de gewenste namen gebruiken."""
    wanted = {fqdn, short}
    found = []
    for number, _line, parsed in entries:
        if parsed is None:
            continue
        addr, names = parsed
        if addr != MANAGED_ADDR and wanted.intersection(names):
            found.append(f"regel {number} ({esc(addr)})")
    return found


def render_hosts(root, fqdn):
    short = validate_fqdn(fqdn)
    path = path_of(root, "hosts")
    text = read_text(path)
    if text is None:
        raise Unsafe("/etc/hosts ontbreekt; Primous maakt het niet zelf aan (localhost-regels onbekend)")
    entries = parse_hosts(text, path)
    conflicts = hosts_conflicts(entries, fqdn, short)
    if conflicts:
        raise Unsafe(
            "/etc/hosts gebruikt de gewenste naam al voor een ander adres: "
            + ", ".join(conflicts)
            + "; los dit handmatig op (Primous verwijdert geen bestaande vermeldingen)"
        )
    managed = f"{MANAGED_ADDR}\t{fqdn} {short}"
    out = []
    inserted = False
    insert_after_loopback = None
    for number, line, parsed in entries:
        if line.strip() == MARKER:
            continue
        if parsed is not None and parsed[0] == MANAGED_ADDR:
            if not inserted:
                out += [MARKER, managed]
                inserted = True
            continue
        out.append(line)
        if parsed is not None and parsed[0] == "127.0.0.1":
            insert_after_loopback = len(out)
    if not inserted:
        position = insert_after_loopback if insert_after_loopback is not None else 0
        out[position:position] = [MARKER, managed]
    return "\n".join(out) + "\n"


def removed_names(root, fqdn):
    """Namen op 127.0.1.1 die bij het bijwerken verdwijnen (voor het plan)."""
    text = read_text(path_of(root, "hosts"))
    if text is None:
        return []
    short = fqdn.split(".", 1)[0]
    names = []
    for _number, _line, parsed in parse_hosts(text, path_of(root, "hosts")):
        if parsed is not None and parsed[0] == MANAGED_ADDR:
            names += [n for n in parsed[1] if n not in (fqdn, short) and n not in names]
    return names


def hosts_status(root, fqdn):
    short = validate_fqdn(fqdn)
    path = path_of(root, "hosts")
    text = read_text(path)
    if text is None:
        return False, "/etc/hosts ontbreekt"
    try:
        entries = parse_hosts(text, path)
    except Unsafe as exc:
        return False, str(exc)
    conflicts = hosts_conflicts(entries, fqdn, short)
    managed = [p for _n, _l, p in entries if p is not None and p[0] == MANAGED_ADDR]
    if conflicts:
        return False, "conflicterende vermelding: " + ", ".join(conflicts)
    if len(managed) != 1 or managed[0][1] != [fqdn, short]:
        return False, f"{MANAGED_ADDR} wijkt af van '{fqdn} {short}'"
    return True, f"{MANAGED_ADDR} {fqdn} {short}"


# --- controles ----------------------------------------------------------------


def item(items, ident, ok, detail, severity="critical", change=None):
    items.append({"id": ident, "ok": bool(ok), "severity": severity, "detail": detail, "change": change})


def parse_getent(line):
    parts = (line or "").split()
    return (parts[0], parts[1:]) if parts else (None, [])


def cloud_init_status(root):
    """True/None als cloud-init de hostname niet beheert; anders een waarschuwing."""
    if read_text(path_of(root, "cloud_cfg")) is None:
        return True, "geen cloud-init-configuratie"
    files = [path_of(root, "cloud_cfg")]
    directory = path_of(root, "cloud_cfg_d")
    if os.path.isdir(directory):
        files += sorted(os.path.join(directory, n) for n in os.listdir(directory) if n.endswith(".cfg"))
    preserve = False
    for name in files:
        text = read_text(name) or ""
        for line in text.splitlines():
            if re.fullmatch(r"\s*preserve_hostname\s*:\s*true\s*", line):
                preserve = True
    if preserve:
        return True, "cloud-init behoudt de hostname (preserve_hostname: true)"
    return False, "cloud-init kan hostname of /etc/hosts overschrijven (preserve_hostname ontbreekt)"


def cmd_check(args):
    fqdn = args.fqdn
    short = validate_fqdn(fqdn)
    root = args.root
    items = []

    text = read_text(path_of(root, "hostname"))
    current = (text or "").strip()
    item(items, "etc_hostname", current == short, f"/etc/hostname: {esc(current)}", change=None if current == short else "hostname")

    ok, detail = hosts_status(root, fqdn)
    item(items, "hosts_entry", ok, detail, change=None if ok else "hosts")

    if not args.static_only:
        kernel = args.kernel_hostname or ""
        item(items, "kernel_hostname", kernel == short, f"actieve hostname: {esc(kernel)}", change=None if kernel == short else "hostname")
        resolved = args.hostname_f or ""
        item(items, "hostname_f", resolved == fqdn, f"hostname -f: {esc(resolved)}")
        problems = []
        for label, line, name in (("FQDN", args.getent_fqdn, fqdn), ("hostname", args.getent_short, short)):
            addr, names = parse_getent(line)
            if addr != MANAGED_ADDR or not names or names[0] != fqdn:
                problems.append(f"{label} lost op naar {esc(addr)} {esc(' '.join(names))}")
        item(items, "local_resolution", not problems, "; ".join(problems) or f"lokaal opgelost naar {MANAGED_ADDR}")

    ok, detail = cloud_init_status(root)
    item(items, "cloud_init_preserves_hostname", ok, detail, severity="warning")

    changes = []
    for entry in items:
        if entry["change"] and not entry["ok"] and entry["change"] not in changes:
            changes.append(entry["change"])
    result = {
        "schema_version": 1,
        "module": "fqdn",
        "desired": {"fqdn": fqdn, "hostname": short},
        "changes": changes,
        "removed_names": removed_names(root, fqdn) if "hosts" in changes else [],
        "items": [{k: v for k, v in e.items() if k != "change"} for e in items],
        "ok": all(e["ok"] for e in items if e["severity"] == "critical"),
    }
    if args.format == "tsv":
        out = [f"ok\t{int(result['ok'])}"]
        out += [f"change\t{c}" for c in changes]
        out += [f"removed\t{n}" for n in result["removed_names"]]
        for e in result["items"]:
            detail = "".join(ch if 32 <= ord(ch) < 127 or ord(ch) > 159 else " " for ch in e["detail"])
            out.append("\t".join(["item", e["id"], str(int(e["ok"])), e["severity"], detail]))
        sys.stdout.write("\n".join(out) + "\n")
    else:
        json.dump(result, sys.stdout, ensure_ascii=True, sort_keys=True)
        sys.stdout.write("\n")
    return 0


def cmd_validate(args):
    validate_fqdn(args.fqdn)
    return 0


def cmd_render(args):
    if args.what == "hosts":
        sys.stdout.write(render_hosts(args.root, args.fqdn))
    else:
        sys.stdout.write(validate_fqdn(args.fqdn) + "\n")
    return 0


def cmd_verify(args):
    short = validate_fqdn(args.fqdn)
    text = read_text(args.file, missing_ok=False)
    if args.what == "hosts":
        # De kandidaat moet exact zijn wat render_hosts uit de huidige toestand maakt.
        ok = text == render_hosts(args.root, args.fqdn)
    else:
        ok = text == short + "\n"
    if not ok:
        print(f"fqdn: FOUT: kandidaat voor {args.what} voldoet niet", file=sys.stderr)
        return 1
    return 0


def cmd_paths(_args):
    for key in ("hostname", "hosts"):
        print("/" + PATHS[key])
    return 0


def build_parser():
    parser = argparse.ArgumentParser(prog="fqdn.py")
    sub = parser.add_subparsers(dest="command", required=True)

    val = sub.add_parser("validate")
    val.add_argument("--fqdn", required=True)
    val.set_defaults(func=cmd_validate)

    render = sub.add_parser("render")
    render.add_argument("--what", required=True, choices=("hosts", "hostname"))
    render.add_argument("--fqdn", required=True)
    render.add_argument("--root", default="/")
    render.set_defaults(func=cmd_render)

    verify = sub.add_parser("verify")
    verify.add_argument("--what", required=True, choices=("hosts", "hostname"))
    verify.add_argument("--fqdn", required=True)
    verify.add_argument("--root", default="/")
    verify.add_argument("file")
    verify.set_defaults(func=cmd_verify)

    check = sub.add_parser("check")
    check.add_argument("--fqdn", required=True)
    check.add_argument("--root", default="/")
    check.add_argument("--static-only", action="store_true")
    check.add_argument("--kernel-hostname", default="")
    check.add_argument("--hostname-f", default="")
    check.add_argument("--getent-fqdn", default="")
    check.add_argument("--getent-short", default="")
    check.add_argument("--format", choices=("json", "tsv"), default="json")
    check.set_defaults(func=cmd_check)

    paths = sub.add_parser("paths")
    paths.set_defaults(func=cmd_paths)
    return parser


def main(argv=None):
    parser = build_parser()
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return 2 if exc.code else 0
    root = getattr(args, "root", "/")
    if not os.path.isabs(root) or ".." in root.split(os.sep):
        print("fqdn: FOUT: --root moet een absoluut pad zonder '..' zijn", file=sys.stderr)
        return 2
    try:
        return args.func(args)
    except Invalid as exc:
        print(f"fqdn: FOUT: {exc}", file=sys.stderr)
        return 2
    except Unsafe as exc:
        print(f"fqdn: FOUT: {exc}", file=sys.stderr)
        return 3
    except OSError as exc:
        print(f"fqdn: FOUT: {esc(exc.strerror or exc)}", file=sys.stderr)
        return 3


if __name__ == "__main__":
    sys.exit(main())
