"""Schoont VM-testartefacten vóór upload (#25, B7).

Gebruik (altijd met ``python3 -I``):

    redact.py copy BRONMAP DOELMAP GEHEIMENBESTAND
        Kopieert alleen gewone bestanden (geen symlinks, apparaten of sockets) van
        BRONMAP naar DOELMAP. Iedere geregistreerde geheime waarde wordt vervangen door
        [GEREDIGEERD]. Bestanden met LUKS-headerdata, een privésleutel of een omvang
        boven de limiet worden niet gekopieerd. Na het schonen wordt iedere kopie
        opnieuw gecontroleerd; blijft er iets over, dan wordt de kopie verwijderd.
        DOELMAP/redactie.json vermeldt per bestand wat er is gebeurd (zonder inhoud).
    redact.py check MAP GEHEIMENBESTAND
        Exit 1 als een bestand in MAP nog een geheim, LUKS-headerdata of een
        privésleutel bevat, of als MAP iets anders dan gewone bestanden en mappen bevat.

GEHEIMENBESTAND bevat één geheime waarde per regel (alleen leesbaar voor de eigenaar).
Geheimen komen nooit via argumenten binnen. Een fout geeft exit 1 (fail closed).
"""

import json
import os
import stat
import sys

MARKER = b"[GEREDIGEERD]"
MAX_FILE = 64 * 1024 * 1024
MIN_SECRET = 8
# LUKS1/LUKS2 primaire header en LUKS2 secundaire header (cryptsetup-formaat).
FORBIDDEN = {
    b"LUKS\xba\xbe": "LUKS-headerdata",
    b"SKUL\xba\xbe": "LUKS-headerdata",
}
PRIVATE_KEY = (b"-----BEGIN ", b"PRIVATE KEY-----")


class RedactError(Exception):
    pass


def load_secrets(path):
    st = os.lstat(path)
    if not stat.S_ISREG(st.st_mode):
        raise RedactError("geheimenbestand is geen gewoon bestand")
    if st.st_mode & 0o077:
        raise RedactError("geheimenbestand is leesbaar voor anderen")
    if st.st_uid != os.geteuid():
        raise RedactError("geheimenbestand heeft een andere eigenaar")
    with open(path, "rb") as handle:
        lines = handle.read().splitlines()
    secrets = sorted({line for line in lines if line}, key=len, reverse=True)
    for secret in secrets:
        if len(secret) < MIN_SECRET:
            raise RedactError("een geregistreerd geheim is te kort om veilig te herkennen")
    return secrets


def problem(data, secrets):
    for marker, label in FORBIDDEN.items():
        if marker in data:
            return label
    if PRIVATE_KEY[0] in data and PRIVATE_KEY[1] in data:
        return "privésleutel"
    for secret in secrets:
        if secret in data:
            return "geheime waarde"
    return None


def walk(root):
    for current, dirs, files in os.walk(root, followlinks=False):
        dirs.sort()
        for name in sorted(files) + [d for d in dirs if os.path.islink(os.path.join(current, d))]:
            yield os.path.join(current, name)


def copy(src, dst, secrets):
    if os.path.lexists(dst) and os.listdir(dst):
        raise RedactError("doelmap is niet leeg")
    os.makedirs(dst, mode=0o755, exist_ok=True)
    report = []
    for path in walk(src):
        rel = os.path.relpath(path, src)
        st = os.lstat(path)
        if not stat.S_ISREG(st.st_mode):
            report.append({"bestand": rel, "actie": "overgeslagen", "reden": "geen gewoon bestand"})
            continue
        if st.st_size > MAX_FILE:
            report.append({"bestand": rel, "actie": "overgeslagen", "reden": "te groot"})
            continue
        with open(path, "rb") as handle:
            data = handle.read()
        found = problem(data, [])
        if found:
            report.append({"bestand": rel, "actie": "overgeslagen", "reden": found})
            continue
        count = 0
        for secret in secrets:
            count += data.count(secret)
            data = data.replace(secret, MARKER)
        if problem(data, secrets):
            report.append({"bestand": rel, "actie": "overgeslagen", "reden": "schonen mislukt"})
            continue
        target = os.path.join(dst, rel)
        os.makedirs(os.path.dirname(target), mode=0o755, exist_ok=True)
        fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        entry = {"bestand": rel, "actie": "gekopieerd"}
        if count:
            entry["vervangen"] = count
        report.append(entry)
    with open(os.path.join(dst, "redactie.json"), "w", encoding="utf-8") as handle:
        json.dump({"schema_version": 1, "bestanden": report}, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
    return check(dst, secrets)


def check(root, secrets):
    bad = 0
    for current, dirs, files in os.walk(root, followlinks=False):
        for name in dirs + files:
            path = os.path.join(current, name)
            st = os.lstat(path)
            rel = os.path.relpath(path, root)
            if stat.S_ISDIR(st.st_mode):
                continue
            if not stat.S_ISREG(st.st_mode):
                print(f"Fout: {rel}: geen gewoon bestand", file=sys.stderr)
                bad += 1
                continue
            with open(path, "rb") as handle:
                found = problem(handle.read(), secrets)
            if found:
                print(f"Fout: {rel}: bevat {found}", file=sys.stderr)
                bad += 1
    return 1 if bad else 0


def main(argv):
    try:
        if len(argv) == 4 and argv[0] == "copy":
            return copy(argv[1], argv[2], load_secrets(argv[3]))
        if len(argv) == 3 and argv[0] == "check":
            return check(argv[1], load_secrets(argv[2]))
    except (OSError, RedactError) as exc:
        print(f"Fout bij het schonen van artefacten: {exc}", file=sys.stderr)
        return 1
    print(__doc__.strip(), file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
