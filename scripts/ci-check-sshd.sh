#!/usr/bin/env bash
# Valideert de sshd-configuratie met 'sshd -t' (controle na de hardening in de
# workflow "Integratie CIS (Ubuntu Pro)").
#
#   scripts/ci-check-sshd.sh [--config BESTAND]
#
# 'sshd -t' vereist de privilege-separation-map /run/sshd. Die maakt systemd pas
# aan bij het starten van ssh.service (RuntimeDirectory=sshd). Op een systeem
# waar ssh niet draait, zoals een GitHub-runner, ontbreekt de map. sshd -t meldt
# dan "Missing privilege separation directory: /run/sshd": een ontbrekende
# runtimevoorwaarde, geen ongeldige configuratie.
#
# Ontbreekt de map, dan maakt dit script haar tijdelijk aan (root, 0755, zoals
# systemd), valideert en verwijdert haar daarna weer. SSH wordt niet gestart of
# ingeschakeld; de configuratie wordt niet gewijzigd.
#
# Exitcode 0: configuratie geldig, of sshd niet geïnstalleerd (melding).
# Exitcode 1: configuratie ongeldig, of de validatie kon niet worden uitgevoerd.
set -euo pipefail

config=""
case "$#:${1:-}" in
0:) ;;
2:--config) config="$2" ;;
*)
    echo "Gebruik: $0 [--config BESTAND]" >&2
    exit 2
    ;;
esac

# Alleen voor de unittests: een andere locatie dan /run/sshd.
rundir="${PRIMOUS_TEST_SSHD_RUNDIR:-/run/sshd}"

if ! sshd_bin="$(command -v sshd)"; then
    echo "sshd is niet geïnstalleerd; er is geen SSH-configuratie om te valideren."
    exit 0
fi

created=0
cleanup() {
    if [[ $created -eq 1 ]]; then
        if ! sudo rmdir -- "$rundir"; then
            echo "::warning::De tijdelijk aangemaakte map $rundir kon niet worden verwijderd."
        fi
    fi
}
trap cleanup EXIT

if [[ ! -d "$rundir" ]]; then
    echo "Runtimevoorwaarde: $rundir ontbreekt (ssh draait niet); tijdelijk aanmaken voor de validatie."
    if ! sudo mkdir -m 0755 -- "$rundir"; then
        echo "::error::Kan $rundir niet aanmaken; de sshd-configuratie is niet gevalideerd."
        exit 1
    fi
    created=1
fi

args=(-t)
if [[ -n "$config" ]]; then
    args+=(-f "$config")
fi

rc=0
sudo "$sshd_bin" "${args[@]}" || rc=$?
if [[ $rc -ne 0 ]]; then
    echo "::error::De sshd-configuratie is ongeldig (sshd -t gaf code $rc)."
    exit 1
fi
echo "sshd-configuratie geldig"
