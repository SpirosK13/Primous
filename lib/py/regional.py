#!/usr/bin/env python3
"""Regionale instellingen (issue #15): controle, weergave en verificatie.

Altijd uitvoeren met `python3 -I`; alleen de standaardbibliotheek. Dit programma
leest systeembestanden als data (nooit `source` of shell-evaluatie) en schrijft
zelf uitsluitend de symlink /etc/localtime (subcommando `set-localtime`); alle
andere bestanden schrijft de module via `atomic_write` van #10.

Gebruik (alle paden relatief aan --root, standaard /):

    regional.py check   DESIRED... [--root R] [--available-locales BESTAND]
    regional.py render  --what locale|keyboard|adjtime|environment|timezone DESIRED... [--root R]
    regional.py verify  --what ... DESIRED... [--root R] BESTAND
    regional.py set-localtime --timezone TZ [--root R]
    regional.py paths   [--root R]

DESIRED: --system L --regional L --timezone TZ --layout X --variant X --model X

Exitcodes: 0 gelukt (bij `check`: de JSON-uitvoer zegt of er afwijkingen zijn),
1 verificatie mislukt, 2 ongeldige invoer of gebruik, 3 bestaande toestand is
onveilig of onleesbaar (niets wijzigen).

Technische uitvoer is locale-onafhankelijk: vaste ASCII-sleutels, JSON met
`ensure_ascii`, en alle bestanden worden expliciet als UTF-8 gelezen.
"""

import argparse
import json
import os
import re
import stat
import sys

# Locale-categorieën volgens issue #15.
REGIONAL_CATEGORIES = (
    "LC_TIME",
    "LC_NUMERIC",
    "LC_MONETARY",
    "LC_PAPER",
    "LC_MEASUREMENT",
    "LC_ADDRESS",
    "LC_TELEPHONE",
    "LC_IDENTIFICATION",
    "LC_NAME",
)
SYSTEM_CATEGORIES = ("LANG", "LC_MESSAGES")

LOCALE_RE = re.compile(r"[a-z]{2,3}_[A-Z]{2}\.UTF-8")
TIMEZONE_RE = re.compile(r"[A-Za-z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+){0,2}")
XKB_NAME_RE = re.compile(r"[a-z][a-z0-9_]{0,31}")
XKB_VARIANT_RE = re.compile(r"[a-z0-9_]{0,32}")
# Waarden die uit /etc/default/keyboard worden overgenomen (XKBOPTIONS, BACKSPACE).
SAFE_VALUE_RE = re.compile(r"[A-Za-z0-9_:,.+-]{0,128}")
ASSIGN_RE = re.compile(r"\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)")

MAX_FILE = 64 * 1024
MANAGED_HEADER = "# Beheerd door Primous (issue #15); wijzig via /etc/primous/bootstrap.json."

PATHS = {
    "default_locale": "etc/default/locale",
    "environment": "etc/environment",
    "locale_conf": "etc/locale.conf",
    "keyboard": "etc/default/keyboard",
    "localtime": "etc/localtime",
    "timezone": "etc/timezone",
    "adjtime": "etc/adjtime",
    "crypttab": "etc/crypttab",
    "supported": "usr/share/i18n/SUPPORTED",
    "zoneinfo": "usr/share/zoneinfo",
    "xkb_rules": "usr/share/X11/xkb/rules/evdev.lst",
    "locale_gen": "etc/locale.gen",
    "locales_local": "var/lib/locales/supported.d/local",
    "locale_archive": "usr/lib/locale/locale-archive",
}


class Unsafe(Exception):
    """Bestaande toestand is onleesbaar of onveilig; niets wijzigen (exit 3)."""


class Invalid(Exception):
    """Ongeldige gewenste waarde of ongeldig gebruik (exit 2)."""


def esc(text):
    """Onbetrouwbare tekst veilig weergeven (geen stuurtekens)."""
    return json.dumps(str(text), ensure_ascii=True)


def path_of(root, key):
    return os.path.join(root, PATHS[key])


def read_text(path, missing_ok=True):
    """Leest een klein gewoon bestand als UTF-8; None als het ontbreekt."""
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
    except OSError as exc:
        raise Unsafe(f"{esc(path)} niet leesbaar: {exc.strerror}")
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        raise Unsafe(f"{esc(path)} is geen geldige UTF-8")


def parse_assignments(text, path):
    """KEY=VALUE-regels als data. Geeft (dict, lijst van (sleutel, waarde, regel))."""
    values = {}
    entries = []
    for number, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            entries.append((None, None, line))
            continue
        match = ASSIGN_RE.fullmatch(line)
        if not match:
            raise Unsafe(f"{esc(path)} regel {number}: geen KEY=VALUE")
        key, value = match.group(1), match.group(2).strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        if any(ch in value for ch in "\"'`$\\;&|<>(){}") or any(ord(ch) < 32 for ch in value):
            raise Unsafe(f"{esc(path)} regel {number}: waarde van {key} bevat shell-syntaxis")
        if key in values:
            raise Unsafe(f"{esc(path)} regel {number}: {key} komt dubbel voor")
        values[key] = value
        entries.append((key, value, line))
    return values, entries


def add_desired_args(parser):
    parser.add_argument("--system", required=True)
    parser.add_argument("--regional", required=True)
    parser.add_argument("--timezone", required=True)
    parser.add_argument("--layout", required=True)
    parser.add_argument("--variant", required=True)
    parser.add_argument("--model", required=True)


def supported_locales(root):
    text = read_text(path_of(root, "supported"), missing_ok=False)
    names = set()
    for line in text.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1] == "UTF-8":
            names.add(parts[0])
    return names


def xkb_catalog(root):
    """Modellen, indelingen en varianten (per indeling) uit evdev.lst."""
    text = read_text(path_of(root, "xkb_rules"), missing_ok=False)
    section = None
    models, layouts, variants = set(), set(), set()
    for line in text.splitlines():
        if line.startswith("! "):
            section = line[2:].strip()
            continue
        parts = line.split()
        if not parts:
            continue
        if section == "model":
            models.add(parts[0])
        elif section == "layout":
            layouts.add(parts[0])
        elif section == "variant" and len(parts) >= 2 and parts[1].endswith(":"):
            variants.add((parts[1][:-1], parts[0]))
    return models, layouts, variants


def zone_file(root, tz):
    return os.path.join(path_of(root, "zoneinfo"), tz)


def validate_desired(args):
    """Controleert de gewenste waarden syntactisch én tegen het doelsysteem."""
    for name in ("system", "regional"):
        value = getattr(args, name)
        if not LOCALE_RE.fullmatch(value):
            raise Invalid(f"locale {esc(value)} heeft geen toegestane vorm (UTF-8 verplicht)")
    if not TIMEZONE_RE.fullmatch(args.timezone) or ".." in args.timezone:
        raise Invalid(f"tijdzone {esc(args.timezone)} heeft geen toegestane vorm")
    if not XKB_NAME_RE.fullmatch(args.layout) or not XKB_NAME_RE.fullmatch(args.model):
        raise Invalid("toetsenbordindeling of -model heeft geen toegestane vorm")
    if not XKB_VARIANT_RE.fullmatch(args.variant):
        raise Invalid("toetsenbordvariant heeft geen toegestane vorm")

    root = args.root
    supported = supported_locales(root)
    for name in ("system", "regional"):
        value = getattr(args, name)
        if value not in supported:
            raise Invalid(f"locale {esc(value)} wordt door dit systeem niet ondersteund")

    zpath = zone_file(root, args.timezone)
    try:
        st = os.stat(zpath)
        with open(zpath, "rb") as handle:
            magic = handle.read(4)
    except OSError:
        raise Invalid(f"tijdzone {esc(args.timezone)} bestaat niet op dit systeem")
    if not stat.S_ISREG(st.st_mode) or magic != b"TZif":
        raise Invalid(f"tijdzone {esc(args.timezone)} is geen geldig zoneinfo-bestand")

    models, layouts, variants = xkb_catalog(root)
    if args.model not in models:
        raise Invalid(f"toetsenbordmodel {esc(args.model)} is onbekend")
    if args.layout not in layouts:
        raise Invalid(f"toetsenbordindeling {esc(args.layout)} is onbekend")
    if args.variant and (args.layout, args.variant) not in variants:
        raise Invalid(f"variant {esc(args.variant)} bestaat niet voor {esc(args.layout)}")


def normalize_locale(name):
    """en_US.UTF-8 en en_US.utf8 zijn dezelfde locale (glibc-normalisatie)."""
    if "." not in name:
        return name
    base, codeset = name.split(".", 1)
    modifier = ""
    if "@" in codeset:
        codeset, modifier = codeset.split("@", 1)
        modifier = "@" + modifier
    codeset = re.sub(r"[^a-z0-9]", "", codeset.lower())
    return f"{base}.{codeset}{modifier}"


# --- weergave -----------------------------------------------------------------


def desired_locale_values(args):
    values = {key: args.system for key in SYSTEM_CATEGORIES}
    values.update({key: args.regional for key in REGIONAL_CATEGORIES})
    return values


def render_locale(args):
    lines = [MANAGED_HEADER, "# Geen LC_ALL: lokale en persoonlijke instellingen blijven mogelijk."]
    for key, value in desired_locale_values(args).items():
        lines.append(f"{key}={value}")
    return "\n".join(lines) + "\n"


KEYBOARD_MANAGED = {"XKBMODEL": "model", "XKBLAYOUT": "layout", "XKBVARIANT": "variant"}


def render_keyboard(args):
    current = read_text(path_of(args.root, "keyboard"))
    kept = []
    if current is not None:
        values, entries = parse_assignments(current, path_of(args.root, "keyboard"))
        for key, value, _line in entries:
            if key is None or key in KEYBOARD_MANAGED:
                continue
            if not SAFE_VALUE_RE.fullmatch(value):
                raise Unsafe(f"/etc/default/keyboard: waarde van {key} kan niet veilig worden behouden")
            kept.append((key, value))
    lines = [MANAGED_HEADER]
    for key, attr in KEYBOARD_MANAGED.items():
        lines.append(f'{key}="{getattr(args, attr)}"')
    keys = [key for key, _ in kept]
    if "XKBOPTIONS" not in keys:
        kept.insert(0, ("XKBOPTIONS", ""))
    if "BACKSPACE" not in keys:
        kept.append(("BACKSPACE", "guess"))
    for key, value in kept:
        lines.append(f'{key}="{value}"')
    return "\n".join(lines) + "\n"


def parse_adjtime(text, path):
    lines = text.splitlines()
    if len(lines) < 3 or lines[2] not in ("UTC", "LOCAL"):
        raise Unsafe(f"{esc(path)} heeft geen geldig formaat (derde regel UTC of LOCAL)")
    return lines


def render_adjtime(args):
    path = path_of(args.root, "adjtime")
    text = read_text(path)
    if text is None:
        # Geen /etc/adjtime: systemd en hwclock gaan dan van UTC uit. Niets schrijven.
        raise Invalid("adjtime ontbreekt; RTC staat al in UTC-modus, niets te schrijven")
    lines = parse_adjtime(text, path)
    lines[2] = "UTC"
    return "\n".join(lines) + "\n"


def lc_all_lines(text):
    found = []
    for number, line in enumerate(text.splitlines(), 1):
        match = ASSIGN_RE.fullmatch(line)
        if match and match.group(1) == "LC_ALL":
            found.append(number)
    return found


def render_environment(args):
    path = path_of(args.root, "environment")
    text = read_text(path)
    if text is None:
        raise Invalid("environment ontbreekt; niets te schrijven")
    drop = set(lc_all_lines(text))
    kept = [line for number, line in enumerate(text.splitlines(), 1) if number not in drop]
    return "\n".join(kept) + ("\n" if kept else "")


def render_timezone(args):
    return args.timezone + "\n"


RENDERERS = {
    "locale": render_locale,
    "keyboard": render_keyboard,
    "adjtime": render_adjtime,
    "environment": render_environment,
    "timezone": render_timezone,
}


# --- controle -----------------------------------------------------------------


def item(items, ident, ok, detail, severity="critical", change=None):
    items.append({"id": ident, "ok": bool(ok), "severity": severity, "detail": detail, "change": change})


def check_locale_file(args, text, path, items):
    if text is None:
        item(items, "default_locale", False, "/etc/default/locale ontbreekt", change="locale")
        return
    try:
        values, _ = parse_assignments(text, path)
    except Unsafe as exc:
        item(items, "default_locale", False, str(exc), change="locale")
        return
    expected = desired_locale_values(args)
    wrong = sorted(k for k, v in expected.items() if values.get(k) != v)
    extra = sorted(k for k in values if k not in expected)
    if wrong or extra:
        detail = "afwijkend: " + ",".join(wrong + [f"{k}(onverwacht)" for k in extra])
        item(items, "default_locale", False, detail, change="locale")
    else:
        item(items, "default_locale", True, "LANG/LC_MESSAGES en regionale categorieën zoals gewenst")


def check_lc_all(root, items):
    problems = []
    changes = None
    for key, label in (("default_locale", "/etc/default/locale"), ("environment", "/etc/environment")):
        try:
            text = read_text(path_of(root, key))
        except Unsafe as exc:
            problems.append(str(exc))
            continue
        if text is not None and lc_all_lines(text):
            problems.append(f"LC_ALL in {label}")
            if key == "environment":
                changes = "environment"
    # /etc/locale.conf is op Ubuntu niet gangbaar; aanwezigheid met LC_ALL is een fout,
    # maar Primous wijzigt dit bestand niet (geen eigenaar; melden).
    try:
        text = read_text(path_of(root, "locale_conf"))
    except Unsafe as exc:
        text = None
        problems.append(str(exc))
    if text is not None and lc_all_lines(text):
        problems.append("LC_ALL in /etc/locale.conf (handmatig verwijderen)")
    item(items, "no_permanent_lc_all", not problems, "; ".join(problems) or "geen permanente LC_ALL", change=changes)


def check_locales_generated(args, available, items):
    if available is None:
        item(items, "locales_generated", False, "lijst met beschikbare locales ontbreekt")
        return
    have = {normalize_locale(name) for name in available}
    missing = [n for n in dict.fromkeys((args.system, args.regional)) if normalize_locale(n) not in have]
    item(
        items,
        "locales_generated",
        not missing,
        ("ontbrekend: " + ",".join(missing)) if missing else "benodigde locales gegenereerd",
        change="generate" if missing else None,
    )
    return missing


def localtime_target(root):
    path = path_of(root, "localtime")
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return None, "ontbreekt"
    if not stat.S_ISLNK(st.st_mode):
        return None, "geen symlink"
    target = os.readlink(path)
    prefix_abs = "/usr/share/zoneinfo/"
    prefix_rel = "../usr/share/zoneinfo/"
    for prefix in (prefix_abs, prefix_rel):
        if target.startswith(prefix):
            return target[len(prefix):], None
    return None, "wijst niet naar /usr/share/zoneinfo"


def check_timezone(args, items):
    current, problem = localtime_target(args.root)
    details = []
    ok = True
    if current != args.timezone:
        ok = False
        details.append(f"/etc/localtime: {problem or esc(current)}")
    tz_text = read_text(path_of(args.root, "timezone"))
    if tz_text is not None and tz_text.strip() != args.timezone:
        ok = False
        details.append("/etc/timezone wijkt af")
    item(items, "timezone", ok, "; ".join(details) or f"tijdzone {args.timezone} (zomertijd automatisch via IANA-zone)", change=None if ok else "timezone")


def check_rtc(root, items):
    path = path_of(root, "adjtime")
    text = read_text(path)
    if text is None:
        item(items, "rtc_utc", True, "geen /etc/adjtime: RTC in UTC-modus (standaard)")
        return
    lines = parse_adjtime(text, path)
    if lines[2] == "UTC":
        item(items, "rtc_utc", True, "RTC in UTC-modus")
    else:
        item(items, "rtc_utc", False, "RTC in LOCAL-modus", change="adjtime")


def check_keyboard(args, items):
    path = path_of(args.root, "keyboard")
    text = read_text(path)
    if text is None:
        item(items, "keyboard", False, "/etc/default/keyboard ontbreekt", change="keyboard")
        return
    try:
        values, _ = parse_assignments(text, path)
    except Unsafe as exc:
        item(items, "keyboard", False, str(exc), change="keyboard")
        return
    wrong = [k for k, attr in KEYBOARD_MANAGED.items() if values.get(k, "") != getattr(args, attr)]
    if wrong:
        item(items, "keyboard", False, "afwijkend: " + ",".join(wrong), change="keyboard")
    else:
        item(items, "keyboard", True, f"{args.layout}/{args.variant or '-'}/{args.model} (console en initramfs lezen dit bestand)")


def luks_present(root):
    """True als /etc/crypttab een actieve regel heeft; bij twijfel True (fail closed)."""
    try:
        text = read_text(path_of(root, "crypttab"))
    except Unsafe:
        return True
    if text is None:
        return False
    return any(line.strip() and not line.strip().startswith("#") for line in text.splitlines())


def cmd_check(args):
    validate_desired(args)
    available = None
    if args.available_locales == "-":
        text = sys.stdin.buffer.read(MAX_FILE + 1).decode("utf-8", errors="replace")
        available = [line.strip() for line in text.splitlines() if line.strip()]
    elif args.available_locales:
        text = read_text(args.available_locales, missing_ok=False)
        available = [line.strip() for line in text.splitlines() if line.strip()]
    items = []
    missing = check_locales_generated(args, available, items) or []
    check_locale_file(args, read_text(path_of(args.root, "default_locale")), path_of(args.root, "default_locale"), items)
    check_lc_all(args.root, items)
    check_timezone(args, items)
    check_rtc(args.root, items)
    check_keyboard(args, items)
    luks = luks_present(args.root)
    keyboard_change = any(i["id"] == "keyboard" and not i["ok"] for i in items)
    # Een gewijzigde indeling komt bij de eerstvolgende initramfs-update ook in de
    # initramfs (LUKS-invoer). Zonder geverifieerde invoer (#20, #25) niet wijzigen.
    blocked = luks and keyboard_change
    item(
        items,
        "luks_keyboard_safe",
        not blocked,
        "toetsenbordwijziging op een systeem met LUKS vereist geverifieerde invoer (#20, #25); niet_geïmplementeerd"
        if blocked
        else ("LUKS aanwezig, indeling ongewijzigd" if luks else "geen LUKS in /etc/crypttab"),
    )
    changes = [i["change"] for i in items if i["change"] and not i["ok"]]
    result = {
        "schema_version": 1,
        "module": "locale",
        "desired": {
            "system": args.system,
            "regional": args.regional,
            "timezone": args.timezone,
            "keyboard": {"layout": args.layout, "variant": args.variant, "model": args.model},
            "rtc_utc": True,
        },
        "luks_present": luks,
        "keyboard_blocked": blocked,
        "changes": changes,
        "missing_locales": missing,
        "items": [{k: v for k, v in i.items() if k != "change"} for i in items],
        "ok": all(i["ok"] for i in items),
    }
    if args.format == "tsv":
        write_tsv(result)
    else:
        json.dump(result, sys.stdout, ensure_ascii=True, sort_keys=True)
        sys.stdout.write("\n")
    return 0


def tsv_field(text):
    """Eén TSV-veld: geen tabs, regeleinden of andere stuurtekens."""
    return "".join(ch if 32 <= ord(ch) < 127 or ord(ch) > 159 else " " for ch in str(text))


def write_tsv(result):
    """Regelgebaseerde samenvatting voor bash (vaste ASCII-sleutels, locale-onafhankelijk).

    ok<TAB>0|1, blocked<TAB>0|1, change<TAB>NAAM, item<TAB>ID<TAB>0|1<TAB>ERNST<TAB>DETAIL
    """
    out = [f"ok\t{int(result['ok'])}", f"blocked\t{int(result['keyboard_blocked'])}"]
    out += [f"change\t{name}" for name in result["changes"]]
    out += [f"missing\t{name}" for name in result["missing_locales"]]
    for entry in result["items"]:
        out.append("item\t" + "\t".join(
            [entry["id"], str(int(entry["ok"])), entry["severity"], tsv_field(entry["detail"])]
        ))
    sys.stdout.write("\n".join(out) + "\n")


def cmd_render(args):
    validate_desired(args)
    sys.stdout.write(RENDERERS[args.what](args))
    return 0


def cmd_verify(args):
    """Controleert een kandidaatbestand (validatiecommando voor atomic_write)."""
    validate_desired(args)
    text = read_text(args.file, missing_ok=False)
    path = args.file
    if args.what == "locale":
        values, _ = parse_assignments(text, path)
        ok = values == desired_locale_values(args)
    elif args.what == "keyboard":
        values, _ = parse_assignments(text, path)
        ok = all(values.get(k, "") == getattr(args, a) for k, a in KEYBOARD_MANAGED.items())
    elif args.what == "adjtime":
        ok = parse_adjtime(text, path)[2] == "UTC"
    elif args.what == "environment":
        # Alleen LC_ALL-regels mogen verdwijnen; de rest blijft letterlijk gelijk.
        ok = not lc_all_lines(text) and text == render_environment(args)
    else:
        ok = text == args.timezone + "\n"
    if not ok:
        print(f"regional: FOUT: kandidaat voor {args.what} voldoet niet", file=sys.stderr)
        return 1
    return 0


def cmd_set_localtime(args):
    """Vervangt /etc/localtime atomair door een symlink naar de gewenste zone.

    Geen `timedatectl set-timezone`: bij een RTC in LOCAL-modus schrijft dat ook de
    hardwareklok (B5, eigenaar #18). De module registreert de back-up vóór deze stap.
    """
    if not TIMEZONE_RE.fullmatch(args.timezone) or ".." in args.timezone:
        raise Invalid("ongeldige tijdzone")
    if not os.path.isfile(zone_file(args.root, args.timezone)):
        raise Invalid(f"tijdzone {esc(args.timezone)} bestaat niet op dit systeem")
    link = path_of(args.root, "localtime")
    directory = os.path.dirname(link)
    st = os.lstat(directory)
    if stat.S_ISLNK(st.st_mode) or st.st_mode & 0o022:
        raise Unsafe(f"{esc(directory)} is een symlink of schrijfbaar voor groep/anderen")
    if os.path.lexists(link) and not os.path.islink(link) and not os.path.isfile(link):
        raise Unsafe("/etc/localtime is geen bestand of symlink")
    target = "/usr/share/zoneinfo/" + args.timezone
    tmp = os.path.join(directory, f".localtime.primous-tmp-{os.getpid()}")
    try:
        os.symlink(target, tmp)
        os.replace(tmp, link)
    finally:
        if os.path.lexists(tmp):
            os.unlink(tmp)
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)
    return 0


def cmd_paths(args):
    """Beheerde configuraties (registratie bij #10 en driftcontrole #12)."""
    for key in (
        "default_locale",
        "environment",
        "keyboard",
        "localtime",
        "timezone",
        "adjtime",
        "locale_gen",
        "locales_local",
        "locale_archive",
    ):
        print("/" + PATHS[key])
    return 0


def build_parser():
    parser = argparse.ArgumentParser(prog="regional.py", add_help=True)
    sub = parser.add_subparsers(dest="command", required=True)

    check = sub.add_parser("check")
    add_desired_args(check)
    check.add_argument("--root", default="/")
    check.add_argument("--available-locales")
    check.add_argument("--format", choices=("json", "tsv"), default="json")
    check.set_defaults(func=cmd_check)

    render = sub.add_parser("render")
    add_desired_args(render)
    render.add_argument("--root", default="/")
    render.add_argument("--what", required=True, choices=sorted(RENDERERS))
    render.set_defaults(func=cmd_render)

    verify = sub.add_parser("verify")
    add_desired_args(verify)
    verify.add_argument("--root", default="/")
    verify.add_argument("--what", required=True, choices=sorted(RENDERERS))
    verify.add_argument("file")
    verify.set_defaults(func=cmd_verify)

    setlt = sub.add_parser("set-localtime")
    setlt.add_argument("--root", default="/")
    setlt.add_argument("--timezone", required=True)
    setlt.set_defaults(func=cmd_set_localtime)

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
        print("regional: FOUT: --root moet een absoluut pad zonder '..' zijn", file=sys.stderr)
        return 2
    try:
        return args.func(args)
    except Invalid as exc:
        print(f"regional: FOUT: {exc}", file=sys.stderr)
        return 2
    except Unsafe as exc:
        print(f"regional: FOUT: {exc}", file=sys.stderr)
        return 3
    except OSError as exc:
        print(f"regional: FOUT: {esc(exc.strerror or exc)}", file=sys.stderr)
        return 3


if __name__ == "__main__":
    sys.exit(main())
