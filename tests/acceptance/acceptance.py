"""Hulpprogramma's voor de integrale acceptatietests (#13). Altijd ``python3 -I``.

Alleen standaardbibliotheek. Alle invoer (modulelijst, rapporten, result.json) komt uit
de te testen code of de VM en is onbetrouwbaar: strikt lezen, bij twijfel ``failed``.

    acceptance.py manifest MANIFEST SCENARIOMAP LIBBESTAND
        Controleert tests/acceptance/scenarios.json tegen de scenariobestanden en de
        fasefuncties in tests/acceptance/lib.sh. Exit 0 geldig, 1 ongeldig.
    acceptance.py release-scenarios MANIFEST
        De voor een release verplichte scenario's, één per regel.
    acceptance.py modules LIJST
        Leest de uitvoer van ``bootstrap.sh --list-modules`` en drukt per fase van de
        volledige keten die nog ``gepland`` is een controle ``not_implemented`` af.
        Exit 0 alles geïntegreerd, 7 nog niet alles, 1 onleesbare lijst (fail closed).
    acceptance.py run-id RAPPORT
        Het run-ID uit een JSON-eindrapport (exit 1 als het ontbreekt of ongeldig is).
    acceptance.py report RAPPORT FASE [VORIG-RUN-ID]
        Beoordeelt een JSON-eindrapport (#11) van een volledige run; FASE is ``first``,
        ``second``, ``fault`` (na foutinjectie) of ``postboot``. Drukt controles af.
        Exit 0 alles geslaagd, 1 minstens één controle mislukt.
    acceptance.py summarize --manifest M --sha SHA --ubuntu VERSIE --out BESTAND RESULTMAP...
        Vat de result.json-bestanden van één matrixcel samen (bewijs) en beslist.
        Exit 0 alleen als ieder verplicht scenario precies één keer ``passed`` is, telt
        als acceptatie, geen kandidaat is en exact commit SHA en VERSIE testte.
        Anders 1 (ook bij ontbrekende, verouderde of onleesbare resultaten).

Controles worden afgedrukt als ``NAAM<TAB>STATUS<TAB>TOELICHTING`` (geen tabs of
regeleinden in de velden), zodat tests/acceptance/lib.sh ze aan ``vm_check`` kan geven.
"""

import argparse
import json
import os
import re
import sys

CHECK_STATUSES = ("passed", "failed", "not_implemented", "not_run")
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_.-]{0,63}$")
MODULE_ID_RE = re.compile(r"^[a-z][a-z0-9_]{0,31}$")
SHA_RE = re.compile(r"^[0-9a-f]{40}$")
VERSION_RE = re.compile(r"^[0-9]{2}\.04$")
RUN_ID_RE = re.compile(r"^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$")
MAX_INPUT = 4 * 1024 * 1024

# Volgorde volgens B10 en de runtimevolgorde van Epic #6: eerst de USG-fix, dan de
# baseline-audit, dan de Primous-configuratie, als laatste de eindaudit.
CONFIG_MODULES = ("locale", "fqdn", "dns", "nts", "apt_sources", "auto_updates", "firewall")
ON_REQUEST_MODULES = ("password", "luks")  # alleen op verzoek: 'skipped' toegestaan
OK_STEP = ("ok", "warning")
FAULT_EXPECTED = "failed"


class InputError(Exception):
    pass


def emit(name, status, detail=""):
    if not NAME_RE.match(name) or status not in CHECK_STATUSES:
        raise InputError(f"ongeldige controle {name!r}/{status!r}")
    clean = re.sub(r"[\t\r\n\x00-\x1f]+", " ", str(detail))[:400]
    print(f"{name}\t{status}\t{clean}")
    return status


def _no_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise InputError(f"dubbele sleutel '{key}'")
        result[key] = value
    return result


def _reject_constant(name):
    raise InputError(f"ongeldige waarde {name}")


def load_json(path):
    try:
        with open(path, "rb") as handle:
            raw = handle.read(MAX_INPUT + 1)
    except OSError as exc:
        raise InputError(f"kan {os.path.basename(path)} niet lezen: {exc.strerror}") from None
    if len(raw) > MAX_INPUT:
        raise InputError(f"{os.path.basename(path)} is te groot")
    try:
        return json.loads(raw.decode("utf-8"), object_pairs_hook=_no_duplicates,
                          parse_constant=_reject_constant)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise InputError(f"{os.path.basename(path)} is geen geldige JSON: {exc}") from None


# --- manifest ----------------------------------------------------------------------

MANIFEST_KEYS = {"schema_version", "release_scenarios", "diagnostic_scenarios", "phases"}
PHASE_KEYS = {"id", "description", "issues", "needs_bootstrap"}


def load_manifest(path):
    data = load_json(path)
    if not isinstance(data, dict) or set(data) != MANIFEST_KEYS:
        raise InputError(f"manifest: verwacht precies de sleutels {sorted(MANIFEST_KEYS)}")
    if data["schema_version"] != 1:
        raise InputError("manifest: schema_version moet 1 zijn")
    names = []
    for key in ("release_scenarios", "diagnostic_scenarios"):
        value = data[key]
        if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
            raise InputError(f"manifest: {key} moet een lijst met namen zijn")
        names.extend(value)
    if not data["release_scenarios"]:
        raise InputError("manifest: geen verplichte scenario's (fail closed)")
    for name in names:
        if not re.match(r"^acceptance(-[a-z0-9]+)*$", name) or len(name) > 41:
            raise InputError(f"manifest: ongeldige scenarionaam '{name}'")
    if len(set(names)) != len(names):
        raise InputError("manifest: scenario dubbel vermeld")
    phases = data["phases"]
    if not isinstance(phases, list) or not phases:
        raise InputError("manifest: phases moet een niet-lege lijst zijn")
    ids = []
    for phase in phases:
        if not isinstance(phase, dict) or set(phase) != PHASE_KEYS:
            raise InputError(f"manifest: fase moet precies {sorted(PHASE_KEYS)} hebben")
        if not isinstance(phase["id"], str) or not re.match(r"^[a-z][a-z0-9_]{0,31}$", phase["id"]):
            raise InputError("manifest: ongeldige fase-id")
        if not isinstance(phase["description"], str) or not phase["description"]:
            raise InputError(f"manifest: fase {phase['id']} zonder beschrijving")
        if not isinstance(phase["issues"], list) or not phase["issues"] or \
                not all(isinstance(i, int) and not isinstance(i, bool) and i > 0 for i in phase["issues"]):
            raise InputError(f"manifest: fase {phase['id']} zonder geldige issuenummers")
        if not isinstance(phase["needs_bootstrap"], bool):
            raise InputError(f"manifest: fase {phase['id']}: needs_bootstrap moet true/false zijn")
        ids.append(phase["id"])
    if len(set(ids)) != len(ids):
        raise InputError("manifest: fase dubbel vermeld")
    return data


def cmd_manifest(manifest_path, scenario_dir, lib_path):
    data = load_manifest(manifest_path)
    errors = []
    listed = set(data["release_scenarios"]) | set(data["diagnostic_scenarios"])
    present = {f[:-3] for f in os.listdir(scenario_dir)
               if f.startswith("acceptance") and f.endswith(".sh")}
    for name in sorted(listed - present):
        errors.append(f"scenario '{name}' staat in het manifest maar {name}.sh ontbreekt")
    for name in sorted(present - listed):
        errors.append(f"scenariobestand {name}.sh staat niet in het manifest")
    with open(lib_path, encoding="utf-8") as handle:
        lib = handle.read()
    defined = set(re.findall(r"^acc_phase_([a-z0-9_]+)\(\)", lib, re.M))
    ids = {p["id"] for p in data["phases"]}
    for phase in sorted(ids - defined):
        errors.append(f"fase '{phase}' heeft geen functie acc_phase_{phase} in lib.sh")
    for phase in sorted(defined - ids):
        errors.append(f"functie acc_phase_{phase} staat niet in het manifest")
    arrays = re.findall(r"^ACC_NO_BOOTSTRAP_PHASES=\(([a-z0-9_ ]*)\)$", lib, re.M)
    no_bootstrap = {p["id"] for p in data["phases"] if not p["needs_bootstrap"]}
    if len(arrays) != 1 or set(arrays[0].split()) != no_bootstrap:
        errors.append("ACC_NO_BOOTSTRAP_PHASES in lib.sh wijkt af van needs_bootstrap in het manifest")
    for name in sorted(listed & present):
        with open(os.path.join(scenario_dir, name + ".sh"), encoding="utf-8") as handle:
            text = handle.read()
        calls = re.findall(r"^\s*acc_run\s+(.+?)\s*$", text, re.M)
        if len(calls) != 1:
            errors.append(f"{name}.sh moet precies één 'acc_run FASE...' bevatten")
            continue
        for phase in calls[0].split():
            if phase not in ids:
                errors.append(f"{name}.sh gebruikt onbekende fase '{phase}'")
        if "SCENARIO_REQUIRES=(pro)" not in text:
            errors.append(f"{name}.sh moet SCENARIO_REQUIRES=(pro) hebben (volledige bootstrap)")
    for name in data["release_scenarios"]:
        if name not in present:
            continue
        with open(os.path.join(scenario_dir, name + ".sh"), encoding="utf-8") as handle:
            calls = re.findall(r"^\s*acc_run\s+(.+?)\s*$", handle.read(), re.M)
        used = set(calls[0].split()) if len(calls) == 1 else set()
        for phase in sorted(ids - used):
            errors.append(f"verplicht scenario '{name}' slaat fase '{phase}' over")
    for message in errors:
        print(f"FOUT: {message}", file=sys.stderr)
    if not errors:
        print(f"OK: manifest met {len(listed)} scenario's en {len(ids)} fasen")
    return 1 if errors else 0


# --- modulelijst ---------------------------------------------------------------------

LIST_COLUMNS = ("ID", "TYPE", "EIGENAAR", "MODI", "VEREIST", "BESCHRIJVING")


def parse_module_list(text):
    lines = [line for line in text.splitlines() if line.strip()]
    if not lines:
        raise InputError("lege modulelijst")
    header = lines[0]
    positions = []
    for column in LIST_COLUMNS:
        match = re.search(r"(?:^|\s)(" + column + r")(?:\s|$)", header)
        if not match:
            raise InputError(f"kolom {column} ontbreekt in de kop van --list-modules")
        positions.append(match.start(1))
    if positions != sorted(positions) or positions[0] != 0:
        raise InputError("onverwachte kolomvolgorde in --list-modules")
    modules = []
    for line in lines[1:]:
        cells = []
        for index, start in enumerate(positions):
            end = positions[index + 1] if index + 1 < len(positions) else len(line)
            cells.append(line[start:end].strip())
        mod_id, mod_type, owner, modes = cells[0], cells[1], cells[2], cells[3]
        if not MODULE_ID_RE.match(mod_id) or mod_type not in ("module", "gepland") \
                or not re.match(r"^#[0-9]{1,4}$", owner) \
                or not re.match(r"^[a-z]+(,[a-z]+)*$", modes):
            raise InputError(f"onleesbare regel in --list-modules: {line.strip()[:80]!r}")
        modules.append({"id": mod_id, "type": mod_type, "owner": owner, "modes": modes.split(",")})
    if not modules:
        raise InputError("modulelijst zonder modules")
    if len({m["id"] for m in modules}) != len(modules):
        raise InputError("module dubbel in --list-modules")
    return modules


def cmd_modules(path):
    try:
        with open(path, encoding="utf-8") as handle:
            modules = parse_module_list(handle.read(MAX_INPUT))
    except (OSError, UnicodeDecodeError, InputError) as exc:
        emit("modulelijst", "failed", f"--list-modules onleesbaar: {exc}")
        return 1
    chain = [m for m in modules if "full" in m["modes"]]
    missing = [m for m in chain if m["type"] == "gepland"]
    for module in missing:
        emit(f"module-{module['id'].replace('_', '-')}", "not_implemented",
             f"fase '{module['id']}' van {module['owner']} is nog niet geïntegreerd (gepland)")
    if missing:
        emit("modulelijst", "not_implemented",
             f"{len(missing)} van {len(chain)} fasen van de volledige keten nog niet geïntegreerd")
        return 7
    emit("modulelijst", "passed", f"alle {len(chain)} fasen van de volledige keten zijn modules")
    return 0


# --- rapport ---------------------------------------------------------------------------


def _index(steps, step_id):
    return [i for i, s in enumerate(steps) if s.get("id") == step_id]


def _audit(checks, module, label):
    """Onderscheidt een geldige audit met afwijkingen van een onvolledige audit."""
    own = [c for c in checks if c.get("module") == module]
    if not own:
        return "failed", f"{label}: geen auditcontroles in het rapport (onvolledige audit)"
    critical = [c for c in own if c.get("severity") == "critical" and c.get("ok") is not True]
    deviations = [c for c in own if c.get("severity") == "warning" and c.get("ok") is not True]
    if critical:
        ids = ", ".join(str(c.get("id")) for c in critical[:5])
        return "failed", f"{label}: onvolledige of mislukte audit ({ids})"
    return "passed", f"{label}: geldige audit, {len(deviations)} CIS-afwijking(en) als waarschuwing"


def cmd_report(path, phase, previous):
    prefix = f"rapport-{phase}"
    try:
        report = load_json(path)
        if not isinstance(report, dict):
            raise InputError("rapport is geen JSON-object")
        if report.get("schema_version") != 1 or not isinstance(report.get("run_id"), str) \
                or not RUN_ID_RE.match(report["run_id"]) \
                or not isinstance(report.get("steps"), list) \
                or not isinstance(report.get("checks"), list) \
                or not isinstance(report.get("status"), str) \
                or not all(isinstance(s, dict) for s in report["steps"]) \
                or not all(isinstance(c, dict) for c in report["checks"]):
            raise InputError("schema_version, run_id, status, steps of checks ontbreekt of is ongeldig")
    except InputError as exc:
        emit(f"{prefix}-schema", "failed", str(exc))
        return 1
    results = [emit(f"{prefix}-schema", "passed", f"run {report['run_id']}")]
    steps, checks, status = report["steps"], report["checks"], report["status"]

    if report.get("mode") != "full":
        results.append(emit(f"{prefix}-modus", "failed", f"verwacht mode=full, kreeg {report.get('mode')!r}"))

    reboot = report.get("reboot") if isinstance(report.get("reboot"), dict) else {}
    if phase == "fault":
        ok = status == FAULT_EXPECTED
        results.append(emit(f"{prefix}-status", "passed" if ok else "failed",
                            f"status {status!r} na foutinjectie (verwacht 'failed', nooit gereed)"))
        return 0 if all(r == "passed" for r in results) else 1
    allowed = ("validated",) if phase == "postboot" else ("validated", "reboot_required")
    if status not in allowed:
        results.append(emit(f"{prefix}-status", "failed", f"status {status!r}, verwacht {' of '.join(allowed)}"))
    elif (status == "reboot_required") != (reboot.get("required") is True):
        results.append(emit(f"{prefix}-status", "failed", "status en reboot.required spreken elkaar tegen"))
    else:
        results.append(emit(f"{prefix}-status", "passed", status))

    bad = [s for s in steps if s.get("status") not in OK_STEP
           and not (s.get("id") in ON_REQUEST_MODULES and s.get("status") == "skipped")]
    if bad:
        detail = ", ".join(f"{s.get('id')}={s.get('status')}" for s in bad[:8])
        results.append(emit(f"{prefix}-stappen", "failed", f"stappen niet geslaagd: {detail}"))
    else:
        results.append(emit(f"{prefix}-stappen", "passed", f"{len(steps)} stappen ok of waarschuwing"))

    critical = [c for c in checks if c.get("severity") == "critical" and c.get("ok") is not True]
    if critical:
        results.append(emit(f"{prefix}-kritiek", "failed",
                            f"{len(critical)} kritieke controle(s) mislukt bij status {status}"))
    else:
        results.append(emit(f"{prefix}-kritiek", "passed", "geen mislukte kritieke controles"))

    if phase == "postboot":
        section = (report.get("sections") or {}).get("revalidation") if isinstance(report.get("sections"), dict) else None
        if not isinstance(section, dict) or not previous or section.get("previous_run_id") != previous:
            results.append(emit("hervalidatie-rapport", "failed",
                                "geen sectie revalidation met previous_run_id van de run vóór de herstart"))
        else:
            results.append(emit("hervalidatie-rapport", "passed", f"hervalidatie van run {previous}"))
        results.append(emit(*(("audit-postboot",) + _audit(checks, "cis_postboot", "post-reboot-audit"))))
        return 0 if all(r == "passed" for r in results) else 1

    # B10: iedere volledige run eerst de USG-fix, geen fix achteraf.
    fixes = _index(steps, "cis")
    order = []
    if len(fixes) != 1:
        order.append(f"verwacht precies één stap 'cis' (USG-fix), gevonden {len(fixes)}")
    baseline, final = _index(steps, "cis_baseline"), _index(steps, "cis_audit")
    if len(baseline) != 1 or len(final) != 1:
        order.append("baseline- of eindaudit ontbreekt of komt dubbel voor")
    config = {m: _index(steps, m) for m in CONFIG_MODULES}
    absent = [m for m, idx in config.items() if len(idx) != 1]
    if absent:
        order.append(f"configuratiestappen ontbreken of dubbel: {', '.join(absent)}")
    if not order:
        positions = [i for idx in config.values() for i in idx]
        if not fixes[0] < baseline[0] < min(positions):
            order.append("USG-fix en baseline-audit moeten vóór alle Primous-configuratie komen")
        if max(positions) > final[0]:
            order.append("eindaudit moet na alle Primous-configuratie komen")
    if order:
        results.append(emit("b10-volgorde", "failed", "; ".join(order)))
    else:
        results.append(emit("b10-volgorde", "passed", "USG-fix, baseline-audit, configuratie, eindaudit"))
    results.append(emit(*(("audit-baseline",) + _audit(checks, "cis_baseline", "baseline-audit"))))
    results.append(emit(*(("audit-eind",) + _audit(checks, "cis_audit", "eindaudit"))))
    comparison = (report.get("sections") or {}).get("cis_audit") if isinstance(report.get("sections"), dict) else None
    if not isinstance(comparison, dict) or "comparison" not in comparison:
        results.append(emit("audit-vergelijking", "failed", "geen vergelijking baseline/eind in sections.cis_audit"))
    else:
        results.append(emit("audit-vergelijking", "passed", "vergelijking baseline/eind aanwezig"))
    return 0 if all(r == "passed" for r in results) else 1


# --- samenvatting per matrixcel -----------------------------------------------------------


def cmd_summarize(args):
    problems = []
    data = {"schema_version": 1, "sha": args.sha, "ubuntu": args.ubuntu, "scenarios": {}}
    try:
        if not SHA_RE.match(args.sha):
            raise InputError("ongeldige SHA")
        if not VERSION_RE.match(args.ubuntu):
            raise InputError("ongeldige Ubuntu-versie")
        required = load_manifest(args.manifest)["release_scenarios"]
    except InputError as exc:
        problems.append(str(exc))
        required = []
    seen = {}
    for directory in args.results:
        path = os.path.join(directory, "result.json")
        try:
            result = load_json(path)
            if not isinstance(result, dict) or not isinstance(result.get("scenario"), str):
                raise InputError("geen scenario in result.json")
        except InputError as exc:
            problems.append(f"{directory}: {exc}")
            continue
        name = result["scenario"]
        if name in seen:
            problems.append(f"scenario '{name}' heeft meerdere resultaten")
        seen[name] = result
        entry = {key: result.get(key) for key in
                 ("status", "reason", "ubuntu", "source", "candidate", "counts_as_acceptance",
                  "run_id", "started", "finished", "image_sha256", "pro_detach", "cleanup")}
        entry["checks"] = [{k: c.get(k) for k in ("name", "status", "detail")}
                           for c in result.get("checks", []) if isinstance(c, dict)]
        data["scenarios"][name] = entry
    for name in required:
        result = seen.get(name)
        if result is None:
            problems.append(f"verplicht scenario '{name}' heeft geen resultaat (ontbreekt)")
            continue
        if result.get("status") != "passed":
            problems.append(f"scenario '{name}': status {result.get('status')!r}"
                            f"{' (' + str(result.get('reason')) + ')' if result.get('reason') else ''}")
        if result.get("counts_as_acceptance") is not True or result.get("candidate") is not False:
            problems.append(f"scenario '{name}' telt niet als acceptatie (kandidaat of niet geslaagd)")
        if result.get("source") != f"git:{args.sha}":
            problems.append(f"scenario '{name}' testte {result.get('source')!r}, niet git:{args.sha} (verouderd of andere code)")
        if result.get("ubuntu") != args.ubuntu:
            problems.append(f"scenario '{name}' draaide op Ubuntu {result.get('ubuntu')!r}, niet {args.ubuntu}")
    data["decision"] = "passed" if not problems else "failed"
    data["problems"] = problems
    out_dir = os.path.dirname(os.path.abspath(args.out))
    if not os.path.isdir(out_dir):
        print(f"FOUT: map voor {args.out} bestaat niet", file=sys.stderr)
        return 1
    with open(args.out, "w", encoding="utf-8") as handle:
        json.dump(data, handle, ensure_ascii=False, indent=2, sort_keys=True)
        handle.write("\n")
    for problem in problems:
        print(f"MISLUKT: {problem}")
    print(f"Acceptatie Ubuntu {args.ubuntu} op {args.sha}: {data['decision']}")
    return 0 if not problems else 1


def main(argv):
    try:
        if len(argv) == 4 and argv[0] == "manifest":
            return cmd_manifest(argv[1], argv[2], argv[3])
        if len(argv) == 2 and argv[0] == "release-scenarios":
            for name in load_manifest(argv[1])["release_scenarios"]:
                print(name)
            return 0
        if len(argv) == 2 and argv[0] == "modules":
            return cmd_modules(argv[1])
        if len(argv) == 2 and argv[0] == "run-id":
            report = load_json(argv[1])
            run_id = report.get("run_id") if isinstance(report, dict) else None
            if not isinstance(run_id, str) or not RUN_ID_RE.match(run_id):
                raise InputError("rapport zonder geldig run_id")
            print(run_id)
            return 0
        if len(argv) in (3, 4) and argv[0] == "report" and argv[2] in ("first", "second", "fault", "postboot"):
            previous = argv[3] if len(argv) == 4 else ""
            if previous and not RUN_ID_RE.match(previous):
                raise InputError("ongeldig vorig run-ID")
            return cmd_report(argv[1], argv[2], previous)
        if argv and argv[0] == "summarize":
            parser = argparse.ArgumentParser(prog="acceptance.py summarize")
            for option in ("--manifest", "--sha", "--ubuntu", "--out"):
                parser.add_argument(option, required=True)
            parser.add_argument("results", nargs="*")
            return cmd_summarize(parser.parse_args(argv[1:]))
    except InputError as exc:
        print(f"FOUT: {exc}", file=sys.stderr)
        return 1
    print(__doc__.strip(), file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
