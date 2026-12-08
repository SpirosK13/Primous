# shellcheck shell=bash
# lib/nts.sh — NTS via chrony en klokvertrouwen (issue #18, besluit B5). Alleen functies;
# `source` heeft geen bijwerkingen. Contract: docs/INTERFACES.md, sectie "NTS en veilige
# initialisatie (eigenaar #18)"; ontwerp en beslispunten: docs/NTS.md.
#
# Publieke interface:
#   nts_clock_plausible          alleen lezen: is de systeemklok aannemelijk (vóór netwerk)?
#   nts_manual_clock_correction  alleen interactief: gecontroleerde handmatige correctie
#   nts_chrony_apply             chrony-configuratie (alleen NTS) en uitschakelen van timesyncd
#   nts_wait_sync                wacht op vastgestelde NTS-synchronisatie (timeout uit #14)
#   nts_validate                 alleen lezen: configuratie, tijdsdiensten en synchronisatie
#
# Integratiepunten (nog niet op deze branch): #10 backup_register/atomic_write/backup_restore,
# #11 log_* en lib/py/report.py, #14 config_get/config_get_array. Ontbreekt er een, dan
# not_implemented en niet-nul (fail closed).
#
# Testcontext: alleen met PRIMOUS_TEST_ROOT. Systeempaden liggen dan onder die map en
# systeemcommando's komen uitsluitend uit "$PRIMOUS_TEST_ROOT/bin"; de klok wordt nooit
# echt gezet (lib/py/nts_policy.py set-clock legt dan alleen vast).

NTS_CHRONY_CONF=/etc/chrony/chrony.conf

nts__path() {
    # Binnen bootstrap.sh core_path van #7 (gevalideerde testcontext); daarbuiten (losse
    # unittests van deze bibliotheek) hetzelfde gedrag op basis van PRIMOUS_TEST_ROOT.
    if declare -F core_path >/dev/null; then
        printf '%s' "$(core_path "$1")"
        return
    fi
    printf '%s%s' "${PRIMOUS_TEST_ROOT:-}" "$1"
}

nts__log() {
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
    printf '%s %s [nts] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$msg" >&2
}

nts__py() {
    if [[ -z "${PRIMOUS_ROOT:-}" ]]; then
        printf 'nts: FOUT: PRIMOUS_ROOT is niet gezet\n' >&2
        return 2
    fi
    python3 -I "$PRIMOUS_ROOT/lib/py/nts_policy.py" "$@"
}

nts__sys() {
    local cmd="$1"
    shift
    if [[ -n "${PRIMOUS_TEST_ROOT:-}" ]]; then
        if [[ ! -x "$PRIMOUS_TEST_ROOT/bin/$cmd" ]]; then
            nts__log ERROR "testcontext: $cmd ontbreekt in de testmap; geweigerd"
            return 127
        fi
        "$PRIMOUS_TEST_ROOT/bin/$cmd" "$@"
        return
    fi
    command "$cmd" "$@"
}

nts__require() {
    local fn missing=()
    for fn in "$@"; do
        declare -F "$fn" >/dev/null || missing+=("$fn")
    done
    if ((${#missing[@]} > 0)); then
        nts__log ERROR "not_implemented: integratie ontbreekt (${missing[*]})"
        return 1
    fi
}

# Rapport (#11). Ontbreekt report.py, dan not_implemented (NTS_REPORT_MISSING=1).
nts__report() {
    local report="${PRIMOUS_ROOT:-}/lib/py/report.py"
    if [[ ! -f "$report" ]]; then
        nts__log ERROR "not_implemented: rapportage via lib/py/report.py (#11) ontbreekt"
        NTS_REPORT_MISSING=1
        return 0
    fi
    python3 -I "$report" "$@" || NTS_REPORT_MISSING=1
}

nts__check() {
    local severity="$1" id="$2" result="$3" detail="$4"
    if [[ "$result" == ok ]]; then
        nts__log INFO "controle $id: ok"
    else
        nts__log ERROR "controle $id ($severity): $detail"
    fi
    nts__report check --module nts --id "$id" --severity "$severity" "--$result" "$detail"
}

nts__order() {
    local -a nts__providers=()
    config_get_array nts.providers nts__providers || return
    if ((${#nts__providers[@]} == 0)); then
        nts__log ERROR "nts.providers is leeg"
        return 1
    fi
    local IFS=,
    printf '%s' "${nts__providers[*]}"
}

nts__setting() {
    python3 -I -c 'import json,sys
d=json.load(open(sys.argv[1], encoding="utf-8"))
print(d[sys.argv[2]][sys.argv[3]])' "$PRIMOUS_ROOT/policy/nts-providers.json" "$1" "$2"
}

nts_clock_plausible() {
    local now=()
    if [[ -n "${PRIMOUS_TEST_ROOT:-}" && -f "$PRIMOUS_TEST_ROOT/now" ]]; then
        now=(--now "$(<"$PRIMOUS_TEST_ROOT/now")")
    fi
    nts__py clock-check --root "${PRIMOUS_TEST_ROOT:-/}" "${now[@]}"
}

# Handmatige correctie (B5): alleen interactief, nooit bij --yes. De ingevoerde UTC-tijd
# wordt gecontroleerd op aannemelijkheid en alleen in de systeemklok gezet (nooit RTC). Het
# klokvertrouwen wordt "manual" en geldt nooit als bewijs van synchronisatie.
nts_manual_clock_correction() {
    if [[ "${PRIMOUS_ASSUME_YES:-0}" == 1 || "${PRIMOUS_INTERACTIVE:-0}" != 1 ]]; then
        nts__log ERROR "klok niet aannemelijk en geen interactieve uitvoering: stop (B5)"
        return 1
    fi
    local input result offset attempt
    for attempt in 1 2 3; do
        printf 'Huidige UTC-tijd (JJJJ-MM-DDTUU:MM:SSZ), leeg om te stoppen: ' >&2
        IFS= read -r input || return 1
        [[ -z "$input" ]] && return 1
        if result="$(nts__py set-clock --utc "$input" --root "${PRIMOUS_TEST_ROOT:-/}")"; then
            offset="$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["offset_seconds"])' "$result")"
            nts__log WARN "systeemklok handmatig gecorrigeerd (${offset} s); klokvertrouwen: manual"
            nts__report clock --trust manual --offset-seconds "$offset" --detail "handmatige correctie (B5)"
            return 0
        fi
        nts__log WARN "ongeldige of niet-aannemelijke tijd (poging $attempt van 3)"
    done
    return 1
}

nts_chrony_apply() {
    local order min_sources conf rc=0
    local -a eligible=()
    nts__require config_get config_get_array backup_register atomic_write backup_restore || return 1
    order="$(nts__order)" || return 1
    config_get nts.min_sources min_sources || return 1
    mapfile -t eligible < <(nts__py eligible --order "$order" --lines 2>/dev/null)
    if ((${#eligible[@]} == 0)); then
        nts__log ERROR "geen goedgekeurde NTS-provider is bruikbaar (verificatie of beslispunten open); chrony ongewijzigd (fail closed)"
        return 1
    fi
    order="$(
        IFS=,
        printf '%s' "${eligible[*]}"
    )"
    conf="$(nts__path "$NTS_CHRONY_CONF")"
    mkdir -p -- "$(dirname -- "$conf")" || return 1
    backup_register nts "$conf" || return 1
    nts__py render-chrony --order "$order" --min-sources "$min_sources" |
        atomic_write "$conf" 0644 root:root \
            python3 -I "$PRIMOUS_ROOT/lib/py/nts_policy.py" lint-chrony --min-sources "$min_sources" || rc=1
    if ((rc == 0)); then
        # Conflicterende tijdsdienst uit (B5/#18); USG zet die bij iedere fix weer aan (#8).
        nts__sys systemctl disable --now systemd-timesyncd.service || rc=1
        nts__sys systemctl enable chrony.service || rc=1
        nts__sys systemctl restart chrony.service || rc=1
    fi
    if ((rc != 0)); then
        nts__log ERROR "chrony-configuratie mislukt; vorige configuratie wordt hersteld"
        backup_restore nts || nts__log ERROR "herstel van de chrony-configuratie mislukt (status failed, #10)"
        return 1
    fi
    nts__log INFO "chrony geconfigureerd met NTS-bronnen van: $order"
}

# Eén beoordeling van de actuele synchronisatie. Uitvoer: JSON van sync-status.
nts__sync_once() {
    local min_sources="$1" dir rc=0
    dir="$(mktemp -d)" || return 1
    nts__sys chronyc -c tracking >"$dir/tracking" 2>/dev/null || rc=1
    nts__sys chronyc -c -N sources >"$dir/sources" 2>/dev/null || rc=1
    nts__sys chronyc -c -N authdata >"$dir/authdata" 2>/dev/null || rc=1
    if ((rc == 0)); then
        nts__py sync-status --tracking "$dir/tracking" --sources "$dir/sources" \
            --authdata "$dir/authdata" --min-sources "$min_sources" || rc=1
    fi
    rm -rf -- "$dir"
    return "$rc"
}

# Wacht op NTS-synchronisatie. Timeout uit timeouts.nts_sync_seconds (#14); null betekent
# "nog niet vastgesteld" (M-NTS4) en stopt fail closed. Geslaagd: klokvertrouwen "nts".
nts_wait_sync() {
    local timeout min_sources retries pause poll attempt elapsed status=""
    nts__require config_get || return 1
    if ! config_get timeouts.nts_sync_seconds timeout || [[ ! "$timeout" =~ ^[1-9][0-9]{0,3}$ ]]; then
        nts__log ERROR "timeouts.nts_sync_seconds niet vastgesteld (M-NTS4); stop (fail closed)"
        return 1
    fi
    config_get nts.min_sources min_sources || return 1
    retries="$(nts__setting sync retries)" || return 1
    pause="$(nts__setting sync retry_pause_seconds)" || return 1
    poll="$(nts__setting sync poll_interval_seconds)" || return 1
    for ((attempt = 0; attempt <= retries; attempt++)); do
        if ((attempt > 0)); then
            nts__log WARN "nog geen NTS-synchronisatie; nieuwe poging $attempt van $retries"
            nts__sys sleep "$pause"
        fi
        elapsed=0
        while ((elapsed < timeout)); do
            if status="$(nts__sync_once "$min_sources")"; then
                nts__log INFO "NTS-synchronisatie vastgesteld"
                nts__report clock --trust nts --detail "NTS-synchronisatie vastgesteld"
                printf '%s\n' "$status"
                return 0
            fi
            nts__sys sleep "$poll"
            elapsed=$((elapsed + poll))
        done
    done
    nts__log ERROR "geen NTS-synchronisatie binnen de timeout: ${status:-geen status}"
    return 1
}

nts_validate() {
    local conf min_sources="" status rc=0
    conf="$(nts__path "$NTS_CHRONY_CONF")"
    if declare -F config_get >/dev/null; then
        config_get nts.min_sources min_sources || min_sources=""
    fi
    if [[ -z "$min_sources" ]]; then
        nts__check critical nts.config fail "not_implemented: nts.min_sources niet leesbaar (#14)"
        rc=1
    elif [[ -f "$conf" ]] && nts__py lint-chrony --min-sources "$min_sources" "$conf"; then
        nts__check critical nts.config ok "alleen NTS-bronnen, authselectmode require, minsources $min_sources"
    else
        nts__check critical nts.config fail "chrony-configuratie ontbreekt, is onveilig of bevat ongeautoriseerde bronnen"
        rc=1
    fi
    if nts__sys systemctl is-active --quiet systemd-timesyncd.service; then
        nts__check critical nts.conflicting_service fail "systemd-timesyncd actief (onbeveiligde NTP; na USG-fix #8?)"
        rc=1
    else
        nts__check critical nts.conflicting_service ok "geen conflicterende tijdsdienst"
    fi
    if nts__sys systemctl is-active --quiet chrony.service; then
        nts__check critical nts.chrony_active ok "chrony actief"
    else
        nts__check critical nts.chrony_active fail "chrony niet actief"
        rc=1
    fi
    if [[ -n "$min_sources" ]] && status="$(nts__sync_once "$min_sources")"; then
        nts__check critical nts.sync ok "NTS-synchronisatie: $status"
    else
        nts__check critical nts.sync fail "geen vastgestelde NTS-synchronisatie: ${status:-geen status}"
        rc=1
    fi
    if [[ "${NTS_REPORT_MISSING:-0}" == 1 ]]; then
        rc=1
    fi
    return "$rc"
}
