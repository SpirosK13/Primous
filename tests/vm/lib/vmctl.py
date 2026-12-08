"""Hulpprogramma's voor de VM-testinfrastructuur (#25). Altijd ``python3 -I``.

    vmctl.py free-port
        Een vrije TCP-poort op 127.0.0.1 (voor SSH-doorsturing naar de VM).
    vmctl.py kvm-check [APPARAAT]
        Controleert of /dev/kvm bestaat en bruikbaar is (KVM_GET_API_VERSION).
        Drukt één JSON-regel af; exit 0 = bruikbaar, 6 = infrastructuur niet beschikbaar.
    vmctl.py qmp SOCKET COMMANDO [JSON-ARGUMENTEN]
        Eén QMP-commando naar QEMU (bijv. system_reset, set_link, quit).
    vmctl.py console-send SOCKET
        Stuurt stdin naar de seriële console (bijv. een testpassphrase; nooit als argument).
    vmctl.py console-wait LOGBESTAND REGEX SECONDEN
        Wacht tot het consolelog REGEX bevat; exit 1 na de timeout.
    vmctl.py check-line NAAM STATUS [TOELICHTING]
        Eén JSON-regel voor checks.jsonl (status: passed, failed, not_implemented, not_run).
    vmctl.py meta BESTAND RUN-ID UBUNTU SCENARIO SUPPORT START EIND BRON IMAGE STATUS
               REDEN PRO-DETACH CLEANUP PRO-VEREIST
        Schrijft de metadata (geen geheimen) voor result.
    vmctl.py status RESULT.JSON
        Drukt de eindstatus af.
    vmctl.py result CHECKS.JSONL METADATA.JSON SCENARIO-EXITCODE
        Bepaalt de eindstatus en drukt result.json af. Exit: 0 passed, 1 failed,
        5 not_run, 7 not_implemented. Zonder geregistreerde controles: failed (fail closed).
"""

import errno
import fcntl
import json
import os
import re
import socket
import sys
import time

KVM_GET_API_VERSION = 0xAE00
CHECK_STATUSES = ("passed", "failed", "not_implemented", "not_run")
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_.-]{0,63}$")


def free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        print(sock.getsockname()[1])
    return 0


def _read(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read().strip()
    except OSError:
        return None


def kvm_check(device):
    info = {
        "device": device,
        "exists": os.path.exists(device),
        "readable": os.access(device, os.R_OK),
        "writable": os.access(device, os.W_OK),
        "api_version": None,
        # Alleen ter informatie (multi-cloud-pool, zie docs/TESTING.md); geen geheim.
        "sys_vendor": _read("/sys/class/dmi/id/sys_vendor"),
        "status": "infra_unavailable",
    }
    if not info["exists"]:
        info["reason"] = "/dev/kvm ontbreekt: geen hardwarevirtualisatie op deze runner"
    elif not (info["readable"] and info["writable"]):
        info["reason"] = "/dev/kvm bestaat, maar de huidige gebruiker heeft geen lees- en schrijfrechten"
    else:
        try:
            fd = os.open(device, os.O_RDWR | os.O_CLOEXEC)
            try:
                info["api_version"] = fcntl.ioctl(fd, KVM_GET_API_VERSION)
            finally:
                os.close(fd)
        except OSError as exc:
            info["reason"] = f"/dev/kvm niet bruikbaar: {errno.errorcode.get(exc.errno, exc.errno)}"
        else:
            if info["api_version"] == 12:
                info["status"] = "available"
            else:
                info["reason"] = f"onverwachte KVM API-versie {info['api_version']}"
    print(json.dumps(info, ensure_ascii=False, sort_keys=True))
    return 0 if info["status"] == "available" else 6


def qmp(path, command, arguments):
    request = {"execute": command}
    if arguments:
        request["arguments"] = json.loads(arguments)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(10)
        sock.connect(path)
        stream = sock.makefile("rwb")
        json.loads(stream.readline())  # begroeting
        for message in ({"execute": "qmp_capabilities"}, request):
            stream.write(json.dumps(message).encode() + b"\n")
            stream.flush()
            while True:
                line = stream.readline()
                if not line:
                    if command == "quit":
                        return 0
                    raise OSError("QMP-verbinding onverwacht gesloten")
                reply = json.loads(line)
                if "event" in reply:
                    continue
                if "error" in reply:
                    print(f"QMP-fout: {reply['error'].get('desc')}", file=sys.stderr)
                    return 1
                break
    return 0


def console_send(path):
    data = sys.stdin.buffer.read()
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(10)
        sock.connect(path)
        sock.sendall(data)
    return 0


def console_wait(path, pattern, seconds):
    regex = re.compile(pattern.encode())
    deadline = time.monotonic() + float(seconds)
    while time.monotonic() < deadline:
        try:
            with open(path, "rb") as handle:
                if regex.search(handle.read()):
                    return 0
        except FileNotFoundError:
            pass
        time.sleep(1)
    print(f"Timeout: '{pattern}' niet op de console binnen {seconds} s", file=sys.stderr)
    return 1


def check_line(name, status, detail):
    if not NAME_RE.match(name) or status not in CHECK_STATUSES:
        print("Fout: ongeldige naam of status voor een controle", file=sys.stderr)
        return 2
    print(json.dumps({"name": name, "status": status, "detail": detail[:500]}, ensure_ascii=False))
    return 0


def result(checks_path, meta_path, scenario_rc):
    checks = []
    try:
        with open(checks_path, encoding="utf-8") as handle:
            for line in handle:
                if line.strip():
                    checks.append(json.loads(line))
    except FileNotFoundError:
        pass
    with open(meta_path, encoding="utf-8") as handle:
        meta = json.load(handle)
    statuses = [c.get("status") for c in checks]
    if meta.get("status"):
        status = meta["status"]  # vooraf bepaald (not_run, infra_unavailable, failed)
    elif int(scenario_rc) != 0 or "failed" in statuses or not checks:
        status = "failed"
    elif "not_implemented" in statuses:
        status = "not_implemented"
    elif "not_run" in statuses:
        status = "not_run"
    else:
        status = "passed"
    if meta.get("pro_detach") == "failed" or meta.get("cleanup") == "failed":
        status = "failed"
        meta.setdefault("reason", "opruimen of Pro-ontkoppeling mislukt")
    if not checks and status == "failed":
        meta.setdefault("reason", "het scenario registreerde geen controles")
    meta["status"] = status
    meta["checks"] = checks
    meta["scenario_exit_code"] = int(scenario_rc)
    # Een kandidaat-versie telt nooit als acceptatie (B1).
    meta["counts_as_acceptance"] = status == "passed" and not meta.get("candidate", False)
    print(json.dumps(meta, ensure_ascii=False, indent=2, sort_keys=True))
    return {"passed": 0, "failed": 1, "not_run": 5, "infra_unavailable": 6, "not_implemented": 7}[status]


def meta(argv):
    (path, run_id, ubuntu, scenario, support, started, finished, source, image,
     status, reason, detach, cleanup, pro) = argv
    data = {
        "schema_version": 1, "run_id": run_id, "ubuntu": ubuntu, "scenario": scenario,
        "candidate": support == "candidate", "started": started, "finished": finished,
        "source": source, "image_sha256": image, "pro_required": pro == "1",
        "pro_detach": detach, "cleanup": cleanup,
    }
    if status:
        data["status"] = status
    if reason:
        data["reason"] = reason
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(data, handle)
    return 0


def main(argv):
    if argv == ["free-port"]:
        return free_port()
    if argv and argv[0] == "kvm-check" and len(argv) <= 2:
        return kvm_check(argv[1] if len(argv) == 2 else "/dev/kvm")
    if argv and argv[0] == "qmp" and len(argv) in (3, 4):
        return qmp(argv[1], argv[2], argv[3] if len(argv) == 4 else "")
    if argv and argv[0] == "console-send" and len(argv) == 2:
        return console_send(argv[1])
    if argv and argv[0] == "console-wait" and len(argv) == 4:
        return console_wait(argv[1], argv[2], argv[3])
    if argv and argv[0] == "check-line" and len(argv) in (3, 4):
        return check_line(argv[1], argv[2], argv[3] if len(argv) == 4 else "")
    if argv and argv[0] == "result" and len(argv) == 4:
        return result(argv[1], argv[2], argv[3])
    if argv and argv[0] == "meta" and len(argv) == 15:
        return meta(argv[1:])
    if argv and argv[0] == "status" and len(argv) == 2:
        with open(argv[1], encoding="utf-8") as handle:
            print(json.load(handle)["status"])
        return 0
    print(__doc__.strip(), file=sys.stderr)
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError) as exc:
        print(f"Fout: {exc}", file=sys.stderr)
        sys.exit(1)
