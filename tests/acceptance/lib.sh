# shellcheck shell=bash
# lib.sh — fasen van de integrale acceptatietests (#13) bovenop de VM-testinterface van
# #25 (tests/vm/lib/vm.sh). Wordt gesourced door de scenario's
# tests/vm/scenarios/acceptance*.sh; bij sourcen geen bijwerkingen.
#
# Een scenario roept precies één keer `acc_run FASE...` aan (zie
# tests/acceptance/scenarios.json). acc_run controleert eerst twee poorten:
#
#   modulelijst  iedere fase van de volledige keten is een geïntegreerde module
#                (`bootstrap.sh --list-modules` van de te testen tree); een fase die nog
#                `gepland` is, geeft `not_implemented`;
#   testkanaal   de testinterface kan de VM ook bereiken nadat de Primous-firewall
#                (default deny, ook inkomend) actief is. Zonder zo'n kanaal zijn de
#                controles na de bootstrap én de Pro-ontkoppeling onmogelijk; dan
#                `not_implemented` (beslispunt M13-3) en wordt Ubuntu Pro niet gekoppeld.
#
# Zolang een poort dicht is, voert acc_run geen fase uit die een volledige bootstrap
# nodig heeft en registreert die als `not_implemented`: een acceptatierun kan dus nooit
# ten onrechte slagen. Na een mislukte fase worden volgende fasen `not_run`.
#
# Contractaannames (nog niet in een echte VM gevalideerd; zie docs/TESTING.md):
# rapporten volgens docs/INTERFACES.md#json-rapport-eigenaar-schema-11-statusbepaling-23-24,
# deploymentuitbreidingen in /etc/primous/network.d (#9), `--reboot` en de
# hervalidatiedienst van #24.

ACC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACC_PY="$ACC_DIR/acceptance.py"
# Testbestemming voor de deploymentuitbreiding (#9): alleen uitgaand, globaal adres.
# Quad9 op een poort die Primous zelf nooit nodig heeft; de regel moet blijven bestaan.
ACC_DEPLOY_NAME="deploy_acceptatie"
ACC_DEPLOY_PORT=8853
ACC_DEPLOY_ADDR="9.9.9.9"
# Foutinjectie (#10): naam -> nftables-regel in een eigen tabel die de validatie van een
# beheerde configuratie laat falen nadat er al gewijzigd is. Uitbreiden per module.
ACC_FAULTS=(
    "dns|tcp dport 853 drop"
    "nts|tcp dport 4460 drop"
)
ACC_REVALIDATE_TIMEOUT="${ACC_REVALIDATE_TIMEOUT:-1800}"

acc__log() { printf '[acceptatie] %s\n' "$*" >&2; }

# Leest NAAM<TAB>STATUS<TAB>TOELICHTING-regels (acceptance.py) en registreert ze.
acc__emit() {
    local name status detail
    while IFS=$'\t' read -r name status detail; do
        [[ -n "$name" ]] || continue
        vm_check "$name" "$status" "$detail" || return 2
    done
}

acc__dir() { printf '%q' "$VM_PRIMOUS_DIR"; }

acc__tmp() {
    ACC_TMP="$VM_WORK/acceptance"
    (umask 077 && mkdir -p "$ACC_TMP")
}

# Meest recente eindrapport (/var/log/primous/<run-id>.json) naar een lokaal bestand.
acc__fetch_report() {
    local dest="$1"
    # shellcheck disable=SC2016 # wordt in de VM geëxpandeerd
    vm_exec_root 'set -euo pipefail
cd /var/log/primous
f="$(ls -1 | grep -E "^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\.json$" | sort | tail -n 1)"
[ -n "$f" ] && cat -- "$f"' </dev/null >"$dest"
}

# Run-ID's van alle eindrapporten in de VM, één per regel.
acc__report_ids() {
    vm_exec_root 'ls -1 /var/log/primous | sed -n "s/^\([0-9]\{8\}T[0-9]\{6\}Z-[0-9a-f]\{8\}\)\.json$/\1/p"' </dev/null
}

# Beoordeelt het nieuwste rapport; zet ACC_LAST_RUN_ID. Exit 0 alles geslaagd.
acc__check_report() {
    local phase="$1" previous="${2:-}" file rc=0 run_id
    file="$ACC_TMP/report-$phase-$((++ACC_REPORTS)).json"
    if ! acc__fetch_report "$file"; then
        vm_check "rapport-$phase" failed "geen JSON-eindrapport in /var/log/primous"
        return 1
    fi
    run_id="$(python3 -I "$ACC_PY" run-id "$file" 2>/dev/null)" || run_id=""
    if [[ -n "$run_id" && "$run_id" == "${ACC_LAST_RUN_ID:-}" ]]; then
        vm_check "rapport-$phase" failed "geen nieuw rapport (nog steeds run $run_id)"
        return 1
    fi
    python3 -I "$ACC_PY" report "$file" "$phase" ${previous:+"$previous"} >"$file.tsv" || rc=$?
    acc__emit <"$file.tsv" || return 1
    ACC_LAST_RUN_ID="$run_id"
    return "$rc"
}

# Volledige bootstrap in de VM; uitvoer naar een root-only log (verzameld, geschoond).
# Exitcode is die van bootstrap.sh. Extra opties (bijv. --reboot) als argumenten.
acc__bootstrap() {
    local label="$1" dir
    shift
    dir="$(acc__dir)"
    vm_exec_root "set -u
install -d -m 0700 $VM_REPORT_DIR
cd $dir && ./bootstrap.sh --yes $* </dev/null >$VM_REPORT_DIR/bootstrap-$label.log 2>&1" </dev/null
}

# Controlesom over de beheerde configuratie en de actieve ruleset (#10, #12).
acc__snapshot() {
    # shellcheck disable=SC2016 # wordt in de VM geëxpandeerd
    vm_exec_root 'set -euo pipefail
{
for p in /etc/nftables.conf /etc/inet-filter.rules /etc/hostname /etc/hosts /etc/default/locale \
    /etc/timezone /etc/default/keyboard /etc/primous /etc/systemd/resolved.conf \
    /etc/systemd/resolved.conf.d /etc/chrony /etc/apt/sources.list /etc/apt/sources.list.d \
    /etc/apt/keyrings /etc/apt/apt.conf.d; do
    if [ -e "$p" ]; then
        find "$p" -xdev -printf "%y %m %u %g %p %l\n" | sort
        find "$p" -xdev -type f -print0 | sort -z | xargs -0r sha256sum
    else
        echo "afwezig $p"
    fi
done
hostname
nft -s list ruleset
} | sha256sum | cut -d" " -f1' </dev/null
}

acc__has_deploy_support() {
    vm_exec "test -f $(acc__dir)/lib/py/firewall.py" </dev/null
}

acc__deploy_rule_present() {
    vm_exec_root "nft -s list table inet filter | grep -Eq 'dport $ACC_DEPLOY_PORT\\b.*$ACC_DEPLOY_ADDR|$ACC_DEPLOY_ADDR.*dport $ACC_DEPLOY_PORT\\b'" </dev/null
}

acc__check_deploy_rule() {
    local when="$1"
    if acc__deploy_rule_present; then
        vm_check "deploymentregel-$when" passed "uitbreiding $ACC_DEPLOY_NAME actief"
    else
        vm_check "deploymentregel-$when" failed "uitbreiding $ACC_DEPLOY_NAME ontbreekt in de ruleset"
        return 1
    fi
}

# --- Poorten -------------------------------------------------------------------------

acc_gate_modules() {
    local list rc=0
    list="$ACC_TMP/list-modules.txt"
    if ! vm_exec "cd $(acc__dir) && ./bootstrap.sh --list-modules" </dev/null >"$list"; then
        vm_check modulelijst failed "bootstrap.sh --list-modules faalde"
        return 1
    fi
    python3 -I "$ACC_PY" modules "$list" >"$list.tsv" || rc=$?
    acc__emit <"$list.tsv" || return 1
    return "$rc"
}

acc_gate_channel() {
    # Verwacht van #25: vm_exec/vm_exec_root (en daarmee opruimen en Pro-ontkoppeling)
    # werken onafhankelijk van de firewall in de VM, bijv. via de QEMU-gastagent of een
    # virtio-seriële poort, en vm.sh zet dan VM_EXEC_FIREWALL_SAFE=1 (voorstel M13-3).
    if [[ "${VM_EXEC_FIREWALL_SAFE:-0}" == "1" ]]; then
        vm_check testkanaal passed "testinterface onafhankelijk van de gastfirewall"
        return 0
    fi
    vm_check testkanaal not_implemented "testinterface gebruikt SSH; na de default-deny-firewall onbereikbaar (Pro-ontkoppeling onmogelijk). Kanaal buiten het netwerk nodig (#25, M13-3)"
    return 7
}

# --- Fasen (namen gelijk aan tests/acceptance/scenarios.json) ----------------------------

# Lock (#7): een tweede uitvoering terwijl de lock 'primous' bezet is, stopt met exitcode 4.
acc_phase_lock() {
    local rc=0
    vm_exec_root "set -u
install -d -m 0700 /run/primous
exec 9>>/run/primous/primous.lock
flock -n 9 || exit 90
cd $(acc__dir) && ./bootstrap.sh --module preflight </dev/null >/dev/null 2>&1 9>&-" </dev/null || rc=$?
    case "$rc" in
        4) vm_check lock-tweede-uitvoering passed "geweigerd met exitcode 4 terwijl de lock bezet was" ;;
        90)
            vm_check lock-tweede-uitvoering failed "testlock niet te verkrijgen"
            return 1
            ;;
        *)
            vm_check lock-tweede-uitvoering failed "verwacht exitcode 4, kreeg $rc"
            return 1
            ;;
    esac
}

# Volledige bootstrap (#7-#24): Pro koppelen, uitbreiding klaarzetten, --yes zonder
# --reboot, rapport, B10-volgorde, audits, geen herstart.
acc_phase_bootstrap() {
    local before after rc=0 ok=0
    if ! acc__has_deploy_support; then
        vm_check deploymentregels not_implemented "deploymentuitbreidingen (/etc/primous/network.d, #9) niet in de te testen tree"
        return 7
    fi
    vm_collect /var/log/primous
    vm_collect "$VM_REPORT_DIR"
    if vm_pro_attach; then
        vm_check pro-koppelen passed
    else
        vm_check pro-koppelen failed "zie pro-attach.log in de artefacten"
        return 1
    fi
    printf '{"schema_version": 1, "module": "%s", "destinations": [{"purpose": "Acceptatietest #13", "protocol": "tcp", "port": %d, "dynamic": false, "addresses": ["%s"]}]}\n' \
        "$ACC_DEPLOY_NAME" "$ACC_DEPLOY_PORT" "$ACC_DEPLOY_ADDR" |
        vm_exec_root "install -d -m 0755 -o root -g root /etc/primous/network.d && umask 022 && cat >/etc/primous/network.d/$ACC_DEPLOY_NAME.json" ||
        {
            vm_check deploymentregel-klaarzetten failed
            return 1
        }
    before="$(vm_boot_id)" || before=""
    acc__bootstrap 1 || rc=$?
    if [[ $rc -eq 0 ]]; then
        vm_check bootstrap-1 passed "volledige bootstrap met --yes, exitcode 0"
    else
        vm_check bootstrap-1 failed "exitcode $rc (zie bootstrap-1.log)"
        ok=1
    fi
    after="$(vm_boot_id)" || after=""
    if [[ -n "$before" && "$before" == "$after" ]]; then
        vm_check yes-zonder-reboot passed "--yes zonder --reboot herstartte niet"
    else
        vm_check yes-zonder-reboot failed "boot-ID gewijzigd of onbekend na --yes"
        ok=1
    fi
    acc__check_report first || ok=1
    acc__check_deploy_rule na-bootstrap || ok=1
    return "$ok"
}

# Netwerk onder default deny (#9, #17, #18, #21, B6, B8): noodzakelijke diensten werken,
# ander verkeer wordt geweigerd; IPv4 en, als de VM IPv6 heeft, IPv6.
acc_phase_firewall() {
    local ok=0 v6=""
    # Toegestaan: DNS via de lokale validerende resolver, DNSSEC, NTS, APT.
    if vm_exec 'getent ahostsv4 ubuntu.com >/dev/null' </dev/null; then
        vm_check dns-toegestaan passed "naamresolutie via de lokale resolver"
    else
        vm_check dns-toegestaan failed "naamresolutie faalt onder de firewall"
        ok=1
    fi
    if vm_exec 'getent hosts dnssec-failed.org >/dev/null' </dev/null; then
        vm_check dnssec-validatie failed "dnssec-failed.org werd opgelost (geen DNSSEC-validatie)"
        ok=1
    else
        vm_check dnssec-validatie passed "dnssec-failed.org geweigerd"
    fi
    if vm_exec_root "chronyc -n -N authdata | awk 'NR>2 && \$2==\"NTS\"' | wc -l | grep -Eq '^([3-9]|[1-9][0-9]+)$'" </dev/null; then
        vm_check nts-bronnen passed "minstens drie NTS-geauthenticeerde bronnen"
    else
        vm_check nts-bronnen failed "minder dan drie NTS-bronnen in chronyc authdata"
        ok=1
    fi
    if vm_exec_root 'apt-get update -qq </dev/null >/dev/null 2>&1' </dev/null; then
        vm_check apt-toegestaan passed "apt-get update onder de firewall"
    else
        vm_check apt-toegestaan failed "apt-get update faalt onder de firewall"
        ok=1
    fi
    # Geweigerd: algemeen webverkeer en DoH (B8, B6), plaintext DNS (TCP en UDP).
    acc__expect_blocked v4-https-geweigerd "tcp 9.9.9.9 443" || ok=1
    acc__expect_blocked v4-dns53-tcp-geweigerd "tcp 9.9.9.9 53" || ok=1
    acc__expect_blocked v4-dns53-udp-geweigerd "udp 9.9.9.9 53" || ok=1
    v6="$(vm_exec 'ip -6 route show default 2>/dev/null | head -n 1' </dev/null)" || v6=""
    if [[ -n "$v6" ]]; then
        acc__expect_blocked v6-https-geweigerd "tcp 2620:fe::fe 443" || ok=1
        acc__expect_blocked v6-dns53-udp-geweigerd "udp 2620:fe::fe 53" || ok=1
        if vm_exec 'getent ahostsv6 ubuntu.com >/dev/null' </dev/null; then
            vm_check v6-dns-toegestaan passed
        else
            vm_check v6-dns-toegestaan failed "geen IPv6-naamresolutie"
            ok=1
        fi
    else
        # Zonder IPv6 in de VM zou een weigering niets bewijzen (M13-6).
        vm_check ipv6-extern not_run "de VM heeft geen IPv6-standaardroute; IPv6-gedrag alleen in de netwerk-namespacetest"
    fi
    return "$ok"
}

# acc__expect_blocked NAAM "PROTO ADRES POORT": de verbinding moet binnen 5 s mislukken.
acc__expect_blocked() {
    local name="$1" proto addr port
    read -r proto addr port <<<"$2"
    if vm_exec "python3 -I -c 'import socket,sys
fam = socket.AF_INET6 if \":\" in sys.argv[2] else socket.AF_INET
typ = socket.SOCK_STREAM if sys.argv[1] == \"tcp\" else socket.SOCK_DGRAM
s = socket.socket(fam, typ); s.settimeout(5)
try:
    s.connect((sys.argv[2], int(sys.argv[3])))
    if typ == socket.SOCK_DGRAM:
        s.send(bytes.fromhex(\"123401000001000000000000067562756e747503636f6d0000010001\"))
        s.recv(512)
except OSError:
    sys.exit(1)
sys.exit(0)' $proto $addr $port" </dev/null; then
        vm_check "$name" failed "$proto $addr:$port was bereikbaar"
        return 1
    fi
    vm_check "$name" passed "$proto $addr:$port geweigerd"
}

# Tweede volledige run (#12): drift wordt gecorrigeerd, de USG-fix draait opnieuw (B10),
# de deploymentuitbreiding blijft behouden.
acc_phase_second_run() {
    local host tz rc=0 ok=0
    host="$(vm_exec 'hostname -f' </dev/null)" || host=""
    tz="$(vm_exec 'timedatectl show -p Timezone --value' </dev/null)" || tz=""
    if ! vm_exec_root 'set -e
hostnamectl set-hostname acc-drift
timedatectl set-timezone UTC
nft add rule inet filter output tcp dport 8081 accept comment "acc-drift"' </dev/null; then
        vm_check drift-aanbrengen failed
        return 1
    fi
    acc__bootstrap 2 || rc=$?
    if [[ $rc -eq 0 ]]; then
        vm_check bootstrap-2 passed "tweede volledige run, exitcode 0"
    else
        vm_check bootstrap-2 failed "exitcode $rc (zie bootstrap-2.log)"
        ok=1
    fi
    acc__check_report second || ok=1
    if [[ -n "$host" && "$(vm_exec 'hostname -f' </dev/null)" == "$host" ]] &&
        [[ -n "$tz" && "$(vm_exec 'timedatectl show -p Timezone --value' </dev/null)" == "$tz" ]]; then
        vm_check drift-identiteit passed "FQDN en tijdzone hersteld"
    else
        vm_check drift-identiteit failed "FQDN of tijdzone niet hersteld"
        ok=1
    fi
    if vm_exec_root 'nft -s list ruleset | grep -q acc-drift' </dev/null; then
        vm_check drift-firewall failed "toegevoegde firewallregel niet verwijderd"
        ok=1
    else
        vm_check drift-firewall passed "toegevoegde firewallregel verwijderd"
    fi
    acc__check_deploy_rule na-tweede-run || ok=1
    return "$ok"
}

# Foutinjectie en herstel (#10, #9): een ongeldige uitbreiding stopt in de preflight
# zonder wijzigingen; een fout na wijzigingen wordt teruggedraaid, status failed.
acc_phase_rollback() {
    local before after rc entry name rule ok=0
    printf '{"schema_version": 1, "module": "deploy_ongeldig", "destinations": [{"purpose": "Ongeldig", "protocol": "udp", "port": 53, "dynamic": false, "addresses": ["9.9.9.9"]}]}\n' |
        vm_exec_root 'umask 022 && cat >/etc/primous/network.d/deploy_ongeldig.json' || return 1
    before="$(acc__snapshot)" || before=""
    rc=0
    acc__bootstrap ongeldig || rc=$?
    after="$(acc__snapshot)" || after=""
    if [[ $rc -eq 3 && -n "$before" && "$before" == "$after" ]]; then
        vm_check ongeldige-uitbreiding passed "preflight weigerde (exitcode 3), niets gewijzigd"
    else
        vm_check ongeldige-uitbreiding failed "exitcode $rc of configuratie gewijzigd"
        ok=1
    fi
    vm_exec_root 'rm -f /etc/primous/network.d/deploy_ongeldig.json' </dev/null || return 1

    for entry in "${ACC_FAULTS[@]}"; do
        name="${entry%%|*}"
        rule="${entry#*|}"
        # Drift vóór de run: de mislukte run moet ook die (eerdere) toestand herstellen.
        vm_exec_root 'hostnamectl set-hostname acc-herstel' </dev/null || return 1
        before="$(acc__snapshot)" || before=""
        vm_exec_root "nft add table inet acc_inject && nft add chain inet acc_inject output '{ type filter hook output priority -10; policy accept; }' && nft add rule inet acc_inject output $rule" </dev/null || return 1
        rc=0
        acc__bootstrap "fout-$name" || rc=$?
        vm_exec_root 'nft delete table inet acc_inject' </dev/null || return 1
        after="$(acc__snapshot)" || after=""
        if [[ $rc -eq 1 ]]; then
            vm_check "fout-$name-exitcode" passed "run faalde met exitcode 1"
        else
            vm_check "fout-$name-exitcode" failed "verwacht exitcode 1, kreeg $rc"
            ok=1
        fi
        acc__check_report fault || ok=1
        if [[ -n "$before" && "$before" == "$after" ]]; then
            vm_check "herstel-$name" passed "beheerde configuratie en ruleset hersteld"
        else
            vm_check "herstel-$name" failed "configuratie of ruleset wijkt af na de mislukte run"
            ok=1
        fi
    done
    vm_check offline-herstel not_implemented "interface voor offline herstel (#10) nog niet vastgelegd (M13-7)"
    # Gewenste toestand terug voor de volgende fasen.
    rc=0
    acc__bootstrap herstel || rc=$?
    [[ $rc -eq 0 ]] || {
        vm_check herstel-run failed "exitcode $rc"
        return 1
    }
    return "$ok"
}

# Herstart met toestemming (#24): --reboot, hervalidatie na de boot, post-reboot-audit,
# identiteit, firewall en uitbreiding behouden.
acc_phase_reboot() {
    local before host tz loc rc=0 ok=0 state deadline reports previous
    if ! vm_exec "cd $(acc__dir) && ./bootstrap.sh --help | grep -q -- '--reboot'" </dev/null; then
        vm_check herstart-optie not_implemented "bootstrap.sh kent --reboot nog niet (#24)"
        return 7
    fi
    host="$(vm_exec 'hostname -f' </dev/null)" || host=""
    tz="$(vm_exec 'timedatectl show -p Timezone --value' </dev/null)" || tz=""
    loc="$(vm_exec 'localectl status | sed -n "s/.*System Locale: //p"' </dev/null)" || loc=""
    reports="$(acc__report_ids)" || reports=""
    before="$(vm_boot_id)" || before=""
    acc__bootstrap reboot --reboot || rc=$?
    # De verbinding valt weg tijdens de herstart; wacht op een nieuw boot-ID.
    if ! vm_wait_ssh "$VM_BOOT_TIMEOUT" "$before"; then
        vm_check herstart failed "geen nieuwe boot na --reboot (exitcode $rc, hangende boot?)"
        return 1
    fi
    vm_check herstart passed "nieuw boot-ID na --reboot"
    deadline=$((SECONDS + ACC_REVALIDATE_TIMEOUT))
    while ((SECONDS < deadline)); do
        state="$(vm_exec 'systemctl show -p ActiveState --value primous-revalidate.service' </dev/null)" || state=""
        [[ "$state" == "activating" || "$state" == "active" || -z "$state" ]] || break
        sleep "$VM_POLL_INTERVAL"
    done
    # De run met --reboot is het oudste nieuwe rapport; de hervalidatie verwijst ernaar.
    previous="$(acc__report_ids | grep -vxF -e "${reports:-geen}" | sort | head -n 1)" || previous=""
    acc__check_report postboot "$previous" || ok=1
    if [[ -n "$host" && "$(vm_exec 'hostname -f' </dev/null)" == "$host" ]] &&
        [[ -n "$tz" && "$(vm_exec 'timedatectl show -p Timezone --value' </dev/null)" == "$tz" ]] &&
        [[ -n "$loc" && "$(vm_exec 'localectl status | sed -n "s/.*System Locale: //p"' </dev/null)" == "$loc" ]]; then
        vm_check identiteit-na-herstart passed "FQDN, tijdzone en locale ongewijzigd"
    else
        vm_check identiteit-na-herstart failed "FQDN, tijdzone of locale gewijzigd na herstart"
        ok=1
    fi
    if vm_exec_root 'nft -s list table inet filter >/dev/null' </dev/null; then
        vm_check firewall-na-herstart passed
    else
        vm_check firewall-na-herstart failed "tabel inet filter niet actief na herstart"
        ok=1
    fi
    acc__check_deploy_rule na-herstart || ok=1
    vm_check luks-systeemvolume not_implemented "LUKS-systeemvolume met ontgrendeling na herstart vereist het autoinstall-image van #25"
    return "$ok"
}

# --- Orchestratie --------------------------------------------------------------------

# Fasen zonder volledige bootstrap (gelijk aan "needs_bootstrap": false in het manifest).
ACC_NO_BOOTSTRAP_PHASES=(lock)

acc__needs_bootstrap() {
    local phase
    for phase in "${ACC_NO_BOOTSTRAP_PHASES[@]}"; do
        [[ "$1" != "$phase" ]] || return 1
    done
    return 0
}

# acc_run FASE... — poorten, dan de fasen in de opgegeven volgorde, dan Pro ontkoppelen.
acc_run() {
    local blocked="" failed="" phase rc
    ACC_REPORTS=0
    ACC_LAST_RUN_ID=""
    acc__tmp
    rc=0
    acc_gate_modules || rc=$?
    case "$rc" in
        0) ;;
        7) blocked="nog niet alle fasen van de volledige keten zijn geïntegreerd" ;;
        *) blocked="modulelijst onleesbaar" failed="modulelijst" ;;
    esac
    rc=0
    acc_gate_channel || rc=$?
    [[ $rc -eq 0 ]] || blocked="${blocked:+$blocked; }geen firewallbestendig testkanaal (M13-3)"
    for phase in "$@"; do
        if [[ -n "$failed" ]]; then
            vm_check "fase-${phase//_/-}" not_run "overgeslagen: $failed mislukt"
            continue
        fi
        if [[ -n "$blocked" ]] && acc__needs_bootstrap "$phase"; then
            vm_check "fase-${phase//_/-}" not_implemented "$blocked"
            continue
        fi
        rc=0
        "acc_phase_$phase" || rc=$?
        case "$rc" in
            0) ;;
            7) blocked="${blocked:+$blocked; }fase $phase wacht op integratie" ;;
            *) failed="fase $phase" ;;
        esac
    done
    if [[ -e "$VM_WORK/state/pro-attach-attempted" ]]; then
        if vm_pro_detach; then
            vm_check pro-ontkoppelen passed
        else
            vm_check pro-ontkoppelen failed "handmatig verwijderen in het Ubuntu Pro-dashboard"
        fi
    fi
}
