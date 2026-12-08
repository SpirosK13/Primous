# shellcheck shell=bash
# modules/pro.sh — Ubuntu Pro-koppeling: bestaande koppeling hergebruiken, anders
# koppelen met een veilig tokenbestand (--pro-token-file) of interactief.
# Eigenaar: #7 (ook van het Pro-token als secret). Modulecontract: docs/INTERFACES.md.
#
# Het token verschijnt nooit in procesargumenten, de omgeving van subprocessen,
# uitvoer of logbestanden: het gaat via een tijdelijk configuratiebestand (0600, in
# de root-only map $PRIMOUS_RUN_DIR) naar 'pro attach --attach-config'.
#
# Invoer: PRIMOUS_PRO_TOKEN_FILE (door de orchestrator gezet vanuit --pro-token-file).

mod_pro_describe() { echo "Ubuntu Pro: bestaande koppeling hergebruiken of veilig koppelen (tokenbestand of interactief)"; }
mod_pro_requires() { echo preflight; }

mod_pro_preflight() {
    command -v pro >/dev/null 2>&1 || {
        error "Het commando 'pro' ontbreekt (pakket ubuntu-pro-client)."
        return 1
    }
    if pro_is_attached; then
        return 0
    fi
    if [[ -n "${PRIMOUS_PRO_TOKEN_FILE:-}" ]]; then
        core_secret_file_check "$PRIMOUS_PRO_TOKEN_FILE" || return 1
        return 0
    fi
    if [[ $PRIMOUS_INTERACTIVE -eq 1 ]]; then
        return 0
    fi
    error "Dit systeem is niet aan Ubuntu Pro gekoppeld. Gebruik --pro-token-file FILE of koppel eerst met 'sudo pro attach'."
    return 1
}

mod_pro_plan() {
    if pro_is_attached; then
        echo "Ubuntu Pro: bestaande koppeling hergebruiken"
    elif [[ -n "${PRIMOUS_PRO_TOKEN_FILE:-}" ]]; then
        echo "Ubuntu Pro: koppelen met het token uit $PRIMOUS_PRO_TOKEN_FILE"
    else
        echo "Ubuntu Pro: interactief koppelen (browser of token)"
    fi
}

# Koppelt met een token zonder dat het token op de opdrachtregel (ps) verschijnt.
# Het token komt via de variabele _PRO_TOKEN binnen (nooit als argument).
_pro_attach_with_token() {
    local cfg rc=0
    [[ -n "${_PRO_TOKEN:-}" ]] || die "Leeg Ubuntu Pro-token."
    if [[ ! "$_PRO_TOKEN" =~ ^[A-Za-z0-9_-]{1,256}$ ]]; then
        unset _PRO_TOKEN
        die "Het Ubuntu Pro-token heeft een ongeldig formaat."
    fi
    (umask 077 && mkdir -p -- "$PRIMOUS_RUN_DIR")
    cfg="$(mktemp -p "$PRIMOUS_RUN_DIR" pro-attach.XXXXXXXX)"
    core_cleanup_add "$cfg"
    chmod 600 "$cfg"
    printf "token: '%s'\n" "$_PRO_TOKEN" >"$cfg"
    unset _PRO_TOKEN
    pro attach --attach-config "$cfg" || rc=$?
    rm -f -- "$cfg"
    [[ $rc -eq 0 ]] || die "Koppelen met Ubuntu Pro is niet gelukt (pro attach gaf code $rc)."
}

mod_pro_apply() {
    if pro_is_attached; then
        echo "Ubuntu Pro: gekoppeld"
        return 0
    fi

    if [[ -n "${PRIMOUS_PRO_TOKEN_FILE:-}" ]]; then
        core_secret_file_check "$PRIMOUS_PRO_TOKEN_FILE" || die "Het tokenbestand is ongeldig."
        echo "Ubuntu Pro koppelen met token uit $PRIMOUS_PRO_TOKEN_FILE"
        _PRO_TOKEN="$(tr -d '[:space:]' <"$PRIMOUS_PRO_TOKEN_FILE")"
        _pro_attach_with_token
        pro_is_attached || die "Koppelen met Ubuntu Pro is niet gelukt."
        return 0
    fi

    [[ $PRIMOUS_INTERACTIVE -eq 1 ]] ||
        die "Dit systeem is niet aan Ubuntu Pro gekoppeld. Gebruik --pro-token-file FILE of koppel eerst met 'sudo pro attach'."

    warn "Dit systeem is niet aan Ubuntu Pro gekoppeld; dat is nodig voor USG."
    echo "Ubuntu Pro is gratis voor persoonlijk gebruik op maximaal 5 machines."
    echo
    echo "  1) Koppelen via de browser (je krijgt een code voor ubuntu.com/pro/attach)"
    echo "  2) Koppelen met een token (van ubuntu.com/pro/dashboard)"
    echo "  3) Stoppen"
    local choice=""
    read -r -p "Keuze [1-3]: " choice || choice=""
    case "$choice" in
        1) pro attach || die "Koppelen met Ubuntu Pro is niet gelukt." ;;
        2)
            _PRO_TOKEN=""
            read -r -s -p "Token (wordt niet getoond): " _PRO_TOKEN || _PRO_TOKEN=""
            echo
            _pro_attach_with_token
            ;;
        *)
            echo "Gestopt."
            exit 0
            ;;
    esac
    pro_is_attached || die "Koppelen met Ubuntu Pro is niet gelukt."
}

mod_pro_validate() {
    pro_is_attached || {
        error "Dit systeem is niet aan Ubuntu Pro gekoppeld."
        return 1
    }
}
