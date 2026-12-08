# shellcheck shell=bash
# modules/firewall.sh — firewall op standaard weigeren (CIS nftables_ensure_default_deny_policy).
# Inhoudelijke eigenaar: #9 (firewallbeleid). Verplaatst uit bootstrap.sh zonder
# gedragswijziging; de back-up gebruikt nog de bestaande eigen logica tot #10 de
# gedeelde back-up levert. Modulecontract: docs/INTERFACES.md.
#
# USG voert deze CIS-regel bewust niet uit, omdat je jezelf op afstand kunt
# buitensluiten. Op een werkstation is het veilig: inkomend alleen antwoorden op eigen
# verbindingen, uitgaand alles toegestaan. Installeert files/nftables/inet-filter.rules
# als /etc/inet-filter.rules en maakt /etc/nftables.conf die alleen dat bestand laadt
# (idempotent).

_FIREWALL_SKIPPED=0

mod_firewall_describe() { echo "Firewall: nftables standaard weigeren (input, forward, output) met syntaxcontrole, back-up en terugzetten"; }
mod_firewall_requires() { echo preflight; }

_firewall_rules_src() { printf '%s\n' "$PRIMOUS_ROOT/files/nftables/inet-filter.rules"; }

mod_firewall_preflight() {
    [[ -f "$(_firewall_rules_src)" ]] || {
        error "Firewallregels ontbreken: $(_firewall_rules_src)"
        return 1
    }
}

mod_firewall_plan() {
    echo "Firewall: nftables op standaard weigeren (input, forward, output) in /etc/nftables.conf en"
    echo "          /etc/inet-filter.rules; syntaxcontrole vooraf, back-up en terugzetten bij een fout"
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
}

mod_firewall_validate() {
    [[ $_FIREWALL_SKIPPED -eq 0 ]] || return 0
    _firewall_policy_drop_active
}
