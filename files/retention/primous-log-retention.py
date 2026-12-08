#!/usr/bin/python3 -I
"""Bewaarbeleid voor Primous-logs en -rapporten (eigenaar: issue #11).

Verwijdert per uitvoering het logbestand en het eindrapport in /var/log/primous
(<run-id>.log, <run-id>.json) en de werkmap /var/lib/primous/runs/<run-id>/ zodra die
ouder zijn dan het bewaartermijn (standaard 90 dagen, voorlopige standaard uit Epic #6).

Veiligheidsregels (fail closed):
- alleen namen die exact het patroon van een uitvoerings-ID volgen; andere bestanden
  blijven staan;
- nooit symlinks volgen; alleen gewone bestanden van de uitvoerende gebruiker;
- de mappen moeten van de uitvoerende gebruiker zijn zonder groeps- of andere rechten,
  anders weigert het script (exitcode 1) zonder iets te verwijderen;
- een wijzigingstijd in de toekomst (klokprobleem, B5) wordt overgeslagen en gemeld;
- de lopende uitvoering (--keep of PRIMOUS_RUN_ID) wordt nooit verwijderd;
- een werkmap met onbekende inhoud blijft staan.

Leeftijd = wijzigingstijd (mtime) van het bestand; voor een werkmap de jongste
wijzigingstijd van de map en haar bestanden.

Wordt geïnstalleerd als /usr/local/sbin/primous-log-retention en dagelijks gestart door
primous-log-retention.timer (installatie: integratie in de orchestrator, #7). Alleen
standaardbibliotheek; paden worden voor tests uitsluitend via PRIMOUS_TEST_ROOT omgeleid.

Exitcodes: 0 gelukt (ook als er niets te doen was), 1 geweigerd of fout, 2 ongeldig gebruik.
"""

import argparse
import os
import re
import stat
import sys
import time

DEFAULT_DAYS = 90
FUTURE_TOLERANCE = 300
RUN_ID = r"[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}"
LOG_FILE_RE = re.compile(rf"^({RUN_ID})\.(log|json)$")
LOG_TMP_RE = re.compile(rf"^\.({RUN_ID})\.json\.tmp-[A-Za-z0-9_]+$")
RUN_DIR_RE = re.compile(rf"^({RUN_ID})$")
RUN_DIR_FILE_RE = re.compile(r"^(report\.json|clock\.json|\.lock|\.(report|clock)\.json\.tmp-[A-Za-z0-9_]+)$")


class Refused(Exception):
    pass


def warn(msg):
    print(f"primous-log-retention: waarschuwing: {msg}", file=sys.stderr)


def base_dir():
    root = os.environ.get("PRIMOUS_TEST_ROOT")
    if root:
        if not os.path.isabs(root) or root == "/" or os.path.islink(root) or not os.path.isdir(root):
            raise Refused("PRIMOUS_TEST_ROOT moet een bestaande absolute testmap zijn")
        return root.rstrip("/")
    if os.geteuid() != 0:
        raise Refused("rootrechten vereist")
    return ""


def open_private_dir(path, dir_fd=None):
    """Opent een map zonder symlinks te volgen en controleert eigenaar en rechten."""
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=dir_fd)
    st = os.fstat(fd)
    if st.st_uid != os.geteuid() or stat.S_IMODE(st.st_mode) & 0o077:
        os.close(fd)
        raise Refused(f"{path}: onveilige eigenaar of rechten; niets verwijderd")
    return fd


def _is_old(mtime, now, max_age, name):
    if mtime > now + FUTURE_TOLERANCE:
        warn(f"{name}: wijzigingstijd ligt in de toekomst (klok?); overgeslagen")
        return False
    return now - mtime > max_age


def prune_log_dir(path, now, max_age, keep, dry_run, removed):
    try:
        fd = open_private_dir(path)
    except FileNotFoundError:
        return
    try:
        for entry in sorted(os.listdir(fd)):
            match = LOG_FILE_RE.match(entry) or LOG_TMP_RE.match(entry)
            if not match or match.group(1) == keep:
                continue
            st = os.stat(entry, dir_fd=fd, follow_symlinks=False)
            if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid():
                warn(f"{path}/{entry}: geen gewoon bestand van deze gebruiker; overgeslagen")
                continue
            if _is_old(st.st_mtime, now, max_age, f"{path}/{entry}"):
                if not dry_run:
                    os.unlink(entry, dir_fd=fd)
                removed.append(f"{path}/{entry}")
    finally:
        os.close(fd)


def prune_runs_dir(path, now, max_age, keep, dry_run, removed):
    try:
        fd = open_private_dir(path)
    except FileNotFoundError:
        return
    try:
        for entry in sorted(os.listdir(fd)):
            match = RUN_DIR_RE.match(entry)
            if not match or match.group(1) == keep:
                continue
            st = os.stat(entry, dir_fd=fd, follow_symlinks=False)
            if not stat.S_ISDIR(st.st_mode):
                warn(f"{path}/{entry}: geen map; overgeslagen")
                continue
            try:
                sub = open_private_dir(entry, dir_fd=fd)
            except Refused as exc:
                warn(str(exc))
                continue
            try:
                names = os.listdir(sub)
                newest = st.st_mtime
                usable = True
                for name in names:
                    fst = os.stat(name, dir_fd=sub, follow_symlinks=False)
                    if (not RUN_DIR_FILE_RE.match(name) or not stat.S_ISREG(fst.st_mode)
                            or fst.st_uid != os.geteuid()):
                        warn(f"{path}/{entry}: onbekende inhoud ({name}); overgeslagen")
                        usable = False
                        break
                    newest = max(newest, fst.st_mtime)
                if not usable or not _is_old(newest, now, max_age, f"{path}/{entry}"):
                    continue
                if not dry_run:
                    for name in names:
                        os.unlink(name, dir_fd=sub)
            finally:
                os.close(sub)
            if not dry_run:
                os.rmdir(entry, dir_fd=fd)
            removed.append(f"{path}/{entry}/")
    finally:
        os.close(fd)


def main(argv=None):
    parser = argparse.ArgumentParser(prog="primous-log-retention",
                                     description="Bewaarbeleid Primous-logs (#11)")
    parser.add_argument("--days", type=int, default=DEFAULT_DAYS,
                        help=f"bewaartermijn in dagen (standaard {DEFAULT_DAYS})")
    parser.add_argument("--keep", default=os.environ.get("PRIMOUS_RUN_ID", ""),
                        help="uitvoerings-ID dat nooit wordt verwijderd")
    parser.add_argument("--dry-run", action="store_true", help="alleen tonen")
    args = parser.parse_args(argv)
    if not 1 <= args.days <= 3650:
        parser.error("--days moet tussen 1 en 3650 liggen")
    os.umask(0o077)
    removed = []
    try:
        base = base_dir()
        now = time.time()
        max_age = args.days * 86400
        prune_log_dir(f"{base}/var/log/primous", now, max_age, args.keep, args.dry_run, removed)
        prune_runs_dir(f"{base}/var/lib/primous/runs", now, max_age, args.keep, args.dry_run,
                       removed)
    except Refused as exc:
        print(f"primous-log-retention: geweigerd: {exc}", file=sys.stderr)
        return 1
    except OSError as exc:
        print(f"primous-log-retention: fout: {exc}", file=sys.stderr)
        return 1
    finally:
        verb = "zou verwijderen" if args.dry_run else "verwijderd"
        for item in removed:
            print(f"{verb}: {item}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
