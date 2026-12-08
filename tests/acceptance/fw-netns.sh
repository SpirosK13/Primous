#!/usr/bin/env bash
# fw-netns.sh — gedragstest van een nftables-ruleset zonder VM (#13, PR-deel zonder
# secrets). Laadt de ruleset in een tijdelijke, anonieme netwerk-namespace
# ("werkstation") die via een veth-paar met een tweede anonieme namespace ("peer") is
# verbonden, en toetst toegestaan en geweigerd verkeer over IPv4 en IPv6. Het netwerk
# van de host of runner wordt niet gewijzigd: alle interfaces en regels verdwijnen met
# de namespaces wanneer het script stopt.
#
# Gebruik (als root): tests/acceptance/fw-netns.sh --uitgaand gepland|afgedwongen RULESET
#
#   --uitgaand gepland      Algemeen uitgaand verkeer is nog toegestaan (strikte allowlist
#                           van #9, B8, nog niet actief): de weigering wordt als
#                           not_implemented gemeld; uitgaand verkeer met antwoord moet werken.
#   --uitgaand afgedwongen  Uitgaand verkeer naar een niet-toegestane bestemming moet
#                           geweigerd worden (B8).
#
# Uitvoer: per controle NAAM<TAB>STATUS<TAB>TOELICHTING. Exitcodes: 0 alles geslaagd,
# 1 een controle mislukt (of de testopstelling werkt niet), 2 ongeldig gebruik,
# 7 alleen nog not_implemented-controles open.

set -euo pipefail

usage() { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; }
die_usage() {
    echo "Fout: $*" >&2
    exit 2
}

OUTBOUND="" RULESET="" INNER=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --uitgaand)
            [[ $# -ge 2 ]] || die_usage "--uitgaand verwacht een waarde"
            OUTBOUND="$2"
            shift
            ;;
        --binnen-namespace) INNER=1 ;;
        -h | --help)
            usage
            exit 0
            ;;
        -*) die_usage "onbekende optie '$1'" ;;
        *)
            [[ -z "$RULESET" ]] || die_usage "precies één ruleset"
            RULESET="$1"
            ;;
    esac
    shift
done
[[ "$OUTBOUND" == "gepland" || "$OUTBOUND" == "afgedwongen" ]] || die_usage "--uitgaand gepland|afgedwongen ontbreekt"
[[ -n "$RULESET" && -f "$RULESET" && ! -L "$RULESET" ]] || die_usage "ruleset ontbreekt of is geen gewoon bestand"
RULESET="$(cd "$(dirname "$RULESET")" && pwd)/$(basename "$RULESET")"
[[ $EUID -eq 0 ]] || die_usage "alleen als root (namespaces); de host wordt niet gewijzigd"
for tool in ip nft nsenter unshare python3; do
    command -v "$tool" >/dev/null || die_usage "$tool ontbreekt"
done

if [[ $INNER -eq 0 ]]; then
    # Nieuwe, anonieme netwerk-namespace voor het werkstation; de host blijft ongemoeid.
    exec unshare --net -- "$0" --binnen-namespace --uitgaand "$OUTBOUND" "$RULESET"
fi

# --- Binnen de werkstation-namespace ------------------------------------------------
TMP="$(mktemp -d)"
PEER=""
PIDS=()
# shellcheck disable=SC2317 # via trap
cleanup() {
    local pid
    for pid in "${PIDS[@]}" "$PEER"; do
        if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
    done
    rm -rf -- "$TMP"
}
trap cleanup EXIT

FAILED=0 PENDING=0
check() {
    printf '%s\t%s\t%s\n' "$1" "$2" "${3:-}"
    case "$2" in
        failed) FAILED=1 ;;
        not_implemented) PENDING=1 ;;
    esac
}

cat >"$TMP/net.py" <<'EOF'
import socket, sys
mode, addr, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
fam = socket.AF_INET6 if ":" in addr else socket.AF_INET
if mode == "serve":
    s = socket.socket(fam, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if fam == socket.AF_INET6:
        s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    s.bind((addr, port))
    s.listen(8)
    while True:
        c, _ = s.accept()
        c.sendall(b"primous-ok\n")
        c.close()
else:
    s = socket.socket(fam, socket.SOCK_STREAM)
    s.settimeout(3)
    try:
        s.connect((addr, port))
        ok = s.recv(16) == b"primous-ok\n"
    except OSError:
        ok = False
    sys.exit(0 if ok else 1)
EOF

# Tweede anonieme namespace voor de peer; unshare voert sleep uit met hetzelfde PID.
unshare --net sleep 900 &
PEER=$!
sleep 0.2
P() { nsenter --net="/proc/$PEER/ns/net" "$@"; }

W4=192.0.2.1 P4=192.0.2.2 W6=2001:db8:13::1 P6=2001:db8:13::2
ip link set lo up
ip link add vw type veth peer name vp
ip link set vp netns "$PEER"
ip addr add "$W4/24" dev vw
ip -6 addr add "$W6/64" dev vw nodad
ip link set vw up
P ip link set lo up
P ip addr add "$P4/24" dev vp
P ip -6 addr add "$P6/64" dev vp nodad
P ip link set vp up

serve() { # NS ADRES POORT
    if [[ "$1" == peer ]]; then
        P python3 -I "$TMP/net.py" serve "$2" "$3" &
    else
        python3 -I "$TMP/net.py" serve "$2" "$3" &
    fi
    PIDS+=("$!")
}
probe() { # NS ADRES POORT
    if [[ "$1" == peer ]]; then
        P python3 -I "$TMP/net.py" probe "$2" "$3"
    else
        python3 -I "$TMP/net.py" probe "$2" "$3"
    fi
}

serve werkstation "$W4" 2222
serve werkstation "$W6" 2222
serve werkstation 127.0.0.1 2223
serve peer "$P4" 8080
serve peer "$P6" 8080
sleep 1

# Controle van de opstelling zonder ruleset: anders bewijst een weigering niets.
setup_ok=1
for target in "peer $W4 2222" "peer $W6 2222" "werkstation $P4 8080" "werkstation $P6 8080"; do
    # shellcheck disable=SC2086 # bewust gesplitst: NS ADRES POORT
    probe $target || setup_ok=0
done
if [[ $setup_ok -eq 1 ]]; then
    check opstelling passed "IPv4 en IPv6 in beide richtingen bereikbaar zonder ruleset"
else
    check opstelling failed "testopstelling zonder ruleset niet bereikbaar; uitkomsten zouden niets bewijzen"
    exit 1
fi

printf 'flush ruleset\ninclude "%s"\n' "$RULESET" >"$TMP/nftables.conf"
if nft -c -f "$TMP/nftables.conf" 2>"$TMP/nft.err" && nft -f "$TMP/nftables.conf" 2>>"$TMP/nft.err"; then
    check syntax passed "nft -c en laden geslaagd"
else
    check syntax failed "$(tr '\n' ' ' <"$TMP/nft.err" | cut -c1-300)"
    exit 1
fi

for fam in 4 6; do
    w="W$fam" p="P$fam"
    if probe peer "${!w}" 2222; then
        check "inkomend-v$fam-geweigerd" failed "nieuwe inkomende TCP-verbinding naar ${!w}:2222 toegestaan"
    else
        check "inkomend-v$fam-geweigerd" passed "nieuwe inkomende TCP-verbinding geweigerd"
    fi
    if [[ "$OUTBOUND" == gepland ]]; then
        if probe werkstation "${!p}" 8080; then
            check "uitgaand-v$fam-antwoord" passed "uitgaande verbinding met antwoord (ct established)"
        else
            check "uitgaand-v$fam-antwoord" failed "uitgaande verbinding of antwoord geblokkeerd"
        fi
        check "uitgaand-v$fam-geweigerd" not_implemented "strikte uitgaande allowlist (B8, #9) nog niet actief"
    elif probe werkstation "${!p}" 8080; then
        check "uitgaand-v$fam-geweigerd" failed "uitgaand verkeer naar een niet-toegestane bestemming toegestaan (B8)"
    else
        check "uitgaand-v$fam-geweigerd" passed "uitgaand verkeer naar een niet-toegestane bestemming geweigerd"
    fi
done
if probe werkstation 127.0.0.1 2223; then
    check loopback passed "loopback toegestaan"
else
    check loopback failed "loopback geblokkeerd"
fi
for chain in input forward output; do
    if nft list chain inet filter "$chain" 2>/dev/null | grep -q 'policy drop;'; then
        check "beleid-$chain" passed "policy drop"
    else
        check "beleid-$chain" failed "chain $chain zonder policy drop"
    fi
done

[[ $FAILED -eq 0 ]] || exit 1
[[ $PENDING -eq 0 ]] || exit 7
exit 0
