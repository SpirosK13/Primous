#!/usr/bin/env bash
# bootstrap.sh — werkt het systeem volledig bij via apt.
# Gebruik: ./bootstrap.sh   (vraagt zelf om sudo indien nodig)

set -euo pipefail

# Herstart via sudo als we geen root zijn
if [[ $EUID -ne 0 ]]; then
    exec sudo -- "$0" "$@"
fi

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

step "Pakketlijsten bijwerken (apt update)"
apt-get update

step "Pakketten upgraden (apt upgrade)"
apt-get "${APT_OPTS[@]}" upgrade

step "Distributie-upgrade (apt dist-upgrade)"
apt-get "${APT_OPTS[@]}" dist-upgrade

step "Overbodige pakketten verwijderen (apt autoremove)"
apt-get -y autoremove --purge

step "Klaar"
if [[ -f /var/run/reboot-required ]]; then
    echo "Let op: een herstart is nodig om de updates te voltooien."
fi
