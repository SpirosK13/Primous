# shellcheck shell=bash
# Bootstrapconfiguratie (issue #14, besluit B9): dunne bash-laag rond
# lib/py/config.py. Bij `source` geen bijwerkingen.
#
# Configuratie is data, nooit code: waarden worden NUL-afgesloten ingelezen
# (mapfile -d ''), nooit via eval, source of ongecontroleerde interpolatie.
# Vereist PRIMOUS_ROOT (runtimecontext van #7).
#
# Functies:
#   config_get SLEUTEL VARNAAM        één waarde in variabele VARNAAM
#   config_get_array SLEUTEL VARNAAM  lijstwaarde in array VARNAAM
#   config_summary [ARG...]           overzicht als tekst (geen secrets) op stdout
#   config_save                       integratie pending (#10): weigert fail closed
#
# Exitcodes: 0 gelukt, 2 ongeldige configuratie of ongeldig gebruik,
# 1 kritiek (bijv. opslaan nog niet geïntegreerd).

config__py() {
    if [[ -z "${PRIMOUS_ROOT:-}" ]]; then
        printf 'config: FOUT: PRIMOUS_ROOT is niet gezet\n' >&2
        return 2
    fi
    python3 -I "$PRIMOUS_ROOT/lib/py/config.py" "$@"
}

config__check_name() {
    if [[ ! "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || [[ "$1" == config__* ]]; then
        printf 'config: FOUT: ongeldige variabelenaam\n' >&2
        return 2
    fi
}

# config__read SOORT SLEUTEL: vult config__values; geeft de exitcode van config.py.
config__read() {
    local mode="$1" key="$2" rc=0
    local -a args=(get)
    [[ "$mode" == array ]] && args+=(--array)
    config__values=()
    mapfile -d '' -t config__values < <(config__py "${args[@]}" -- "$key")
    wait "$!" || rc=$?
    if ((rc != 0)); then
        config__values=()
        return "$rc"
    fi
}

config_get() {
    if (($# != 2)); then
        printf 'config: FOUT: gebruik: config_get SLEUTEL VARNAAM\n' >&2
        return 2
    fi
    config__check_name "$2" || return
    local -a config__values
    config__read scalar "$1" || return
    if ((${#config__values[@]} != 1)); then
        printf 'config: FOUT: precies één waarde verwacht voor %s\n' "$1" >&2
        return 2
    fi
    printf -v "$2" '%s' "${config__values[0]}"
}

config_get_array() {
    if (($# != 2)); then
        printf 'config: FOUT: gebruik: config_get_array SLEUTEL VARNAAM\n' >&2
        return 2
    fi
    config__check_name "$2" || return
    local -a config__values
    config__read array "$1" || return
    # Kopie naar de array van de aanroeper zonder eval (namereference).
    local -n config__target="$2"
    # shellcheck disable=SC2034  # namereference naar de array van de aanroeper
    config__target=("${config__values[@]}")
}

# Overzicht van de gewenste configuratie (lokaal of, met --stdin, een
# voorgestelde configuratie). Bevat per definitie geen secrets: secretvelden
# worden door config.py altijd geweigerd.
config_summary() {
    config__py summary "$@"
}

# Opslaan van /etc/primous/bootstrap.json.
#
# INTEGRATIE PENDING (#10): opslaan gebeurt uitsluitend via de herstelinterface
# van #10 (backup_register + atomic_write uit lib/backup.sh). Zolang die
# integratie niet in deze functie is uitgevoerd, weigert config_save fail closed
# en meldt not_implemented; de voorgestelde configuratie (stdin) wordt wel eerst
# gevalideerd, zodat een ongeldige invoer altijd als ongeldig (exitcode 2) wordt
# gemeld. Er is bewust geen eigen kopie van het back-upmechanisme.
config_save() {
    config__py validate --stdin >/dev/null || return
    printf 'config: FOUT: not_implemented: opslaan van de lokale configuratie vereist de herstelinterface van #10 (atomic_write); niets opgeslagen\n' >&2
    return 1
}
