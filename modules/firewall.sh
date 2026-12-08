# shellcheck shell=bash
# modules/firewall.sh — nftables-firewall (CIS nftables_ensure_default_deny_policy, B8).
# Eigenaar: #9 (firewallbeleid en geïntegreerde netwerkvalidatie). Modulecontract en
# netwerkcontract: docs/INTERFACES.md.
#
# Twee delen:
# 1. Overgangsfirewall (actief): installeert files/nftables/inet-filter.rules als
#    /etc/inet-filter.rules en maakt /etc/nftables.conf die alleen dat bestand laadt.
#    Inkomend en forward standaard weigeren; uitgaand policy drop, maar nog alle nieuwe
#    verbindingen toegestaan. De back-up gebruikt nog de eigen logica tot #10 de
#    gedeelde back-up levert (rebasepunt).
# 2. Strikte firewall (voorbereid, niet actief): lib/py/firewall.py bouwt uit
#    policy/network/*.json en /etc/primous/network.d/*.json een ruleset met default drop
#    voor input, output en forward. De preflight genereert en controleert die kandidaat
#    (nft -c) als er netwerkbeleid is; activeren meldt not_implemented tot #10, #17,
#    #18, #21 en #22 geïntegreerd zijn (zie docs/ARCHITECTURE.md, Firewall).

_FIREWALL_SKIPPED=0
# Strikte firewall: 'absent' (geen netwerkbeleid) of 'candidate' (gegenereerd en gecontroleerd).
_FIREWALL_STRICT="absent"
_FIREWALL_STRICT_WAITS="#10, #17, #18, #21 en #22"

mod_firewall_describe() { echo "Firewall: nftables standaard weigeren (input, forward, output) met syntaxcontrole, back-up en terugzetten; strikte uitgaande firewall voorbereid"; }
mod_firewall_requires() { echo preflight; }

_firewall_rules_src() { printf '%s\n' "$PRIMOUS_ROOT/files/nftables/inet-filter.rules"; }
_firewall_policy_dir() { printf '%s\n' "$PRIMOUS_ROOT/policy/network"; }
_firewall_py() { python3 -I "$PRIMOUS_ROOT/lib/py/firewall.py" "$@"; }

# Gemeenschappelijke bronopties van lib/py/firewall.py. Uitbreidingen in
# /etc/primous/network.d moeten van root zijn (in de testcontext: van de uitvoerende
# gebruiker, zoals bij secretbestanden).
_firewall_source_opts() {
    local owner=0
    if core_is_test_context; then
        owner="$EUID"
    fi
    printf '%s\0' --policy-dir "$(_firewall_policy_dir)" \
        --extra-dir "$(core_path /etc/primous/network.d)" --extra-owner "$owner"
}

# 0 als er netwerkbeleid van modules is (policy/network/*.json).
_firewall_has_policy() {
    local dir
    dir="$(_firewall_policy_dir)"
    [[ -d "$dir" ]] && compgen -G "$dir/*.json" >/dev/null
}

# Detecteert vooraf conflicterende firewallbeheerders, andere nftables-tabellen en het
# risico op SSH-buitensluiting. Alleen lezen.
_firewall_conflicts() {
    local tables foreign
    if systemctl is-active --quiet firewalld; then
        error "Firewall: firewalld is actief en beheert de firewall ook; schakel firewalld uit of kies één beheerder. Er is niets gewijzigd."
        return 1
    fi
    if tables="$(nft list tables 2>/dev/null)"; then
        foreign="$(grep -vx 'table inet filter' <<<"$tables" | sed '/^$/d' | paste -sd, - || true)"
        if [[ -n "$foreign" ]]; then
            warn "Firewall: andere nftables-tabellen gevonden ($foreign). De overgangsfirewall laadt met 'flush ruleset' en verwijdert die; de strikte firewall vervangt alleen 'inet filter'."
        fi
    fi
    if systemctl is-active --quiet ssh || [[ -n "${SSH_CONNECTION:-}" ]]; then
        warn "Firewall: SSH is actief. Inkomend verkeer wordt standaard geweigerd: een bestaande sessie blijft werken, nieuwe inkomende SSH-verbindingen worden geblokkeerd."
    fi
}

# Genereert de strikte ruleset in een tijdelijk bestand en controleert de syntax met
# 'nft -c' (wijzigt niets). Zet _FIREWALL_STRICT.
_firewall_strict_candidate() {
    local -a src
    local tmp arch
    if ! _firewall_has_policy; then
        _FIREWALL_STRICT="absent"
        return 0
    fi
    mapfile -d '' -t src < <(_firewall_source_opts)
    _firewall_py check "${src[@]}" >/dev/null || {
        error "Firewall: het netwerkbeleid is ongeldig (zie hierboven); er is niets gewijzigd."
        return 1
    }
    arch="$(dpkg --print-architecture)" || {
        error "Firewall: de architectuur kon niet worden bepaald."
        return 1
    }
    tmp="$(mktemp -d)"
    core_cleanup_add "$tmp"
    _firewall_py render "${src[@]}" --passwd "$(core_path /etc/passwd)" \
        --os-release "$(core_path /etc/os-release)" --arch "$arch" >"$tmp/primous.nft" || {
        error "Firewall: de strikte ruleset kon niet worden gegenereerd; er is niets gewijzigd."
        return 1
    }
    nft -c -f "$tmp/primous.nft" || {
        error "Firewall: de gegenereerde strikte ruleset is ongeldig volgens 'nft -c'; er is niets gewijzigd."
        return 1
    }
    _FIREWALL_STRICT="candidate"
}

mod_firewall_preflight() {
    [[ -f "$(_firewall_rules_src)" ]] || {
        error "Firewallregels ontbreken: $(_firewall_rules_src)"
        return 1
    }
    _firewall_conflicts
    _firewall_strict_candidate
}

mod_firewall_plan() {
    echo "Firewall: nftables op standaard weigeren (input, forward, output) in /etc/nftables.conf en"
    echo "          /etc/inet-filter.rules; syntaxcontrole vooraf, back-up en terugzetten bij een fout"
    if [[ "$_FIREWALL_STRICT" == "candidate" ]]; then
        echo "          strikte uitgaande firewall: kandidaat gegenereerd en gecontroleerd, nog niet"
        echo "          geactiveerd (not_implemented, wacht op $_FIREWALL_STRICT_WAITS)"
    else
        echo "          strikte uitgaande firewall: not_implemented (geen netwerkbeleid; wacht op $_FIREWALL_STRICT_WAITS)"
    fi
}

# Inhoud van nftables.conf die alleen het opgegeven regelbestand laadt.
_firewall_nft_conf() {
    printf '#!/usr/sbin/nft -f\n# Beheerd door primous bootstrap.sh; regels staan in %s\n\nflush ruleset\n\ninclude "%s"\n' "$1" "$1"
}

# 0 als de input-, forward- en output-chain 'policy drop' hebben.
_firewall_policy_drop_active() {
    local ruleset hook
    ruleset="$(nft list ruleset)" || return 1
    for hook in input forward output; do
        grep "hook $hook" <<<"$ruleset" | grep -qw 'policy drop' || {
            error "Firewall: de $hook-chain heeft na het laden geen 'policy drop'."
            return 1
        }
    done
}

mod_firewall_apply() {
    local nft_dir conf rules src tmp stamp f
    nft_dir="$(core_path /etc)"
    conf="$nft_dir/nftables.conf"
    rules="$nft_dir/inet-filter.rules"
    src="$(_firewall_rules_src)"

    step "Firewall instellen: standaard weigeren (nftables)"
    if ! systemctl is-active --quiet nftables; then
        warn "nftables is niet actief; de firewall voor standaard weigeren is niet ingesteld."
        _FIREWALL_SKIPPED=1
        return 0
    fi
    [[ -f "$src" ]] || die "Firewallregels ontbreken: $src"

    # 1. Syntax controleren voordat er iets verandert.
    tmp="$(mktemp -d)"
    core_cleanup_add "$tmp"
    cp "$src" "$tmp/inet-filter.rules"
    _firewall_nft_conf "$tmp/inet-filter.rules" >"$tmp/nftables.conf"
    if ! nft -c -f "$tmp/nftables.conf"; then
        rm -rf -- "$tmp"
        die "De firewallregels in $src zijn ongeldig; er is niets veranderd."
    fi

    # 2. Huidige bestanden bewaren en de nieuwe installeren.
    stamp="$(date +%Y%m%d%H%M%S)"
    for f in "$conf" "$rules"; do
        if [[ -f "$f" ]]; then
            cp -a "$f" "$f.primous-bak-$stamp"
        fi
    done
    cp "$tmp/inet-filter.rules" "$rules"
    chmod 600 "$rules"
    _firewall_nft_conf "$rules" >"$conf"
    chmod 755 "$conf"
    rm -rf -- "$tmp"

    # 3. Laden; bij een fout de vorige configuratie terugzetten.
    if ! nft -f "$conf"; then
        warn "Laden van de firewall mislukt; de vorige configuratie wordt teruggezet."
        for f in "$conf" "$rules"; do
            if [[ -f "$f.primous-bak-$stamp" ]]; then
                cp -a "$f.primous-bak-$stamp" "$f"
            else
                rm -f -- "$f"
            fi
        done
        nft -f "$conf" || warn "Ook de vorige firewallconfiguratie kon niet worden geladen."
        die "De firewall voor standaard weigeren kon niet worden geladen."
    fi

    # 4. Controleren dat policy drop echt actief is.
    _firewall_policy_drop_active || die "De firewall voor standaard weigeren is niet actief."
    echo "Firewall: standaard weigeren actief (input, forward, output); back-up met achtervoegsel .primous-bak-$stamp"
    warn "Firewall: de strikte uitgaande firewall is not_implemented (wacht op $_FIREWALL_STRICT_WAITS); uitgaande verbindingen zijn nog toegestaan."
}

# 0 als de geïnstalleerde bestanden overeenkomen met de bron (bijv. niet door de
# USG-regel nftables_rules_permanent overschreven).
_firewall_files_match() {
    local etc
    etc="$(core_path /etc)"
    if cmp -s "$(_firewall_rules_src)" "$etc/inet-filter.rules" &&
        cmp -s <(_firewall_nft_conf "$etc/inet-filter.rules") "$etc/nftables.conf"; then
        return 0
    fi
    error "Firewall: /etc/nftables.conf of /etc/inet-filter.rules wijkt af van de Primous-configuratie."
    return 1
}

mod_firewall_validate() {
    [[ $_FIREWALL_SKIPPED -eq 0 ]] || return 0
    _firewall_policy_drop_active
    _firewall_files_match
}
