# shellcheck shell=bash
# lib/cis.sh — gedeelde CIS-auditfuncties: auditfasen, opslag per uitvoering, vergelijking
# per regel en de herauditinterface. Eigenaar: #8 (CIS-hardening, audits en
# auditvergelijking, B4/B10). Contract: docs/INTERFACES.md (CIS-audit en
# auditvergelijking).
#
# Bij 'source' worden alleen functies en constanten gedefinieerd; er wordt niets
# uitgevoerd en niets gewijzigd. Vereist lib/core.sh en lib/pro.sh (CIS_PROFILE).
#
# De uitkomst van een audit wordt nooit afgeleid uit de exitcode van usg: USG geeft ook
# bij mislukte regels exitcode 0. lib/py/cis_results.py leest het XCCDF-resultaatbestand
# en past de volledigheidscriteria toe.

[[ -z "${_PRIMOUS_CIS_LOADED:-}" ]] || return 0
_PRIMOUS_CIS_LOADED=1

readonly CIS_PHASES="baseline final post-reboot diagnostic"

_cis_py() { python3 -I "$PRIMOUS_ROOT/lib/py/cis_results.py" "$@"; }
cis_policy_file() { printf '%s\n' "$PRIMOUS_ROOT/policy/cis.json"; }

# Alleen lezen: het CIS-beleid is geldig en gelijk aan het vaste profiel, zonder
# tailoring. Waarschuwt als er een USG-default-tailoring bestaat (die Primous nooit
# gebruikt: het profiel wordt altijd expliciet meegegeven).
cis_policy_check() {
    local line profile tailoring
    line="$(_cis_py policy "$(cis_policy_file)")" || {
        error "Het CIS-beleid $(cis_policy_file) is ongeldig."
        return 1
    }
    IFS=$'\t' read -r profile tailoring _ <<<"$line"
    if [[ "$profile" != "$CIS_PROFILE" || "$tailoring" != "none" ]]; then
        error "Het CIS-beleid ($profile, tailoring $tailoring) wijkt af van het vaste profiel $CIS_PROFILE zonder tailoring."
        return 1
    fi
    if [[ -e "$(core_path /etc/usg/default-tailoring.xml)" ]]; then
        warn "Er bestaat een USG-default-tailoring (/etc/usg/default-tailoring.xml); Primous gebruikt die niet en geeft altijd het profiel $CIS_PROFILE mee."
    fi
}

# Map met de auditrapporten van één uitvoering: $PRIMOUS_STATE_DIR/cis/<run-id>.
cis_run_dir() { printf '%s/cis/%s\n' "$PRIMOUS_STATE_DIR" "$1"; }

# _cis_private_dir MAP [bestaand]: maakt MAP met modus 0700 als die nog niet bestaat en
# weigert symlinks, vreemde eigenaren en (zonder 'bestaand') ruimere rechten dan 0700.
# Met 'bestaand' (de gedeelde map PRIMOUS_STATE_DIR) mag een bestaande map niet
# schrijfbaar zijn voor groep of anderen; de rechten worden dan niet gewijzigd.
_cis_private_dir() {
    local dir="$1" shared="${2:-}" mode
    if [[ -L "$dir" ]]; then
        die "$dir is een symlink; geweigerd."
    fi
    if [[ ! -d "$dir" ]]; then
        (umask 077 && mkdir -- "$dir") || die "Kan $dir niet aanmaken."
    fi
    [[ "$(stat -c '%u' -- "$dir")" == "$EUID" ]] || die "$dir is niet van uid $EUID; geweigerd."
    mode="$(stat -c '%a' -- "$dir")"
    if [[ -n "$shared" ]]; then
        (((8#$mode & 8#022) == 0)) || die "$dir is schrijfbaar voor groep of anderen; geweigerd."
    elif [[ "$mode" != "700" ]]; then
        die "$dir heeft rechten $mode; vereist is 700."
    fi
}

_cis_valid_phase() { [[ " $CIS_PHASES " == *" $1 "* ]]; }

# cis_audit_phase RUN_ID FASE
# Voert 'usg audit' uit met een uniek resultaatpad voor deze uitvoering en fase en
# valideert het rapport. Bij een geldige, volledige audit (ook met afwijkingen) is de
# returncode 0 en staat de samenvatting in <rundir>/<fase>/summary.json. Een ontbrekend,
# oud, verkeerd, ongeldig of onvolledig rapport stopt de uitvoering (die, exitcode 1).
# Een fase kan per uitvoering maar één keer worden uitgevoerd.
cis_audit_phase() {
    local run_id="$1" phase="$2" run_dir dir start rc=0 out line pass fail na unassessed info
    _cis_valid_phase "$phase" || die "Onbekende auditfase '$phase'."
    [[ "$run_id" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$ ]] || die "Ongeldig uitvoerings-ID '$run_id'."
    _cis_private_dir "$PRIMOUS_STATE_DIR" bestaand
    _cis_private_dir "$PRIMOUS_STATE_DIR/cis"
    run_dir="$(cis_run_dir "$run_id")"
    _cis_private_dir "$run_dir"
    dir="$run_dir/$phase"
    if [[ -e "$dir" || -L "$dir" ]]; then
        die "De auditfase '$phase' is voor uitvoering $run_id al uitgevoerd; een rapport wordt nooit hergebruikt of overschreven."
    fi
    (umask 077 && mkdir -- "$dir") || die "Kan $dir niet aanmaken."

    echo "CIS-audit, fase $phase (usg audit $CIS_PROFILE)"
    start="$(date +%s)"
    usg audit "$CIS_PROFILE" --results-file "$dir/results.xml" --html-file "$dir/report.html" || rc=$?
    if [[ $rc -ne 0 ]]; then
        printf 'usg audit gaf exitcode %s\n' "$rc" >"$dir/usg-exitcode"
        die "usg audit (fase $phase) gaf exitcode $rc: USG of OpenSCAP is niet correct uitgevoerd; de audit telt niet."
    fi
    if ! out="$(_cis_py summarize --policy "$(cis_policy_file)" --results "$dir/results.xml" \
        --run-id "$run_id" --phase "$phase" --not-before "$start" --owner-uid "$EUID" \
        --out "$dir/summary.json" 2>&1)"; then
        die "Het auditrapport (fase $phase) is ongeldig of onvolledig: $out"
    fi
    line="${out%%$'\n'*}"
    read -r pass fail na unassessed info <<<"$line"
    echo "Rapport: $dir/results.xml"
    echo "Uitslag ($phase): $pass geslaagd, $fail niet geslaagd, $na niet van toepassing, $unassessed niet beoordeeld, $info informatief"
    if [[ $fail -gt 0 ]]; then
        warn "Niet alle CIS-regels zijn geslaagd ($fail afwijkingen); zie het rapport. Geldige CIS-afwijkingen zijn een waarschuwing."
    fi
    if [[ $unassessed -gt 0 ]]; then
        warn "$unassessed CIS-regels zijn niet beoordeeld (notchecked, error of unknown); de uitslag is daar onzeker."
    fi
}

# cis_compare RUN_ID VAN NAAR
# Vergelijkt twee volledige audits van dezelfde uitvoering per regel en schrijft
# <rundir>/compare-VAN-NAAR.json. Onbedoelde regressies worden expliciet gemeld
# (waarschuwing, zie M8-6). Niet vergelijkbaar (andere regelset, benchmark of profiel,
# ontbrekende samenvatting): die.
cis_compare() {
    local run_id="$1" from="$2" to="$3" run_dir out line reg imp exist delib unc rule change note
    run_dir="$(cis_run_dir "$run_id")"
    if ! out="$(_cis_py compare --policy "$(cis_policy_file)" --before "$run_dir/$from/summary.json" \
        --after "$run_dir/$to/summary.json" --out "$run_dir/compare-$from-$to.json" 2>&1)"; then
        die "De audits $from en $to zijn niet vergelijkbaar: $out"
    fi
    line="${out%%$'\n'*}"
    read -r reg imp exist delib unc <<<"$line"
    echo "Vergelijking $from -> $to: $reg onbedoelde regressies, $imp verbeteringen, $exist bestaande afwijkingen, $delib bewuste afwijkingen, $unc niet beoordeeld"
    if [[ $reg -gt 0 ]]; then
        warn "Onbedoelde CIS-regressies ($from -> $to):"
        while IFS=$'\t' read -r _ rule change note; do
            warn "  $rule ($change)${note:+ — $note}"
        done < <(sed 1d <<<"$out")
    fi
}

# cis_section RUN_ID: schrijft <rundir>/section.json (integratiepunt #11; zolang
# lib/py/report.py ontbreekt, is de rapportintegratie not_implemented).
cis_section() {
    local run_dir
    run_dir="$(cis_run_dir "$1")"
    _cis_py section --run-dir "$run_dir" --out "$run_dir/section.json" ||
        die "De rapportsectie cis kon niet worden samengesteld."
    echo "CIS-rapportsectie: $run_dir/section.json (opname in het JSON-rapport: not_implemented, #11)"
}

# cis_reaudit RUN_ID
# Herauditinterface voor de hervalidatie na een herstart (aanroeper en moment: #24;
# integrale test: #13). Vereist een volledige eindaudit ('final') van RUN_ID. Voert de
# fase 'post-reboot' uit en vergelijkt die met 'final'. De aanroeper houdt de lock
# 'primous' en heeft de runtimecontext (lib/core.sh) gezet. Stopt bij een ontbrekende,
# ongeldige of onvolledige audit met exitcode 1.
cis_reaudit() {
    local run_id="$1"
    [[ "$run_id" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$ ]] || die "Ongeldig uitvoerings-ID '$run_id'."
    [[ -f "$(cis_run_dir "$run_id")/final/summary.json" ]] ||
        die "Er is geen eindaudit van uitvoering $run_id; hervalidatie na herstart is niet mogelijk."
    cis_audit_phase "$run_id" post-reboot
    cis_compare "$run_id" final post-reboot
    cis_section "$run_id"
}
