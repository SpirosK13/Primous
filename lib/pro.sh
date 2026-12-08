# shellcheck shell=bash
# lib/pro.sh — gedeelde, alleen-lezende hulpfuncties voor Ubuntu Pro en USG.
# Gebruikt door de modules pro (#7), usg, cis en cis_audit (#8).
#
# Bij 'source' wordt niets uitgevoerd.

[[ -z "${_PRIMOUS_PRO_LOADED:-}" ]] || return 0
_PRIMOUS_PRO_LOADED=1

# Vast profiel: Primous gebruikt altijd CIS Level 1 Workstation, zonder tailoring.
# shellcheck disable=SC2034 # gebruikt door modules
readonly CIS_PROFILE="cis_level1_workstation"

pro_status_json() { pro status --format json; }

# 0 als het systeem aan Ubuntu Pro gekoppeld is.
pro_is_attached() {
    pro_status_json | python3 -I -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("attached") else 1)'
}

# Status van een Pro-dienst (bijv. 'enabled'); leeg als die onbekend is.
pro_service_status() {
    pro_status_json | python3 -I -c '
import json, sys
for s in json.load(sys.stdin).get("services", []):
    if s.get("name") == sys.argv[1]:
        print(s.get("status", "")); break' "$1"
}
