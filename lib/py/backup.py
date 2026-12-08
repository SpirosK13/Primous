#!/usr/bin/env python3
"""backup.py — configuratieback-ups, atomair schrijven en herstel voor Primous (#10).

Uitvoeren met ``python3 -I``; alleen de standaardbibliotheek. Dit programma is zowel
de motor achter ``lib/backup.sh`` als de offline herstel-CLI:

    sudo python3 -I lib/py/backup.py list
    sudo python3 -I lib/py/backup.py show RUN-ID
    sudo python3 -I lib/py/backup.py restore --run-id RUN-ID (--module ID | --all)
    sudo python3 -I lib/py/backup.py status --run-id RUN-ID
    sudo python3 -I lib/py/backup.py prune [--keep N]

Opslag: /var/lib/primous/backups/<run-id>/ (map 0700, bestanden 0600, eigenaar de
uitvoerende gebruiker, in de praktijk root). Alleen PRIMOUS_TEST_ROOT verplaatst de
opslag (tests). Zie docs/INTERFACES.md, sectie "Back-up, atomair schrijven en herstel".

Met ``--machine`` zijn meldingen regels ``INFO|WARN|ERROR<TAB>tekst`` en gegevens regels
``DATA<TAB>waarde`` op stdout (voor lib/backup.sh); anders gaan meldingen naar stderr.
"""

import argparse
import datetime
import errno
import fcntl
import grp
import hashlib
import json
import os
import pwd
import re
import secrets
import shutil
import stat
import subprocess
import sys

SCHEMA_VERSION = 1
# Configuratiebestanden zijn klein; grotere bestanden horen niet in deze opslag.
MAX_FILE_SIZE = 16 * 1024 * 1024
# Voorlopig bewaarbeleid (M4): de back-ups van de laatste 10 uitvoeringen.
DEFAULT_KEEP = 10
RUN_ID_RE = re.compile(r"^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$")
MODULE_RE = re.compile(r"^[a-z0-9_]{1,64}$")
TMP_RE = re.compile(r"^\..+\.primous-tmp-[0-9a-f]{12}$")
OWNER_PART = r"([A-Za-z_][A-Za-z0-9_.-]{0,31}|[0-9]{1,10})"
OWNER_RE = re.compile(rf"^{OWNER_PART}:{OWNER_PART}$")
MODE_RE = re.compile(r"^0?[0-7]{3}$")

MACHINE = False


class BackupError(Exception):
    """Fout die met een duidelijke melding en niet-nul eindigt."""


# --- meldingen ------------------------------------------------------------------


def clean(text):
    """Maakt tekst veilig voor één logregel (geen stuurtekens)."""
    return "".join(c if c.isprintable() else "?" for c in str(text))


def emit(level, message):
    message = clean(message)
    if MACHINE:
        print(f"{level}\t{message}", flush=True)
    else:
        label = {"INFO": "", "WARN": "Waarschuwing: ", "ERROR": "Fout: "}[level]
        print(f"{label}{message}", file=sys.stderr, flush=True)


def data(value):
    if MACHINE:
        print(f"DATA\t{clean(value)}", flush=True)
    else:
        print(value, flush=True)


def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# --- opslaglocatie en beveiligde mappen -------------------------------------------


def state_dir():
    test_root = os.environ.get("PRIMOUS_TEST_ROOT", "")
    if test_root:
        if not os.path.isabs(test_root):
            raise BackupError("PRIMOUS_TEST_ROOT moet een absoluut pad zijn")
        return os.path.join(test_root, "var/lib/primous")
    return "/var/lib/primous"


def backups_dir():
    return os.path.join(state_dir(), "backups")


def check_private_dir(path, create, mask=0o077):
    """Map moet bestaan (of wordt 0700 gemaakt), geen symlink zijn, van de huidige
    gebruiker zijn en geen rechten hebben buiten ``mask``."""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        if not create:
            raise BackupError(f"map bestaat niet: {path}") from None
        os.makedirs(os.path.dirname(path), exist_ok=True)
        os.mkdir(path, 0o700)
        os.chmod(path, 0o700)
        st = os.lstat(path)
    if not stat.S_ISDIR(st.st_mode):
        raise BackupError(f"geen map (of een symlink): {path}")
    if st.st_uid != os.geteuid():
        raise BackupError(f"map heeft een onverwachte eigenaar (uid {st.st_uid}): {path}")
    if stat.S_IMODE(st.st_mode) & mask:
        raise BackupError(f"map heeft onveilige rechten ({stat.S_IMODE(st.st_mode):04o}): {path}")


def check_run_id(run_id):
    if not run_id or not RUN_ID_RE.match(run_id):
        raise BackupError(f"ongeldig of ontbrekend run-ID: {run_id!r}")
    return run_id


def resolve_run_dir(args, create=False):
    """Bepaalt en controleert de back-upmap van één uitvoering."""
    if getattr(args, "run_dir", None):
        run_dir = args.run_dir
        if not os.path.isabs(run_dir) or os.path.normpath(run_dir) != run_dir:
            raise BackupError("--run-dir moet een genormaliseerd absoluut pad zijn")
        check_run_id(os.path.basename(run_dir))
        base = os.path.dirname(run_dir)
    else:
        run_id = getattr(args, "run_id", None) or os.environ.get("PRIMOUS_RUN_ID", "")
        base = backups_dir()
        run_dir = os.path.join(base, check_run_id(run_id))
    check_private_dir(os.path.dirname(base), create, mask=0o022)
    check_private_dir(base, create)
    check_private_dir(run_dir, create)
    return run_dir


class Lock:
    """Exclusieve lock op de back-upopslag (alle uitvoeringen), via flock."""

    def __init__(self, base):
        self.path = os.path.join(base, ".lock")
        self.fd = None

    def __enter__(self):
        self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        fcntl.flock(self.fd, fcntl.LOCK_EX)
        return self

    def __exit__(self, *exc):
        os.close(self.fd)


# --- bestanden in de opslag -------------------------------------------------------


def fsync_dir(path_or_fd):
    if isinstance(path_or_fd, int):
        os.fsync(path_or_fd)
        return
    fd = os.open(path_or_fd, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write_private(path, content, replace=False):
    """Schrijft ``content`` (bytes) als 0600-bestand; bij ``replace`` atomair."""
    target = path
    if replace:
        path = f"{path}.tmp"
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        os.fchmod(fd, 0o600)
        view = memoryview(content)
        while view:
            view = view[os.write(fd, view) :]
        os.fsync(fd)
    finally:
        os.close(fd)
    if replace:
        os.rename(path, target)
    fsync_dir(os.path.dirname(target))


def read_private(path, limit=MAX_FILE_SIZE * 4):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid():
            raise BackupError(f"onveilig bestand in de back-upopslag: {path}")
        if stat.S_IMODE(st.st_mode) & 0o077:
            raise BackupError(f"bestand in de back-upopslag is niet 0600: {path}")
        chunks, size = [], 0
        while True:
            chunk = os.read(fd, 1 << 16)
            if not chunk:
                break
            size += len(chunk)
            if size > limit:
                raise BackupError(f"bestand te groot: {path}")
            chunks.append(chunk)
        return b"".join(chunks)
    finally:
        os.close(fd)


def load_json(path, default=None):
    try:
        raw = read_private(path)
    except FileNotFoundError:
        if default is not None:
            return default
        raise BackupError(f"ontbreekt: {path}") from None
    try:
        value = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as e:
        raise BackupError(f"ongeldige JSON in {path}: {e}") from None
    if not isinstance(value, dict) or value.get("schema_version") != SCHEMA_VERSION:
        raise BackupError(f"onbekend formaat in {path}")
    return value


def save_json(path, value):
    write_private(path, (json.dumps(value, indent=2, sort_keys=True) + "\n").encode(), True)


def load_manifest(run_dir):
    manifest = load_json(os.path.join(run_dir, "manifest.json"))
    if manifest.get("run_id") != os.path.basename(run_dir):
        raise BackupError("manifest hoort niet bij deze back-upmap")
    if not isinstance(manifest.get("entries"), list):
        raise BackupError("manifest zonder registraties")
    return manifest


def new_manifest(run_dir, base):
    seq_path = os.path.join(base, ".sequence")
    try:
        seq = int(read_private(seq_path, 64).decode().strip() or "0") + 1
    except FileNotFoundError:
        seq = 1
    except ValueError:
        raise BackupError(f"ongeldige teller: {seq_path}") from None
    write_private(seq_path, f"{seq}\n".encode(), True)
    return {
        "schema_version": SCHEMA_VERSION,
        "run_id": os.path.basename(run_dir),
        "sequence": seq,
        "created_at": now(),
        "entries": [],
    }


def manifest_or_new(run_dir):
    if os.path.lexists(os.path.join(run_dir, "manifest.json")):
        return load_manifest(run_dir)
    return new_manifest(run_dir, os.path.dirname(run_dir))


def rollback_state(run_dir):
    return load_json(os.path.join(run_dir, "rollback.json"), default={})


def refuse_after_timer_restore(run_dir):
    if rollback_state(run_dir).get("fired_at"):
        raise BackupError(
            "het tijdgestuurde herstel is al uitgevoerd; deze uitvoering mag niets meer wijzigen"
        )


# --- doelpaden ---------------------------------------------------------------------


def check_target_path(path):
    if (
        not os.path.isabs(path)
        or os.path.normpath(path) != path
        or path.startswith("//")
        or path == "/"
        or any(ord(c) < 32 or ord(c) == 127 for c in path)
    ):
        raise BackupError(f"ongeldig pad (absoluut, genormaliseerd, zonder stuurtekens): {path!r}")
    if len(os.path.basename(path)) > 200:
        raise BackupError(f"bestandsnaam te lang: {path}")
    return path


def open_parent(path):
    """Opent de bovenliggende map; die moet van root of de huidige gebruiker zijn en
    niet schrijfbaar voor groep of anderen (geen race met andere gebruikers)."""
    parent = os.path.dirname(path)
    try:
        fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    except FileNotFoundError:
        raise BackupError(f"map bestaat niet: {parent}") from None
    except NotADirectoryError:
        raise BackupError(f"geen map: {parent}") from None
    st = os.fstat(fd)
    if st.st_uid not in (0, os.geteuid()) or stat.S_IMODE(st.st_mode) & 0o022:
        os.close(fd)
        raise BackupError(
            f"onveilige map (eigenaar uid {st.st_uid}, rechten {stat.S_IMODE(st.st_mode):04o}): {parent}"
        )
    return fd


def lstat_at(dir_fd, name):
    try:
        return os.lstat(name, dir_fd=dir_fd)
    except FileNotFoundError:
        return None


def read_regular_at(dir_fd, name, expected):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=dir_fd)
    try:
        st = os.fstat(fd)
        if (st.st_dev, st.st_ino) != (expected.st_dev, expected.st_ino) or not stat.S_ISREG(
            st.st_mode
        ):
            raise BackupError("bestand veranderde tijdens het lezen")
        if st.st_size > MAX_FILE_SIZE:
            raise BackupError(f"bestand groter dan {MAX_FILE_SIZE} bytes")
        chunks = []
        while True:
            chunk = os.read(fd, 1 << 16)
            if not chunk:
                break
            chunks.append(chunk)
        content = b"".join(chunks)
        if len(content) > MAX_FILE_SIZE:
            raise BackupError(f"bestand groter dan {MAX_FILE_SIZE} bytes")
        return content
    finally:
        os.close(fd)


def missing_ancestors(path):
    missing, cur = [], os.path.dirname(path)
    while cur != "/" and not os.path.lexists(cur):
        missing.append(cur)
        cur = os.path.dirname(cur)
    return missing


# --- registreren ---------------------------------------------------------------------


def snapshot_file(path, run_dir, entry_id):
    """Legt de huidige toestand van ``path`` vast (inhoud, metadata of afwezigheid)."""
    entry = {"kind": "file", "path": path}
    if missing_ancestors(path):
        entry.update(state="absent", missing_parents=missing_ancestors(path))
        return entry
    pfd = open_parent(path)
    try:
        name = os.path.basename(path)
        st = lstat_at(pfd, name)
        if st is None:
            entry.update(state="absent", missing_parents=[])
            return entry
        meta = {
            "mode": f"{stat.S_IMODE(st.st_mode):04o}",
            "uid": st.st_uid,
            "gid": st.st_gid,
            "atime_ns": st.st_atime_ns,
            "mtime_ns": st.st_mtime_ns,
        }
        if stat.S_ISLNK(st.st_mode):
            entry.update(state="symlink", link_target=os.readlink(name, dir_fd=pfd), **meta)
            return entry
        if not stat.S_ISREG(st.st_mode):
            raise BackupError(f"alleen gewone bestanden en symlinks worden ondersteund: {path}")
        content = read_regular_at(pfd, name, st)
        try:
            xattrs = sorted(os.listxattr(path, follow_symlinks=False))
        except OSError:
            xattrs = []
    finally:
        os.close(pfd)
    blob = f"blobs/{entry_id:06d}"
    write_private(os.path.join(run_dir, blob), content)
    entry.update(
        state="file",
        size=len(content),
        sha256=hashlib.sha256(content).hexdigest(),
        blob=blob,
        **meta,
    )
    if xattrs:
        entry["xattrs_not_preserved"] = xattrs
        emit(
            "WARN",
            f"uitgebreide attributen (ACL/xattr) worden niet hersteld: {path}: {', '.join(xattrs)}",
        )
    return entry


def nft_run(*args, input_text=None):
    try:
        return subprocess.run(
            ["nft", *args],
            input=input_text,
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
    except FileNotFoundError:
        raise BackupError("nft is niet gevonden") from None
    except subprocess.TimeoutExpired:
        raise BackupError(f"nft {' '.join(args)} reageerde niet binnen 60 seconden") from None


def snapshot_nft(run_dir, entry_id):
    res = nft_run("list", "ruleset")
    if res.returncode != 0:
        raise BackupError(
            f"de actieve nftables-ruleset kon niet worden gelezen: {res.stderr.strip()}"
        )
    content = res.stdout.encode()
    blob = f"blobs/{entry_id:06d}"
    write_private(os.path.join(run_dir, blob), content)
    return {
        "kind": "nft",
        "path": "nftables:ruleset",
        "state": "ruleset",
        "size": len(content),
        "sha256": hashlib.sha256(content).hexdigest(),
        "blob": blob,
    }


def register(args, kind):
    module = check_module(args.module)
    paths = [check_target_path(p) for p in args.paths] if kind == "file" else ["nftables:ruleset"]
    run_dir = resolve_run_dir(args, create=True)
    check_private_dir(os.path.join(run_dir, "blobs"), create=True)
    with Lock(os.path.dirname(run_dir)):
        refuse_after_timer_restore(run_dir)
        manifest = manifest_or_new(run_dir)
        entries = manifest["entries"]
        for path in paths:
            if any(e["module"] == module and e["path"] == path for e in entries):
                emit(
                    "INFO",
                    f"back-up bestaat al voor {module}: {path} (eerste toestand blijft bewaard)",
                )
                continue
            entry_id = max((e["id"] for e in entries), default=0) + 1
            if kind == "file":
                entry = snapshot_file(path, run_dir, entry_id)
            else:
                entry = snapshot_nft(run_dir, entry_id)
            earlier = any(e["path"] == path for e in entries)
            entry.update(
                id=entry_id,
                module=module,
                point="intermediate" if earlier else "original",
                registered_at=now(),
            )
            entries.append(entry)
            save_json(os.path.join(run_dir, "manifest.json"), manifest)
            what = {
                "file": "bestand",
                "symlink": "symlink",
                "absent": "afwezigheid",
                "ruleset": "actieve ruleset",
            }[entry["state"]]
            emit("INFO", f"back-up ({what}, {entry['point']}) voor {module}: {path}")
    return 0


def check_module(module):
    if not module or not MODULE_RE.match(module):
        raise BackupError(f"ongeldige module-ID: {module!r}")
    return module


# --- atomair schrijven ---------------------------------------------------------------


def parse_owner(owner):
    m = OWNER_RE.match(owner or "")
    if not m:
        raise BackupError(f"ongeldige eigenaar (verwacht GEBRUIKER:GROEP): {owner!r}")
    user, group = m.groups()
    try:
        uid = int(user) if user.isdigit() else pwd.getpwnam(user).pw_uid
        gid = int(group) if group.isdigit() else grp.getgrnam(group).gr_gid
    except KeyError:
        raise BackupError(f"onbekende gebruiker of groep: {owner}") from None
    return uid, gid


def parse_mode(mode):
    if not MODE_RE.match(mode or ""):
        raise BackupError(f"ongeldige modus (verwacht bijv. 0644, maximaal 0777): {mode!r}")
    return int(mode, 8)


def check_replaceable(pfd, name, path):
    st = lstat_at(pfd, name)
    if st is not None and not stat.S_ISREG(st.st_mode):
        kind = "een symlink" if stat.S_ISLNK(st.st_mode) else "geen gewoon bestand"
        raise BackupError(f"doel is {kind}; geweigerd: {path}")


def registered_in_run(path):
    """atomic_write vereist een back-upregistratie van het pad in deze uitvoering."""
    ns = argparse.Namespace(run_dir=None, run_id=None)
    try:
        run_dir = resolve_run_dir(ns)
        manifest = load_manifest(run_dir)
    except BackupError as e:
        raise BackupError(
            f"geen back-up geregistreerd voor {path} ({e}); roep eerst backup_register aan"
        ) from None
    if not any(e["kind"] == "file" and e["path"] == path for e in manifest["entries"]):
        raise BackupError(f"geen back-up geregistreerd voor {path}; roep eerst backup_register aan")
    return run_dir


def tmp_create(args):
    path = check_target_path(args.path)
    mode = parse_mode(args.mode)
    uid, gid = parse_owner(args.owner)
    registered_in_run(path)
    content = sys.stdin.buffer.read(MAX_FILE_SIZE + 1)
    if len(content) > MAX_FILE_SIZE:
        raise BackupError(f"inhoud groter dan {MAX_FILE_SIZE} bytes")
    pfd = open_parent(path)
    try:
        name = os.path.basename(path)
        check_replaceable(pfd, name, path)
        tmp_name = f".{name}.primous-tmp-{secrets.token_hex(6)}"
        fd = os.open(
            tmp_name,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
            0o600,
            dir_fd=pfd,
        )
        try:
            view = memoryview(content)
            while view:
                view = view[os.write(fd, view) :]
            if (uid, gid) != (os.geteuid(), os.getegid()):
                os.fchown(fd, uid, gid)
            os.fchmod(fd, mode)
            os.fsync(fd)
        except BaseException:
            os.unlink(tmp_name, dir_fd=pfd)
            raise
        finally:
            os.close(fd)
    finally:
        os.close(pfd)
    data(os.path.join(os.path.dirname(path), tmp_name))
    return 0


def check_tmp_for(tmp, path):
    check_target_path(path)
    check_target_path(tmp)
    name = os.path.basename(path)
    tmp_name = os.path.basename(tmp)
    if (
        os.path.dirname(tmp) != os.path.dirname(path)
        or not tmp_name.startswith(f".{name}.primous-tmp-")
        or not TMP_RE.match(tmp_name)
    ):
        raise BackupError(f"onverwacht tijdelijk bestand: {tmp}")
    return name, tmp_name


def tmp_commit(args):
    name, tmp_name = check_tmp_for(args.tmp, args.path)
    run_dir = registered_in_run(args.path)
    with Lock(os.path.dirname(run_dir)):
        pfd = open_parent(args.path)
        try:
            try:
                refuse_after_timer_restore(run_dir)
                st = lstat_at(pfd, tmp_name)
                if st is None or not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
                    raise BackupError(f"tijdelijk bestand ontbreekt of is ongeldig: {args.tmp}")
                check_replaceable(pfd, name, args.path)
            except BackupError:
                remove_at(pfd, tmp_name)
                raise
            os.rename(tmp_name, name, src_dir_fd=pfd, dst_dir_fd=pfd)
            os.fsync(pfd)
        finally:
            os.close(pfd)
    emit("INFO", f"atomair geschreven: {args.path}")
    return 0


def remove_at(pfd, name):
    try:
        os.unlink(name, dir_fd=pfd)
    except FileNotFoundError:
        pass


def tmp_discard(args):
    _, tmp_name = check_tmp_for(args.tmp, args.path)
    pfd = open_parent(args.path)
    try:
        st = lstat_at(pfd, tmp_name)
        if st is not None and stat.S_ISREG(st.st_mode):
            os.unlink(tmp_name, dir_fd=pfd)
            os.fsync(pfd)
    finally:
        os.close(pfd)
    return 0


def cleanup_stale_tmp(dirs):
    """Ruimt tijdelijke bestanden van een onderbroken atomic_write op."""
    removed = []
    for d in sorted(dirs):
        try:
            pfd = open_parent(os.path.join(d, "x"))
        except BackupError:
            continue
        try:
            for tmp_name in os.listdir(pfd):
                if not TMP_RE.match(tmp_name):
                    continue
                st = lstat_at(pfd, tmp_name)
                if st and stat.S_ISREG(st.st_mode) and st.st_uid in (0, os.geteuid()):
                    os.unlink(tmp_name, dir_fd=pfd)
                    removed.append(os.path.join(d, tmp_name))
            os.fsync(pfd)
        finally:
            os.close(pfd)
    return removed


# --- herstel ---------------------------------------------------------------------------


def blob_content(run_dir, entry):
    content = read_private(os.path.join(run_dir, entry["blob"]), MAX_FILE_SIZE)
    if hashlib.sha256(content).hexdigest() != entry["sha256"]:
        raise BackupError("controlesom van de back-up klopt niet")
    return content


def restore_file(run_dir, entry):
    path = entry["path"]
    check_target_path(path)
    name = os.path.basename(path)
    state = entry["state"]
    if state == "absent" and missing_ancestors(path):
        return "unchanged", "was afwezig en is nog steeds afwezig"
    content = blob_content(run_dir, entry) if state == "file" else None
    pfd = open_parent(path)
    try:
        cur = lstat_at(pfd, name)
        if cur is not None and stat.S_ISDIR(cur.st_mode):
            raise BackupError("is nu een map; handmatig herstel nodig")
        if state == "absent":
            if cur is None:
                action = "unchanged"
            else:
                os.unlink(name, dir_fd=pfd)
                os.fsync(pfd)
                action = "removed"
        elif state == "symlink":
            if (
                cur is not None
                and stat.S_ISLNK(cur.st_mode)
                and os.readlink(name, dir_fd=pfd) == entry["link_target"]
            ):
                action = "unchanged"
            else:
                tmp_name = f".{name}.primous-tmp-{secrets.token_hex(6)}"
                os.symlink(entry["link_target"], tmp_name, dir_fd=pfd)
                try:
                    os.chown(
                        tmp_name, entry["uid"], entry["gid"], dir_fd=pfd, follow_symlinks=False
                    )
                    os.rename(tmp_name, name, src_dir_fd=pfd, dst_dir_fd=pfd)
                except BaseException:
                    remove_at(pfd, tmp_name)
                    raise
                os.fsync(pfd)
                action = "restored"
        else:
            action = "restored"
            if cur is not None and stat.S_ISREG(cur.st_mode) and same_file(pfd, name, cur, entry):
                action = "unchanged"
            else:
                write_restored(pfd, name, content, entry)
        verify_file(pfd, name, entry)
    finally:
        os.close(pfd)
    if state == "absent":
        for d in entry.get("missing_parents", []):
            try:
                os.rmdir(d)
            except FileNotFoundError:
                pass
            except OSError as e:
                if e.errno in (errno.ENOTEMPTY, errno.EEXIST):
                    emit(
                        "WARN",
                        f"map {d} is door de uitvoering aangemaakt en niet leeg; niet verwijderd",
                    )
                    break
                raise
    return action, ""


def same_file(pfd, name, cur, entry):
    if (f"{stat.S_IMODE(cur.st_mode):04o}", cur.st_uid, cur.st_gid) != (
        entry["mode"],
        entry["uid"],
        entry["gid"],
    ):
        return False
    try:
        content = read_regular_at(pfd, name, cur)
    except BackupError:
        return False
    return hashlib.sha256(content).hexdigest() == entry["sha256"]


def write_restored(pfd, name, content, entry):
    tmp_name = f".{name}.primous-tmp-{secrets.token_hex(6)}"
    fd = os.open(
        tmp_name,
        os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
        0o600,
        dir_fd=pfd,
    )
    try:
        try:
            view = memoryview(content)
            while view:
                view = view[os.write(fd, view) :]
            if (entry["uid"], entry["gid"]) != (os.geteuid(), os.getegid()):
                os.fchown(fd, entry["uid"], entry["gid"])
            os.fchmod(fd, int(entry["mode"], 8))
            os.fsync(fd)
            os.utime(fd, ns=(entry["atime_ns"], entry["mtime_ns"]))
        finally:
            os.close(fd)
        os.rename(tmp_name, name, src_dir_fd=pfd, dst_dir_fd=pfd)
    except BaseException:
        remove_at(pfd, tmp_name)
        raise
    os.fsync(pfd)


def verify_file(pfd, name, entry):
    cur = lstat_at(pfd, name)
    state = entry["state"]
    ok = {
        "absent": lambda: cur is None,
        "symlink": lambda: (
            cur is not None
            and stat.S_ISLNK(cur.st_mode)
            and os.readlink(name, dir_fd=pfd) == entry["link_target"]
        ),
        "file": lambda: (
            cur is not None and stat.S_ISREG(cur.st_mode) and same_file(pfd, name, cur, entry)
        ),
    }[state]()
    if not ok:
        raise BackupError("controle na herstel mislukt; handmatig herstel nodig")


NFT_VOLATILE = [
    (re.compile(r"counter packets \d+ bytes \d+"), "counter"),
    (re.compile(r"\s+expires \S+"), ""),
]


def normalize_ruleset(text):
    lines = []
    for line in text.splitlines():
        for pattern, repl in NFT_VOLATILE:
            line = pattern.sub(repl, line)
        line = line.rstrip()
        if line.strip() and line.strip() != "flush ruleset":
            lines.append(line)
    return lines


def restore_nft(run_dir, entry):
    saved = blob_content(run_dir, entry).decode()
    current = nft_run("list", "ruleset")
    if current.returncode == 0 and normalize_ruleset(current.stdout) == normalize_ruleset(saved):
        return "unchanged", ""
    script = os.path.join(run_dir, f"nft-restore-{entry['id']:06d}.nft")
    write_private(script, f"flush ruleset\n{saved}".encode(), True)
    check = nft_run("-c", "-f", script)
    if check.returncode != 0:
        raise BackupError(f"de bewaarde ruleset is ongeldig volgens nft -c: {check.stderr.strip()}")
    load = nft_run("-f", script)
    if load.returncode != 0:
        raise BackupError(f"laden van de bewaarde ruleset mislukt: {load.stderr.strip()}")
    after = nft_run("list", "ruleset")
    if after.returncode != 0 or normalize_ruleset(after.stdout) != normalize_ruleset(saved):
        raise BackupError("de actieve ruleset wijkt na herstel af van de back-up")
    return "restored", ""


def restore(args):
    run_dir = resolve_run_dir(args)
    if args.module:
        check_module(args.module)
    with Lock(os.path.dirname(run_dir)):
        if args.reason == "timer":
            rb = rollback_state(run_dir)
            if not rb.get("armed") or rb.get("disarmed") or rb.get("fired_at"):
                emit("INFO", "tijdgestuurd herstel is uitgeschakeld of al uitgevoerd; niets gedaan")
                return 0
            rb["fired_at"] = now()
            save_json(os.path.join(run_dir, "rollback.json"), rb)
            emit("WARN", f"tijdgestuurd herstel gestart voor module {rb['module']}")
        return restore_locked(run_dir, args.module, args.reason)


def restore_locked(run_dir, module, reason):
    manifest = load_manifest(run_dir)
    entries = [e for e in manifest["entries"] if module is None or e["module"] == module]
    started = now()
    results, failed = [], 0
    if not entries:
        emit(
            "WARN",
            f"niets geregistreerd om te herstellen ({'alle modules' if module is None else module})",
        )
    for entry in sorted(entries, key=lambda e: e["id"], reverse=True):
        later = any(
            e["path"] == entry["path"] and e["point"] == "intermediate" for e in manifest["entries"]
        )
        result = {
            "module": entry["module"],
            "target": entry["path"],
            "point": entry["point"],
            "at": None,
        }
        try:
            if entry["kind"] == "nft":
                action, detail = restore_nft(run_dir, entry)
            else:
                action, detail = restore_file(run_dir, entry)
            if action != "unchanged" and entry["point"] == "original" and later:
                detail = "teruggezet naar de oorspronkelijke toestand van vóór latere tussentijdse herstelpunten (mogelijk minder strikt)"
            result.update(action=action, detail=detail)
            word = {
                "restored": "hersteld",
                "removed": "verwijderd (was oorspronkelijk afwezig)",
                "unchanged": "ongewijzigd (al in de bewaarde toestand)",
            }[action]
            suffix = f"; {detail}" if detail else ""
            emit(
                "WARN" if detail else "INFO",
                f"{word}: {entry['path']} ({entry['module']}, {entry['point']}){suffix}",
            )
        except (BackupError, OSError, KeyError, ValueError) as e:
            failed += 1
            result.update(action="failed", detail=f"handmatig herstel nodig: {e}")
            emit(
                "ERROR",
                f"herstel mislukt: {entry['path']} ({entry['module']}): {e}; handmatig herstel nodig",
            )
        result["at"] = now()
        results.append(result)
    dirs = {os.path.dirname(e["path"]) for e in entries if e["kind"] == "file"}
    for tmp in cleanup_stale_tmp(dirs):
        emit("INFO", f"achtergebleven tijdelijk bestand opgeruimd: {tmp}")
    recovery = load_json(
        os.path.join(run_dir, "recovery.json"),
        default={
            "schema_version": SCHEMA_VERSION,
            "run_id": os.path.basename(run_dir),
            "restores": [],
        },
    )
    recovery["restores"].append(
        {
            "scope": module or "all",
            "reason": reason,
            "started_at": started,
            "finished_at": now(),
            "ok": failed == 0,
            "results": results,
        }
    )
    save_json(os.path.join(run_dir, "recovery.json"), recovery)
    if failed:
        emit(
            "ERROR",
            f"herstel onvolledig: {failed} van {len(entries)} onderdelen vereisen handmatig herstel; "
            f"zie python3 -I lib/py/backup.py show {os.path.basename(run_dir)}",
        )
        return 1
    emit(
        "INFO",
        f"herstel voltooid ({len(entries)} onderdelen); de uitvoering geldt als mislukt (geen deploymentgereedheid)",
    )
    return 0


# --- status, rapportage en beheer ------------------------------------------------------


def recovery_status(run_dir):
    recovery = load_json(os.path.join(run_dir, "recovery.json"), default={"restores": []})
    restores = recovery.get("restores", [])
    if not restores:
        return "none"
    if any(not r.get("ok") for r in restores):
        return "restore_failed"
    return "restored"


def cmd_status(args):
    run_id = check_run_id(args.run_id or os.environ.get("PRIMOUS_RUN_ID", ""))
    if not os.path.lexists(os.path.join(backups_dir(), run_id)):
        # Geen back-upmap betekent: in deze uitvoering niets hersteld.
        data("none")
        return 0
    status = recovery_status(resolve_run_dir(args))
    data(status)
    return 0 if status == "none" else 1


def cmd_recovery_json(args):
    run_dir = resolve_run_dir(args)
    recovery = load_json(os.path.join(run_dir, "recovery.json"), default={"restores": []})
    flat = []
    for r in recovery.get("restores", []):
        for res in r.get("results", []):
            flat.append({**res, "reason": r.get("reason"), "scope": r.get("scope")})
    print(json.dumps(flat, sort_keys=True))
    return 0


def list_runs():
    base = backups_dir()
    if not os.path.lexists(base):
        return []
    check_private_dir(os.path.dirname(base), False, mask=0o022)
    check_private_dir(base, False)
    runs = []
    for name in os.listdir(base):
        if not RUN_ID_RE.match(name):
            continue
        run_dir = os.path.join(base, name)
        try:
            check_private_dir(run_dir, False)
            manifest = load_manifest(run_dir)
        except BackupError as e:
            emit("WARN", f"back-upmap overgeslagen: {name}: {e}")
            continue
        runs.append((manifest.get("sequence", 0), name, manifest, run_dir))
    return sorted(runs)


def cmd_list(_args):
    runs = list_runs()
    if not runs:
        emit("INFO", f"geen back-ups in {backups_dir()}")
    for seq, name, manifest, run_dir in runs:
        modules = sorted({e["module"] for e in manifest["entries"]})
        print(
            f"{name}\tvolgnummer {seq}\t{len(manifest['entries'])} registraties\t"
            f"modules: {','.join(modules) or '-'}\therstel: {recovery_status(run_dir)}"
        )
    return 0


def cmd_show(args):
    run_dir = resolve_run_dir(args)
    manifest = load_manifest(run_dir)
    print(
        f"Uitvoering {manifest['run_id']} (volgnummer {manifest['sequence']}, {manifest['created_at']})"
    )
    for e in manifest["entries"]:
        extra = {
            "file": f"modus {e.get('mode')} uid {e.get('uid')} gid {e.get('gid')} sha256 {e.get('sha256', '')[:12]}",
            "symlink": f"-> {e.get('link_target')}",
            "absent": "oorspronkelijk afwezig",
            "ruleset": f"{e.get('size')} bytes",
        }[e["state"]]
        print(f"  #{e['id']} {e['module']}\t{e['point']}\t{clean(e['path'])}\t{extra}")
    recovery = load_json(os.path.join(run_dir, "recovery.json"), default={"restores": []})
    for r in recovery.get("restores", []):
        print(
            f"Herstel {r['started_at']} ({r['reason']}, {r['scope']}): {'geslaagd' if r['ok'] else 'ONVOLLEDIG'}"
        )
        for res in r["results"]:
            print(
                f"  {res['action']}\t{clean(res['target'])}\t{res['module']}\t{clean(res.get('detail', ''))}"
            )
    rb = rollback_state(run_dir)
    if rb:
        print(
            f"Tijdgestuurd herstel: module {rb.get('module')}, ingesteld {rb.get('armed_at')}, "
            f"uitgeschakeld {bool(rb.get('disarmed'))}, uitgevoerd {rb.get('fired_at') or 'nee'}"
        )
    return 0


def cmd_prune(args):
    if args.keep < 1:
        raise BackupError("--keep moet minimaal 1 zijn")
    base = backups_dir()
    if not os.path.lexists(base):
        return 0
    current = os.environ.get("PRIMOUS_RUN_ID", "")
    with Lock(base):
        runs = list_runs()
        for _seq, name, _manifest, run_dir in runs[: max(0, len(runs) - args.keep)]:
            rb = rollback_state(run_dir)
            if name == current:
                continue
            if recovery_status(run_dir) == "restore_failed":
                emit("WARN", f"bewaard: {name} (onvolledig herstel; handmatig afhandelen)")
                continue
            if rb.get("armed") and not rb.get("disarmed") and not rb.get("fired_at"):
                emit("WARN", f"bewaard: {name} (tijdgestuurd herstel nog actief)")
                continue
            shutil.rmtree(run_dir)
            emit("INFO", f"verwijderd volgens bewaarbeleid: {name}")
        fsync_dir(base)
    return 0


# --- tijdgestuurd herstel ----------------------------------------------------------------


def rollback_prepare(args):
    module = check_module(args.module)
    if args.seconds < 30 or args.seconds > 86400:
        raise BackupError("SECONDEN moet tussen 30 en 86400 liggen")
    run_dir = resolve_run_dir(args)
    with Lock(os.path.dirname(run_dir)):
        manifest = load_manifest(run_dir)
        if not any(e["module"] == module for e in manifest["entries"]):
            raise BackupError(f"niets geregistreerd voor module {module}; eerst backup_register")
        rb = rollback_state(run_dir)
        if rb.get("fired_at"):
            raise BackupError("het tijdgestuurde herstel van deze uitvoering is al uitgevoerd")
        if rb.get("armed") and not rb.get("disarmed"):
            raise BackupError("er is al een tijdgestuurd herstel actief; eerst rollback_disarm")
        # Kopie van dit programma in de root-only back-upmap: de timer voert later geen
        # code uit een (mogelijk door een gebruiker beschrijfbare) checkout uit.
        with open(os.path.abspath(__file__), "rb") as f:
            write_private(os.path.join(run_dir, "restore.py"), f.read(), True)
        unit = f"primous-rollback-{os.path.basename(run_dir)}"
        save_json(
            os.path.join(run_dir, "rollback.json"),
            {
                "schema_version": SCHEMA_VERSION,
                "armed": True,
                "disarmed": False,
                "fired_at": None,
                "module": module,
                "seconds": args.seconds,
                "unit": unit,
                "armed_at": now(),
            },
        )
    data(unit)
    data(run_dir)
    return 0


def rollback_disarm(args):
    run_dir = resolve_run_dir(args)
    with Lock(os.path.dirname(run_dir)):  # wacht tot een lopend herstel klaar is
        rb = rollback_state(run_dir)
        if not rb.get("armed"):
            raise BackupError("er is geen tijdgestuurd herstel ingesteld")
        if rb.get("fired_at"):
            emit(
                "ERROR",
                f"het tijdgestuurde herstel is al uitgevoerd ({rb['fired_at']}); de wijziging is teruggedraaid",
            )
            return 3
        rb["disarmed"] = True
        rb["disarmed_at"] = now()
        save_json(os.path.join(run_dir, "rollback.json"), rb)
    emit("INFO", "tijdgestuurd herstel uitgeschakeld")
    return 0


# --- CLI ---------------------------------------------------------------------------------


def build_parser():
    p = argparse.ArgumentParser(prog="backup.py", description="Primous: back-ups en herstel (#10)")
    p.add_argument("--machine", action="store_true", help=argparse.SUPPRESS)
    sub = p.add_subparsers(dest="command", required=True)

    def with_run(sp):
        sp.add_argument("--run-id", help="run-ID (standaard PRIMOUS_RUN_ID)")
        sp.add_argument("--run-dir", help=argparse.SUPPRESS)
        return sp

    sp = with_run(sub.add_parser("register", help="bestanden registreren vóór een wijziging"))
    sp.add_argument("--module", required=True)
    sp.add_argument("paths", nargs="+")
    sp = with_run(sub.add_parser("register-nft", help="actieve nftables-ruleset registreren"))
    sp.add_argument("--module", required=True)
    sp = sub.add_parser("tmp-create", help="intern (lib/backup.sh)")
    sp.add_argument("path")
    sp.add_argument("mode")
    sp.add_argument("owner")
    for name in ("tmp-commit", "tmp-discard"):
        sp = sub.add_parser(name, help="intern (lib/backup.sh)")
        sp.add_argument("tmp")
        sp.add_argument("path")
    sp = with_run(sub.add_parser("restore", help="herstellen (omgekeerde volgorde)"))
    g = sp.add_mutually_exclusive_group(required=True)
    g.add_argument("--module")
    g.add_argument("--all", action="store_true")
    sp.add_argument("--reason", choices=["automatic", "manual", "timer"], default="manual")
    with_run(sub.add_parser("status", help="herstelstatus: none, restored of restore_failed"))
    with_run(sub.add_parser("recovery-json", help="herstelresultaten als JSON (rapport #11)"))
    sub.add_parser("list", help="alle bewaarde uitvoeringen")
    sp = sub.add_parser("show", help="registraties en herstel van één uitvoering")
    sp.add_argument("run_id")
    sp = sub.add_parser("prune", help="bewaarbeleid toepassen")
    sp.add_argument("--keep", type=int, default=DEFAULT_KEEP)
    sp = with_run(sub.add_parser("rollback-prepare", help="intern (lib/backup.sh)"))
    sp.add_argument("--module", required=True)
    sp.add_argument("--seconds", type=int, required=True)
    with_run(sub.add_parser("rollback-disarm", help="intern (lib/backup.sh)"))
    return p


def main(argv=None):
    global MACHINE
    args = build_parser().parse_args(argv)
    MACHINE = args.machine
    os.umask(0o077)
    handlers = {
        "register": lambda a: register(a, "file"),
        "register-nft": lambda a: register(a, "nft"),
        "tmp-create": tmp_create,
        "tmp-commit": tmp_commit,
        "tmp-discard": tmp_discard,
        "restore": lambda a: restore(
            argparse.Namespace(**{**vars(a), "module": None if a.all else a.module})
        ),
        "status": cmd_status,
        "recovery-json": cmd_recovery_json,
        "list": cmd_list,
        "show": cmd_show,
        "prune": cmd_prune,
        "rollback-prepare": rollback_prepare,
        "rollback-disarm": rollback_disarm,
    }
    try:
        return handlers[args.command](args)
    except BackupError as e:
        emit("ERROR", str(e))
        return 1
    except OSError as e:
        emit("ERROR", f"{e.strerror or e}: {e.filename or ''}".strip())
        return 1


if __name__ == "__main__":
    sys.exit(main())
