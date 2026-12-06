#!/usr/bin/env bash
# Voert de nftables-controles van USG (CIS Level 1, Ubuntu 24.04) uit op de
# uitvoer van 'nft list ruleset' in bestand $1. Overgenomen uit
# /usr/share/usg-benchmarks/ubuntu2404_CIS_1/ubuntu2404/checks/sce/.
# Gebruikt in de unittests en in de CI-integratietest.
set -euo pipefail
output="$(cat "$1")"
fail() {
    echo "CIS-controle mislukt: $1" >&2
    exit 1
}

# nftables_ensure_default_deny_policy
for hook in input forward output; do
    grep "hook $hook" <<<"$output" | grep -wq 'policy drop' || fail "nftables_ensure_default_deny_policy ($hook)"
done

# set_nftables_base_chain
for hook in input forward output; do
    grep -q "hook $hook" <<<"$output" || fail "set_nftables_base_chain ($hook)"
done

# set_nftables_table
grep -q 'table inet' <<<"$output" || fail "set_nftables_table"

# set_nftables_loopback_traffic (leest de input-chain tot de eerste '}')
input="$(awk '/hook input/,/}/' <<<"$output")"
grep -q 'iif "lo" accept' <<<"$input" || fail "set_nftables_loopback_traffic (iif lo)"
grep -q 'ip saddr' <<<"$input" || fail "set_nftables_loopback_traffic (ip saddr)"
grep -q 'ip6 saddr' <<<"$input" || fail "set_nftables_loopback_traffic (ip6 saddr)"

echo "Alle nftables-controles van CIS geslaagd."
