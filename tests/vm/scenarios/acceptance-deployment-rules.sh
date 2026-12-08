# shellcheck shell=bash
# Scenario "acceptance-deployment-rules" (#13): Deploymentuitbreiding behouden na bootstrap, tweede run en herstart.
# Fasen en poorten: tests/acceptance/lib.sh; overzicht: tests/acceptance/scenarios.json.
# Zolang niet alle fasen van de volledige keten geïntegreerd zijn of het testkanaal niet
# firewallbestendig is: not_implemented (exitcode 7), nooit geslaagd. Vereist Ubuntu Pro
# (alleen via de environment ubuntu-pro op main, B7); zonder token: not_run.

# shellcheck disable=SC2034 # gelezen door run.sh
SCENARIO_DESCRIPTION="Deploymentuitbreiding behouden na bootstrap, tweede run en herstart"
# shellcheck disable=SC2034
SCENARIO_REQUIRES=(pro)

# shellcheck source=/dev/null
. "$VM_LIB/../../acceptance/lib.sh"

scenario_main() {
    acc_run bootstrap second_run reboot
}
