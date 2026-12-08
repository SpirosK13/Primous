# shellcheck shell=bash
# Testdubbel voor de herstelinterface van #10 (lib/backup.sh): backup_register en
# atomic_write volgens docs/INTERFACES.md. Alleen voor tests; bewaart kopieën in
# BACKUP_DIR en schrijft iedere aanroep naar BACKUP_LOG.

backup_register() {
    local module="$1" path
    shift
    for path in "$@"; do
        printf 'backup %s %s\n' "$module" "$path" >>"$BACKUP_LOG"
        if [[ -e "$path" ]]; then
            mkdir -p "$BACKUP_DIR$(dirname "$path")"
            cp -p -- "$path" "$BACKUP_DIR$path"
        fi
    done
}

# atomic_write PAD MODUS EIGENAAR [VALIDATIECOMMANDO...]: het validatiecommando
# krijgt het tijdelijke bestand als laatste argument (aanname (A), contract #10).
atomic_write() {
    local path="$1" mode="$2"
    shift 3
    local tmp
    tmp="$(mktemp "$(dirname "$path")/.primous-tmp.XXXXXX")"
    cat >"$tmp"
    if (($# > 0)) && ! "$@" "$tmp"; then
        rm -f -- "$tmp"
        printf 'validate-failed %s\n' "$path" >>"$BACKUP_LOG"
        return 1
    fi
    chmod "$mode" "$tmp"
    mv -f -- "$tmp" "$path"
    printf 'write %s\n' "$path" >>"$BACKUP_LOG"
}
