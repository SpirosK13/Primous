#!/usr/bin/env bash
# Testdouble voor resolvectl (DNS-tests); geen echte DNS.
set -euo pipefail
printf 'resolvectl %s\n' "$*" >>"$MOCK_LOG"
case "${1:-}" in
    dns)
        printf 'Global: 11.0.1.1#dot.beta.example.net\nLink 2 (eth0):\n'
        if [[ -e "$MOCK_STATE/per_link" ]]; then
            printf 'Link 3 (wlan0): 192.168.1.1\n'
        fi
        ;;
    query)
        if [[ "${2:-}" == "--type=SOA" ]]; then
            if [[ -e "$MOCK_STATE/dnssec_broken" ]]; then
                printf '%s\n' '. IN SOA a.root-servers.net.' '-- Data is authenticated: no'
            else
                printf '%s\n' '. IN SOA a.root-servers.net.' '-- Data is authenticated: yes'
            fi
        elif [[ -e "$MOCK_STATE/bogus_accepted" ]]; then
            printf '%s\n' "$2: 192.0.2.1" '-- Data is authenticated: no'
        else
            printf '%s: resolve call failed: DNSSEC validation failed: invalid\n' "$2"
            exit 1
        fi
        ;;
    *) exit 0 ;;
esac
