# shellcheck shell=bash
# lib/dns.sh — beveiligde DNS (issue #17, besluit B6). Alleen functies; `source`
# heeft geen bijwerkingen. Contract: docs/INTERFACES.md, sectie "DNS (eigenaar #17)";
# ontwerp en beslispunten: docs/DNS.md.
#
# Publieke interface:
#   dns_initial_apply      initiele DNS-modus (systemd-resolved, strict DoT + DNSSEC) voor de
#                          minimale veilige netwerkvoorbereiding; aangeroepen door de
#                          veilige initialisatie van #18 (B5), nooit door andere modules
#   dns_initial_validate   alleen lezen: controleert de initiele modus en de lokale validatie
#   dns_health_run         een ronde van primous-dns-health (failover/failback, hysterese)
#
# Afhankelijkheden (integratiepunten, nog niet op deze branch):
#   #7  lock_acquire/lock_release (lib/lock.sh)      -> health-timer
#   #10 backup_register/atomic_write/backup_restore   -> iedere wijziging
#   #11 log_info/log_warn/log_error, lib/py/report.py -> meldingen en controles
#   #14 config_get/config_get_array (lib/config.sh)   -> dns.providers en limits/timeouts
# Ontbreekt een afhankelijkheid, dan meldt de functie not_implemented en geeft niet-nul
# terug (fail closed). Er is geen eigen kopie van die mechanismen.
#
# Testcontext: alleen als PRIMOUS_TEST_ROOT gezet is, worden systeempaden onder die map
# gelegd en systeemcommando's uitsluitend uit "$PRIMOUS_TEST_ROOT/bin" uitgevoerd. De echte
# DNS-configuratie van de host wordt in tests nooit aangeraakt.

DNS_RESOLVED_DROPIN=/etc/systemd/resolved.conf.d/90-primous-dns.conf
DNS_NM_DROPIN=/etc/NetworkManager/conf.d/90-primous-dns.conf
DNS_NETWORKD_DROPIN_NAME=90-primous-dns.conf
DNS_STUB_RESOLV=/run/systemd/resolve/stub-resolv.conf
DNS_STATE_FILE=/var/lib/primous/dns/state.json

dns__path() {
    # Binnen bootstrap.sh core_path van #7 (gevalideerde testcontext); daarbuiten (losse
    # unittests en de health-check) hetzelfde gedrag op basis van PRIMOUS_TEST_ROOT.
    if declare -F core_path >/dev/null; then
        printf '%s' "$(core_path "$1")"
        return
    fi
    printf '%s%s' "${PRIMOUS_TEST_ROOT:-}" "$1"
}

dns__log() {
    local level="$1" msg="$2"
    if declare -F log_info >/dev/null; then
        case "$level" in
            INFO) log_info "$msg" ;;
            WARN) log_warn "$msg" ;;
            *) log_error "$msg" ;;
        esac
        return 0
    fi
    # TERUGVAL TOT INTEGRATIE MET #11: contractformaat naar stderr, geen eigen logbestand.
    printf '%s %s [dns] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$msg" >&2
}

dns__py() {
    if [[ -z "${PRIMOUS_ROOT:-}" ]]; then
        printf 'dns: FOUT: PRIMOUS_ROOT is niet gezet\n' >&2
        return 2
    fi
    python3 -I "$PRIMOUS_ROOT/lib/py/dns_policy.py" "$@"
}

# Systeemcommando. In testcontext uitsluitend uit $PRIMOUS_TEST_ROOT/bin (nooit het echte).
dns__sys() {
    local cmd="$1"
    shift
    if [[ -n "${PRIMOUS_TEST_ROOT:-}" ]]; then
        if [[ ! -x "$PRIMOUS_TEST_ROOT/bin/$cmd" ]]; then
            dns__log ERROR "testcontext: $cmd ontbreekt in de testmap; geweigerd"
            return 127
        fi
        "$PRIMOUS_TEST_ROOT/bin/$cmd" "$@"
        return
    fi
    command "$cmd" "$@"
}

# Registreert een controle via report.py (#11). Ontbreekt report.py, dan not_implemented.
dns__check() {
    local severity="$1" id="$2" result="$3" detail="$4"
    local report="${PRIMOUS_ROOT:-}/lib/py/report.py"
    if [[ "$result" == ok ]]; then
        dns__log INFO "controle $id: ok"
    else
        dns__log ERROR "controle $id ($severity): $detail"
    fi
    if [[ ! -f "$report" ]]; then
        dns__log ERROR "not_implemented: rapportage via lib/py/report.py (#11) ontbreekt"
        DNS_REPORT_MISSING=1
        return 0
    fi
    python3 -I "$report" check --module dns --id "$id" --severity "$severity" "--$result" "$detail" ||
        DNS_REPORT_MISSING=1
}

# dns__require FUNCTIE... : not_implemented als een integratiefunctie ontbreekt.
dns__require() {
    local fn missing=()
    for fn in "$@"; do
        declare -F "$fn" >/dev/null || missing+=("$fn")
    done
    if ((${#missing[@]} > 0)); then
        dns__log ERROR "not_implemented: integratie ontbreekt (${missing[*]})"
        return 1
    fi
}

# Leest de prioriteitsvolgorde uit de configuratie (#14) als komma-gescheiden lijst.
dns__order() {
    local -a dns__providers=()
    config_get_array dns.providers dns__providers || return
    if ((${#dns__providers[@]} == 0)); then
        dns__log ERROR "dns.providers is leeg"
        return 1
    fi
    local IFS=,
    printf '%s' "${dns__providers[*]}"
}

dns__limit() {
    local key="$1" var="$2" value=""
    config_get "$key" value || return
    if [[ ! "$value" =~ ^[1-9][0-9]{0,2}$ ]]; then
        dns__log ERROR "$key: ongeldige waarde"
        return 2
    fi
    printf -v "$var" '%s' "$value"
}

# Netwerkbeheerders waarvan per-link DNS geneutraliseerd moet worden (M-DNS6).
dns__networkd_files() {
    local dir file
    for dir in /run/systemd/network /etc/systemd/network; do
        for file in "$(dns__path "$dir")"/*.network; do
            [[ -f "$file" ]] && basename -- "$file"
        done
    done | sort -u
}

# Bestanden die de initiele modus beheert (een per regel, zonder testvoorvoegsel).
dns__managed_files() {
    printf '%s\n' "$DNS_RESOLVED_DROPIN"
    if dns__sys systemctl is-enabled --quiet NetworkManager.service 2>/dev/null; then
        printf '%s\n' "$DNS_NM_DROPIN"
    fi
    local name
    while IFS= read -r name; do
        [[ -n "$name" ]] && printf '/etc/systemd/network/%s.d/%s\n' "$name" "$DNS_NETWORKD_DROPIN_NAME"
    done < <(dns__networkd_files)
}

dns__render_for() {
    local file="$1" provider="$2"
    case "$file" in
        "$DNS_RESOLVED_DROPIN")
            if [[ -n "$provider" ]]; then
                dns__py render-resolved --provider "$provider"
            else
                dns__py render-resolved --none
            fi
            ;;
        "$DNS_NM_DROPIN") dns__py render-nm ;;
        */"$DNS_NETWORKD_DROPIN_NAME") dns__py render-networkd ;;
        *) return 2 ;;
    esac
}

# Activeert PROVIDER (leeg = geen upstream, fail closed) met back-up, atomair schrijven,
# herladen en validatie; bij falen volledig herstel via #10.
dns__activate() {
    local provider="$1" file target rc=0
    local -a files=() targets=()
    dns__require backup_register atomic_write backup_restore || return 1
    mapfile -t files < <(dns__managed_files)
    for file in "${files[@]}"; do
        targets+=("$(dns__path "$file")")
    done
    backup_register dns "${targets[@]}" || return 1
    for file in "${files[@]}"; do
        target="$(dns__path "$file")"
        mkdir -p -- "$(dirname -- "$target")" || rc=1
        if [[ "$file" == "$DNS_RESOLVED_DROPIN" ]]; then
            dns__render_for "$file" "$provider" | atomic_write "$target" 0644 root:root \
                python3 -I "$PRIMOUS_ROOT/lib/py/dns_policy.py" lint-resolved --mode initial || rc=1
        else
            dns__render_for "$file" "$provider" | atomic_write "$target" 0644 root:root || rc=1
        fi
        ((rc == 0)) || break
    done
    if ((rc == 0)); then
        dns__sys systemctl reload-or-restart systemd-resolved.service || rc=1
        if [[ " ${files[*]} " == *" $DNS_NM_DROPIN "* ]]; then
            dns__sys systemctl reload NetworkManager.service || rc=1
        fi
        if [[ "${files[*]}" == *"/etc/systemd/network/"* ]]; then
            dns__sys networkctl reload || rc=1
        fi
    fi
    if ((rc == 0)) && [[ -n "$provider" ]]; then
        dns_initial_validate || rc=1
    fi
    if ((rc != 0)); then
        dns__log ERROR "activering van ${provider:-geen provider} mislukt; vorige configuratie wordt hersteld"
        if ! backup_restore dns; then
            dns__log ERROR "herstel van de DNS-configuratie mislukt (status failed, #10)"
        fi
        dns__sys systemctl reload-or-restart systemd-resolved.service || true
        return 1
    fi
    dns__log INFO "DNS-provider actief: ${provider:-geen (fail closed)}"
}

dns__write_state() {
    local json="$1" file
    file="$(dns__path "$DNS_STATE_FILE")"
    local dir
    dir="$(dirname -- "$file")"
    if [[ ! -d "$dir" ]]; then
        mkdir -p -- "$(dirname -- "$dir")" && mkdir -m 0700 -- "$dir" || return 1
    fi
    printf '%s' "$json" | dns__py state-write "$file"
}

# Probe van een provider; geeft 0 als minstens een adres een geldig DoT-antwoord gaf.
dns__probe() {
    local provider="$1" out
    out="$(dns__probe_raw "$provider")" || return 1
    [[ "$(dns__json_field "$out" ok)" == true ]]
}

dns__probe_raw() {
    if [[ -n "${PRIMOUS_TEST_ROOT:-}" ]]; then
        dns__sys dns-probe "$1"
        return
    fi
    dns__py probe --provider "$1"
}

dns_initial_apply() {
    local order provider chosen=""
    local -a eligible=()
    dns__require config_get_array backup_register atomic_write backup_restore || return 1
    order="$(dns__order)" || return 1
    mapfile -t eligible < <(dns__py eligible --order "$order" --lines 2>/dev/null)
    if ((${#eligible[@]} == 0)); then
        dns__log ERROR "geen goedgekeurde provider is activeerbaar (verificatie of beslispunten open); geen DNS-wijziging (fail closed)"
        dns__py eligible --order "$order" --lines >/dev/null || true
        return 1
    fi
    for provider in "${eligible[@]}"; do
        if dns__probe "$provider"; then
            chosen="$provider"
            break
        fi
        dns__log WARN "provider $provider niet bereikbaar via DoT met geldig certificaat"
    done
    if [[ -z "$chosen" ]]; then
        dns__log ERROR "geen goedgekeurde provider bereikbaar; geen onversleutelde of andere fallback (fail closed)"
        return 1
    fi
    dns__activate "$chosen" || return 1
    dns__write_state "{\"schema_version\": 1, \"active\": \"$chosen\", \"counters\": {}, \"outage\": false}"
}

dns_initial_validate() {
    local rc=0 file target out
    target="$(dns__path "$DNS_RESOLVED_DROPIN")"
    if [[ -f "$target" ]] && dns__py lint-resolved --mode initial "$target"; then
        dns__check critical dns.config ok "strict DoT, DNSSEC=yes, geen fallback, LLMNR/mDNS uit"
    else
        dns__check critical dns.config fail "resolved-configuratie ontbreekt of is onveilig"
        rc=1
    fi
    file="$(dns__path /etc/resolv.conf)"
    if [[ -L "$file" && "$(realpath -m -- "$file")" == *"${DNS_STUB_RESOLV#/run}" ]]; then
        dns__check critical dns.resolv_conf ok "resolv.conf verwijst naar de stub van resolved"
    else
        dns__check critical dns.resolv_conf fail "resolv.conf verwijst niet naar $DNS_STUB_RESOLV"
        rc=1
    fi
    if out="$(dns__sys resolvectl dns 2>&1)" && printf '%s\n' "$out" | dns__py check-links; then
        dns__check critical dns.per_link ok "geen per-link DNS-servers (DHCP/RDNSS geneutraliseerd)"
    else
        dns__check critical dns.per_link fail "per-link DNS-servers actief of status onbekend"
        rc=1
    fi
    # Lokale DNSSEC-validatie (B6): de getekende rootzone moet lokaal geauthenticeerd zijn.
    # Dit toont ook dat de trust anchor (KSK-2024) werkt. Geen querynamen in het log.
    if out="$(dns__sys resolvectl query --type=SOA . 2>&1)" &&
        printf '%s\n' "$out" | dns__py check-query --expect authenticated; then
        dns__check critical dns.dnssec_local ok "rootzone lokaal gevalideerd via DoT"
    else
        dns__check critical dns.dnssec_local fail "geen lokaal geauthenticeerd antwoord"
        rc=1
    fi
    # Negatieve test (bogus moet falen): testnaam is beslispunt M-DNS8.
    local bogus
    bogus="$(dns__bogus_name)" || bogus=""
    if [[ -z "$bogus" ]]; then
        dns__check critical dns.dnssec_bogus fail "not_implemented: bogus-testnaam niet vastgesteld (M-DNS8)"
        rc=1
    else
        out="$(dns__sys resolvectl query "$bogus" 2>&1)" || true
        if printf '%s\n' "$out" | dns__py check-query --expect failed; then
            dns__check critical dns.dnssec_bogus ok "ongeldige handtekening geweigerd"
        else
            dns__check critical dns.dnssec_bogus fail "ongeldige handtekening niet geweigerd"
            rc=1
        fi
    fi
    # M-DNS7: een actieve Avahi-dienst (mDNS buiten resolved) wordt gemeld, niet uitgeschakeld.
    if dns__sys systemctl is-active --quiet avahi-daemon.service 2>/dev/null; then
        dns__check warning dns.avahi fail "avahi-daemon actief (mDNS buiten resolved; M-DNS7)"
    else
        dns__check warning dns.avahi ok "geen actieve avahi-daemon"
    fi
    if [[ "${DNS_REPORT_MISSING:-0}" == 1 ]]; then
        rc=1
    fi
    return "$rc"
}

dns__bogus_name() {
    python3 -I -c 'import json,sys
d=json.load(open(sys.argv[1], encoding="utf-8"))
n=d["health"]["bogus_test_name"]
sys.exit(1) if n is None else print(n)' "$PRIMOUS_ROOT/policy/dns-providers.json"
}

# Eén ronde van de health-check. Exitcodes: 0 gezond of overgeslagen, 1 kritiek.
dns_health_run() {
    local order failover failback state results decision action target provider rc=0
    dns__require lock_acquire lock_release config_get config_get_array || return 1
    local lock_rc=0
    lock_acquire primous 0 || lock_rc=$?
    if ((lock_rc == 1)); then
        dns__log INFO "andere Primous-uitvoering actief; health-ronde overgeslagen"
        return 0
    elif ((lock_rc != 0)); then
        dns__log ERROR "lock primous kon niet worden aangemaakt (exitcode $lock_rc)"
        return 1
    fi
    {
        order="$(dns__order)" &&
            dns__limit limits.dns_failover_failures failover &&
            dns__limit limits.dns_failback_successes failback
    } || {
        lock_release primous
        return 1
    }
    local -a eligible=()
    mapfile -t eligible < <(dns__py eligible --order "$order" --lines 2>/dev/null)
    results="{"
    for provider in "${eligible[@]}"; do
        if dns__probe "$provider"; then
            results+="\"$provider\": true,"
        else
            results+="\"$provider\": false,"
        fi
    done
    results="${results%,}}"
    state="$(dns__path "$DNS_STATE_FILE")"
    local tmp
    tmp="$(mktemp)" || {
        lock_release primous
        return 1
    }
    printf '%s' "$results" >"$tmp"
    local eligible_order
    eligible_order="$(
        IFS=,
        printf '%s' "${eligible[*]}"
    )"
    if [[ -z "$eligible_order" ]]; then
        dns__log ERROR "geen activeerbare provider; DNS-configuratie ongewijzigd (fail closed)"
        rm -f -- "$tmp"
        lock_release primous
        return 1
    fi
    decision="$(dns__py decide --state "$state" --results "$tmp" --order "$eligible_order" \
        --failover "$failover" --failback "$failback")" || rc=1
    rm -f -- "$tmp"
    if ((rc != 0)); then
        lock_release primous
        return 1
    fi
    action="$(dns__json_field "$decision" action)"
    target="$(dns__json_field "$decision" target)"
    case "$action" in
        keep) ;;
        switch)
            dns__log WARN "providerwissel naar $target ($(dns__json_field "$decision" reason))"
            if ! dns__activate "$target"; then
                rc=1
            fi
            ;;
        outage)
            dns__log ERROR "volledige uitval van goedgekeurde providers; geen fallback (fail closed)"
            rc=1
            ;;
        *) rc=1 ;;
    esac
    if ((rc == 0)) || [[ "$action" == outage ]]; then
        dns__write_state "$(dns__json_field "$decision" state)" || rc=1
    fi
    lock_release primous
    return "$rc"
}

dns__json_field() {
    python3 -I -c 'import json,sys
v=json.loads(sys.argv[1])[sys.argv[2]]
print("" if v is None else (json.dumps(v, sort_keys=True) if isinstance(v,(dict,list,bool)) else v))' "$1" "$2"
}
