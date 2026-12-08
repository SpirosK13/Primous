# shellcheck shell=bash
# lib/core.sh — runtimecontext, exitcodes, terminaluitvoer en afgeschermde testhaken.
# Eigenaar: issue #7. Contract: docs/INTERFACES.md (Runtimecontext, Exitcodes).
#
# Bij 'source' worden alleen functies en constanten gedefinieerd; er wordt niets
# uitgevoerd en niets gewijzigd.

[[ -z "${_PRIMOUS_CORE_LOADED:-}" ]] || return 0
_PRIMOUS_CORE_LOADED=1

# --- Exitcodes ----------------------------------------------------------------
# shellcheck disable=SC2034 # gebruikt door bootstrap.sh en modules
readonly PRIMOUS_EXIT_OK=0 PRIMOUS_EXIT_FAILED=1 PRIMOUS_EXIT_USAGE=2 PRIMOUS_EXIT_PREFLIGHT=3 \
    PRIMOUS_EXIT_LOCKED=4

# Niet-interactieve apt-opties: bestaande configuratiebestanden blijven behouden.
# shellcheck disable=SC2034 # gebruikt door modules
readonly PRIMOUS_APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# Markeringsbestand van een geldige testmap (zie core_test_root_check).
readonly PRIMOUS_TEST_MARKER=".primous-test-root"

_PRIMOUS_SYSROOT=""
_PRIMOUS_TEST_CONTEXT=0
_PRIMOUS_PHASE="init"
_PRIMOUS_CURRENT_STEP=""
_PRIMOUS_CLEANUP=()
PRIMOUS_REBOOT_REASONS=()

# --- Terminaluitvoer ------------------------------------------------------------
# Kleuren alleen op een terminal. Logging naar bestand is eigendom van #11.
_core_color() {
    local fd="$1" code="$2"
    shift 2
    if [[ -t "$fd" ]]; then
        printf '\033[%sm%s\033[0m\n' "$code" "$*"
    else
        printf '%s\n' "$*"
    fi
}

say() { printf '%s\n' "$*"; }
step() {
    printf '\n'
    _core_color 1 '1;34' "==> $*"
}
warn() { _core_color 2 '1;33' "$*" >&2; }
error() { _core_color 2 '1;31' "Fout: $*" >&2; }

# Kritieke fout: stopt met exitcode 1 (in de preflight omgezet naar 3, zie core_on_exit).
die() {
    error "$*"
    exit "$PRIMOUS_EXIT_FAILED"
}

# Ongeldig gebruik: stopt met exitcode 2, zonder wijzigingen.
die_usage() {
    error "$*"
    exit "$PRIMOUS_EXIT_USAGE"
}

# --- Versie ---------------------------------------------------------------------
# In een Git-checkout afgeleid van de release-tags; buiten Git uit het VERSION-bestand
# van het officiële distributiearchief. Alleen een schone checkout precies op een tag
# vX.Y.Z toont X.Y.Z. Schoon betekent: geen gewijzigde of gestagede bestanden en geen
# niet-genegeerde nieuwe (untracked) bestanden; anders
# 'ontwikkelversie (<git describe>[-dirty])'.
core_version() {
    local root="$1" describe status
    local -a git_cmd=(git -c safe.directory="$root" -C "$root")
    if [[ -e "$root/.git" ]] && command -v git >/dev/null 2>&1 &&
        describe="$(GIT_OPTIONAL_LOCKS=0 "${git_cmd[@]}" describe --tags --match 'v[0-9]*' --always 2>/dev/null)" &&
        status="$(GIT_OPTIONAL_LOCKS=0 "${git_cmd[@]}" status --porcelain --untracked-files=normal 2>/dev/null)"; then
        [[ -z "$status" ]] || describe="$describe-dirty"
        if [[ "$describe" =~ ^v((0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*))$ ]]; then
            echo "${BASH_REMATCH[1]}"
        else
            echo "ontwikkelversie ($describe)"
        fi
    elif [[ -f "$root/VERSION" ]]; then
        cat "$root/VERSION"
    else
        echo "onbekend"
    fi
}

# --- Testhaken ------------------------------------------------------------------
# Testhaken zijn alleen actief in een geldige testcontext: PRIMOUS_TEST_ROOT wijst naar
# een testmap die
#   - een absoluut pad is, geen '/' en geen symlink;
#   - eigendom is van de uitvoerende gebruiker en niet schrijfbaar voor groep of anderen;
#   - het markeringsbestand .primous-test-root bevat (gewoon bestand, geen symlink,
#     eigendom van de uitvoerende gebruiker).
# Bij een rootuitvoering moet de testmap dus van root zijn: een gewone gebruiker kan via
# sudo (env_keep, SETENV, sudo -E) wel de variabele doorgeven, maar geen geldige testmap
# van root maken. Iedere andere PRIMOUS_TEST_-variabele zonder geldige testcontext wordt
# geweigerd (exitcode 2), zodat testhaken nooit stilzwijgend in een echte uitvoering
# meedoen. In de testcontext wijzen alle systeempaden naar de testmap (core_path) en
# wordt de rechtenverhoging via sudo overgeslagen.

# core_test_root_check DIR UID: 0 als DIR een geldige testmap is voor gebruiker UID.
core_test_root_check() {
    local dir="$1" uid="$2" marker mode
    marker="$dir/$PRIMOUS_TEST_MARKER"
    if [[ "$dir" != /* || "$dir" == "/" || "$dir" == *"/../"* || "$dir" == *"/.." ]]; then
        error "Testhaken geweigerd: PRIMOUS_TEST_ROOT moet een absoluut pad naar een testmap zijn."
        return 1
    fi
    if [[ -L "$dir" || ! -d "$dir" ]]; then
        error "Testhaken geweigerd: $dir is geen map (of is een symlink)."
        return 1
    fi
    if [[ "$(stat -c '%u' -- "$dir")" != "$uid" ]]; then
        error "Testhaken geweigerd: $dir is niet van de uitvoerende gebruiker (uid $uid)."
        return 1
    fi
    mode="$(stat -c '%a' -- "$dir")"
    if (((8#$mode & 8#022) != 0)); then
        error "Testhaken geweigerd: $dir is schrijfbaar voor groep of anderen."
        return 1
    fi
    if [[ -L "$marker" || ! -f "$marker" || "$(stat -c '%u' -- "$marker")" != "$uid" ]]; then
        error "Testhaken geweigerd: het markeringsbestand $PRIMOUS_TEST_MARKER ontbreekt of is ongeldig."
        return 1
    fi
}

# Bepaalt de testcontext; weigert (exitcode 2) bij ongeldige of losse testhaken.
core_test_context_init() {
    local var
    if [[ -n "${PRIMOUS_TEST_ROOT+x}" ]]; then
        core_test_root_check "$PRIMOUS_TEST_ROOT" "$EUID" || exit "$PRIMOUS_EXIT_USAGE"
        _PRIMOUS_TEST_CONTEXT=1
        _PRIMOUS_SYSROOT="$PRIMOUS_TEST_ROOT"
        return 0
    fi
    while IFS= read -r var; do
        if [[ "$var" == PRIMOUS_TEST_* ]]; then
            die_usage "Testhaak $var is gezet zonder geldige testcontext (PRIMOUS_TEST_ROOT); geweigerd."
        fi
    done < <(compgen -e)
}

core_is_test_context() { [[ $_PRIMOUS_TEST_CONTEXT -eq 1 ]]; }

# core_path /absoluut/pad: het systeempad, in de testcontext onder de testmap.
core_path() { printf '%s%s\n' "$_PRIMOUS_SYSROOT" "$1"; }

# Is uitvoering met rootrechten nodig (geen testcontext en geen root)?
core_needs_elevation() { [[ $EUID -ne 0 && $_PRIMOUS_TEST_CONTEXT -eq 0 ]]; }

# --- Runtimecontext -------------------------------------------------------------
core_new_run_id() {
    local hex
    hex="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
    [[ "$hex" =~ ^[0-9a-f]{8}$ ]] || die "Kan geen uitvoerings-ID maken."
    printf '%s-%s\n' "$(date -u +%Y%m%dT%H%M%SZ)" "$hex"
}

# Oorspronkelijke gebruiker. sudo legt de aanroeper vast vóór de rechtenverhoging in
# SUDO_UID (sudo zet die zelf; een aanroeper kan hem niet doorgeven). Zonder sudo is de
# uitvoerende gebruiker de oorspronkelijke gebruiker. Ongeldig of onbekend: exitcode 2.
core_detect_orig_user() {
    local uid="$EUID" name
    if [[ -n "${SUDO_UID:-}" && ($EUID -eq 0 || $_PRIMOUS_TEST_CONTEXT -eq 1) ]]; then
        uid="$SUDO_UID"
    fi
    [[ "$uid" =~ ^(0|[1-9][0-9]{0,9})$ ]] ||
        die_usage "Ongeldige oorspronkelijke gebruiker (SUDO_UID '$uid')."
    name="$(getent passwd "$uid" | cut -d: -f1)" || name=""
    [[ -n "$name" ]] || die_usage "Onbekende oorspronkelijke gebruiker (uid $uid)."
    printf '%s %s\n' "$name" "$uid"
}

is_tty() {
    [[ -t 0 ]] && return 0
    [[ $_PRIMOUS_TEST_CONTEXT -eq 1 && -n "${PRIMOUS_TEST_TTY:-}" ]]
}

# core_init_context MODUS ASSUME_YES ROOT: zet de runtimecontext (readonly, geëxporteerd).
core_init_context() {
    local mode="$1" assume_yes="$2" root="$3" orig interactive=0
    orig="$(core_detect_orig_user)"
    is_tty && interactive=1

    PRIMOUS_RUN_ID="$(core_new_run_id)"
    PRIMOUS_ROOT="$root"
    PRIMOUS_MODE="$mode"
    PRIMOUS_ASSUME_YES="$assume_yes"
    PRIMOUS_INTERACTIVE="$interactive"
    PRIMOUS_ORIG_USER="${orig% *}"
    PRIMOUS_ORIG_UID="${orig##* }"
    PRIMOUS_CONF_DIR="$(core_path /etc/primous)"
    PRIMOUS_STATE_DIR="$(core_path /var/lib/primous)"
    PRIMOUS_LOG_DIR="$(core_path /var/log/primous)"
    PRIMOUS_RUN_DIR="$(core_path /run/primous)"
    readonly PRIMOUS_RUN_ID PRIMOUS_ROOT PRIMOUS_MODE PRIMOUS_ASSUME_YES PRIMOUS_INTERACTIVE \
        PRIMOUS_ORIG_USER PRIMOUS_ORIG_UID PRIMOUS_CONF_DIR PRIMOUS_STATE_DIR PRIMOUS_LOG_DIR \
        PRIMOUS_RUN_DIR
    export PRIMOUS_RUN_ID PRIMOUS_ROOT PRIMOUS_MODE PRIMOUS_ASSUME_YES PRIMOUS_INTERACTIVE \
        PRIMOUS_ORIG_USER PRIMOUS_ORIG_UID PRIMOUS_CONF_DIR PRIMOUS_STATE_DIR PRIMOUS_LOG_DIR \
        PRIMOUS_RUN_DIR
    export DEBIAN_FRONTEND=noninteractive
}

# --- Fasen en afronding ---------------------------------------------------------
# De orchestrator zet de fase; core_on_exit vertaalt een mislukking naar de exitcode
# van het contract: in de preflight 3 (er is niets gewijzigd), tijdens de uitvoering 1.
core_set_phase() {
    _PRIMOUS_PHASE="$1"
    _PRIMOUS_CURRENT_STEP="${2:-}"
}

# Tijdelijk bestand of map dat bij het afsluiten altijd wordt opgeruimd.
core_cleanup_add() { _PRIMOUS_CLEANUP+=("$1"); }

core_reboot_reason() { PRIMOUS_REBOOT_REASONS+=("$1"); }

# Ruimt de geregistreerde tijdelijke bestanden nu op (ook vóór een herstart, #24).
core_cleanup_run() {
    local path
    for path in "${_PRIMOUS_CLEANUP[@]}"; do
        rm -rf -- "$path"
    done
    _PRIMOUS_CLEANUP=()
}

core_on_exit() {
    local rc=$?
    set +e
    core_cleanup_run
    if [[ $rc -ne 0 ]]; then
        case "$_PRIMOUS_PHASE" in
            preflight)
                if [[ $rc -ne $PRIMOUS_EXIT_USAGE ]]; then
                    rc=$PRIMOUS_EXIT_PREFLIGHT
                fi
                error "Geweigerd in de preflight${_PRIMOUS_CURRENT_STEP:+ ($_PRIMOUS_CURRENT_STEP)}; er is niets gewijzigd."
                ;;
            apply)
                rc=$PRIMOUS_EXIT_FAILED
                error "Stap '$_PRIMOUS_CURRENT_STEP' is mislukt (status failed); de uitvoering is gestopt."
                ;;
        esac
    fi
    exit "$rc"
}

# --- Secretbestanden ------------------------------------------------------------
# Een secretbestand is een gewoon bestand (geen symlink, geen map), eigendom van root
# (in de testcontext: van de uitvoerende gebruiker) met modus 0600 of 0400.
core_secret_file_check() {
    local file="$1" owner=0 mode
    [[ $_PRIMOUS_TEST_CONTEXT -eq 0 ]] || owner="$EUID"
    if [[ -L "$file" ]]; then
        error "Secretbestand $file is een symlink; geweigerd."
        return 1
    fi
    if [[ ! -f "$file" ]]; then
        error "Secretbestand $file bestaat niet of is geen gewoon bestand."
        return 1
    fi
    if [[ "$(stat -c '%u' -- "$file")" != "$owner" ]]; then
        error "Secretbestand $file moet eigendom zijn van root (uid $owner); geweigerd."
        return 1
    fi
    mode="$(stat -c '%a' -- "$file")"
    if [[ "$mode" != "600" && "$mode" != "400" ]]; then
        error "Secretbestand $file heeft rechten $mode; vereist is 600 of 400."
        return 1
    fi
}
