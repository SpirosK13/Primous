# shellcheck shell=bash
# Scenario "reboot" (#25), skelet: herstart met hervatting van de testsessie en een
# LUKS-testvolume (loopbackbestand in de VM, nooit op de host) dat na de herstart
# opnieuw wordt ontgrendeld. Een LUKS-versleuteld systeemvolume met ontgrendeling via
# de seriële console is nog niet geïmplementeerd (not_implemented; zie docs/TESTING.md).

# shellcheck disable=SC2034 # gelezen door run.sh
SCENARIO_DESCRIPTION="Herstart met hervatting en LUKS-testvolume"
# shellcheck disable=SC2034
SCENARIO_REQUIRES=(luks)

scenario_main() {
    local before after content
    if vm_luks_create data &&
        vm_exec_root 'printf primous-reboot-marker >/mnt/primous-test-data/marker' </dev/null; then
        vm_check luks-aanmaken passed "LUKS2-testvolume als bestand in de VM"
    else
        vm_check luks-aanmaken failed
        return 0
    fi

    before="$(vm_boot_id)" || before=""
    if vm_reboot; then
        after="$(vm_boot_id)" || after=""
        if [[ -n "$before" && -n "$after" && "$before" != "$after" ]]; then
            vm_check herstart passed "nieuw boot-ID na herstart"
        else
            vm_check herstart failed "boot-ID ongewijzigd of onbekend"
        fi
    else
        vm_check herstart failed "herstart mislukt of timeout (hangende boot)"
        return 0
    fi

    if vm_luks_open data && content="$(vm_exec_root 'cat /mnt/primous-test-data/marker' </dev/null)" &&
        [[ "$content" == "primous-reboot-marker" ]]; then
        vm_check luks-na-herstart passed "testvolume ontgrendeld en inhoud intact"
    else
        vm_check luks-na-herstart failed
    fi

    vm_check luks-systeemvolume not_implemented "LUKS-systeemvolume met ontgrendeling via de seriële console volgt (autoinstall-image, #25)"
}
