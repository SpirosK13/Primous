# shellcheck shell=bash
# modules/reboot.sh — herstartbehoefte, herstarttoestemming en hervalidatie na herstart.
# Eigenaar: #24 (reboot_required, --reboot en hervalidatie; B4). Modulecontract en
# hervalidatiecontract: docs/INTERFACES.md. Ontwerp: docs/ARCHITECTURE.md (Herstart).
#
# Afrondingshook: draait in iedere modus als laatste stap (ook bij --module).
# - Herstart nooit zonder --reboot; --yes is geen toestemming. Zonder --reboot alleen
#   een melding.
# - Bij een volledige uitvoering met herstartbehoefte: persistente, niet-vertrouwelijke
#   marker (lib/py/revalidation.py) en een eenmalige hervalidatiedienst
#   (files/systemd/primous-revalidate.service). Zolang de marker open staat, weigert
#   iedere nieuwe uitvoering in de preflight (exitcode 3).
# - De hervalidatie (bootstrap.sh --revalidate) herstart zelf nooit (lusbeveiliging).

readonly REBOOT_UNIT="primous-revalidate.service"
_REBOOT_REASONS=()
_REBOOT_SERVICES=()
_REBOOT_APPROVED=0
_REBOOT_REPORT_NOTED=0

_reboot_py() { python3 -I "$PRIMOUS_ROOT/lib/py/revalidation.py" --state-dir "$PRIMOUS_STATE_DIR" "$@"; }
_reboot_helper() { python3 -I "$PRIMOUS_ROOT/lib/py/revalidation.py" "$@"; }

# --- Rapport (schema en hulpprogramma: #11) -----------------------------------------
# Rebasepunt: zodra #11 (lib/py/report.py) en de integratie in bootstrap.sh (#7) er
# zijn, worden herstartredenen, de status reboot_required en de sectie 'revalidation'
# in het werkrapport vastgelegd. Tot dan meldt deze functie eenmalig not_implemented.
_reboot_report() {
    local py="$PRIMOUS_ROOT/lib/py/report.py" work="" rc=0
    if [[ -f "$py" ]]; then
        work="$(python3 -I "$py" path --work 2>/dev/null)" || work=""
    fi
    if [[ -z "$work" || ! -f "$work" ]]; then
        if [[ $_REBOOT_REPORT_NOTED -eq 0 ]]; then
            _REBOOT_REPORT_NOTED=1
            say "JSON-rapport (#11): nog niet geïntegreerd; herstartbehoefte en hervalidatie worden niet in een rapport vastgelegd (not_implemented)."
        fi
        return 0
    fi
    python3 -I "$py" "$@" || rc=$?
    if [[ $rc -ne 0 ]]; then
        warn "Het JSON-rapport weigerde 'report.py $1' (code $rc); de rapportstatus wordt daardoor niet reboot_required of validated (fail closed)."
    fi
    return 0
}

# --- Herstartbehoefte bepalen --------------------------------------------------------
_reboot_add() {
    local r
    for r in "${_REBOOT_REASONS[@]}"; do
        [[ "$r" != "$1" ]] || return 0
    done
    _REBOOT_REASONS+=("$1")
}

# Pakketnamen uit reboot-required.pkgs (alleen geldige namen, maximaal 20).
_reboot_pkgs() {
    local file="$1" line list=""
    local -i n=0
    [[ -f "$file" && ! -L "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[a-z0-9][a-z0-9+.:-]{0,127}$ ]] || continue
        [[ ", $list, " != *", $line, "* ]] || continue
        list="${list:+$list, }$line"
        n+=1
        [[ $n -lt 20 ]] || break
    done <"$file"
    [[ -z "$list" ]] || printf ': %s' "$list"
}

# Kernel en microcode via 'needrestart -b' (batchmodus: toont alleen, herstart nooit
# iets; '-r l' maakt dat expliciet). Zonder needrestart: eigen vergelijking van de
# actieve kernel met /boot. Onbekend telt als herstartbehoefte (fail closed, M24-2).
_reboot_kernel() {
    local out parsed kind a b c rc=0
    if command -v needrestart >/dev/null 2>&1; then
        out="$(needrestart -b -r l 2>/dev/null)" || rc=$?
        if [[ $rc -ne 0 ]]; then
            _reboot_add "Herstartbehoefte van de kernel onbekend (needrestart gaf code $rc)"
            return 0
        fi
        parsed="$(_reboot_helper parse-needrestart <<<"$out")"
    else
        parsed="$(_reboot_helper kernel-fallback --osrelease "$(core_path /proc/sys/kernel/osrelease)" \
            --boot "$(core_path /boot)")"
    fi
    while IFS=$'\t' read -r kind a b c; do
        case "$kind" in
            kernel)
                case "$a" in
                    1) ;;
                    2 | 3) _reboot_add "Nieuwere kernel geïnstalleerd (actief: $b, nieuwste: $c)" ;;
                    *) _reboot_add "Herstartbehoefte van de kernel onbekend (kernelstatus niet vast te stellen)" ;;
                esac
                ;;
            ucode)
                [[ "$a" != "2" ]] || _reboot_add "Nieuwere processormicrocode geïnstalleerd"
                ;;
            svc)
                _REBOOT_SERVICES+=("$a")
                ;;
        esac
    done <<<"$parsed"
}

# Verzamelt alle herstartredenen: eigen redenen van modules (core_reboot_reason),
# reboot-required(.pkgs) van Ubuntu en de kernel-/microcodestatus.
_reboot_collect() {
    local r f
    _REBOOT_REASONS=()
    _REBOOT_SERVICES=()
    for r in "${PRIMOUS_REBOOT_REASONS[@]}"; do
        _reboot_add "$r"
    done
    for f in /run/reboot-required /var/run/reboot-required; do
        f="$(core_path "$f")"
        if [[ -f "$f" ]]; then
            _reboot_add "Pakketupdates vereisen een herstart (reboot-required$(_reboot_pkgs "$f.pkgs"))"
        fi
    done
    _reboot_kernel
}

# Diensten met verouderde bibliotheken: alleen melden, nooit zelf herstarten (M24-3).
_reboot_services_note() {
    [[ ${#_REBOOT_SERVICES[@]} -gt 0 ]] || return 0
    warn "Diensten gebruiken verouderde bibliotheken (niet automatisch herstart): ${_REBOOT_SERVICES[*]}"
}

_reboot_boot_id() {
    local id
    id="$(cat -- "$(core_path /proc/sys/kernel/random/boot_id)" 2>/dev/null)" || return 1
    [[ "$id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || return 1
    printf '%s\n' "$id"
}

_reboot_luks_note() {
    local file
    file="$(core_path /etc/crypttab)"
    if [[ -f "$file" ]] && grep -qE '^[[:space:]]*[^#[:space:]]' "$file"; then
        say "LUKS: na de herstart moet het versleutelde volume op de console worden ontgrendeld; Primous omzeilt dat niet. De hervalidatie start pas daarna."
    fi
}

# --- Hervalidatiedienst -------------------------------------------------------------
# Een rootdienst voert alleen code uit een map uit die volledig van root is (in de
# testcontext: van de uitvoerende gebruiker) en niet schrijfbaar is voor anderen, ook
# niet via een bovenliggende map (een map met sticky bit is toegestaan). Anders wordt
# de dienst niet ingericht en geldt de handmatige route (M24-4: installatiemap).
_reboot_trusted_root() {
    local root="$PRIMOUS_ROOT" uid=0 dir owner mode bad
    core_is_test_context && uid="$EUID"
    [[ "$root" =~ ^/[A-Za-z0-9._/-]+$ && "$root" != *"/."* && "$root" != *"//"* ]] || return 1
    [[ "$(realpath -e -- "$root" 2>/dev/null)" == "$root" ]] || return 1
    dir="$root"
    while :; do
        owner="$(stat -c '%u' -- "$dir")" || return 1
        mode="$(stat -c '%a' -- "$dir")" || return 1
        [[ "$owner" == "0" || "$owner" == "$uid" ]] || return 1
        if (((8#$mode & 8#022) != 0 && (8#$mode & 8#1000) == 0)); then
            return 1
        fi
        [[ "$dir" != "/" ]] || break
        dir="$(dirname -- "$dir")"
    done
    bad="$(find "$root" \( -name .git -o -name node_modules \) -prune -o \
        \( ! -uid "$uid" -o -perm /022 \) -print -quit 2>/dev/null)" || return 1
    [[ -z "$bad" ]]
}

# 0: ingericht; 1: niet ingericht (onveilige installatiemap, handmatige route).
# Rebasepunt #10: de unit is beheerde configuratie (backup_register vóór het schrijven).
_reboot_install_unit() {
    local dir
    _reboot_trusted_root || return 1
    dir="$(core_path /etc/systemd/system)"
    # Expliciete foutafhandeling: deze functie wordt in een if-context aangeroepen.
    mkdir -p -- "$dir" || die "De map $dir kon niet worden aangemaakt."
    _reboot_helper render-unit --template "$PRIMOUS_ROOT/files/systemd/$REBOOT_UNIT" \
        --root "$PRIMOUS_ROOT" --output "$dir/$REBOOT_UNIT" ||
        die "De hervalidatiedienst $REBOOT_UNIT kon niet worden geschreven."
    systemctl daemon-reload || die "systemctl daemon-reload is mislukt; de hervalidatiedienst is niet ingericht."
    systemctl enable "$REBOOT_UNIT" || die "De hervalidatiedienst $REBOOT_UNIT kon niet worden ingeschakeld."
}

# --- Modulecontract -------------------------------------------------------------------
mod_reboot_describe() { echo "Herstart: behoefte bepalen, alleen met --reboot herstarten, eenmalig hervalideren na herstart"; }
mod_reboot_requires() { :; }

# Weigert iedere nieuwe uitvoering zolang herstart en hervalidatie nog open staan.
mod_reboot_preflight() {
    local state
    state="$(_reboot_py state)" || {
        error "De hervalidatiemarker in $PRIMOUS_STATE_DIR is ongeldig; controleer hem handmatig (zie de herstelroute in docs/ARCHITECTURE.md)."
        return 1
    }
    case "$state" in
        pending | running)
            error "Herstart en hervalidatie van een eerdere uitvoering staan nog open (status reboot_required). Herstart eerst het systeem; daarna volgt de hervalidatie automatisch (of handmatig: sudo $PRIMOUS_ROOT/bootstrap.sh --revalidate)."
            return 1
            ;;
        failed)
            warn "De vorige hervalidatie na herstart is mislukt (status failed); deployment blijft geblokkeerd tot een geslaagde hervalidatie of een nieuwe volledige uitvoering."
            ;;
    esac
}

mod_reboot_plan() {
    if [[ "${PRIMOUS_ALLOW_REBOOT:-0}" == "1" ]]; then
        echo "Herstart: na afloop herstarten als dat nodig is (--reboot), daarna eenmalig hervalideren"
    fi
}

mod_reboot_apply() {
    local r state boot_id
    local -a args=()
    _reboot_collect
    if [[ ${#_REBOOT_REASONS[@]} -eq 0 ]]; then
        if [[ "$PRIMOUS_MODE" == "full" ]]; then
            state="$(_reboot_py state)"
            if [[ "$state" != "none" ]]; then
                _reboot_py clear
                say "De vorige hervalidatiemarker ($state) is vervallen: deze volledige uitvoering vereist geen herstart."
            fi
        fi
        if [[ "${PRIMOUS_ALLOW_REBOOT:-0}" == "1" ]]; then
            say "Geen herstart nodig; er wordt niet herstart."
        fi
        _reboot_services_note
        return 0
    fi

    echo "Let op: een herstart is nodig om alle wijzigingen te laten ingaan. Redenen:"
    for r in "${_REBOOT_REASONS[@]}"; do
        say "  - $r"
        args+=(--reason "$r")
    done
    _reboot_services_note
    for r in "${_REBOOT_REASONS[@]}"; do
        _reboot_report reboot --reason "$r"
    done

    if [[ "$PRIMOUS_MODE" != "full" ]]; then
        say "Deze gedeeltelijke uitvoering registreert geen hervalidatie; herstart handmatig en voer daarna een volledige bootstrap uit."
        return 0
    fi

    boot_id="$(_reboot_boot_id)" || die "Het boot-ID kan niet worden gelezen; de herstartbehoefte kan niet veilig worden vastgelegd."
    [[ "${PRIMOUS_ALLOW_REBOOT:-0}" != "1" ]] || args+=(--reboot-requested)
    _reboot_py write --run-id "$PRIMOUS_RUN_ID" --boot-id "$boot_id" "${args[@]}"
    say "Status: reboot_required. Hervalidatie na herstart vastgelegd in $PRIMOUS_STATE_DIR/pending-revalidation."
    _reboot_report status reboot_required --reason "Herstart nodig; hervalidatie na herstart vereist (#24)."

    if _reboot_install_unit; then
        say "Hervalidatiedienst $REBOOT_UNIT ingericht: draait eenmalig na de volgende herstart."
    else
        warn "Hervalidatiedienst niet ingericht: $PRIMOUS_ROOT is niet volledig van root of is schrijfbaar voor anderen; een rootdienst voert daar geen code uit. Voer na de herstart handmatig uit: sudo $PRIMOUS_ROOT/bootstrap.sh --revalidate"
    fi
    _reboot_luks_note

    if [[ "${PRIMOUS_ALLOW_REBOOT:-0}" == "1" ]]; then
        _REBOOT_APPROVED=1
        say "Het systeem wordt na afronding van deze uitvoering herstart (--reboot)."
    else
        say "Er wordt niet automatisch herstart (--yes is geen toestemming). Herstart handmatig (sudo systemctl reboot) of gebruik --reboot; na de herstart volgt de hervalidatie."
    fi
}

# In een volledige run of bij --module: niets (apply bepaalt en meldt). Bij de
# hervalidatie: kritiek als na de herstart nog steeds een herstart nodig is; er wordt
# dan nooit opnieuw automatisch herstart (lusbeveiliging).
mod_reboot_validate() {
    [[ "$PRIMOUS_MODE" == "revalidate" ]] || return 0
    _reboot_collect
    _reboot_services_note
    if [[ ${#_REBOOT_REASONS[@]} -gt 0 ]]; then
        error "Ook na de herstart is nog een herstart nodig (${_REBOOT_REASONS[*]}); er wordt niet opnieuw automatisch herstart."
        return 1
    fi
}

# --- Hooks voor de orchestrator (alleen bootstrap.sh roept deze aan) -----------------

# Na de volledige uitvoering, na het vrijgeven van de lock: herstart alleen na
# toestemming (--reboot) en pas als tijdelijke geheimen aantoonbaar zijn opgeruimd.
reboot_finalize() {
    local leftover rc=0
    [[ $_REBOOT_APPROVED -eq 1 ]] || return 0
    step "Herstart (--reboot)"
    core_cleanup_run
    leftover="$(find "$PRIMOUS_RUN_DIR" -mindepth 1 ! -name '*.lock' -print -quit 2>/dev/null)" || leftover="?"
    if [[ -n "$leftover" ]]; then
        error "Tijdelijke bestanden in $PRIMOUS_RUN_DIR zijn niet opgeruimd; er wordt niet herstart. Verwijder ze en herstart handmatig."
        return 1
    fi
    say "Tijdelijke geheimen zijn opgeruimd. Het systeem wordt nu herstart."
    _reboot_luks_note
    systemctl reboot || rc=$?
    if [[ $rc -ne 0 ]]; then
        error "Herstarten is mislukt (systemctl gaf code $rc); herstart handmatig. De hervalidatie volgt na de herstart."
        return 1
    fi
}

# Start een hervalidatiepoging (bootstrap.sh --revalidate [--retry]). Stopt zelf als er
# niets te doen is (0), het systeem nog niet is herstart (3) of de lusbeveiliging
# ingrijpt (1).
reboot_revalidate_begin() {
    local retry="$1" boot_id out rc=0
    local -a opts=()
    [[ "$retry" != "1" ]] || opts+=(--retry)
    boot_id="$(_reboot_boot_id)" || die "Het boot-ID kan niet worden gelezen; hervalidatie niet mogelijk."
    out="$(_reboot_py begin --boot-id "$boot_id" "${opts[@]}")" || rc=$?
    case "$rc" in
        0)
            say "Hervalidatie van uitvoering $out na herstart (poging vastgelegd)."
            ;;
        10)
            say "Er staat geen hervalidatie open; er is niets gedaan."
            exit "$PRIMOUS_EXIT_OK"
            ;;
        11)
            error "Het systeem is sinds de uitvoering nog niet herstart; de hervalidatie volgt pas na een herstart. Er is niets gewijzigd."
            exit "$PRIMOUS_EXIT_PREFLIGHT"
            ;;
        12)
            error "Lusbeveiliging: de hervalidatie is eerder mislukt of onderbroken en wordt niet automatisch herhaald (status failed). Herstelroute: los de oorzaak op en voer 'sudo $PRIMOUS_ROOT/bootstrap.sh --revalidate --retry' of een nieuwe volledige uitvoering uit."
            exit "$PRIMOUS_EXIT_FAILED"
            ;;
        *)
            error "De hervalidatiemarker in $PRIMOUS_STATE_DIR is ongeldig of onleesbaar; er is niets gevalideerd."
            exit "$PRIMOUS_EXIT_FAILED"
            ;;
    esac
}

# Rondt de poging af. $1: mislukte stappen, $2: niet-geïmplementeerde stappen.
# Alleen als alles is geslaagd en niets ontbreekt, wordt de marker verwijderd; anders
# blijft hij met status failed staan en blokkeert hij deployment.
reboot_revalidate_finish() {
    local failed="$1" ni="$2" section detail
    if [[ -z "$failed" && -z "$ni" ]]; then
        section="$(_reboot_py finish --result validated --print-section)"
        _reboot_report section --module revalidation <<<"$section"
        say "Hervalidatie na herstart geslaagd; de marker is verwijderd. De eindstatus volgt uit de eindvalidatie (#23)."
        return 0
    fi
    detail="Hervalidatie na herstart niet geslaagd; mislukt: ${failed:-geen}; not_implemented: ${ni:-geen}"
    section="$(_reboot_py finish --result failed --detail "$detail" --print-section)"
    _reboot_report section --module revalidation <<<"$section"
    error "$detail. Status failed; deployment blijft geblokkeerd. Herstelroute: zie docs/ARCHITECTURE.md (Herstart en hervalidatie)."
    return 1
}
