# shellcheck shell=bash
# Scenario "pro-usg-audit" (#25): koppelt de VM aan Ubuntu Pro, installeert USG, voert
# `usg audit` uit en ontkoppelt. Vereist een Pro-token (alleen via de environment
# ubuntu-pro op main, B7); zonder token: not_run, nooit geslaagd. Ontkoppelen gebeurt
# hier expliciet en daarnaast altijd in de opruimfase (ook bij fouten en timeouts).
# Nog niet in een echte VM gevalideerd (zie docs/TESTING.md).

# shellcheck disable=SC2034 # gelezen door run.sh
SCENARIO_DESCRIPTION="Ubuntu Pro koppelen, usg audit, ontkoppelen"
# shellcheck disable=SC2034
SCENARIO_REQUIRES=(pro)

scenario_main() {
    vm_collect /var/lib/usg
    if vm_pro_attach usg; then
        vm_check pro-attach passed
    else
        vm_check pro-attach failed "zie pro-attach.log in de artefacten"
        return 0
    fi
    if vm_exec_root 'DEBIAN_FRONTEND=noninteractive apt-get install -y -qq usg' </dev/null >/dev/null; then
        vm_check usg-installatie passed
    else
        vm_check usg-installatie failed
        return 0
    fi
    # Een geldige audit met afwijkingen is geen infrastructuurfout: alleen het
    # ontbreken van een resultaatbestand telt hier als fout.
    if vm_exec_root 'usg audit cis_level1_workstation </dev/null >/var/log/primous-test/usg-audit.log 2>&1; ls /var/lib/usg/usg-results-*.xml >/dev/null' </dev/null; then
        vm_check usg-audit passed "auditresultaat aanwezig"
    else
        vm_check usg-audit failed "geen auditresultaat (zie usg-audit.log)"
    fi
    if vm_pro_detach; then
        vm_check pro-detach passed
    else
        vm_check pro-detach failed "handmatig verwijderen in het Ubuntu Pro-dashboard"
    fi
}
