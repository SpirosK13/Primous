#!/usr/bin/env python3
"""Centrale en lokale bootstrapconfiguratie van Primous (issue #14, besluit B9).

Altijd uitvoeren met ``python3 -I``; alleen de standaardbibliotheek.

Bestanden:

    <PRIMOUS_ROOT>/policy/bootstrap.schema.json   schema (centraal, in Git)
    <PRIMOUS_ROOT>/policy/defaults.json           standaardwaarden en vergrendelde eisen
    /etc/primous/bootstrap.json                   lokale gewenste configuratie (root-only)

Subcommando's (zie ook docs/INTERFACES.md#configuratie-eigenaar-14):

    validate [--central | --stdin | --local PAD | PAD] [--allow-incomplete]
    effective [--stdin | --local PAD] [--allow-incomplete]
    get [--array] [--stdin | --local PAD] -- SLEUTEL
    summary [--stdin | --local PAD]
    set [--stdin | --local PAD | --new] [--unset SLEUTEL]... [SLEUTEL=WAARDE]...
    migrate [--stdin | --local PAD]
    decide --assume-yes 0|1 --interactive 0|1 [--input PAD] [--local PAD]

Configuratie is data, nooit code: er wordt niets uitgevoerd of geïnterpoleerd.
Uitvoer voor bash (``get``) is NUL-afgesloten. Iedere fout geeft een melding op
stderr en exitcode 2; er wordt dan niets op stdout geschreven.

Testcontext: alleen als PRIMOUS_TEST_ROOT naar een veilige testmap wijst en het
proces NIET als root draait, worden bestanden binnen die map gecontroleerd op
eigendom van de huidige gebruiker in plaats van root, en ligt het standaardpad
van de lokale configuratie onder die map. Zie docs/INTERFACES.md.
"""

import json
import os
import re
import stat
import sys
import unicodedata

# --- Vaste grenzen ---------------------------------------------------------------

MAX_CONFIG_BYTES = 64 * 1024
MAX_CONFIG_DEPTH = 8
MAX_SCHEMA_BYTES = 256 * 1024
MAX_SCHEMA_DEPTH = 32
MAX_STRING_LENGTH = 255
MAX_ARRAY_ITEMS = 64
MAX_INT_DIGITS = 18

SCHEMA_FORMAT = "primous-config-schema"
SCHEMA_FORMAT_VERSION = 1

EXIT_OK = 0
EXIT_INVALID = 2

PRODUCTION_LOCAL_PATH = "/etc/primous/bootstrap.json"

# Sleutelnamen die op een secret wijzen worden altijd geweigerd (B9: geen
# wachtwoorden, passphrases of tokens in configuratie).
SECRET_KEY_RE = re.compile(
    r"passw|passphrase|secret|token|credential|private[_-]?key|api[_-]?key"
    r"|luks[_-]?key|keyfile|key[_-]?file",
    re.IGNORECASE,
)

KEY_PATH_RE = re.compile(r"[a-z][a-z0-9_]{0,63}(\.[a-z][a-z0-9_]{0,63}){0,7}")
FQDN_LABEL_RE = re.compile(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?")

OVERRIDE_MODES = ("allowed", "locked", "not_below", "not_above", "subset", "none")
NODE_TYPES = ("object", "string", "integer", "boolean", "array")
COMMON_ATTRS = {"type", "description", "label", "owner", "provisional"}
LEAF_ATTRS = {"override", "nullable", "no_default", "const", "subset_of"}
TYPE_ATTRS = {
    "object": {"properties"},
    "string": {"pattern", "enum", "min_length", "max_length", "format"},
    "integer": {"minimum", "maximum", "enum"},
    "boolean": set(),
    "array": {"items", "min_items", "max_items", "unique_items"},
}
ITEM_ATTRS = {
    "string": {"type", "pattern", "enum", "min_length", "max_length", "format"},
    "integer": {"type", "minimum", "maximum", "enum"},
}
STRING_FORMATS = ("fqdn",)


class ConfigError(Exception):
    """Ongeldige configuratie, ongeldig gebruik of onveilige bestandstoestand."""


def q(value, limit=80):
    """Veilige weergave van onbetrouwbare tekst in meldingen (geen stuurtekens)."""
    text = json.dumps(str(value), ensure_ascii=True)
    if len(text) > limit:
        text = text[: limit - 4] + '..."'
    return text


# --- Testcontext en bestandscontrole ---------------------------------------------


class Trust:
    """Wie mag eigenaar zijn van lokale configuratie en waar stopt de mapcontrole."""

    def __init__(self):
        self.uid = 0
        self.test_root = None
        raw = os.environ.get("PRIMOUS_TEST_ROOT")
        if raw is None or raw == "":
            return
        if os.geteuid() == 0:
            raise ConfigError(
                "PRIMOUS_TEST_ROOT is gezet terwijl het proces als root draait; "
                "testhaken zijn bij rootuitvoering geweigerd"
            )
        if not os.path.isabs(raw) or ".." in raw.split("/"):
            raise ConfigError("PRIMOUS_TEST_ROOT moet een absoluut pad zonder '..' zijn")
        root = os.path.normpath(raw)
        try:
            st = os.lstat(root)
        except OSError as exc:
            raise ConfigError(f"PRIMOUS_TEST_ROOT is niet bruikbaar: {exc.strerror}") from None
        if not stat.S_ISDIR(st.st_mode):
            raise ConfigError("PRIMOUS_TEST_ROOT moet een map zijn (geen symlink)")
        if st.st_uid != os.geteuid() or st.st_mode & 0o022:
            raise ConfigError(
                "PRIMOUS_TEST_ROOT moet eigendom zijn van de huidige gebruiker en "
                "mag niet door groep of anderen schrijfbaar zijn"
            )
        self.uid = os.geteuid()
        self.test_root = root

    def default_local_path(self):
        if self.test_root is not None:
            return self.test_root + PRODUCTION_LOCAL_PATH
        return PRODUCTION_LOCAL_PATH

    def for_path(self, path):
        """(verwachte eigenaar, begin van de mapcontrole) voor dit pad."""
        if self.test_root is not None and (
            path == self.test_root or path.startswith(self.test_root + "/")
        ):
            return self.uid, self.test_root
        return 0, "/"


def _clean_abs_path(path):
    if not isinstance(path, str) or not path:
        raise ConfigError("leeg pad")
    if "\x00" in path:
        raise ConfigError("pad bevat een NUL-teken")
    if ".." in path.split("/"):
        raise ConfigError(f"pad mag geen '..' bevatten: {q(path)}")
    return os.path.normpath(os.path.abspath(path))


def _check_dir_chain(directory, owner_uid, start):
    """Iedere map van start tot en met directory: geen symlink, juiste eigenaar,
    niet schrijfbaar door groep of anderen. Ontbrekende mappen: False."""
    if start == "/":
        chain = ["/"]
        rel = directory.strip("/")
    else:
        chain = [start]
        rel = directory[len(start):].strip("/")
    current = chain[0]
    for part in [p for p in rel.split("/") if p]:
        current = os.path.join(current, part)
        chain.append(current)
    for entry in chain:
        try:
            st = os.lstat(entry)
        except FileNotFoundError:
            return False
        except OSError as exc:
            raise ConfigError(f"map {q(entry)} niet te controleren: {exc.strerror}") from None
        if stat.S_ISLNK(st.st_mode):
            raise ConfigError(f"map {q(entry)} is een symlink; geweigerd")
        if not stat.S_ISDIR(st.st_mode):
            raise ConfigError(f"{q(entry)} is geen map")
        if st.st_uid != owner_uid:
            raise ConfigError(
                f"map {q(entry)} heeft eigenaar uid {st.st_uid}; verwacht uid {owner_uid}"
            )
        if st.st_mode & 0o022:
            raise ConfigError(
                f"map {q(entry)} is schrijfbaar door groep of anderen "
                f"(modus {stat.S_IMODE(st.st_mode):04o}); geweigerd"
            )
    return True


def _read_fd(fd, limit, label):
    chunks = []
    total = 0
    while True:
        chunk = os.read(fd, 65536)
        if not chunk:
            break
        chunks.append(chunk)
        total += len(chunk)
        if total > limit:
            raise ConfigError(f"{label} is groter dan {limit} bytes; geweigerd")
    return b"".join(chunks)


def read_local_file(path, trust, missing_ok=False):
    """Leest een lokaal configuratiebestand met eigendom- en rechtencontrole.

    Geeft None terug als het bestand ontbreekt en missing_ok waar is."""
    path = _clean_abs_path(path)
    owner_uid, start = trust.for_path(path)
    directory = os.path.dirname(path)
    if not _check_dir_chain(directory, owner_uid, start):
        if missing_ok:
            return None
        raise ConfigError(f"configuratiebestand {q(path)} ontbreekt")
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | getattr(os, "O_CLOEXEC", 0)
    try:
        fd = os.open(path, flags)
    except FileNotFoundError:
        if missing_ok:
            return None
        raise ConfigError(f"configuratiebestand {q(path)} ontbreekt") from None
    except OSError as exc:
        if os.path.islink(path):
            raise ConfigError(f"configuratiebestand {q(path)} is een symlink; geweigerd") from None
        raise ConfigError(f"configuratiebestand {q(path)} niet te openen: {exc.strerror}") from None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ConfigError(f"{q(path)} is geen gewoon bestand; geweigerd")
        if st.st_uid != owner_uid:
            raise ConfigError(
                f"configuratiebestand {q(path)} heeft eigenaar uid {st.st_uid}; "
                f"verwacht uid {owner_uid} (root)"
            )
        if st.st_mode & 0o022:
            raise ConfigError(
                f"configuratiebestand {q(path)} is schrijfbaar door groep of anderen "
                f"(modus {stat.S_IMODE(st.st_mode):04o}); geweigerd"
            )
        if st.st_nlink != 1:
            raise ConfigError(f"configuratiebestand {q(path)} heeft meerdere harde links; geweigerd")
        if st.st_size > MAX_CONFIG_BYTES:
            raise ConfigError(f"configuratiebestand is groter dan {MAX_CONFIG_BYTES} bytes; geweigerd")
        return _read_fd(fd, MAX_CONFIG_BYTES, "configuratiebestand")
    finally:
        os.close(fd)


def read_central_file(path, limit):
    """Centraal beleid deelt de vertrouwensgrens van de code zelf (bootstrap.sh):
    geen eigenaarcontrole, wel geen symlink, gewoon bestand, niet wereldschrijfbaar."""
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | getattr(os, "O_CLOEXEC", 0)
    try:
        fd = os.open(path, flags)
    except OSError as exc:
        raise ConfigError(f"centraal bestand {q(path)} niet te openen: {exc.strerror}") from None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ConfigError(f"centraal bestand {q(path)} is geen gewoon bestand")
        if st.st_mode & 0o002:
            raise ConfigError(f"centraal bestand {q(path)} is wereldschrijfbaar; geweigerd")
        return _read_fd(fd, limit, "centraal bestand")
    finally:
        os.close(fd)


def read_stdin():
    return _read_fd(sys.stdin.fileno(), MAX_CONFIG_BYTES, "invoer op stdin")


# --- Strikte JSON ------------------------------------------------------------------


def _check_depth(text, max_depth):
    depth = 0
    in_string = False
    escaped = False
    for ch in text:
        if in_string:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
        elif ch == '"':
            in_string = True
        elif ch in "[{":
            depth += 1
            if depth > max_depth:
                raise ConfigError(f"JSON is dieper genest dan {max_depth} niveaus; geweigerd")
        elif ch in "]}":
            depth -= 1


def _reject_constant(name):
    raise ConfigError(f"niet-standaard JSON-waarde {name} is niet toegestaan")


def _reject_float(text):
    raise ConfigError(f"getal {q(text)} is geen geheel getal; drijvende komma is niet toegestaan")


def _parse_int(text):
    digits = text.lstrip("-")
    if len(digits) > MAX_INT_DIGITS:
        raise ConfigError("geheel getal heeft te veel cijfers; geweigerd")
    return int(text)


def _check_key(key):
    if SECRET_KEY_RE.search(key):
        raise ConfigError(
            f"sleutel {q(key)} lijkt een secret (wachtwoord, passphrase, token of sleutel); "
            "secrets horen nooit in configuratie (B9)"
        )


def _pairs_hook(pairs):
    result = {}
    for key, value in pairs:
        _check_key(key)
        if key in result:
            raise ConfigError(f"dubbele sleutel {q(key)}")
        result[key] = value
    return result


def parse_json(data, max_depth, label):
    if not isinstance(data, (bytes, bytearray)):
        raise ConfigError("interne fout: bytes verwacht")
    try:
        text = data.decode("utf-8", errors="strict")
    except UnicodeDecodeError:
        raise ConfigError(f"{label} is geen geldige UTF-8") from None
    if text.startswith("﻿"):
        raise ConfigError(f"{label} begint met een BOM; geweigerd")
    _check_depth(text, max_depth)
    try:
        value = json.loads(
            text,
            object_pairs_hook=_pairs_hook,
            parse_constant=_reject_constant,
            parse_float=_reject_float,
            parse_int=_parse_int,
        )
    except ConfigError:
        raise
    except RecursionError:
        raise ConfigError(f"{label} is te diep genest; geweigerd") from None
    except ValueError as exc:
        raise ConfigError(f"{label} is geen geldige JSON: {exc}") from None
    if not isinstance(value, dict):
        raise ConfigError(f"{label} moet een JSON-object zijn")
    return value


# --- Schema ------------------------------------------------------------------------


class Schema:
    def __init__(self, doc):
        if doc.get("format") != SCHEMA_FORMAT or doc.get("format_version") != SCHEMA_FORMAT_VERSION:
            raise ConfigError("schema heeft een onbekend formaat")
        unknown = set(doc) - {"format", "format_version", "schema_version", "description", "root"}
        if unknown:
            raise ConfigError(f"schema bevat onbekende sleutels: {q(sorted(unknown))}")
        version = doc.get("schema_version")
        if not _is_int(version) or version < 1:
            raise ConfigError("schema_version van het schema moet een positief geheel getal zijn")
        self.version = version
        self.root = doc.get("root")
        self._check_node(self.root, "", top=True)
        if self.root.get("type") != "object":
            raise ConfigError("schema-root moet een object zijn")
        if "schema_version" in self.root["properties"]:
            raise ConfigError("schema_version is gereserveerd en hoort niet in root.properties")
        for path, node in self.leaves():
            if node.get("override") == "subset":
                ref = self.node_at(node.get("subset_of", ""))
                if ref is None or ref.get("type") != "array" or ref.get("override") != "none":
                    raise ConfigError(
                        f"schema: subset_of van {path} moet verwijzen naar een centraal array-veld"
                    )

    def _check_node(self, node, path, top=False, item=False):
        where = path or "root"
        if not isinstance(node, dict):
            raise ConfigError(f"schema: knoop {where} moet een object zijn")
        ntype = node.get("type")
        if item:
            if ntype not in ITEM_ATTRS:
                raise ConfigError(f"schema: items van {where} moeten string of integer zijn")
            allowed = ITEM_ATTRS[ntype]
        else:
            if ntype not in NODE_TYPES:
                raise ConfigError(f"schema: onbekend type bij {where}")
            allowed = COMMON_ATTRS | TYPE_ATTRS[ntype]
            if ntype != "object":
                allowed |= LEAF_ATTRS
        extra = set(node) - allowed
        if extra:
            raise ConfigError(f"schema: onbekende attributen bij {where}: {q(sorted(extra))}")
        for attr in ("description", "label", "owner"):
            if attr in node and not isinstance(node[attr], str):
                raise ConfigError(f"schema: {attr} bij {where} moet tekst zijn")
        for attr in ("provisional", "nullable", "no_default", "unique_items"):
            if attr in node and not isinstance(node[attr], bool):
                raise ConfigError(f"schema: {attr} bij {where} moet een boolean zijn")
        for attr in ("min_length", "max_length", "minimum", "maximum", "min_items", "max_items"):
            if attr in node and not _is_int(node[attr]):
                raise ConfigError(f"schema: {attr} bij {where} moet een geheel getal zijn")
        if "pattern" in node:
            if not isinstance(node["pattern"], str):
                raise ConfigError(f"schema: pattern bij {where} moet tekst zijn")
            try:
                re.compile(node["pattern"])
            except re.error:
                raise ConfigError(f"schema: ongeldig pattern bij {where}") from None
        if "format" in node and node["format"] not in STRING_FORMATS:
            raise ConfigError(f"schema: onbekend format bij {where}")
        if "enum" in node:
            if not isinstance(node["enum"], list) or not node["enum"]:
                raise ConfigError(f"schema: enum bij {where} moet een niet-lege lijst zijn")
        if ntype == "object":
            props = node.get("properties")
            if not isinstance(props, dict) or not props:
                raise ConfigError(f"schema: object {where} mist properties")
            for name, child in props.items():
                if not re.fullmatch(r"[a-z][a-z0-9_]{0,63}", name):
                    raise ConfigError(f"schema: ongeldige veldnaam {q(name)} bij {where}")
                _check_key(name)
                self._check_node(child, f"{path}.{name}" if path else name)
            return
        if item:
            return
        if top:
            raise ConfigError("schema-root moet een object zijn")
        if node.get("override") not in OVERRIDE_MODES:
            raise ConfigError(f"schema: veld {where} mist een geldige override")
        if node["override"] == "subset" and ntype != "array":
            raise ConfigError(f"schema: override subset bij {where} vereist een array")
        if node["override"] in ("not_below", "not_above") and ntype != "integer":
            raise ConfigError(f"schema: override {node['override']} bij {where} vereist een integer")
        if (node["override"] == "subset") != ("subset_of" in node):
            raise ConfigError(f"schema: subset_of hoort precies bij override subset ({where})")
        if ntype == "array":
            self._check_node(node.get("items"), f"{where}[]", item=True)

    def node_at(self, path):
        node = self.root
        if not path:
            return None
        for part in path.split("."):
            if node.get("type") != "object" or part not in node["properties"]:
                return None
            node = node["properties"][part]
        return node

    def leaves(self, node=None, prefix=""):
        node = self.root if node is None else node
        for name, child in node["properties"].items():
            path = f"{prefix}.{name}" if prefix else name
            if child["type"] == "object":
                yield from self.leaves(child, path)
            else:
                yield path, child


def _is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _check_string_chars(value, path):
    for ch in value:
        if unicodedata.category(ch) in ("Cc", "Cf", "Cs", "Co", "Cn"):
            raise ConfigError(f"{path}: tekst bevat een stuur- of onzichtbaar teken; geweigerd")


def _valid_fqdn(value):
    if len(value) > 253 or value.endswith("."):
        return False
    labels = value.split(".")
    if len(labels) < 2:
        return False
    if any(not FQDN_LABEL_RE.fullmatch(label) for label in labels):
        return False
    return not labels[-1].isdigit()


def check_scalar(node, value, path):
    """Type, bereik en toegestane waarden van één waarde (geen null)."""
    ntype = node["type"]
    if ntype == "string":
        if not isinstance(value, str):
            raise ConfigError(f"{path}: tekst verwacht")
        _check_string_chars(value, path)
        max_len = min(node.get("max_length", MAX_STRING_LENGTH), MAX_STRING_LENGTH)
        if len(value) > max_len or len(value) < node.get("min_length", 0):
            raise ConfigError(f"{path}: lengte {len(value)} valt buiten het toegestane bereik")
        if "pattern" in node and not re.fullmatch(node["pattern"], value):
            raise ConfigError(f"{path}: waarde {q(value)} heeft geen toegestane vorm")
        if node.get("format") == "fqdn" and not _valid_fqdn(value):
            raise ConfigError(
                f"{path}: {q(value)} is geen geldige FQDN (kleine letters, cijfers en '-', "
                "minimaal twee labels, geen afsluitende punt)"
            )
    elif ntype == "integer":
        if not _is_int(value):
            raise ConfigError(f"{path}: geheel getal verwacht")
        if "minimum" in node and value < node["minimum"]:
            raise ConfigError(f"{path}: {value} is kleiner dan het minimum {node['minimum']}")
        if "maximum" in node and value > node["maximum"]:
            raise ConfigError(f"{path}: {value} is groter dan het maximum {node['maximum']}")
    elif ntype == "boolean":
        if not isinstance(value, bool):
            raise ConfigError(f"{path}: true of false verwacht")
    if "enum" in node and value not in node["enum"]:
        raise ConfigError(f"{path}: waarde {q(value)} is niet toegestaan")


def check_leaf(node, value, path):
    if value is None:
        if node.get("nullable"):
            return
        raise ConfigError(f"{path}: null is niet toegestaan")
    if node["type"] == "array":
        if not isinstance(value, list):
            raise ConfigError(f"{path}: lijst verwacht")
        max_items = min(node.get("max_items", MAX_ARRAY_ITEMS), MAX_ARRAY_ITEMS)
        if len(value) > max_items or len(value) < node.get("min_items", 0):
            raise ConfigError(f"{path}: aantal elementen ({len(value)}) valt buiten het toegestane bereik")
        for index, item in enumerate(value):
            check_scalar(node["items"], item, f"{path}[{index}]")
        if node.get("unique_items") and len(set(map(json.dumps, value))) != len(value):
            raise ConfigError(f"{path}: dubbele elementen zijn niet toegestaan")
    else:
        check_scalar(node, value, path)
    if "const" in node and value != node["const"]:
        raise ConfigError(
            f"{path}: centrale beveiligingseis vereist {json.dumps(node['const'])}; "
            "afzwakken is niet toegestaan"
        )


def check_tree(schema_node, data, prefix):
    """Structuur, types en waarden tegen het schema; ontbrekende velden worden
    elders beoordeeld (lokaal mag gedeeltelijk zijn)."""
    if not isinstance(data, dict):
        raise ConfigError(f"{prefix or 'configuratie'}: object verwacht")
    props = schema_node["properties"]
    for key in data:
        if key not in props:
            raise ConfigError(f"onbekende sleutel {q(f'{prefix}.{key}' if prefix else key)}")
    for name, child in props.items():
        path = f"{prefix}.{name}" if prefix else name
        if name not in data:
            continue
        if child["type"] == "object":
            check_tree(child, data[name], path)
        else:
            check_leaf(child, data[name], path)


def get_path(data, path):
    node = data
    for part in path.split("."):
        if not isinstance(node, dict) or part not in node:
            return False, None
        node = node[part]
    return True, node


def set_path(data, path, value):
    parts = path.split(".")
    node = data
    for part in parts[:-1]:
        node = node.setdefault(part, {})
    node[parts[-1]] = value


def del_path(data, path):
    parts = path.split(".")
    stack = [data]
    node = data
    for part in parts[:-1]:
        if part not in node:
            return
        node = node[part]
        stack.append(node)
    node.pop(parts[-1], None)
    for depth in range(len(parts) - 1, 0, -1):
        if not stack[depth]:
            stack[depth - 1].pop(parts[depth - 1], None)


# --- Beleid: centraal, lokaal, effectief ---------------------------------------------


class Policy:
    def __init__(self, policy_dir=None):
        if policy_dir is None:
            here = os.path.dirname(os.path.realpath(__file__))
            policy_dir = os.path.join(os.path.dirname(os.path.dirname(here)), "policy")
        self.dir = policy_dir
        schema_doc = parse_json(
            read_central_file(os.path.join(policy_dir, "bootstrap.schema.json"), MAX_SCHEMA_BYTES),
            MAX_SCHEMA_DEPTH,
            "schema",
        )
        self.schema = Schema(schema_doc)
        defaults = parse_json(
            read_central_file(os.path.join(policy_dir, "defaults.json"), MAX_CONFIG_BYTES),
            MAX_CONFIG_DEPTH,
            "centrale standaardwaarden",
        )
        self.defaults = self._check_defaults(defaults)

    @property
    def version(self):
        return self.schema.version

    def _check_defaults(self, defaults):
        if defaults.get("schema_version") != self.version:
            raise ConfigError("centrale standaardwaarden hebben een andere schemaversie dan het schema")
        body = {k: v for k, v in defaults.items() if k != "schema_version"}
        check_tree(self.schema.root, body, "")
        for path, node in self.schema.leaves():
            present, _ = get_path(body, path)
            if node.get("no_default"):
                if present:
                    raise ConfigError(f"centraal: {path} mag geen standaardwaarde hebben")
            elif not present:
                raise ConfigError(f"centraal: standaardwaarde ontbreekt voor {path}")
        check_semantics(body, "centraal")
        return body

    def check_local(self, local):
        """Valideert een lokale (gedeeltelijke) configuratie inclusief versie en
        afzwakkingsregels; geeft het lokale deel zonder schema_version terug."""
        if "schema_version" not in local:
            raise ConfigError("lokale configuratie mist schema_version")
        version = local["schema_version"]
        if not _is_int(version):
            raise ConfigError("schema_version moet een geheel getal zijn")
        if version != self.version:
            if version < self.version:
                raise ConfigError(
                    f"lokale configuratie heeft schemaversie {version}; huidige versie is "
                    f"{self.version}: migratie vereist (config.py migrate)"
                )
            raise ConfigError(
                f"lokale configuratie heeft schemaversie {version}, nieuwer dan deze Primous-"
                f"versie ({self.version}); geweigerd"
            )
        body = {k: v for k, v in local.items() if k != "schema_version"}
        check_tree(self.schema.root, body, "")
        for path, node in self.schema.leaves():
            present, value = get_path(body, path)
            if present:
                self._check_override(path, node, value)
        return body

    def _check_override(self, path, node, value):
        mode = node["override"]
        _, central = get_path(self.defaults, path)
        if mode == "allowed":
            return
        if mode == "none":
            raise ConfigError(f"{path} is centraal beheerd en mag niet lokaal worden ingesteld")
        if mode == "locked":
            if value != central:
                raise ConfigError(
                    f"{path}: lokale waarde verzwakt of wijzigt een vergrendelde centrale "
                    "beveiligingseis; geweigerd"
                )
            return
        if central is None:
            raise ConfigError(f"{path}: centrale waarde is nog niet vastgesteld; lokaal niet in te stellen")
        if mode == "not_below" and value < central:
            raise ConfigError(f"{path}: lokale waarde {value} is zwakker dan het centrale minimum {central}")
        if mode == "not_above" and value > central:
            raise ConfigError(f"{path}: lokale waarde {value} is zwakker dan het centrale maximum {central}")
        if mode == "subset":
            _, approved = get_path(self.defaults, node["subset_of"])
            for item in value:
                if item not in approved:
                    raise ConfigError(
                        f"{path}: {q(item)} is geen centraal goedgekeurde waarde ({node['subset_of']})"
                    )

    def effective(self, local_body, allow_incomplete=False):
        merged = json.loads(json.dumps(self.defaults))
        if local_body:
            for path, _node in self.schema.leaves():
                present, value = get_path(local_body, path)
                if present:
                    set_path(merged, path, value)
        check_tree(self.schema.root, merged, "")
        for path, node in self.schema.leaves():
            present, _ = get_path(merged, path)
            if not present:
                if node.get("no_default"):
                    if allow_incomplete:
                        continue
                    raise ConfigError(
                        f"{path} ontbreekt: verplicht bij de eerste uitvoering "
                        "(interactief opgeven of vooraf aangeleverde configuratie)"
                    )
                raise ConfigError(f"{path} ontbreekt in de effectieve configuratie")
        check_semantics(merged, "effectief")
        return self.ordered(merged)

    def ordered(self, data, node=None):
        """Volgorde van het schema, met schema_version vooraan op het hoogste niveau."""
        top = node is None
        node = self.schema.root if top else node
        out = {"schema_version": self.version} if top else {}
        for name, child in node["properties"].items():
            if name in data:
                if child["type"] == "object":
                    out[name] = self.ordered(data[name], child)
                else:
                    out[name] = data[name]
        return out


def check_semantics(data, where):
    """Regels over meerdere velden heen (vastgelegd in docs/INTERFACES.md)."""
    nts = data.get("nts", {})
    providers = nts.get("providers")
    per_provider = nts.get("sources_per_provider")
    minimum = nts.get("min_sources")
    if _is_int(per_provider) and _is_int(minimum) and isinstance(providers, list):
        if len(providers) * per_provider < minimum:
            raise ConfigError(
                f"{where}: nts.providers levert {len(providers) * per_provider} bronnen; "
                f"minimaal {minimum} vereist"
            )


# --- Migraties ---------------------------------------------------------------------

# MIGRATIONS[n] zet een lokale configuratie van schemaversie n om naar n + 1.
# Iedere migratie is een pure functie op een kopie (dict -> dict), zonder I/O,
# en krijgt een eigen test (tests/py/test_config.py). Schemaversie 1 is de
# eerste versie; er zijn nog geen productiemigraties.
MIGRATIONS = {}


def migrate_document(doc, target, migrations=None):
    migrations = MIGRATIONS if migrations is None else migrations
    version = doc.get("schema_version")
    if not _is_int(version) or version < 1:
        raise ConfigError("schema_version ontbreekt of is ongeldig; migratie onmogelijk")
    if version > target:
        raise ConfigError(
            f"schemaversie {version} is nieuwer dan deze Primous-versie ({target}); geweigerd"
        )
    doc = json.loads(json.dumps(doc))
    while version < target:
        step = migrations.get(version)
        if step is None:
            raise ConfigError(f"geen migratie beschikbaar van schemaversie {version} naar {version + 1}")
        doc = step(json.loads(json.dumps(doc)))
        if not isinstance(doc, dict) or doc.get("schema_version") != version + 1:
            raise ConfigError(f"migratie {version} -> {version + 1} leverde geen geldig resultaat")
        version += 1
    return doc


# --- Waarden voor set en weergave ----------------------------------------------------


def parse_cli_value(node, raw, path):
    ntype = node["type"]
    if ntype == "string":
        value = raw.lower() if node.get("format") == "fqdn" else raw
    elif ntype == "integer":
        if not re.fullmatch(r"-?[0-9]{1,18}", raw):
            raise ConfigError(f"{path}: geheel getal verwacht")
        value = int(raw)
    elif ntype == "boolean":
        if raw not in ("true", "false"):
            raise ConfigError(f"{path}: true of false verwacht")
        value = raw == "true"
    else:
        value = [item for item in raw.split(",")] if raw else []
        if node["items"]["type"] == "integer":
            value = [parse_cli_value(node["items"], item, path) for item in value]
    return value


def display(value):
    if value is None:
        return "(nog niet vastgesteld)"
    if isinstance(value, bool):
        return "ja" if value else "nee"
    if isinstance(value, list):
        return ", ".join(str(item) for item in value) if value else "(leeg)"
    return str(value)


# --- Invoer ophalen ----------------------------------------------------------------


def load_local(args, trust, policy, missing_ok=True):
    """Geeft (lokaal document of None, bron) terug."""
    if getattr(args, "stdin", False):
        return parse_json(read_stdin(), MAX_CONFIG_DEPTH, "invoer"), "stdin"
    if getattr(args, "new", False):
        return {"schema_version": policy.version}, "nieuw"
    explicit = getattr(args, "local", None)
    path = explicit or trust.default_local_path()
    data = read_local_file(path, trust, missing_ok=missing_ok and explicit is None)
    if data is None:
        return None, "geen"
    return parse_json(data, MAX_CONFIG_DEPTH, "lokale configuratie"), "bestand"


def dump(doc):
    return json.dumps(doc, indent=2, ensure_ascii=True) + "\n"


# --- Subcommando's -------------------------------------------------------------------


def cmd_validate(args, trust, policy):
    if args.central:
        sys.stdout.write(f"OK: centraal schema (versie {policy.version}) en standaardwaarden zijn geldig\n")
        return EXIT_OK
    if args.path and args.local:
        raise ConfigError("gebruik óf een pad óf --local")
    if args.path:
        args.local = args.path
    doc, _source = load_local(args, trust, policy, missing_ok=False)
    body = policy.check_local(doc)
    policy.effective(body, allow_incomplete=args.allow_incomplete)
    sys.stdout.write("OK: lokale configuratie is geldig\n")
    return EXIT_OK


def _effective_from_args(args, trust, policy, allow_incomplete):
    doc, _source = load_local(args, trust, policy)
    body = policy.check_local(doc) if doc is not None else {}
    return policy.effective(body, allow_incomplete=allow_incomplete), body


def cmd_effective(args, trust, policy):
    effective, _ = _effective_from_args(args, trust, policy, args.allow_incomplete)
    sys.stdout.write(dump(effective))
    return EXIT_OK


def cmd_get(args, trust, policy):
    key = args.key
    if key != "schema_version":
        if not KEY_PATH_RE.fullmatch(key) or policy.schema.node_at(key) is None:
            raise ConfigError(f"onbekende sleutel {q(key)}")
        node = policy.schema.node_at(key)
        if node["type"] == "object":
            raise ConfigError(f"{key} is een sectie; vraag een afzonderlijk veld op")
        if (node["type"] == "array") != args.array:
            raise ConfigError(
                f"{key}: gebruik {'--array' if node['type'] == 'array' else 'geen --array'} voor dit veld"
            )
    elif args.array:
        raise ConfigError("schema_version is geen lijst")
    effective, _ = _effective_from_args(args, trust, policy, allow_incomplete=True)
    present, value = get_path(effective, key)
    if not present:
        raise ConfigError(f"{key} is niet ingesteld (verplicht bij de eerste uitvoering)")
    if value is None:
        node = policy.schema.node_at(key)
        owner = node.get("owner", "eigenaar-issue")
        raise ConfigError(f"{key} is nog niet vastgesteld (voorlopig, eigenaar {owner}); fail closed")
    items = value if isinstance(value, list) else [value]
    out = bytearray()
    for item in items:
        if isinstance(item, bool):
            text = "true" if item else "false"
        else:
            text = str(item)
        if "\x00" in text:
            raise ConfigError("interne fout: NUL in waarde")
        out += text.encode("utf-8") + b"\x00"
    sys.stdout.buffer.write(bytes(out))
    return EXIT_OK


def cmd_summary(args, trust, policy):
    effective, body = _effective_from_args(args, trust, policy, allow_incomplete=True)
    lines = [f"Primous-configuratie (schemaversie {policy.version})"]
    rows = []
    for path, node in policy.schema.leaves():
        label = node.get("label", path)
        present, value = get_path(effective, path)
        local_present, _ = get_path(body, path)
        if not present:
            text = "(niet ingesteld: verplicht bij de eerste uitvoering)"
            source = "ontbreekt"
        else:
            text = display(value)
            if node["override"] in ("locked", "none"):
                source = "centraal, vergrendeld"
            elif local_present:
                source = "lokaal"
            else:
                source = "centrale standaard"
        rows.append((label, text, source))
    width = max(len(label) for label, _, _ in rows)
    for label, text, source in rows:
        lines.append(f"  {label.ljust(width)}  {text}  [{source}]")
    sys.stdout.write("\n".join(lines) + "\n")
    return EXIT_OK


def cmd_set(args, trust, policy):
    doc, source = load_local(args, trust, policy)
    if doc is None:
        doc = {"schema_version": policy.version}
    body = policy.check_local(doc)
    for key in args.unset or []:
        node = policy.schema.node_at(key) if KEY_PATH_RE.fullmatch(key) else None
        if node is None or node["type"] == "object":
            raise ConfigError(f"onbekende sleutel {q(key)}")
        del_path(body, key)
    for assignment in args.assignments:
        key, sep, raw = assignment.partition("=")
        if not sep:
            raise ConfigError(f"verwacht SLEUTEL=WAARDE, kreeg {q(assignment)}")
        node = policy.schema.node_at(key) if KEY_PATH_RE.fullmatch(key) else None
        if node is None or node["type"] == "object":
            raise ConfigError(f"onbekende sleutel {q(key)}")
        if node["override"] in ("locked", "none"):
            raise ConfigError(f"{key} is centraal vergrendeld en niet lokaal te wijzigen")
        value = parse_cli_value(node, raw, key)
        check_leaf(node, value, key)
        set_path(body, key, value)
    new_doc = dict(body)
    new_doc["schema_version"] = policy.version
    body = policy.check_local(new_doc)
    policy.effective(body)
    sys.stdout.write(dump(policy.ordered(body)))
    return EXIT_OK


def cmd_migrate(args, trust, policy):
    doc, _source = load_local(args, trust, policy, missing_ok=False)
    migrated = migrate_document(doc, policy.version)
    body = policy.check_local(migrated)
    policy.effective(body, allow_incomplete=True)
    sys.stdout.write(dump(policy.ordered(body)))
    return EXIT_OK


def decide(policy, trust, assume_yes, interactive, input_path=None, local_path=None):
    """Bepaalt hoe de configuratiefase verdergaat. Zie docs/INTERFACES.md."""
    path = local_path or trust.default_local_path()
    raw_local = read_local_file(path, trust, missing_ok=local_path is None)
    if input_path is not None:
        doc = parse_json(read_local_file(input_path, trust), MAX_CONFIG_DEPTH, "aangeleverde configuratie")
        body = policy.check_local(migrate_document(doc, policy.version))
        policy.effective(body)
        return "use_input"
    if raw_local is not None:
        doc = parse_json(raw_local, MAX_CONFIG_DEPTH, "lokale configuratie")
        migrated = migrate_document(doc, policy.version)
        body = policy.check_local(migrated)
        policy.effective(body)
        return "reuse" if migrated == doc else "reuse_migrated"
    if assume_yes:
        raise ConfigError(
            "geen opgeslagen configuratie en --yes: de FQDN is verplicht bij de eerste "
            "uitvoering; lever vooraf een geldige configuratie aan"
        )
    if interactive:
        return "ask"
    raise ConfigError("geen opgeslagen configuratie en geen terminal: FQDN kan niet worden gevraagd")


def cmd_decide(args, trust, policy):
    action = decide(
        policy,
        trust,
        args.assume_yes == "1",
        args.interactive == "1",
        input_path=args.input,
        local_path=args.local,
    )
    sys.stdout.write(action + "\n")
    return EXIT_OK


# --- Opdrachtregel -------------------------------------------------------------------


class _Parser:
    """Minimale, strikte argumentverwerking (argparse geeft bij fouten ook
    exitcode 2, maar we willen één meldingsvorm)."""

    SPEC = {
        "validate": {"flags": {"--central", "--stdin", "--allow-incomplete"}, "values": {"--local"}, "positional": "path"},
        "effective": {"flags": {"--stdin", "--allow-incomplete"}, "values": {"--local"}},
        "get": {"flags": {"--stdin", "--array"}, "values": {"--local"}, "positional": "key", "required_positional": True},
        "summary": {"flags": {"--stdin"}, "values": {"--local"}},
        "set": {"flags": {"--stdin", "--new"}, "values": {"--local"}, "multi": {"--unset"}, "rest": "assignments"},
        "migrate": {"flags": {"--stdin"}, "values": {"--local"}},
        "decide": {"flags": set(), "values": {"--assume-yes", "--interactive", "--input", "--local"}},
    }

    @classmethod
    def parse(cls, argv):
        if not argv:
            raise ConfigError("subcommando ontbreekt (validate, effective, get, summary, set, migrate, decide)")
        command, rest = argv[0], argv[1:]
        if command not in cls.SPEC:
            raise ConfigError(f"onbekend subcommando {q(command)}")
        spec = cls.SPEC[command]
        ns = _Namespace(command)
        for flag in spec["flags"]:
            setattr(ns, flag[2:].replace("-", "_"), False)
        for opt in spec["values"]:
            setattr(ns, opt[2:].replace("-", "_"), None)
        for opt in spec.get("multi", ()):
            setattr(ns, opt[2:].replace("-", "_"), [])
        positional = []
        index = 0
        only_positional = False
        while index < len(rest):
            token = rest[index]
            if not only_positional and token == "--":
                only_positional = True
            elif not only_positional and token.startswith("--"):
                name = token[2:].replace("-", "_")
                if token in spec["flags"]:
                    setattr(ns, name, True)
                elif token in spec["values"] or token in spec.get("multi", ()):
                    index += 1
                    if index >= len(rest):
                        raise ConfigError(f"{token} vereist een waarde")
                    if token in spec["values"]:
                        if getattr(ns, name) is not None:
                            raise ConfigError(f"{token} mag maar één keer voorkomen")
                        setattr(ns, name, rest[index])
                    else:
                        getattr(ns, name).append(rest[index])
                else:
                    raise ConfigError(f"onbekende optie {q(token)} voor {command}")
            else:
                positional.append(token)
            index += 1
        if "rest" in spec:
            setattr(ns, spec["rest"], positional)
        elif "positional" in spec:
            if len(positional) > 1:
                raise ConfigError("te veel argumenten")
            setattr(ns, spec["positional"], positional[0] if positional else None)
            if spec.get("required_positional") and not positional:
                raise ConfigError(f"{command} vereist een {spec['positional']}")
        elif positional:
            raise ConfigError("onverwachte argumenten")
        sources = [s for s in ("stdin", "new") if getattr(ns, s, False)]
        if getattr(ns, "local", None):
            sources.append("local")
        if len(sources) > 1:
            raise ConfigError("kies één invoerbron (--stdin, --local of --new)")
        if command == "decide":
            for opt in ("assume_yes", "interactive"):
                if getattr(ns, opt) not in ("0", "1"):
                    raise ConfigError(f"--{opt.replace('_', '-')} moet 0 of 1 zijn")
        return ns


class _Namespace:
    def __init__(self, command):
        self.command = command


COMMANDS = {
    "validate": cmd_validate,
    "effective": cmd_effective,
    "get": cmd_get,
    "summary": cmd_summary,
    "set": cmd_set,
    "migrate": cmd_migrate,
    "decide": cmd_decide,
}


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    try:
        args = _Parser.parse(argv)
        trust = Trust()
        policy = Policy()
        return COMMANDS[args.command](args, trust, policy)
    except ConfigError as exc:
        sys.stderr.write(f"config: FOUT: {exc}\n")
        return EXIT_INVALID
    except Exception as exc:  # noqa: BLE001 - fail closed bij iedere onverwachte fout
        sys.stderr.write(f"config: FOUT: interne fout ({type(exc).__name__}); configuratie geweigerd\n")
        return EXIT_INVALID


if __name__ == "__main__":
    sys.exit(main())
