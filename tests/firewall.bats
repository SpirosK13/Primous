#!/usr/bin/env bats
# Unittests voor lib/py/firewall.py: de generator van de strikte nftables-ruleset uit
# het netwerkbeleid (issue #9). De generator leest alleen bestanden en schrijft naar
# stdout. Echte nftables wordt alleen gebruikt in een eigen gebruikers- en
# netwerk-namespace (unshare -rn), zonder wijziging aan de host; anders overgeslagen.

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    FW=(python3 -I "$ROOT/lib/py/firewall.py")
    FIX="$ROOT/tests/fixtures/network"
    P="$BATS_TEST_TMPDIR/policy"
    X="$BATS_TEST_TMPDIR/extra"
    mkdir -p "$P" "$X"
    chmod 755 "$X"
    cp "$FIX"/policy/*.json "$P/"
    OSR="$BATS_TEST_TMPDIR/os-release"
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$OSR"
    OWNER="$(id -u)"
}

# render BELEIDSMAP UITBREIDINGSMAP
render() {
    run "${FW[@]}" render --policy-dir "$1" --extra-dir "$2" --extra-owner "$OWNER" \
        --passwd "$FIX/passwd" --os-release "$OSR" --arch "${ARCH:-amd64}"
}

# Schrijft een moduledestination-bestand $1 met één bestemming $2 (JSON-object).
policy_file() {
    printf '{"schema_version": 1, "module": "%s", "destinations": [%s]}\n' "$1" "$2" >"$P/$1.json"
}

# Echte nftables in een eigen namespace beschikbaar?
real_nft() {
    command -v nft >/dev/null && command -v unshare >/dev/null &&
        unshare -rn nft list ruleset >/dev/null 2>&1
}

# --- Geldig beleid ------------------------------------------------------------------

@test "check: alle bestemmingen uit de fixtures, met status" {
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 0 ]
    [[ "$output" == *$'dns\ttcp/853\tstatic\tverified'* ]]
    [[ "$output" == *$'dns\ttcp/853\tstatic\tunverified'* ]]
    [[ "$output" == *$'nts\tudp/123\tdynamic\tunverified'* ]]
    [[ "$output" == *$'apt\ttcp/443\tdynamic\tunverified'* ]]
}

@test "render: default drop in input, forward en output" {
    render "$P" "$X"
    [ "$status" -eq 0 ]
    [[ "$output" == *"hook input priority filter; policy drop;"* ]]
    [[ "$output" == *"hook forward priority filter; policy drop;"* ]]
    [[ "$output" == *"hook output priority filter; policy drop;"* ]]
    # Geen 'policy accept' en geen accept-alles-regel.
    [[ "$output" != *"policy accept"* ]]
    [ -z "$(grep -E $'^\t\t(ct state new.*|meta l4proto ipv6-icmp )?accept$' <<<"$output" || true)" ]
}

@test "render: vervangt alleen de eigen tabel, nooit flush ruleset" {
    render "$P" "$X"
    [ "$status" -eq 0 ]
    [[ "$output" != *"flush ruleset"* ]]
    [ "$(grep -c '^table inet filter$' <<<"$output")" -eq 1 ]
    [ "$(grep -c '^delete table inet filter$' <<<"$output")" -eq 1 ]
}

@test "render: geen algemene HTTP(S)-uitzondering; 443 alleen naar een set met dienst-uid" {
    render "$P" "$X"
    [ "$status" -eq 0 ]
    [ -z "$(grep -E 'dport (80|443)' <<<"$output" | grep -v 'daddr @' || true)" ]
    grep -q 'meta skuid 42 ip daddr @apt_1_v4 tcp dport 443 accept' <<<"$output"
    grep -q 'meta skuid 42 ip6 daddr @apt_1_v6 tcp dport 443 accept' <<<"$output"
    grep -q 'meta skuid 0 ip daddr @apt_3_v4 tcp dport 443 accept' <<<"$output"
}

@test "render: DoT alleen naar de statische providerset en alleen voor de resolver" {
    render "$P" "$X"
    [ "$status" -eq 0 ]
    grep -q 'elements = { 9.9.9.10, 149.112.112.10 }' <<<"$output"
    grep -q 'elements = { 2620:fe::10, 2620:fe::fe:10 }' <<<"$output"
    # unbound bestaat niet in de passwd-fixture; systemd-resolve (991) wel.
    grep -q 'meta skuid 991 ip daddr @dns_1_v4 tcp dport 853 accept' <<<"$output"
    [ "$(grep -c 'dport 853 accept' <<<"$output")" -eq 3 ]
}

@test "render: externe DNS en overige DoT geblokkeerd en gelogd, vóór de uitbreidingen" {
    cp "$FIX/extra/deploy_voorbeeld.json" "$X/"
    render "$P" "$X"
    [ "$status" -eq 0 ]
    dns_drop="$(grep -n 'th dport { 53, 853 } drop' <<<"$output" | cut -d: -f1)"
    dns_log="$(grep -n 'primous-drop-dns' <<<"$output" | cut -d: -f1)"
    deploy="$(grep -n 'daddr @deploy_voorbeeld_1_v4 tcp dport 443 accept' <<<"$output" | cut -d: -f1)"
    module="$(grep -n 'daddr @dns_1_v4 tcp dport 853 accept' <<<"$output" | cut -d: -f1)"
    [ -n "$dns_drop" ]
    [ -n "$deploy" ]
    [ -n "$module" ]
    [ "$module" -lt "$dns_log" ]
    [ "$dns_log" -lt "$dns_drop" ]
    [ "$dns_drop" -lt "$deploy" ]
}

@test "render: NTS-KE en NTP alleen naar dynamische sets van de chrony-uid (M9-3)" {
    render "$P" "$X"
    [ "$status" -eq 0 ]
    grep -q 'meta skuid 112 ip daddr @nts_1_v4 tcp dport 4460 accept' <<<"$output"
    grep -q 'meta skuid 112 ip daddr @nts_2_v4 udp dport 123 accept' <<<"$output"
    [ "$(grep -c 'dport 123' <<<"$output")" -eq 2 ]
    grep -A3 'set nts_2_v4 {' <<<"$output" | grep -q 'flags timeout'
}

@test "render: gelijkwaardige IPv4- en IPv6-regels voor dynamische bestemmingen" {
    render "$P" "$X"
    [ "$status" -eq 0 ]
    v4="$(grep -c ' ip daddr @[a-z_0-9]*_v4 ' <<<"$output")"
    v6="$(grep -c ' ip6 daddr @[a-z_0-9]*_v6 ' <<<"$output")"
    # dns_2 heeft alleen een IPv4-adres; alle andere bestemmingen hebben beide.
    [ "$v4" -eq $((v6 + 1)) ]
}

@test "render: loopback, ICMPv6-ND, DHCP en rate-limited logging" {
    render "$P" "$X"
    [ "$status" -eq 0 ]
    grep -q $'^\t\tiif "lo" accept$' <<<"$output"
    grep -q $'^\t\toif "lo" accept$' <<<"$output"
    grep -q 'nd-neighbor-solicit, nd-neighbor-advert } ip6 hoplimit 255 accept' <<<"$output"
    grep -q 'udp sport 68 udp dport 67 accept' <<<"$output"
    grep -q 'ip6 daddr ff02::1:2 udp sport 546 udp dport 547 accept' <<<"$output"
    for chain in in fwd out dns; do
        grep -q "limit rate 5/minute burst 10 packets log prefix \"primous-drop-$chain: \"" <<<"$output"
    done
    [[ "$output" != *"echo-request"* ]]
}

@test "render: voldoet aan de nftables-controles van CIS" {
    render "$P" "$X"
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" >"$BATS_TEST_TMPDIR/r.nft"
    run "$ROOT/tests/check-nft-cis.sh" "$BATS_TEST_TMPDIR/r.nft"
    [ "$status" -eq 0 ]
}

@test "render: deterministisch en met de hash van iedere bron" {
    render "$P" "$X"
    first="$output"
    render "$P" "$X"
    [ "$output" = "$first" ]
    sum="$(sha256sum "$P/dns.json" | cut -d' ' -f1)"
    [[ "$output" == *"# bron: module dns sha256=$sum"* ]]
}

@test "render: architectuur- en releasevoorwaarden (ports.ubuntu.com)" {
    render "$P" "$X"
    [[ "$output" != *"apt_2_"* ]]
    ARCH=arm64 render "$P" "$X"
    [ "$status" -eq 0 ]
    [[ "$output" == *"daddr @apt_2_v4 tcp dport 443 accept"* ]]
    printf 'ID=ubuntu\nVERSION_ID="26.04"\n' >"$OSR"
    ARCH=arm64 render "$P" "$X"
    [ "$status" -eq 0 ]
    [[ "$output" != *"apt_2_"* ]]
}

@test "render: voorwaarden zonder --os-release of --arch: fail closed" {
    run "${FW[@]}" render --policy-dir "$P" --passwd "$FIX/passwd" --arch amd64
    [ "$status" -eq 1 ]
    [[ "$output" == *"--os-release ontbreekt"* ]]
    run "${FW[@]}" render --policy-dir "$P" --passwd "$FIX/passwd" --os-release "$OSR"
    [ "$status" -eq 1 ]
    [[ "$output" == *"--arch ontbreekt"* ]]
}

@test "render: zonder beleid alleen de basis; niets uitgaand toegestaan" {
    mkdir "$BATS_TEST_TMPDIR/leeg"
    render "$BATS_TEST_TMPDIR/leeg" "$X"
    [ "$status" -eq 0 ]
    [[ "$output" == *"policy drop"* ]]
    [ -z "$(grep 'daddr @' <<<"$output" || true)" ]
}

@test "render: dienstgebruiker bestaat niet: fail closed" {
    policy_file nts '{"purpose": "x", "protocol": "udp", "port": 123, "hosts": ["a.example.org"], "dynamic": true, "service_users": ["bestaatniet"]}'
    render "$P" "$X"
    [ "$status" -eq 1 ]
    [[ "$output" == *"geen van de dienstgebruikers"* ]]
    [[ "$output" != *"table inet"* ]]
}

@test "deploymentuitbreiding: gescheiden van de basisregels en overleeft opnieuw genereren" {
    cp "$FIX/extra/deploy_voorbeeld.json" "$X/"
    render "$P" "$X"
    [ "$status" -eq 0 ]
    [[ "$output" == *"# bron: uitbreiding deploy_voorbeeld sha256="* ]]
    [[ "$output" == *"ip daddr @deploy_voorbeeld_1_v4 tcp dport 443 accept"* ]]
    first="$output"
    render "$P" "$X"
    [ "$output" = "$first" ]
}

@test "ontbrekende uitbreidingsmap is toegestaan" {
    render "$P" "$BATS_TEST_TMPDIR/bestaat-niet"
    [ "$status" -eq 0 ]
}

# --- Ongeldig beleid: altijd exitcode 1 en geen ruleset (fail closed) ----------------

@test "poort 53 is nooit toegestaan" {
    policy_file dns '{"purpose": "x", "protocol": "udp", "port": 53, "addresses": ["9.9.9.10"], "dynamic": false}'
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 1 ]
    [[ "$output" == *"poort 53"* ]]
}

@test "poort 853 alleen in de DNS-module, ook niet via een uitbreiding" {
    policy_file nts '{"purpose": "x", "protocol": "tcp", "port": 853, "addresses": ["9.9.9.10"], "dynamic": false}'
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 1 ]
    [[ "$output" == *"poort 853"* ]]
    cp "$FIX/policy/nts.json" "$P/"
    printf '{"schema_version": 1, "module": "deploy_doh", "destinations": [{"purpose": "x", "protocol": "tcp", "port": 853, "addresses": ["9.9.9.10"], "dynamic": false}]}\n' >"$X/deploy_doh.json"
    render "$P" "$X"
    [ "$status" -eq 1 ]
    [[ "$output" == *"poort 853"* ]]
}

@test "niet-globale adressen, prefixen en IPv4-mapped adressen worden geweigerd" {
    for addr in 10.0.0.1 192.168.1.1 127.0.0.1 169.254.1.1 0.0.0.0 224.0.0.1 192.0.2.1 \
        fd00::1 fe80::1 ::1 ff02::1 2001:db8::1 ::ffff:9.9.9.10 9.9.9.0/24 2620:fe::/48 fe80::1%eth0; do
        policy_file dns "{\"purpose\": \"x\", \"protocol\": \"tcp\", \"port\": 853, \"addresses\": [\"$addr\"], \"dynamic\": false}"
        run "${FW[@]}" check --policy-dir "$P"
        echo "adres: $addr"
        [ "$status" -eq 1 ]
    done
}

@test "dynamic en addresses/hosts moeten bij elkaar passen" {
    policy_file nts '{"purpose": "x", "protocol": "udp", "port": 123, "addresses": ["9.9.9.10"], "dynamic": true}'
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 1 ]
    policy_file nts '{"purpose": "x", "protocol": "udp", "port": 123, "hosts": ["a.example.org"], "dynamic": false}'
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 1 ]
    policy_file nts '{"purpose": "x", "protocol": "udp", "port": 123, "hosts": ["a.example.org"], "addresses": ["9.9.9.10"], "dynamic": true}'
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 1 ]
}

@test "ongeldige hostnamen, poorten, protocollen en teksten worden geweigerd" {
    local bad
    for bad in \
        '"hosts": ["*.example.org"], "port": 443, "protocol": "tcp"' \
        '"hosts": ["Archive.Ubuntu.com"], "port": 443, "protocol": "tcp"' \
        '"hosts": ["localhost"], "port": 443, "protocol": "tcp"' \
        '"hosts": ["1.2.3.4"], "port": 443, "protocol": "tcp"' \
        '"hosts": ["a.example.org."], "port": 443, "protocol": "tcp"' \
        '"hosts": ["a.example.org"], "port": 0, "protocol": "tcp"' \
        '"hosts": ["a.example.org"], "port": 65536, "protocol": "tcp"' \
        '"hosts": ["a.example.org"], "port": "443", "protocol": "tcp"' \
        '"hosts": ["a.example.org"], "port": true, "protocol": "tcp"' \
        '"hosts": ["a.example.org"], "port": 443, "protocol": "icmp"' \
        '"hosts": [], "port": 443, "protocol": "tcp"' \
        '"hosts": ["a.example.org", "a.example.org"], "port": 443, "protocol": "tcp"'; do
        policy_file apt "{\"purpose\": \"x\", \"dynamic\": true, $bad}"
        run "${FW[@]}" check --policy-dir "$P"
        echo "geval: $bad"
        [ "$status" -eq 1 ]
    done
    policy_file apt '{"purpose": "x\" accept", "dynamic": true, "hosts": ["a.example.org"], "port": 443, "protocol": "tcp"}'
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 1 ]
    policy_file apt '{"purpose": "x", "dynamic": true, "hosts": ["a.example.org"], "port": 443, "protocol": "tcp", "service_users": ["root; drop"]}'
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 1 ]
}

@test "onbekende of dubbele sleutels, NaN en verkeerde schemaversie worden geweigerd" {
    policy_file apt '{"purpose": "x", "dynamic": true, "hosts": ["a.example.org"], "port": 443, "protocol": "tcp", "extra": 1}'
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 1 ]
    [[ "$output" == *"onbekende sleutel"* ]]
    printf '{"schema_version": 1, "module": "apt", "module": "apt", "destinations": []}\n' >"$P/apt.json"
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 1 ]
    [[ "$output" == *"dubbele sleutel"* ]]
    printf '{"schema_version": 1, "module": "apt", "destinations": [{"purpose": "x", "dynamic": true, "hosts": ["a.example.org"], "port": NaN, "protocol": "tcp"}]}\n' >"$P/apt.json"
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 1 ]
    printf '{"schema_version": 2, "module": "apt", "destinations": []}\n' >"$P/apt.json"
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 1 ]
}

@test "modulenaam moet gelijk zijn aan de bestandsnaam; deploy_ is voorbehouden" {
    printf '{"schema_version": 1, "module": "dns", "destinations": [{"purpose": "x", "dynamic": true, "hosts": ["a.example.org"], "port": 443, "protocol": "tcp"}]}\n' >"$P/apt.json"
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 1 ]
    cp "$FIX/policy/apt.json" "$P/"
    printf '{"schema_version": 1, "module": "deploy_x", "destinations": [{"purpose": "x", "dynamic": true, "hosts": ["a.example.org"], "port": 443, "protocol": "tcp"}]}\n' >"$P/deploy_x.json"
    run "${FW[@]}" check --policy-dir "$P"
    [ "$status" -eq 1 ]
    mkdir "$BATS_TEST_TMPDIR/p2"
    cp "$FIX/policy/apt.json" "$BATS_TEST_TMPDIR/p2/"
    printf '{"schema_version": 1, "module": "app", "destinations": [{"purpose": "x", "dynamic": true, "hosts": ["a.example.org"], "port": 443, "protocol": "tcp"}]}\n' >"$X/app.json"
    run "${FW[@]}" check --policy-dir "$BATS_TEST_TMPDIR/p2" --extra-dir "$X" --extra-owner "$OWNER"
    [ "$status" -eq 1 ]
    [[ "$output" == *"deploy_<naam>"* ]]
}

@test "symlinks, andere bestanden en onveilige rechten worden geweigerd" {
    mkdir "$BATS_TEST_TMPDIR/p2" "$BATS_TEST_TMPDIR/p3"
    ln -s "$FIX/policy/dns.json" "$BATS_TEST_TMPDIR/p2/dns.json"
    run "${FW[@]}" check --policy-dir "$BATS_TEST_TMPDIR/p2"
    [ "$status" -eq 1 ]
    touch "$BATS_TEST_TMPDIR/p3/notities.txt"
    run "${FW[@]}" check --policy-dir "$BATS_TEST_TMPDIR/p3"
    [ "$status" -eq 1 ]
    ln -s "$P" "$BATS_TEST_TMPDIR/p4"
    run "${FW[@]}" check --policy-dir "$BATS_TEST_TMPDIR/p4"
    [ "$status" -eq 1 ]
    cp "$FIX/extra/deploy_voorbeeld.json" "$X/"
    chmod 664 "$X/deploy_voorbeeld.json"
    run "${FW[@]}" check --policy-dir "$P" --extra-dir "$X" --extra-owner "$OWNER"
    [ "$status" -eq 1 ]
    [[ "$output" == *"schrijfbaar voor groep of anderen"* ]]
    chmod 644 "$X/deploy_voorbeeld.json"
    run "${FW[@]}" check --policy-dir "$P" --extra-dir "$X" --extra-owner $((OWNER + 4242))
    [ "$status" -eq 1 ]
    [[ "$output" == *"eigenaar moet uid"* ]]
    chmod 775 "$X"
    run "${FW[@]}" check --policy-dir "$P" --extra-dir "$X" --extra-owner "$OWNER"
    [ "$status" -eq 1 ]
}

@test "verkeerd gebruik geeft exitcode 2" {
    run "${FW[@]}"
    [ "$status" -eq 2 ]
    run "${FW[@]}" render --policy-dir "$P"
    [ "$status" -eq 2 ]
    run "${FW[@]}" check --onbekend x
    [ "$status" -eq 2 ]
}

# --- Dynamische sets en de elementen voor de updater (M9-1) ---------------------------

manifest() {
    "${FW[@]}" dynamic-sets --policy-dir "$P" --os-release "$OSR" --arch amd64 >"$BATS_TEST_TMPDIR/m.json"
}

@test "dynamic-sets: manifest met set, familie en hosts" {
    manifest
    run python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(" ".join(sorted(s["set"] for s in d["sets"])))' "$BATS_TEST_TMPDIR/m.json"
    [ "$output" = "apt_1_v4 apt_1_v6 apt_3_v4 apt_3_v6 nts_1_v4 nts_1_v6 nts_2_v4 nts_2_v6" ]
}

@test "elements: alleen globale adressen, timeout tussen 15 minuten en 24 uur" {
    manifest
    run "${FW[@]}" elements --manifest "$BATS_TEST_TMPDIR/m.json" <<'IN'
archive.ubuntu.com 91.189.91.81 60
archive.ubuntu.com 2620:2d:4000:1::101 999999
archive.ubuntu.com 10.0.0.1 60
archive.ubuntu.com 127.0.0.1 60
ntppool1.time.nl 94.198.159.10 3600
IN
    [ "$status" -eq 0 ]
    [[ "$output" == *"add element inet filter apt_1_v4 { 91.189.91.81 timeout 900s }"* ]]
    [[ "$output" == *"add element inet filter apt_1_v6 { 2620:2d:4000:1::101 timeout 86400s }"* ]]
    [[ "$output" == *"add element inet filter nts_1_v4 { 94.198.159.10 timeout 3600s }"* ]]
    [[ "$output" == *"add element inet filter nts_2_v4 { 94.198.159.10 timeout 3600s }"* ]]
    [[ "$output" != *"10.0.0.1"* && "$output" != *"127.0.0.1"* ]]
    [ "$(grep -c 'geweigerd: niet-globaal adres' <<<"$output")" -eq 2 ]
}

@test "elements: onbekende host of misvormde invoer: geen uitvoer, exitcode 1" {
    manifest
    run "${FW[@]}" elements --manifest "$BATS_TEST_TMPDIR/m.json" <<<"evil.example.org 91.189.91.81 60"
    [ "$status" -eq 1 ]
    [[ "$output" != *"add element"* ]]
    run "${FW[@]}" elements --manifest "$BATS_TEST_TMPDIR/m.json" <<<"archive.ubuntu.com 91.189.91.81"
    [ "$status" -eq 1 ]
    run "${FW[@]}" elements --manifest "$BATS_TEST_TMPDIR/m.json" <<<"archive.ubuntu.com geen-adres 60"
    [ "$status" -eq 1 ]
}

@test "elements: maximaal aantal elementen per set" {
    manifest
    input=""
    for i in 1 2 3 4; do input+="archive.ubuntu.com 91.189.91.$i 60"$'\n'; done
    run "${FW[@]}" elements --manifest "$BATS_TEST_TMPDIR/m.json" --max-elements 2 <<<"$input"
    [ "$status" -eq 0 ]
    [[ "$output" == *"begrensd: set apt_1_v4 krijgt 2 van 4"* ]]
    [[ "$output" == *"{ 91.189.91.1 timeout 900s, 91.189.91.2 timeout 900s }"* ]]
}

# --- Echte nftables in een eigen namespace (geen hostwijziging) -----------------------

@test "echte nft: gegenereerde ruleset doorstaat 'nft -c', laadt tweemaal en voldoet aan CIS" {
    real_nft || skip "geen nft of geen onbevoorrechte netwerk-namespace beschikbaar"
    cp "$FIX/extra/deploy_voorbeeld.json" "$X/"
    render "$P" "$X"
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" >"$BATS_TEST_TMPDIR/r.nft"
    manifest
    "${FW[@]}" elements --manifest "$BATS_TEST_TMPDIR/m.json" <<<"archive.ubuntu.com 91.189.91.81 60" >"$BATS_TEST_TMPDIR/el.nft"
    run unshare -rn nft -c -f "$BATS_TEST_TMPDIR/r.nft"
    [ "$status" -eq 0 ]
    # shellcheck disable=SC2016 # de namespace-shell krijgt de paden als argumenten
    run unshare -rn sh -c 'nft -f "$1" && nft -f "$1" && nft -f "$2" && nft list ruleset' _ \
        "$BATS_TEST_TMPDIR/r.nft" "$BATS_TEST_TMPDIR/el.nft"
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" >"$BATS_TEST_TMPDIR/listed.txt"
    [ "$(grep -c 'policy drop' "$BATS_TEST_TMPDIR/listed.txt")" -eq 3 ]
    grep -q '91.189.91.81 timeout 15m' "$BATS_TEST_TMPDIR/listed.txt"
    run "$ROOT/tests/check-nft-cis.sh" "$BATS_TEST_TMPDIR/listed.txt"
    [ "$status" -eq 0 ]
}

@test "echte nft: vervangen van de tabel laat andere tabellen staan" {
    real_nft || skip "geen nft of geen onbevoorrechte netwerk-namespace beschikbaar"
    render "$P" "$X"
    printf '%s\n' "$output" >"$BATS_TEST_TMPDIR/r.nft"
    printf 'table ip anders {\n\tchain c {\n\t\ttype filter hook output priority 10; policy accept;\n\t}\n}\n' >"$BATS_TEST_TMPDIR/anders.nft"
    # shellcheck disable=SC2016
    run unshare -rn sh -c 'nft -f "$1" && nft -f "$2" && nft list tables' _ \
        "$BATS_TEST_TMPDIR/anders.nft" "$BATS_TEST_TMPDIR/r.nft"
    [ "$status" -eq 0 ]
    [[ "$output" == *"table ip anders"* ]]
    [[ "$output" == *"table inet filter"* ]]
}
