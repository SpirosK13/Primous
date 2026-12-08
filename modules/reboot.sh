# shellcheck shell=bash
# modules/reboot.sh — herstartdetectie en melding; herstart nooit zelf.
# Inhoudelijke eigenaar: #24 (reboot_required, --reboot en hervalidatie).
# Verplaatst uit bootstrap.sh zonder gedragswijziging. Modulecontract: docs/INTERFACES.md.
#
# Afrondingshook: draait in iedere modus als laatste stap (ook bij --module).

mod_reboot_describe() { echo "Herstart: melden als een herstart nodig is (nooit automatisch herstarten)"; }
mod_reboot_requires() { :; }
mod_reboot_preflight() { :; }
mod_reboot_plan() { :; }

mod_reboot_apply() {
    if [[ -f "$(core_path /var/run/reboot-required)" || ${#PRIMOUS_REBOOT_REASONS[@]} -gt 0 ]]; then
        echo "Let op: een herstart is nodig om alle wijzigingen te laten ingaan."
    fi
}

mod_reboot_validate() { :; }
