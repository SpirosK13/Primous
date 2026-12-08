# shellcheck shell=bash
# modules/packages.sh — volledige APT-route: update, upgrade, dist-upgrade en
# autoremove --purge, zonder verplichte simulatie of aparte bevestiging.
# Eigenaar: #7 (pakketvertrouwen: #21, automatische updates: #22).
# Modulecontract: docs/INTERFACES.md.

mod_packages_describe() { echo "Pakketupdates: apt update, upgrade, dist-upgrade en autoremove --purge"; }
mod_packages_requires() { echo preflight; }

# De pakketstatus is consistent als 'dpkg --audit' niets meldt.
_packages_dpkg_consistent() {
    local out
    out="$(dpkg --audit 2>&1)" || {
        error "'dpkg --audit' kon niet worden uitgevoerd."
        return 1
    }
    if [[ -n "$out" ]]; then
        error "Het pakketbeheer is niet consistent ('dpkg --audit' meldt problemen). Los dit eerst op, bijv. met 'sudo dpkg --configure -a'."
        return 1
    fi
}

mod_packages_preflight() {
    command -v apt-get >/dev/null 2>&1 || {
        error "apt-get ontbreekt."
        return 1
    }
    _packages_dpkg_consistent
}

mod_packages_plan() {
    echo "Pakketten: apt update, upgrade, dist-upgrade en autoremove --purge (bestaande configuratiebestanden blijven behouden)"
}

mod_packages_apply() {
    step "Pakketlijsten bijwerken (apt update)"
    apt-get update

    step "Pakketten upgraden (apt upgrade)"
    apt-get "${PRIMOUS_APT_OPTS[@]}" upgrade

    step "Distributie-upgrade (apt dist-upgrade)"
    apt-get "${PRIMOUS_APT_OPTS[@]}" dist-upgrade

    step "Overbodige pakketten verwijderen (apt autoremove)"
    apt-get -y autoremove --purge
}

mod_packages_validate() { _packages_dpkg_consistent; }
