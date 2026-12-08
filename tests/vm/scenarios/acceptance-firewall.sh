# shellcheck shell=bash
# Scenario "acceptance-firewall" (#13): Volledige bootstrap, daarna toegestaan en geweigerd netwerkverkeer (IPv4/IPv6).
# Fasen en poorten: tests/acceptance/lib.sh; overzicht: tests/acceptance/scenarios.json.
# Zolang niet alle fasen van de volledige keten geïntegreerd zijn of het testkanaal niet
# firewallbestendig is: not_implemented (exitcode 7), nooit geslaagd. Vereist Ubuntu Pro
# (alleen via de environment ubuntu-pro op main, B7); zonder token: not_run.

# shellcheck disable=SC2034 # gelezen door run.sh
SCENARIO_DESCRIPTION="Volledige bootstrap, daarna toegestaan en geweigerd netwerkverkeer (IPv4/IPv6)"
# shellcheck disable=SC2034
SCENARIO_REQUIRES=(pro)

# shellcheck source=/dev/null
. "$VM_LIB/../../acceptance/lib.sh"

scenario_main() {
    acc_run bootstrap firewall
}
