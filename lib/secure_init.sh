# shellcheck shell=bash
# lib/secure_init.sh — geïntegreerde veilige initialisatie van klok, DNS, pakketvertrouwen
# en NTS in de fase "minimale veilige netwerkvoorbereiding" (issue #18, besluit B5).
# Alleen functies; `source` heeft geen bijwerkingen. Vereist lib/nts.sh.
#
# Eigenaar: #18. Aangeroepen door de orchestrator (#7) in de fase "minimale veilige
# netwerkvoorbereiding"; modules roepen elkaar niet aan. De initiële modi van DNS (#17) en
# pakketvertrouwen (#21) worden via hun interfacefuncties gebruikt:
#   #17: dns_initial_apply, dns_initial_validate              (lib/dns.sh)
#   #21: apt_initial_apply, apt_initial_validate, apt_trusted_install PAKKET...
#        (voorstel; de namen worden door #21 vastgesteld)
# Ontbreekt een interface, dan meldt de stap not_implemented en stopt de initialisatie
# (fail closed). Geen enkele stap verzwakt validatie: geen onversleutelde DNS, geen NTP
# zonder NTS, geen uitgeschakelde of versoepelde certificaatvalidatie.
#
#   secure_init_run   0 alleen als NTS-synchronisatie is vastgesteld en DNS en APT onder
#                     betrouwbare tijd opnieuw zijn gevalideerd; anders 1 (kritiek)

secure_init__step() {
    nts__log INFO "veilige initialisatie: $1"
}

secure_init__need() {
    local issue="$1"
    shift
    if ! declare -F "$@" >/dev/null; then
        nts__log ERROR "not_implemented: interface van $issue ontbreekt ($*); veilige initialisatie gestopt"
        return 1
    fi
}

secure_init_run() {
    local plausible
    # 1. Inventarisatie (alleen lezen) en klokaannemelijkheid (B5).
    secure_init__step "klokaannemelijkheid"
    if plausible="$(nts_clock_plausible)"; then
        nts__log INFO "klok aannemelijk: $plausible"
    else
        nts__log WARN "klok niet aannemelijk: ${plausible:-onbekend}"
        if ! nts_manual_clock_correction; then
            nts__log ERROR "geen voldoende betrouwbare initiële klok; uitvoering gestopt (B5)"
            return 1
        fi
    fi

    # 2. Initiële DNS-modus (#17): strict DoT + lokale DNSSEC. Faalt die door certificaat-
    #    of handtekeningtijden, dan is dat een kloksignaal; nooit een andere DNS-modus.
    secure_init__step "initiële DNS-modus (#17)"
    secure_init__need "#17" dns_initial_apply dns_initial_validate || return 1
    dns_initial_apply || {
        nts__log ERROR "initiële DNS-modus mislukt; controleer de klok (B5); geen fallback"
        return 1
    }

    # 3. Initieel pakketvertrouwen (#21): HTTPS + Signed-By; Check-Date blijft aan.
    secure_init__step "initieel pakketvertrouwen (#21)"
    secure_init__need "#21" apt_initial_apply apt_initial_validate || return 1
    apt_initial_apply || return 1

    # 4. Ontbrekende software alleen via de vertrouwde route (#21; M-NTS1).
    if ! nts__sys chronyd --version >/dev/null 2>&1; then
        secure_init__step "chrony installeren via vertrouwde pakketroute (M-NTS1)"
        secure_init__need "#21" apt_trusted_install || return 1
        apt_trusted_install chrony || return 1
    fi

    # 5. Chrony met uitsluitend NTS en wachten op vastgestelde synchronisatie.
    secure_init__step "chrony met NTS"
    nts_chrony_apply || return 1
    nts_wait_sync >/dev/null || {
        nts__log ERROR "geen NTS-synchronisatie tijdens bootstrap: kritiek (B5)"
        return 1
    }

    # 6. Hervalidatie onder betrouwbare tijd.
    secure_init__step "hervalidatie DNS en pakketvertrouwen onder NTS-tijd"
    dns_initial_validate || return 1
    apt_initial_validate || return 1
    nts__log INFO "veilige initialisatie geslaagd; klokvertrouwen: nts"
}
