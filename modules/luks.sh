# shellcheck shell=bash
# Module "luks" (issue #20): interactieve wijziging van de LUKS-passphrase van het
# Ubuntu-systeemvolume.
#
# Volgt het modulecontract uit docs/INTERFACES.md: dit bestand definieert uitsluitend
# functies; `source` heeft geen bijwerkingen.
#
# Volgorde (fail closed, nooit automatisch terugdraaien):
#   1. Alleen op expliciet verzoek (PRIMOUS_LUKS_CHANGE=1) en uitsluitend interactief;
#      --yes laat LUKS ongemoeid en een verzoek met --yes of zonder terminal wordt
#      geweigerd.
#   2. Systeemvolume eenduidig: / -> precies één dm-crypt-laag -> één LUKS-apparaat,
#      LUKS-UUID gelijk in lsblk, cryptsetup en /etc/crypttab; /boot apart en
#      onversleuteld. LUKS2-tokens (TPM2, FIDO2, PKCS#11, recovery, snapd) en
#      crypttab-opties voor tokens/keyscripts: weigeren (beslispunt M-LK3).
#   3. Toetsenbord van console/initramfs via de controle-interface van #15.
#   4. Oude passphrase verborgen invoeren; per actief keyslot testen
#      (open --test-passphrase --key-slot N); precies één slot moet passen.
#   5. Nieuwe passphrase verborgen invoeren met bevestiging.
#   6. Verplichte headerback-up (root-only, buiten de generieke back-ups).
#   7. Nieuwe passphrase toevoegen in een vrij keyslot (versieafhankelijk: cryptsetup
#      < 2.6 zonder --new-key-slot), verifiëren op het nieuwe slot.
#   8. Pas daarna uitsluitend het eenduidig bepaalde oude slot verwijderen; alle andere
#      slots blijven ongewijzigd (vergeleken met een momentopname).
# Passphrases gaan alleen via stdin of een anonieme pipe (/dev/fd/N), nooit via argv,
# omgeving, bestanden of logs.
#
# Gedeelde functies: log_* en log_secret_register (lib/log.sh, #11), lib/py/report.py
# check (#11), core_path (lib/core.sh, #7) en de toetsenbordcontrole
# locale_keyboard_initramfs_check (#15). Zolang #11 ontbreekt: terugval op lib/core.sh.
# Zonder #15 weigert de module de wijziging (not_implemented).
# Integratie in bootstrap.sh (ketenregel en opties, eigenaar #7) is nog open; zie
# docs/ARCHITECTURE.md.

# --- Hulpfuncties ---------------------------------------------------------------

_luks_path() {
    if declare -F core_path >/dev/null; then
        local path
        path="$(core_path "$1")"
        printf '%s' "$path"
        return 0
    fi
    printf '%s%s' "${PRIMOUS_TEST_ROOT:-}" "$1"
}

_luks_log() {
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

_luks_secret_register() {
    if declare -F log_secret_register >/dev/null; then
        log_secret_register
    else
        cat >/dev/null
    fi
}

# $1 ID, $2 severity, $3 ok|fail, $4 detail.
_luks_check() {
    local flag="--ok"
    [[ "$3" == "ok" ]] || flag="--fail"
    if [[ -f "$PRIMOUS_ROOT/lib/py/report.py" ]]; then
        python3 -I "$PRIMOUS_ROOT/lib/py/report.py" check --module luks --id "$1" \
            --severity "$2" "$flag" "$4"
        return
    fi
    if [[ "$3" == "ok" ]]; then
        _luks_log info "Controle luks.$1 ($2): ok - $4"
    else
        _luks_log warn "Controle luks.$1 ($2): mislukt - $4"
    fi
}

_luks_requested() {
    [[ "${PRIMOUS_LUKS_CHANGE:-0}" == "1" ]]
}

# Parser voor lsblk-, luksDump- en crypttab-gegevens (alleen lezen, invoer op stdin).
_luks_py() {
    python3 -I -c '
import hashlib, json, re, sys

cmd = sys.argv[1]
data = sys.stdin.read()

def out(*parts):
    print(" ".join(str(p) for p in parts))

def chain(doc):
    devs = doc.get("blockdevices") or []
    if len(devs) != 1:
        return None, "de bron van / is niet eenduidig"
    node, nodes = devs[0], []
    while True:
        nodes.append(node)
        kids = node.get("children") or []
        if len(kids) > 1:
            return None, "de opslagstructuur onder / vertakt (meerdere onderliggende apparaten)"
        if not kids:
            return nodes, ""
        node = kids[0]

if cmd in ("root", "boot"):
    try:
        nodes, err = chain(json.loads(data))
    except (ValueError, AttributeError):
        nodes, err = None, "lsblk-uitvoer onleesbaar"
    if nodes is None:
        out("ERR", err)
        sys.exit(0)
    crypts = [i for i, n in enumerate(nodes) if n.get("type") == "crypt"]
    if cmd == "boot":
        out("ERR", "/boot is versleuteld") if crypts else out("OK")
        sys.exit(0)
    if not crypts:
        out("ERR", "/ staat niet op een versleuteld volume")
    elif len(crypts) > 1:
        out("ERR", "meerdere dm-crypt-lagen onder /")
    elif crypts[0] + 1 >= len(nodes):
        out("ERR", "dm-crypt-laag zonder onderliggend apparaat")
    else:
        mapping, under = nodes[crypts[0]], nodes[crypts[0] + 1]
        if under.get("fstype") != "crypto_LUKS":
            out("ERR", "het apparaat onder de dm-crypt-laag is geen LUKS-apparaat")
        elif not under.get("path") or not mapping.get("name") or not under.get("uuid"):
            out("ERR", "naam, pad of UUID ontbreekt in de lsblk-uitvoer")
        else:
            out("OK", mapping["name"], under["path"], under["uuid"])
    sys.exit(0)

def sig(text):
    return hashlib.sha256(text.encode()).hexdigest()[:16]

if cmd == "slots2":
    try:
        doc = json.loads(data)
        slots = doc.get("keyslots") or {}
        tokens = doc.get("tokens") or {}
        total = int(doc["config"]["keyslots_size"])
        sizes = [int(v["area"]["size"]) for v in slots.values()]
    except (ValueError, KeyError, TypeError, AttributeError):
        out("ERR", "LUKS2-metadata onleesbaar")
        sys.exit(0)
    for k in sorted(slots, key=int):
        out("slot", k, sig(json.dumps(slots[k], sort_keys=True)))
    for k in sorted(tokens, key=int):
        t = tokens[k] or {}
        out("token", k, re.sub(r"[^A-Za-z0-9_.-]", "_", str(t.get("type", "onbekend"))))
    free = [i for i in range(32) if str(i) not in slots]
    room = total - sum(sizes) >= (max(sizes) if sizes else 1)
    out("free", free[0] if free and room else -1)
    sys.exit(0)

if cmd == "slots1":
    if not re.search(r"^Version:\s*1\s*$", data, re.M):
        out("ERR", "geen LUKS1-header")
        sys.exit(0)
    blocks = re.split(r"(?m)^(?=Key Slot \d+:)", data)
    free = -1
    seen = 0
    for b in blocks:
        m = re.match(r"Key Slot (\d+): (ENABLED|DISABLED)", b)
        if not m:
            continue
        seen += 1
        if m.group(2) == "ENABLED":
            out("slot", m.group(1), sig(b))
        elif free < 0:
            free = int(m.group(1))
    if seen != 8:
        out("ERR", "LUKS1-keyslots onleesbaar")
        sys.exit(0)
    out("free", free)
    sys.exit(0)

if cmd == "crypttab":
    name, uuid = sys.argv[2], sys.argv[3]
    entries, same_uuid = [], 0
    for line in data.splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        f = line.split()
        src = f[1] if len(f) > 1 else ""
        refs_uuid = src in ("UUID=" + uuid, "/dev/disk/by-uuid/" + uuid)
        if refs_uuid:
            same_uuid += 1
        if f[0] == name:
            entries.append((src, f[3] if len(f) > 3 else "", refs_uuid))
    if len(entries) != 1:
        out("ERR", "geen of meerdere regels voor de mapping in /etc/crypttab")
    elif not entries[0][2]:
        out("ERR", "/etc/crypttab verwijst niet naar de LUKS-UUID van het systeemvolume")
    elif same_uuid != 1:
        out("ERR", "meerdere regels in /etc/crypttab voor dezelfde LUKS-UUID")
    else:
        bad = [o for o in entries[0][1].split(",") if o.split("=", 1)[0] in
               ("tpm2-device", "fido2-device", "pkcs11-uri", "keyscript", "header",
                "token-timeout", "tpm2-pcrs", "tpm2-signature")]
        if bad:
            out("ERR", "crypttab gebruikt tokens, een keyscript of een losse header (" + bad[0].split("=", 1)[0] + ")")
        else:
            out("OK")
    sys.exit(0)
out("ERR", "onbekend subcommando")
' "$@"
}

# Systeemvolume bepalen. Zet _LK_MAP, _LK_DEV, _LK_UUID, _LK_TYPE of _LK_REASON.
_luks_identify() {
    _LK_MAP=""
    _LK_DEV=""
    _LK_UUID=""
    _LK_TYPE=""
    _LK_REASON=""
    local src json res status_out boot_src uuid
    src="$(findmnt -n -o SOURCE / 2>/dev/null)" || src=""
    src="${src%%\[*}"
    if [[ "$src" != /dev/* ]]; then
        _LK_REASON="de bron van / is geen blokapparaat"
        return 1
    fi
    json="$(lsblk -J -s -o NAME,PATH,TYPE,FSTYPE,UUID "$src" 2>/dev/null)" || json=""
    res="$(_luks_py root <<<"$json")"
    if [[ "$res" != OK\ * ]]; then
        _LK_REASON="${res#ERR }"
        return 1
    fi
    read -r _ _LK_MAP _LK_DEV _LK_UUID <<<"$res"

    boot_src="$(findmnt -n -o SOURCE /boot 2>/dev/null)" || boot_src=""
    boot_src="${boot_src%%\[*}"
    if [[ "$boot_src" != /dev/* ]]; then
        _LK_REASON="/boot is geen aparte, onversleutelde partitie (GRUB-ontgrendeling wordt niet ondersteund)"
        return 1
    fi
    json="$(lsblk -J -s -o NAME,PATH,TYPE,FSTYPE,UUID "$boot_src" 2>/dev/null)" || json=""
    res="$(_luks_py boot <<<"$json")"
    if [[ "$res" != "OK" ]]; then
        _LK_REASON="${res#ERR }"
        return 1
    fi

    status_out="$(cryptsetup status "$_LK_MAP" 2>/dev/null)" || {
        _LK_REASON="cryptsetup status van $_LK_MAP mislukt"
        return 1
    }
    _LK_TYPE="$(awk '$1 == "type:" { print $2 }' <<<"$status_out")"
    if [[ "$_LK_TYPE" != "LUKS1" && "$_LK_TYPE" != "LUKS2" ]]; then
        _LK_REASON="het systeemvolume is geen LUKS1/LUKS2-volume"
        return 1
    fi
    if [[ "$(awk '$1 == "device:" { print $2 }' <<<"$status_out")" != "$_LK_DEV" ]]; then
        _LK_REASON="cryptsetup en lsblk noemen een ander onderliggend apparaat"
        return 1
    fi
    if ! cryptsetup isLuks "$_LK_DEV" >/dev/null 2>&1; then
        _LK_REASON="geen LUKS-header op $_LK_DEV (losse header wordt niet ondersteund)"
        return 1
    fi
    uuid="$(cryptsetup luksUUID "$_LK_DEV" 2>/dev/null)" || uuid=""
    if [[ "$uuid" != "$_LK_UUID" ]]; then
        _LK_REASON="LUKS-UUID van cryptsetup en lsblk verschillen"
        return 1
    fi
    local crypttab
    crypttab="$(_luks_path /etc/crypttab)"
    if [[ ! -f "$crypttab" ]]; then
        _LK_REASON="/etc/crypttab ontbreekt"
        return 1
    fi
    res="$(_luks_py crypttab "$_LK_MAP" "$_LK_UUID" <"$crypttab")"
    if [[ "$res" != "OK" ]]; then
        _LK_REASON="${res#ERR }"
        return 1
    fi
}

# Momentopname van de keyslots. Zet _LK_SLOTS (actieve slot-ID's), _LK_SIG[ID],
# _LK_TOKENS (aantal), _LK_TOKEN_TYPES en _LK_FREE (eerste vrije slot of -1).
_luks_snapshot() {
    _LK_SLOTS=()
    declare -gA _LK_SIG=()
    _LK_TOKENS=0
    _LK_TOKEN_TYPES=""
    _LK_FREE=-1
    _LK_REASON=""
    local dump parsed kind a b
    if [[ "$_LK_TYPE" == "LUKS2" ]]; then
        dump="$(cryptsetup luksDump --dump-json-metadata "$_LK_DEV" 2>/dev/null)" || {
            _LK_REASON="luksDump van $_LK_DEV mislukt"
            return 1
        }
        parsed="$(_luks_py slots2 <<<"$dump")"
    else
        dump="$(cryptsetup luksDump "$_LK_DEV" 2>/dev/null)" || {
            _LK_REASON="luksDump van $_LK_DEV mislukt"
            return 1
        }
        parsed="$(_luks_py slots1 <<<"$dump")"
    fi
    while read -r kind a b; do
        if [[ "$kind" == "ERR" ]]; then
            _LK_REASON="$a $b"
            return 1
        elif [[ "$kind" == "slot" ]]; then
            _LK_SLOTS+=("$a")
            _LK_SIG[$a]="$b"
        elif [[ "$kind" == "token" ]]; then
            _LK_TOKENS=$((_LK_TOKENS + 1))
            _LK_TOKEN_TYPES+="${_LK_TOKEN_TYPES:+,}$b"
        elif [[ "$kind" == "free" ]]; then
            _LK_FREE="$a"
        fi
    done <<<"$parsed"
    if [[ ${#_LK_SLOTS[@]} -eq 0 ]]; then
        _LK_REASON="geen actieve keyslots gevonden"
        return 1
    fi
}

# cryptsetup-versie. Zet _LK_VER (bijv. 2.4) en _LK_NEW_SYNTAX (1 vanaf 2.6).
_luks_version() {
    local out
    out="$(cryptsetup --version 2>/dev/null)" || out=""
    if [[ ! "$out" =~ ^cryptsetup\ ([0-9]+)\.([0-9]+)\. ]]; then
        _LK_REASON="cryptsetup-versie onbekend"
        return 1
    fi
    local major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}"
    _LK_VER="$major.$minor"
    if [[ "$major" -lt 2 || ("$major" -eq 2 && "$minor" -lt 4) ]]; then
        _LK_REASON="cryptsetup $_LK_VER wordt niet ondersteund (minimaal 2.4)"
        return 1
    fi
    _LK_NEW_SYNTAX=0
    if [[ "$major" -gt 2 || "$minor" -ge 6 ]]; then
        _LK_NEW_SYNTAX=1
    fi
}

# Toetsenbord van console en initramfs: controle-interface van #15.
_luks_keyboard() {
    _LK_KEYBOARD=""
    if ! declare -F locale_keyboard_initramfs_check >/dev/null; then
        _LK_REASON="toetsenbordvalidatie van console/initramfs (#15) is nog niet beschikbaar (not_implemented)"
        return 1
    fi
    if ! _LK_KEYBOARD="$(locale_keyboard_initramfs_check)"; then
        _LK_REASON="toetsenbordindeling van initramfs/console komt niet overeen met de gevalideerde indeling"
        return 1
    fi
}

# Map voor de headerback-up: expliciet (PRIMOUS_LUKS_BACKUP_DIR) of standaard
# <PRIMOUS_STATE_DIR>/luks-header. Zet _LK_BACKUP_DIR. $1 = check|create.
_luks_backup_dir() {
    local dir owner=0 mode
    [[ -z "${PRIMOUS_TEST_ROOT:-}" ]] || owner="$EUID"
    if [[ -n "${PRIMOUS_LUKS_BACKUP_DIR:-}" ]]; then
        dir="$PRIMOUS_LUKS_BACKUP_DIR"
    else
        dir="${PRIMOUS_STATE_DIR:-$(_luks_path /var/lib/primous)}/luks-header"
    fi
    _LK_BACKUP_DIR="$dir"
    if [[ "$dir" != /* ]]; then
        _LK_REASON="map voor de headerback-up is geen absoluut pad"
        return 1
    fi
    if [[ ! -e "$dir" && ! -L "$dir" ]]; then
        if [[ -n "${PRIMOUS_LUKS_BACKUP_DIR:-}" ]]; then
            _LK_REASON="map voor de headerback-up bestaat niet"
            return 1
        fi
        [[ "$1" == "create" ]] || return 0
        if ! (umask 077 && mkdir -p -- "$dir"); then
            _LK_REASON="map voor de headerback-up kan niet worden gemaakt"
            return 1
        fi
    fi
    if [[ -L "$dir" || ! -d "$dir" ]]; then
        _LK_REASON="map voor de headerback-up is geen map (of is een symlink)"
        return 1
    fi
    mode="$(stat -c '%a' -- "$dir")"
    if [[ "$(stat -c '%u' -- "$dir")" != "$owner" || "$mode" != "700" ]]; then
        _LK_REASON="map voor de headerback-up moet van root zijn met rechten 0700"
        return 1
    fi
}

# Verborgen invoer via de terminal. $1 doelvariabele, $2 prompt, $3 fd.
_luks_prompt() {
    local -
    set +x
    local -n _lk_prompt_ref="$1"
    printf '%s' "$2" >&2
    IFS= read -r -s -u "$3" _lk_prompt_ref || _lk_prompt_ref=""
    printf '\n' >&2
}

# Test een passphrase tegen één keyslot. $1 slot, $2 naam van de variabele.
# Retour 0 = past, 2 = past niet, 1 = andere fout (cryptsetup-exitcodes 0/2 zijn de
# enige eenduidige signalen).
_luks_test() {
    local -
    set +x
    local -n _lk_test_ref="$2"
    local rc=0
    printf '%s' "$_lk_test_ref" |
        cryptsetup open --test-passphrase --key-slot "$1" --key-file - "$_LK_DEV" >/dev/null 2>&1 || rc=$?
    if [[ "$rc" -eq 0 || "$rc" -eq 2 ]]; then
        return "$rc"
    fi
    return 1
}

# Bepaalt welk actief slot bij de passphrase hoort. $1 variabele. Zet _LK_MATCHES.
_luks_match_slots() {
    local -
    set +x
    _LK_MATCHES=()
    local slot rc
    for slot in "${_LK_SLOTS[@]}"; do
        rc=0
        _luks_test "$slot" "$1" || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            _LK_MATCHES+=("$slot")
        elif [[ "$rc" -ne 2 ]]; then
            _LK_REASON="cryptsetup gaf een onverwachte fout bij het testen van keyslot $slot"
            return 1
        fi
    done
}

# Nieuwe passphrase: niet leeg, alleen afdrukbare ASCII (toetsenbordrisico, M-LK4).
_luks_new_ok() {
    local -
    set +x
    local -n _lk_new_ref="$1"
    if [[ -z "$_lk_new_ref" ]]; then
        _LK_REASON="lege passphrase"
        return 1
    fi
    if [[ ${#_lk_new_ref} -gt 512 ]]; then
        _LK_REASON="passphrase langer dan 512 tekens"
        return 1
    fi
    local LC_ALL=C re='[^ -~]'
    if [[ "$_lk_new_ref" =~ $re ]]; then
        _LK_REASON="passphrase bevat andere tekens dan afdrukbare ASCII"
        return 1
    fi
}

# Verplichte headerback-up. Zet _LK_BACKUP_FILE.
_luks_header_backup() {
    local file size uuid stamp
    printf -v stamp '%(%Y%m%dT%H%M%SZ)T' -1
    file="$_LK_BACKUP_DIR/luks-header-$_LK_UUID-${PRIMOUS_RUN_ID:-$stamp}.img"
    _LK_BACKUP_FILE="$file"
    if [[ -e "$file" || -L "$file" ]]; then
        _LK_REASON="headerback-up $file bestaat al"
        return 1
    fi
    if ! (umask 077 && cryptsetup luksHeaderBackup "$_LK_DEV" --header-backup-file "$file" >/dev/null 2>&1); then
        _LK_REASON="luksHeaderBackup mislukt"
        return 1
    fi
    chmod 0400 -- "$file" || {
        _LK_REASON="rechten van de headerback-up niet te beperken"
        return 1
    }
    size="$(stat -c '%s' -- "$file" 2>/dev/null)" || size=0
    uuid="$(cryptsetup luksUUID "$file" 2>/dev/null)" || uuid=""
    if [[ "$size" -le 0 ]] || ! cryptsetup isLuks "$file" >/dev/null 2>&1 || [[ "$uuid" != "$_LK_UUID" ]]; then
        _LK_REASON="headerback-up is niet bruikbaar (grootte, LUKS-header of UUID)"
        return 1
    fi
    _LK_BACKUP_SIZE="$size"
}

# Voegt de nieuwe passphrase toe in _LK_NEW_SLOT. $1 oud, $2 nieuw (variabelenamen).
_luks_add_key() {
    local -
    set +x
    local -n _lk_old_ref="$1" _lk_add_ref="$2"
    local rc=0
    if [[ "$_LK_NEW_SYNTAX" -eq 1 ]]; then
        cryptsetup luksAddKey --key-slot "$_LK_OLD_SLOT" --new-key-slot "$_LK_NEW_SLOT" \
            --key-file /dev/fd/3 --new-keyfile /dev/fd/4 "$_LK_DEV" \
            3< <(printf '%s' "$_lk_old_ref") 4< <(printf '%s' "$_lk_add_ref") >/dev/null 2>&1 || rc=$?
    else
        # cryptsetup < 2.6: --key-slot is het nieuwe slot, het nieuwe sleutelbestand is
        # positioneel.
        cryptsetup luksAddKey --key-slot "$_LK_NEW_SLOT" --key-file /dev/fd/3 "$_LK_DEV" /dev/fd/4 \
            3< <(printf '%s' "$_lk_old_ref") 4< <(printf '%s' "$_lk_add_ref") >/dev/null 2>&1 || rc=$?
    fi
    return "$rc"
}

# Verwijdert _LK_OLD_SLOT met de nieuwe passphrase als resterende sleutel.
_luks_kill_old() {
    local -
    set +x
    local -n _lk_kill_ref="$1"
    cryptsetup luksKillSlot --key-file /dev/fd/3 "$_LK_DEV" "$_LK_OLD_SLOT" \
        3< <(printf '%s' "$_lk_kill_ref") >/dev/null 2>&1
}

# Vergelijkt de actuele keyslots met de momentopname vóór de wijziging.
# $1 = verwachte toegevoegde slot(s), $2 = verwachte verwijderde slot(s) (spatie-gescheiden).
_luks_compare() {
    local added=" $1 " removed=" $2 " slot
    local -A before=()
    for slot in "${!_LK_BEFORE[@]}"; do
        before[$slot]="${_LK_BEFORE[$slot]}"
    done
    _luks_snapshot || return 1
    if [[ "$_LK_TOKENS" -ne 0 ]]; then
        _LK_REASON="er zijn onverwacht tokens verschenen"
        return 1
    fi
    for slot in "${!before[@]}"; do
        if [[ "$removed" == *" $slot "* ]]; then
            if [[ -n "${_LK_SIG[$slot]:-}" ]]; then
                _LK_REASON="keyslot $slot is nog actief"
                return 1
            fi
        elif [[ "${_LK_SIG[$slot]:-}" != "${before[$slot]}" ]]; then
            _LK_REASON="keyslot $slot is onverwacht gewijzigd"
            return 1
        fi
    done
    for slot in "${_LK_SLOTS[@]}"; do
        if [[ -z "${before[$slot]:-}" && "$added" != *" $slot "* ]]; then
            _LK_REASON="onverwacht nieuw keyslot $slot"
            return 1
        fi
    done
    for slot in $1; do
        if [[ -z "${_LK_SIG[$slot]:-}" ]]; then
            _LK_REASON="nieuw keyslot $slot ontbreekt"
            return 1
        fi
    done
}

# Gemeenschappelijke controles vóór een wijziging (alleen lezen). Logt de reden.
_luks_ready() {
    if [[ "${PRIMOUS_ASSUME_YES:-0}" == "1" || "${PRIMOUS_INTERACTIVE:-0}" != "1" ]]; then
        _LK_REASON="een LUKS-wijziging is uitsluitend interactief mogelijk (niet met --yes of zonder terminal)"
        return 1
    fi
    _luks_identify || return 1
    _luks_snapshot || return 1
    if [[ "$_LK_TOKENS" -ne 0 ]]; then
        _LK_REASON="het volume heeft LUKS2-tokens ($_LK_TOKEN_TYPES), bijv. TPM2/FIDO2/recovery of snapd; niet ondersteund"
        return 1
    fi
    if [[ "$_LK_FREE" -lt 0 ]]; then
        _LK_REASON="geen vrij keyslot (of te weinig ruimte in het keyslotgebied)"
        return 1
    fi
    _luks_version || return 1
    _luks_keyboard || return 1
}

# --- Modulecontract ----------------------------------------------------------

mod_luks_describe() {
    printf '%s\n' "LUKS-passphrase van het systeemvolume wijzigen (alleen interactief op verzoek, met headerback-up)"
}

mod_luks_requires() {
    printf '%s\n' cis
}

# T14: preflightcontrole van het LUKS-doel. Alleen lezen.
mod_luks_preflight() {
    if ! _luks_requested; then
        _luks_log info "LUKS blijft ongemoeid (geen verzoek)."
        return 0
    fi
    if ! _luks_ready || ! _luks_backup_dir check; then
        _luks_log error "LUKS-wijziging geweigerd: $_LK_REASON."
        return 1
    fi
    _luks_log info "LUKS-systeemvolume: $_LK_DEV (UUID $_LK_UUID, $_LK_TYPE, mapping $_LK_MAP), actieve keyslots: ${_LK_SLOTS[*]}, nieuw slot: $_LK_FREE, cryptsetup $_LK_VER."
    return 0
}

mod_luks_plan() {
    if ! _luks_requested; then
        printf '%s\n' "LUKS: ongemoeid (geen verzoek)"
        return 0
    fi
    if ! _luks_ready || ! _luks_backup_dir check; then
        printf '%s\n' "LUKS: wijziging geweigerd ($_LK_REASON)"
        return 0
    fi
    printf '%s\n' "LUKS-passphrase van $_LK_DEV (UUID $_LK_UUID): interactief wijzigen; headerback-up naar $_LK_BACKUP_DIR; het oude keyslot wordt pas na verificatie van het nieuwe verwijderd"
}

mod_luks_apply() {
    _LUKS_OUTCOME="failed"
    if ! _luks_requested; then
        _luks_log info "LUKS blijft ongemoeid (geen verzoek)."
        _LUKS_OUTCOME="skipped"
        return 0
    fi
    if ! _luks_ready || ! _luks_backup_dir create; then
        _luks_log error "LUKS-wijziging geweigerd: $_LK_REASON."
        return 1
    fi
    declare -gA _LK_BEFORE=()
    local slot
    for slot in "${_LK_SLOTS[@]}"; do
        _LK_BEFORE[$slot]="${_LK_SIG[$slot]}"
    done
    _LK_NEW_SLOT="$_LK_FREE"
    _LK_OLD_SLOT=""

    local -
    set +x
    local tty fd old="" new="" confirm="" attempt
    tty="$(_luks_path /dev/tty)"
    if ! exec {fd}<"$tty"; then
        _luks_log error "LUKS-wijziging geweigerd: geen terminal voor verborgen invoer."
        return 1
    fi
    _luks_log info "Typ de passphrases met de toetsenbordindeling van de opstartprompt (${_LK_KEYBOARD:-onbekend})."

    for attempt in 1 2 3; do
        _luks_prompt old "Huidige LUKS-passphrase: " "$fd"
        if [[ -z "$old" ]]; then
            _luks_log warn "Lege invoer (poging $attempt van 3)."
            continue
        fi
        if ! _luks_match_slots old; then
            old=""
            exec {fd}<&-
            _luks_log error "LUKS-wijziging gestopt: $_LK_REASON."
            return 1
        fi
        if [[ ${#_LK_MATCHES[@]} -eq 1 ]]; then
            _LK_OLD_SLOT="${_LK_MATCHES[0]}"
            break
        fi
        if [[ ${#_LK_MATCHES[@]} -gt 1 ]]; then
            old=""
            exec {fd}<&-
            _luks_log error "LUKS-wijziging gestopt: de huidige passphrase past op meerdere keyslots (${_LK_MATCHES[*]}); niet eenduidig."
            return 1
        fi
        _luks_log warn "De passphrase past op geen enkel keyslot (poging $attempt van 3)."
    done
    if [[ -z "$_LK_OLD_SLOT" ]]; then
        old=""
        exec {fd}<&-
        _luks_log error "LUKS-wijziging gestopt: huidige passphrase niet bevestigd; niets gewijzigd."
        return 1
    fi
    printf '%s' "$old" | _luks_secret_register

    _luks_prompt new "Nieuwe LUKS-passphrase: " "$fd"
    _luks_prompt confirm "Herhaal de nieuwe LUKS-passphrase: " "$fd"
    exec {fd}<&-
    if [[ "$new" != "$confirm" ]]; then
        old=""
        new=""
        confirm=""
        _luks_log error "LUKS-wijziging gestopt: de nieuwe passphrases komen niet overeen; niets gewijzigd."
        return 1
    fi
    confirm=""
    if ! _luks_new_ok new; then
        old=""
        new=""
        _luks_log error "LUKS-wijziging gestopt: $_LK_REASON; niets gewijzigd."
        return 1
    fi
    if [[ "$new" == "$old" ]]; then
        old=""
        new=""
        _luks_log error "LUKS-wijziging gestopt: de nieuwe passphrase is gelijk aan de huidige; niets gewijzigd."
        return 1
    fi
    printf '%s' "$new" | _luks_secret_register
    if ! _luks_match_slots new || [[ ${#_LK_MATCHES[@]} -ne 0 ]]; then
        old=""
        new=""
        _luks_log error "LUKS-wijziging gestopt: de nieuwe passphrase opent al een bestaand keyslot of kon niet worden getest; niets gewijzigd."
        return 1
    fi

    if ! _luks_header_backup; then
        old=""
        new=""
        _luks_log error "LUKS-wijziging gestopt vóór iedere wijziging: $_LK_REASON."
        return 1
    fi
    _luks_log warn "Headerback-up: $_LK_BACKUP_FILE ($_LK_BACKUP_SIZE bytes, alleen root). Deze back-up blijft met de OUDE passphrase bruikbaar om het volume te ontsleutelen; bewaar hem offline en vernietig hem zodra hij niet meer nodig is."

    if ! _luks_add_key old new; then
        old=""
        new=""
        _luks_log error "LUKS-wijziging gestopt: toevoegen van de nieuwe passphrase in keyslot $_LK_NEW_SLOT mislukt. De oude passphrase (keyslot $_LK_OLD_SLOT) is ongewijzigd."
        return 1
    fi
    local rc=0
    _luks_test "$_LK_NEW_SLOT" new || rc=$?
    if [[ "$rc" -ne 0 ]] || ! _luks_compare "$_LK_NEW_SLOT" ""; then
        old=""
        new=""
        _luks_log error "LUKS-wijziging gestopt: de nieuwe passphrase in keyslot $_LK_NEW_SLOT is niet geverifieerd${_LK_REASON:+ ($_LK_REASON)}. Keyslot $_LK_OLD_SLOT met de oude passphrase is NIET verwijderd. Er wordt niets automatisch teruggedraaid; controleer handmatig en verwijder zo nodig keyslot $_LK_NEW_SLOT."
        return 1
    fi
    # Na verwijdering moet het nieuwe, geverifieerde slot overblijven.
    if [[ "$_LK_OLD_SLOT" == "$_LK_NEW_SLOT" || -z "${_LK_SIG[$_LK_NEW_SLOT]:-}" ]]; then
        old=""
        new=""
        _luks_log error "LUKS-wijziging gestopt: verwijderen van keyslot $_LK_OLD_SLOT zou geen geverifieerd keyslot overlaten."
        return 1
    fi
    if ! _luks_kill_old new; then
        old=""
        new=""
        _luks_log error "Verwijderen van het oude keyslot $_LK_OLD_SLOT mislukt. Zowel de oude als de nieuwe passphrase werken nog; verwijder keyslot $_LK_OLD_SLOT handmatig."
        return 1
    fi
    rc=0
    _luks_test "$_LK_NEW_SLOT" new || rc=$?
    old=""
    if [[ "$rc" -ne 0 ]] || ! _luks_compare "$_LK_NEW_SLOT" "$_LK_OLD_SLOT"; then
        new=""
        _luks_log error "Na het verwijderen van keyslot $_LK_OLD_SLOT klopt de keyslotstatus niet${_LK_REASON:+ ($_LK_REASON)}. Niets automatisch teruggedraaid; herstel met de headerback-up alleen na zorgvuldige controle."
        return 1
    fi
    new=""
    _luks_log info "LUKS-passphrase gewijzigd: nieuw keyslot $_LK_NEW_SLOT geverifieerd, oud keyslot $_LK_OLD_SLOT verwijderd; andere keyslots ongewijzigd."
    _LUKS_OUTCOME="changed"
    return 0
}

mod_luks_validate() {
    if ! _luks_requested; then
        _luks_check change warning ok "niet gevraagd; LUKS ongemoeid" || return 1
        return 0
    fi
    if [[ "${_LUKS_OUTCOME:-}" != "changed" ]]; then
        _luks_check change critical fail "gevraagde LUKS-wijziging niet (volledig) uitgevoerd" || return 1
        return 1
    fi
    local ok=1
    if ! _luks_identify || ! _luks_snapshot; then
        ok=0
    elif [[ -z "${_LK_SIG[$_LK_NEW_SLOT]:-}" || -n "${_LK_SIG[$_LK_OLD_SLOT]:-}" ]]; then
        ok=0
        _LK_REASON="keyslotstatus wijkt af"
    fi
    if [[ "$ok" -eq 1 ]]; then
        _luks_check change critical ok "nieuw keyslot $_LK_NEW_SLOT actief, oud keyslot $_LK_OLD_SLOT verwijderd" || return 1
        _luks_check header_backup warning ok "$_LK_BACKUP_FILE ($_LK_BACKUP_SIZE bytes); bevat het oude keyslot" || return 1
        return 0
    fi
    _luks_check change critical fail "$_LK_REASON" || return 1
    return 1
}
