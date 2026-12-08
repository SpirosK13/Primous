# shellcheck shell=bash
# modules/cis_audit.sh — CIS-audit met 'usg audit' en validatie van het XCCDF-rapport.
# Inhoudelijke eigenaar: #8. Verplaatst uit bootstrap.sh zonder gedragswijziging; dit
# is de huidige (eind)audit. Een afzonderlijke baseline-audit en de vergelijking per
# regel zijn gepland in #8. Modulecontract: docs/INTERFACES.md.

_CIS_AUDIT_VALID=0

mod_cis_audit_describe() { echo "CIS-audit: usg audit $CIS_PROFILE met validatie van het XML-rapport"; }
mod_cis_audit_requires() { echo usg; }
mod_cis_audit_preflight() { :; }

mod_cis_audit_plan() {
    echo "CIS-audit: usg audit $CIS_PROFILE; rapport in /var/lib/usg"
}

# Leest een XCCDF/ARF-resultaatbestand (OpenSCAP, gebruikt door USG) en drukt
# "pass fail error" af. Faalt als het bestand geen volledige XML is of geen
# uitgevoerde regels bevat.
_cis_audit_xml_summary() {
    python3 -I - "$1" <<'PY'
import sys
import xml.etree.ElementTree as ET

try:
    root = ET.parse(sys.argv[1]).getroot()
except (ET.ParseError, OSError) as e:
    sys.exit(f"onleesbaar of onvolledig: {e}")

counts = {}
for el in root.iter():
    if el.tag.rsplit("}", 1)[-1] != "rule-result":
        continue
    res = next((c.text or "" for c in el if c.tag.rsplit("}", 1)[-1] == "result"), "")
    res = res.strip()
    if not res:
        sys.exit("rule-result zonder uitslag")
    counts[res] = counts.get(res, 0) + 1

evaluated = sum(n for r, n in counts.items() if r != "notselected")
if evaluated == 0:
    sys.exit("bevat geen uitgevoerde CIS-regels")
print(counts.get("pass", 0), counts.get("fail", 0), counts.get("error", 0) + counts.get("unknown", 0))
PY
}

# Voert usg audit uit en onderscheidt twee soorten mislukking:
# - de audit is uitgevoerd, maar niet alle regels slagen: waarschuwing;
# - de audit is niet (volledig) uitgevoerd: fatale fout.
# De exitcodes van usg audit zijn niet gedocumenteerd. Daarom moet er een nieuw,
# geldig XML-rapport in de resultatenmap staan met uitgevoerde regels; de uitslagen
# daarin bepalen of er een waarschuwing komt.
mod_cis_audit_apply() {
    local results marker rc=0 xmls xml summary err="" pass fail errors
    results="$(core_path /var/lib/usg)"
    step "CIS-controle (usg audit)"
    echo "Controle uitvoeren (usg audit)"
    marker="$(mktemp)"
    core_cleanup_add "$marker"
    usg audit "$CIS_PROFILE" || rc=$?
    xmls="$(find "$results" -maxdepth 1 -type f -name '*.xml' -newer "$marker" 2>/dev/null || true)"
    rm -f -- "$marker"

    [[ -n "$xmls" ]] ||
        die "usg audit heeft geen nieuw XML-rapport gemaakt in $results (exitcode $rc); de audit is niet uitgevoerd."

    while IFS= read -r xml; do
        if summary="$(_cis_audit_xml_summary "$xml" 2>&1)"; then
            echo "Rapport: $xml"
            read -r pass fail errors <<<"$summary"
            echo "Uitslag: $pass geslaagd, $fail niet geslaagd, $errors fout/onbekend"
            if [[ $fail -gt 0 || $errors -gt 0 ]]; then
                warn "Niet alle CIS-regels zijn geslaagd; zie het rapport."
            elif [[ $rc -ne 0 ]]; then
                warn "usg audit gaf exitcode $rc, maar het rapport toont geen mislukte regels."
            fi
            _CIS_AUDIT_VALID=1
            return 0
        fi
        err="$summary"
    done <<<"$xmls"

    die "Het auditrapport is ongeldig ($err; exitcode $rc); de audit is niet volledig uitgevoerd."
}

# Alleen lezen: slaagt alleen als in deze uitvoering een geldig auditrapport is gelezen.
mod_cis_audit_validate() {
    [[ $_CIS_AUDIT_VALID -eq 1 ]] || {
        error "Er is in deze uitvoering geen geldig CIS-auditrapport gelezen."
        return 1
    }
}
