# shellcheck shell=bash
# Module "password" (issue #19): wachtwoordwijziging van de oorspronkelijke gebruiker.
#
# Volgt het modulecontract uit docs/INTERFACES.md: dit bestand definieert uitsluitend
# functies; `source` heeft geen bijwerkingen.
#
# Wat de module doet:
#   - Uitsluitend het account van de oorspronkelijke lokale niet-root gebruiker
#     (PRIMOUS_ORIG_USER/PRIMOUS_ORIG_UID uit de runtimecontext van #7).
#   - Alleen bij een expliciet verzoek (PRIMOUS_PASSWORD_CHANGE=1) of een verlopen
#     wachtwoord; een geldig wachtwoord blijft behouden, er is geen rotatie.
#   - Invoer: interactief verborgen met bevestiging (/dev/tty), of in automatische modus
#     uit een beveiligd wachtwoordbestand (PRIMOUS_PASSWORD_FILE).
#   - Wijziging uitsluitend via `chpasswd` zonder opties (PAM-service "chpasswd"), met het
#     wachtwoord alleen op stdin; nooit in argv, omgeving, bestanden of logs.
#   - Vóór de wijziging wordt gecontroleerd dat het PAM-beleid ook voor root wordt
#     afgedwongen (pam_pwquality en pam_pwhistory met enforce_for_root); anders stopt de
#     module zonder wijziging (fail closed, beslispunt (M) in docs/ARCHITECTURE.md).
#
# Gedeelde functies (niet in dit bestand, contract docs/INTERFACES.md):
#   log_info, log_warn, log_error, log_secret_register (lib/log.sh, #11) en
#   lib/py/report.py check (#11). Zolang #11 die niet levert, vallen _password_log en
#   _password_check terug op de uitvoerfuncties van lib/core.sh (#7); de controles
#   zelf en hun uitkomst (exitcode) blijven ongewijzigd. Er wordt geen back-up van
#   /etc/shadow geregistreerd: zie docs/ARCHITECTURE.md (beslispunt M-PW2).
#
# Integratie in bootstrap.sh (ketenregel en opties, eigenaar #7) is nog open; zie
# docs/ARCHITECTURE.md.

# Systeempad; in de testcontext onder de testmap (core_path van #7, anders
# PRIMOUS_TEST_ROOT voor de losse moduletests).
_password_path() {
    if declare -F core_path >/dev/null; then
        local path
        path="$(core_path "$1")"
        printf '%s' "$path"
        return 0
    fi
    printf '%s%s' "${PRIMOUS_TEST_ROOT:-}" "$1"
}

# Logt via lib/log.sh (#11); tot die beschikbaar is via lib/core.sh (#7). $1 info|warn|error.
_password_log() {
    local level="$1"
    shift
    if declare -F "log_$level" >/dev/null; then
        "log_$level" "$*"
    elif [[ "$level" == "error" ]] && declare -F error >/dev/null; then
        error "$*"
    elif [[ "$level" == "warn" ]] && declare -F warn >/dev/null; then
        warn "$*"
    elif declare -F say >/dev/null; then
        say "$*"
    else
        printf '%s\n' "$*" >&2
    fi
}

# Registreert een ingelezen secret bij de logredactie (#11), als die er is. Zonder
# lib/log.sh is er geen logbestand; de module logt het secret in geen geval.
_password_secret_register() {
    if declare -F log_secret_register >/dev/null; then
        log_secret_register
    else
        cat >/dev/null
    fi
}

# Huidige dag in dagen sinds 1970-01-01 (UTC), zoals in /etc/shadow.
_password_today() {
    if [[ -n "${PRIMOUS_TEST_ROOT:-}" && -n "${PRIMOUS_TEST_TODAY:-}" ]]; then
        printf '%s' "$PRIMOUS_TEST_TODAY"
        return 0
    fi
    local now
    printf -v now '%(%s)T' -1
    printf '%s' "$((now / 86400))"
}

# Registreert een controle in het rapport (#11). $1 ID, $2 severity, $3 ok|fail, $4 detail.
_password_check() {
    local flag="--ok"
    [[ "$3" == "ok" ]] || flag="--fail"
    if [[ -f "$PRIMOUS_ROOT/lib/py/report.py" ]]; then
        python3 -I "$PRIMOUS_ROOT/lib/py/report.py" check --module password --id "$1" \
            --severity "$2" "$flag" "$4"
        return
    fi
    # Rapport (#11) nog niet beschikbaar: alleen loggen. De aanroeper bepaalt de exitcode.
    if [[ "$3" == "ok" ]]; then
        _password_log info "Controle password.$1 ($2): ok - $4"
    else
        _password_log warn "Controle password.$1 ($2): mislukt - $4"
    fi
}

# Waarde uit /etc/login.defs; $1 sleutel, $2 standaardwaarde (alleen gehele getallen).
_password_logindefs() {
    local value
    value="$(awk -v k="$1" '$1 == k && $2 ~ /^[0-9]+$/ { v = $2 } END { print v }' \
        "$(_password_path /etc/login.defs)" 2>/dev/null || true)"
    if [[ "$value" =~ ^[0-9]+$ ]]; then
        printf '%s' "$value"
    else
        printf '%s' "$2"
    fi
}

# Bepaalt en controleert de oorspronkelijke gebruiker. Zet _PW_USER, _PW_UID en bij een
# fout _PW_REASON. Retour 0 als de gebruiker eenduidig een lokale niet-root gebruiker is.
_password_identify() {
    _PW_USER=""
    _PW_UID=""
    _PW_REASON=""
    local user="${PRIMOUS_ORIG_USER:-}" uid="${PRIMOUS_ORIG_UID:-}"
    local passwd shadow uid_min uid_max
    passwd="$(_password_path /etc/passwd)"
    shadow="$(_password_path /etc/shadow)"

    if [[ -z "$user" || -z "$uid" ]]; then
        _PW_REASON="oorspronkelijke gebruiker onbekend (runtimecontext ontbreekt)"
        return 1
    fi
    if [[ ! "$uid" =~ ^[0-9]+$ ]]; then
        _PW_REASON="ongeldige UID van de oorspronkelijke gebruiker"
        return 1
    fi
    if [[ ${#user} -gt 32 || ! "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        _PW_REASON="ongeldige gebruikersnaam van de oorspronkelijke gebruiker"
        return 1
    fi
    if [[ "$uid" -eq 0 || "$user" == "root" ]]; then
        _PW_REASON="de oorspronkelijke gebruiker is root; root wordt nooit gewijzigd"
        return 1
    fi
    if [[ ! -f "$passwd" || ! -f "$shadow" ]]; then
        _PW_REASON="/etc/passwd of /etc/shadow ontbreekt"
        return 1
    fi

    local by_name by_uid entry_uid entry_shell
    by_name="$(awk -F: -v u="$user" '$1 == u { n++ } END { print n + 0 }' "$passwd")"
    by_uid="$(awk -F: -v i="$uid" '$3 == i { n++ } END { print n + 0 }' "$passwd")"
    if [[ "$by_name" -eq 0 ]]; then
        _PW_REASON="gebruiker '$user' is geen lokale gebruiker (/etc/passwd)"
        return 1
    fi
    if [[ "$by_name" -ne 1 || "$by_uid" -ne 1 ]]; then
        _PW_REASON="gebruiker '$user' of UID $uid is niet eenduidig in /etc/passwd"
        return 1
    fi
    entry_uid="$(awk -F: -v u="$user" '$1 == u { print $3 }' "$passwd")"
    entry_shell="$(awk -F: -v u="$user" '$1 == u { print $7 }' "$passwd")"
    if [[ "$entry_uid" != "$uid" ]]; then
        _PW_REASON="naam en UID van de oorspronkelijke gebruiker horen niet bij elkaar"
        return 1
    fi
    uid_min="$(_password_logindefs UID_MIN 1000)"
    uid_max="$(_password_logindefs UID_MAX 60000)"
    if [[ "$uid" -lt "$uid_min" || "$uid" -gt "$uid_max" ]]; then
        _PW_REASON="gebruiker '$user' is een systeemaccount (UID buiten $uid_min-$uid_max)"
        return 1
    fi
    if [[ "$entry_shell" == */nologin || "$entry_shell" == */false || "$entry_shell" == */sync ]]; then
        _PW_REASON="gebruiker '$user' heeft geen loginshell"
        return 1
    fi
    if [[ "$(awk -F: -v u="$user" '$1 == u { n++ } END { print n + 0 }' "$shadow")" -ne 1 ]]; then
        _PW_REASON="gebruiker '$user' heeft geen eenduidige regel in /etc/shadow"
        return 1
    fi
    _PW_USER="$user"
    _PW_UID="$uid"
}

# Leest de shadow-regel van _PW_USER en bepaalt de wachtwoordstatus. Zet _PW_STATUS
# (valid, expired, inactive, empty, locked, disabled, account_expired) en _PW_DETAIL.
# De hash wordt alleen gebruikt om te bepalen óf er een wachtwoord is en wordt nooit
# gelogd of gerapporteerd.
_password_classify() {
    _PW_STATUS="unknown"
    _PW_DETAIL=""
    _PW_LASTCHG=""
    _PW_MAX=""
    _PW_INACTIVE=""
    local line hash lastchg max inactive expire today age
    line="$(awk -F: -v u="$_PW_USER" '$1 == u { print; exit }' "$(_password_path /etc/shadow)")"
    IFS=: read -r _ hash lastchg _ max _ inactive expire _ <<<"$line"
    today="$(_password_today)"
    local f
    for f in "$lastchg" "$max" "$inactive" "$expire"; do
        if [[ -n "$f" && ! "$f" =~ ^[0-9]+$ ]]; then
            _PW_DETAIL="onleesbare verouderingsvelden in /etc/shadow"
            return 1
        fi
    done
    _PW_LASTCHG="$lastchg"
    _PW_MAX="$max"
    _PW_INACTIVE="$inactive"

    if [[ "$hash" == '!'* ]]; then
        _PW_STATUS="locked"
        _PW_DETAIL="wachtwoord is vergrendeld"
    elif [[ "$hash" == '*'* ]]; then
        _PW_STATUS="disabled"
        _PW_DETAIL="account heeft geen wachtwoordlogin"
    elif [[ -n "$expire" && "$today" -ge "$expire" ]]; then
        _PW_STATUS="account_expired"
        _PW_DETAIL="account is verlopen (veld 8 van /etc/shadow)"
    elif [[ -z "$hash" ]]; then
        _PW_STATUS="empty"
        _PW_DETAIL="account heeft geen wachtwoord"
    elif [[ "$lastchg" == "0" ]]; then
        _PW_STATUS="expired"
        _PW_DETAIL="wijziging bij volgende login verplicht"
    elif [[ -z "$lastchg" || -z "$max" ]]; then
        _PW_STATUS="valid"
        _PW_DETAIL="geldig, geen maximale leeftijd"
    else
        age=$((today - lastchg))
        if [[ "$age" -gt "$max" ]]; then
            if [[ -n "$inactive" && "$age" -gt $((max + inactive)) ]]; then
                _PW_STATUS="inactive"
                _PW_DETAIL="verlopen en inactiviteitsperiode voorbij"
            else
                _PW_STATUS="expired"
                _PW_DETAIL="verlopen ($age dagen oud, maximum $max)"
            fi
        else
            _PW_STATUS="valid"
            _PW_DETAIL="geldig, verloopt over $((max - age)) dagen"
        fi
    fi
    return 0
}

# Voorspelt het effect van de USG-wachtwoordveroudering (CIS: maximaal 365 dagen,
# inactief na 45 dagen) op het huidige wachtwoord. Alleen informatief: Primous beslist
# hier niet over (beslispunt (M)). Schrijft een melding naar stdout, of niets.
_password_usg_forecast() {
    local usg_max=365 usg_inactive=45 today age
    [[ "$_PW_STATUS" == "valid" && "$_PW_LASTCHG" =~ ^[1-9][0-9]*$ ]] || return 0
    today="$(_password_today)"
    age=$((today - _PW_LASTCHG))
    if [[ "$age" -gt $((usg_max + usg_inactive)) ]]; then
        printf 'wachtwoord is %s dagen oud: na de USG-veroudering (max %s, inactief %s) is het verlopen en wachtwoordlogin geblokkeerd' \
            "$age" "$usg_max" "$usg_inactive"
    elif [[ "$age" -gt "$usg_max" ]]; then
        printf 'wachtwoord is %s dagen oud: na de USG-veroudering (max %s) is het direct verlopen' \
            "$age" "$usg_max"
    fi
}

_password_requested() {
    [[ "${PRIMOUS_PASSWORD_CHANGE:-0}" == "1" ]]
}

# Invoerroute: file, interactive of none. --yes betekent nooit een prompt.
_password_input_mode() {
    if [[ -n "${PRIMOUS_PASSWORD_FILE:-}" ]]; then
        printf 'file'
    elif [[ "${PRIMOUS_INTERACTIVE:-0}" == "1" && "${PRIMOUS_ASSUME_YES:-0}" != "1" ]]; then
        printf 'interactive'
    else
        printf 'none'
    fi
}

# Is er een wijziging nodig voor de geclassificeerde status? 0 = ja.
_password_change_needed() {
    _password_requested && return 0
    [[ "$_PW_STATUS" == "expired" || "$_PW_STATUS" == "inactive" ]]
}

# Mag het account worden gewijzigd? Vergrendelde, uitgeschakelde en verlopen accounts
# zijn accountbeheer en vallen buiten scope.
_password_changeable() {
    [[ "$_PW_STATUS" != "locked" && "$_PW_STATUS" != "disabled" &&
        "$_PW_STATUS" != "account_expired" && "$_PW_STATUS" != "unknown" ]]
}

# Controleert dat de PAM-stack van chpasswd het wachtwoordbeleid ook voor root afdwingt.
# Zet _PW_PAM_DETAIL. Retour 0 als pam_pwquality en pam_pwhistory beide verplicht in de
# password-stack staan en enforce_for_root actief is.
_password_pam_check() {
    _PW_PAM_DETAIL=""
    local pamd chpasswd_pam stack
    pamd="$(_password_path /etc/pam.d)"
    chpasswd_pam="$pamd/chpasswd"
    if [[ ! -f "$chpasswd_pam" ]]; then
        _PW_PAM_DETAIL="/etc/pam.d/chpasswd ontbreekt"
        return 1
    fi
    # password-regels van chpasswd, met één niveau @include/include/substack.
    stack="$(awk -v dir="$pamd" '
        function emit(file, l, f) {
            while ((getline l < file) > 0) {
                sub(/#.*/, "", l)
                split(l, f)
                if (f[1] == "password" || f[1] == "-password") print l
            }
            close(file)
        }
        { sub(/#.*/, "") }
        $1 == "@include" { emit(dir "/" $2); next }
        ($1 == "password" || $1 == "-password") && ($2 == "include" || $2 == "substack") { emit(dir "/" $3); next }
        $1 == "password" || $1 == "-password" { print }' "$chpasswd_pam")"

    local pwq_line pwh_line
    pwq_line="$(grep -E '(^|[[:space:]/])pam_pwquality\.so([[:space:]]|$)' <<<"$stack" | head -n 1 || true)"
    pwh_line="$(grep -E '(^|[[:space:]/])pam_pwhistory\.so([[:space:]]|$)' <<<"$stack" | head -n 1 || true)"
    if [[ -z "$pwq_line" ]]; then
        _PW_PAM_DETAIL="pam_pwquality staat niet in de password-stack van chpasswd"
        return 1
    fi
    if [[ -z "$pwh_line" ]]; then
        _PW_PAM_DETAIL="pam_pwhistory staat niet in de password-stack van chpasswd"
        return 1
    fi
    local control
    for control in "$(awk '{ print $2 }' <<<"$pwq_line")" "$(awk '{ print $2 }' <<<"$pwh_line")"; do
        if [[ "$control" != "requisite" && "$control" != "required" ]]; then
            _PW_PAM_DETAIL="pam_pwquality/pam_pwhistory is niet verplicht (control '$control')"
            return 1
        fi
    done

    # Instellingen uit de configuratiebestanden (laatste waarde wint) en moduleargumenten.
    local conf_files=() f
    f="$(_password_path /etc/security/pwquality.conf)"
    [[ -f "$f" ]] && conf_files+=("$f")
    for f in "$(_password_path /etc/security/pwquality.conf.d)"/*.conf; do
        [[ -f "$f" ]] && conf_files+=("$f")
    done
    local pwq_root=0 pwq_enforcing=1
    if [[ ${#conf_files[@]} -gt 0 ]]; then
        grep -Eq '^[[:space:]]*enforce_for_root[[:space:]]*$' "${conf_files[@]}" && pwq_root=1
        local enforcing
        enforcing="$(awk -F= '/^[[:space:]]*enforcing[[:space:]]*=/ { gsub(/[[:space:]]/, "", $2); v = $2 } END { print v }' "${conf_files[@]}")"
        [[ "$enforcing" == "0" ]] && pwq_enforcing=0
    fi
    [[ " $pwq_line " == *[[:space:]]enforce_for_root[[:space:]]* ]] && pwq_root=1
    [[ " $pwq_line " == *[[:space:]]enforcing=0[[:space:]]* ]] && pwq_enforcing=0
    if [[ "$pwq_enforcing" -ne 1 ]]; then
        _PW_PAM_DETAIL="pwquality staat op enforcing=0 (alleen waarschuwen)"
        return 1
    fi
    if [[ "$pwq_root" -ne 1 ]]; then
        _PW_PAM_DETAIL="enforce_for_root ontbreekt voor pam_pwquality"
        return 1
    fi

    local pwh_root=0
    f="$(_password_path /etc/security/pwhistory.conf)"
    if [[ -f "$f" ]] && grep -Eq '^[[:space:]]*enforce_for_root[[:space:]]*$' "$f"; then
        pwh_root=1
    fi
    [[ " $pwh_line " == *[[:space:]]enforce_for_root[[:space:]]* ]] && pwh_root=1
    if [[ "$pwh_root" -ne 1 ]]; then
        _PW_PAM_DETAIL="enforce_for_root ontbreekt voor pam_pwhistory"
        return 1
    fi
    _PW_PAM_DETAIL="pam_pwquality en pam_pwhistory dwingen het beleid ook voor root af"
    return 0
}

# Controleert een ingevoerd wachtwoord zonder het te tonen. $1 naam van de variabele.
_password_input_ok() {
    local -
    set +x
    local -n _pw_in_ref="$1"
    if [[ -z "$_pw_in_ref" ]]; then
        _PW_REASON="leeg wachtwoord"
        return 1
    fi
    if [[ ${#_pw_in_ref} -gt 512 ]]; then
        _PW_REASON="wachtwoord langer dan 512 tekens"
        return 1
    fi
    if [[ "$_pw_in_ref" == *[[:cntrl:]]* ]]; then
        _PW_REASON="wachtwoord bevat stuurtekens"
        return 1
    fi
    return 0
}

# Interactief verborgen invoer met bevestiging via de terminal. $1 naam van de
# doelvariabele. Maximaal drie pogingen.
_password_read_interactive() {
    local -
    set +x
    local -n _pw_out_ref="$1"
    local tty fd attempt first="" second=""
    tty="$(_password_path /dev/tty)"
    if ! exec {fd}<"$tty"; then
        _PW_REASON="geen terminal beschikbaar voor verborgen invoer"
        return 1
    fi
    for attempt in 1 2 3; do
        printf 'Nieuw wachtwoord voor %s: ' "$_PW_USER" >&2
        IFS= read -r -s -u "$fd" first || first=""
        printf '\nHerhaal het nieuwe wachtwoord: ' >&2
        IFS= read -r -s -u "$fd" second || second=""
        printf '\n' >&2
        if [[ "$first" != "$second" ]]; then
            _PW_REASON="wachtwoorden komen niet overeen"
        elif _password_input_ok first; then
            _pw_out_ref="$first"
            first=""
            second=""
            exec {fd}<&-
            return 0
        fi
        _password_log warn "Invoer geweigerd: $_PW_REASON (poging $attempt van 3)."
        first=""
        second=""
    done
    exec {fd}<&-
    return 1
}

# Leest of controleert het beveiligde wachtwoordbestand met O_NOFOLLOW en fstat op de
# geopende descriptor. $1 = check|read, $2 = pad. Bij "read" gaat de inhoud (zonder
# afsluitend regeleinde) naar stdout; foutmeldingen bevatten nooit de inhoud.
_password_file() {
    python3 -I -c '
import os, stat, sys

mode, path, owner = sys.argv[1], sys.argv[2], int(sys.argv[3])
LIMIT = 512

def die(msg):
    sys.stderr.write("wachtwoordbestand geweigerd: " + msg + "\n")
    sys.exit(1)

if not os.path.isabs(path):
    die("pad is niet absoluut")
flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NOCTTY | os.O_NONBLOCK | os.O_CLOEXEC
try:
    fd = os.open(path, flags)
except OSError:
    die("niet te openen (ontbreekt of is een symlink)")
st = os.fstat(fd)
if not stat.S_ISREG(st.st_mode):
    die("geen regulier bestand")
if st.st_uid != owner:
    die("eigenaar is niet root")
if stat.S_IMODE(st.st_mode) not in (0o600, 0o400):
    die("rechten zijn niet 0600 of 0400")
if st.st_nlink != 1:
    die("bestand heeft meerdere harde links")
parent = os.path.dirname(path)
try:
    pst = os.lstat(parent)
except OSError:
    die("bovenliggende map ontbreekt")
if not stat.S_ISDIR(pst.st_mode):
    die("bovenliggende map is geen map")
if pst.st_uid != owner:
    die("bovenliggende map is niet van root")
if pst.st_mode & 0o022:
    die("bovenliggende map is schrijfbaar voor groep of anderen")
data = bytearray()
while len(data) <= LIMIT + 1:
    chunk = os.read(fd, LIMIT + 2 - len(data))
    if not chunk:
        break
    data += chunk
os.close(fd)
if data.endswith(b"\n"):
    del data[-1]
ok = True
reason = ""
if not data:
    ok, reason = False, "leeg"
elif len(data) > LIMIT:
    ok, reason = False, "langer dan %d bytes" % LIMIT
elif any(b < 0x20 or b == 0x7F for b in data):
    ok, reason = False, "meer dan één regel of stuurtekens"
else:
    try:
        bytes(data).decode("utf-8")
    except UnicodeDecodeError:
        ok, reason = False, "geen geldige UTF-8"
if ok and mode == "read":
    sys.stdout.buffer.write(data)
    sys.stdout.flush()
for i in range(len(data)):
    data[i] = 0
if not ok:
    die(reason)
' "$1" "$2" "$(_password_secret_owner)"
}

# Verwachte eigenaar van het wachtwoordbestand en de map: root; in de testcontext (#7) de
# uitvoerende gebruiker, zoals core_secret_file_check in lib/core.sh.
_password_secret_owner() {
    if [[ -n "${PRIMOUS_TEST_ROOT:-}" ]]; then
        printf '%s' "$EUID"
    else
        printf '0'
    fi
}

# Leest het wachtwoord uit het bestand in de variabele met naam $1.
_password_read_file() {
    local -
    set +x
    local -n _pw_file_ref="$1"
    local value
    if ! value="$(_password_file read "$PRIMOUS_PASSWORD_FILE")"; then
        _PW_REASON="wachtwoordbestand ongeldig"
        return 1
    fi
    _pw_file_ref="$value"
    value=""
}

# Voert de wijziging uit via chpasswd (PAM). $1 naam van de variabele met het
# wachtwoord. Het wachtwoord gaat alleen via een pipe naar stdin; de omgeving van
# chpasswd is minimaal. Retour 0 alleen als /etc/shadow aantoonbaar is bijgewerkt.
_password_change() {
    local -
    set +x
    local -n _pw_new_ref="$1"
    local before after err rc today
    before="$(awk -F: -v u="$_PW_USER" '$1 == u { print $2 }' "$(_password_path /etc/shadow)")"
    err="$(printf '%s:%s\n' "$_PW_USER" "$_pw_new_ref" |
        env -i "PATH=$PATH" LC_ALL=C chpasswd 2>&1 >/dev/null)" && rc=0 || rc=$?
    # Melding van PAM opschonen: nooit het wachtwoord, geen stuurtekens, begrensd.
    err="${err//"$_pw_new_ref"/[verborgen]}"
    err="${err//[[:cntrl:]]/ }"
    err="${err:0:300}"
    if [[ "$rc" -ne 0 ]]; then
        _PW_REASON="chpasswd/PAM weigerde de wijziging (exitcode $rc)${err:+: $err}"
        before=""
        return 1
    fi
    today="$(_password_today)"
    after="$(awk -F: -v u="$_PW_USER" '$1 == u { print $2 ":" $3 }' "$(_password_path /etc/shadow)")"
    if [[ "${after%%:*}" == "$before" || "${after##*:}" != "$today" ]]; then
        _PW_REASON="chpasswd meldde succes, maar /etc/shadow is niet bijgewerkt"
        before=""
        after=""
        return 1
    fi
    before=""
    after=""
    return 0
}

# --- Modulecontract ----------------------------------------------------------

mod_password_describe() {
    printf '%s\n' "Wachtwoord van de oorspronkelijke gebruiker wijzigen (alleen op verzoek of bij verlopen wachtwoord, via PAM)"
}

mod_password_requires() {
    printf '%s\n' cis
}

# T13: preflightcontrole van de wachtwoordstatus. Alleen lezen.
mod_password_preflight() {
    local requested=0 mode forecast
    _password_requested && requested=1
    mode="$(_password_input_mode)"

    if ! _password_identify; then
        if [[ "$requested" -eq 1 ]]; then
            _password_log error "Wachtwoordwijziging geweigerd: $_PW_REASON."
            return 1
        fi
        _password_log warn "Wachtwoordstatus niet bepaald: $_PW_REASON; het wachtwoord wordt niet gewijzigd."
        return 0
    fi
    if ! _password_classify; then
        _password_log error "Wachtwoordstatus van '$_PW_USER' niet te bepalen: $_PW_DETAIL."
        return 1
    fi
    _password_log info "Wachtwoordstatus van '$_PW_USER': $_PW_STATUS ($_PW_DETAIL)."

    if _password_change_needed; then
        if ! _password_changeable; then
            _password_log error "Wachtwoordwijziging geweigerd: account '$_PW_USER' is $_PW_STATUS ($_PW_DETAIL); dat is accountbeheer buiten Primous."
            return 1
        fi
        if [[ "$mode" == "none" ]]; then
            _password_log error "Wachtwoordwijziging verplicht voor '$_PW_USER' ($_PW_DETAIL), maar er is geen veilige invoer: geef een terminal zonder --yes of een beveiligd wachtwoordbestand."
            return 1
        fi
    fi
    if [[ "$mode" == "file" ]] && ! _password_file check "$PRIMOUS_PASSWORD_FILE" >/dev/null; then
        _password_log error "Het opgegeven wachtwoordbestand is niet veilig of ongeldig."
        return 1
    fi

    forecast="$(_password_usg_forecast)"
    if [[ -n "$forecast" ]]; then
        _password_log warn "Gebruiker '$_PW_USER': $forecast. Primous beslist hier niet zelf over (beslispunt, zie docs/ARCHITECTURE.md)."
        if [[ "$mode" == "none" ]]; then
            _password_log warn "Zonder veilige invoer stopt de module na de hardening als het wachtwoord dan verlopen is."
        fi
    fi
    if ! _password_pam_check; then
        _password_log info "PAM-beleid nog niet voor root afgedwongen ($_PW_PAM_DETAIL); dit wordt na de CIS-hardening opnieuw gecontroleerd."
    fi
    return 0
}

mod_password_plan() {
    local mode
    mode="$(_password_input_mode)"
    if ! _password_identify; then
        printf '%s\n' "Wachtwoord: geen wijziging (oorspronkelijke gebruiker niet bepaald)"
        return 0
    fi
    if ! _password_classify; then
        printf '%s\n' "Wachtwoord van $_PW_USER: status onbekend, wijziging niet mogelijk"
        return 0
    fi
    if ! _password_change_needed; then
        printf '%s\n' "Wachtwoord van $_PW_USER: ongewijzigd (geldig wachtwoord blijft behouden)"
        return 0
    fi
    local why="op verzoek"
    _password_requested || why="omdat het verlopen is"
    if [[ "$mode" == "file" ]]; then
        printf '%s\n' "Wachtwoord van $_PW_USER: wijzigen $why, uit beveiligd wachtwoordbestand, via PAM (chpasswd)"
    elif [[ "$mode" == "interactive" ]]; then
        printf '%s\n' "Wachtwoord van $_PW_USER: wijzigen $why, verborgen invoer met bevestiging, via PAM (chpasswd)"
    else
        printf '%s\n' "Wachtwoord van $_PW_USER: wijziging $why vereist, maar er is geen veilige invoer (de run stopt)"
    fi
}

mod_password_apply() {
    _PASSWORD_OUTCOME="failed"
    local requested=0 mode pw=""
    _password_requested && requested=1
    mode="$(_password_input_mode)"

    if ! _password_identify; then
        if [[ "$requested" -eq 1 ]]; then
            _password_log error "Wachtwoordwijziging geweigerd: $_PW_REASON."
            return 1
        fi
        _password_log warn "Wachtwoord niet gewijzigd: $_PW_REASON."
        _PASSWORD_OUTCOME="skipped"
        return 0
    fi
    if ! _password_classify; then
        _password_log error "Wachtwoordstatus van '$_PW_USER' niet te bepalen: $_PW_DETAIL."
        return 1
    fi
    if ! _password_change_needed; then
        if [[ "$_PW_STATUS" != "valid" ]]; then
            _password_log warn "Account '$_PW_USER': $_PW_DETAIL; Primous wijzigt dit niet."
        else
            _password_log info "Wachtwoord van '$_PW_USER' is geldig en blijft behouden."
        fi
        _PASSWORD_OUTCOME="unchanged"
        return 0
    fi
    if ! _password_changeable; then
        _password_log error "Wachtwoordwijziging geweigerd: account '$_PW_USER' is $_PW_STATUS ($_PW_DETAIL)."
        return 1
    fi
    if ! _password_pam_check; then
        _password_log error "Wachtwoordwijziging gestopt: het PAM-beleid wordt niet voor root afgedwongen ($_PW_PAM_DETAIL). Primous past de door USG beheerde PAM-configuratie niet zelf aan."
        return 1
    fi
    if [[ "$mode" == "none" ]]; then
        _password_log error "Wachtwoordwijziging verplicht voor '$_PW_USER' ($_PW_DETAIL), maar er is geen veilige invoer. Gestopt zonder wijziging."
        return 1
    fi
    if [[ "$mode" == "file" ]] && ! _password_read_file pw; then
        _password_log error "Wachtwoordwijziging gestopt: $_PW_REASON."
        return 1
    fi
    if [[ "$mode" == "interactive" ]] && ! _password_read_interactive pw; then
        _password_log error "Wachtwoordwijziging gestopt: $_PW_REASON."
        return 1
    fi
    printf '%s' "$pw" | _password_secret_register
    if ! _password_change pw; then
        pw=""
        unset pw
        _password_log error "Wachtwoord van '$_PW_USER' niet gewijzigd: $_PW_REASON."
        return 1
    fi
    pw=""
    unset pw
    _password_log info "Wachtwoord van '$_PW_USER' gewijzigd via PAM."
    _PASSWORD_OUTCOME="changed"
    return 0
}

mod_password_validate() {
    local critical_failed=0 requested=0 sev
    _password_requested && requested=1

    if ! _password_identify; then
        if [[ "$requested" -eq 1 ]]; then
            _password_check user critical fail "$_PW_REASON" || return 1
            return 1
        fi
        _password_check user warning fail "niet bepaald: $_PW_REASON" || return 1
        return 0
    fi
    _password_check user critical ok "oorspronkelijke gebruiker $_PW_USER (UID $_PW_UID)" || return 1

    if ! _password_classify; then
        _password_check status critical fail "$_PW_DETAIL" || return 1
        return 1
    fi
    if [[ "$_PW_STATUS" == "valid" ]]; then
        _password_check status critical ok "$_PW_DETAIL" || return 1
    elif [[ "$_PW_STATUS" == "expired" || "$_PW_STATUS" == "inactive" ]]; then
        _password_check status critical fail "$_PW_DETAIL" || return 1
        critical_failed=1
    else
        _password_check status warning fail "$_PW_DETAIL" || return 1
    fi

    sev="warning"
    if [[ "$requested" -eq 1 || "${_PASSWORD_OUTCOME:-}" == "changed" ]]; then
        sev="critical"
    fi
    if _password_pam_check; then
        _password_check pam_enforce_for_root "$sev" ok "$_PW_PAM_DETAIL" || return 1
    else
        _password_check pam_enforce_for_root "$sev" fail "$_PW_PAM_DETAIL" || return 1
        [[ "$sev" == "critical" ]] && critical_failed=1
    fi

    if [[ "$requested" -eq 1 || "${_PASSWORD_OUTCOME:-}" == "changed" || "${_PASSWORD_OUTCOME:-}" == "failed" ]]; then
        if [[ "${_PASSWORD_OUTCOME:-}" == "changed" && "$_PW_LASTCHG" == "$(_password_today)" ]]; then
            _password_check change critical ok "gewijzigd via PAM" || return 1
        else
            _password_check change critical fail "gevraagde of verplichte wijziging niet uitgevoerd" || return 1
            critical_failed=1
        fi
    fi

    local aging="maximum ${_PW_MAX:-geen}, inactief ${_PW_INACTIVE:-geen}"
    _password_check aging warning ok "$aging" || return 1
    [[ "$critical_failed" -eq 0 ]]
}
