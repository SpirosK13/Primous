# shellcheck shell=bash
# Testdubbels voor moduletests (issues #15 en #16): eenvoudige vervangers van de
# interfaces van #14 (config_get), #10 (backup_register, atomic_write,
# backup_restore) zolang die bibliotheken niet op deze branch staan. Alleen voor
# tests; wordt in een subproces geladen vóór de module (zie tests/module_helper.bash).
#
# Na de rebase op #10 en #14 vervangen de echte bibliotheken deze dubbels in de
# integratietests; de modulecontracten blijven gelijk.
#
# Omgeving: CONFIG_TSV (sleutel<TAB>waarde), BACKUP_DIR, MOCK_LOG.
# DOUBLE_NO_CONFIG=1 of DOUBLE_NO_BACKUP=1 laat de betreffende interface weg.

# DOUBLE_CORE_ROOT gezet: core_path zoals lib/core.sh van #7 (systeemroot als voorvoegsel).
if [[ -n "${DOUBLE_CORE_ROOT:-}" ]]; then
    core_path() { printf '%s%s\n' "$DOUBLE_CORE_ROOT" "$1"; }
fi

if [[ "${DOUBLE_NO_CONFIG:-0}" != 1 ]]; then
    config_get() {
        local key="$1" var="$2" k v
        while IFS=$'\t' read -r k v; do
            if [[ "$k" == "$key" ]]; then
                printf -v "$var" '%s' "$v"
                return 0
            fi
        done <"$CONFIG_TSV"
        printf 'config: FOUT: %s ontbreekt of is null\n' "$key" >&2
        return 2
    }
fi

if [[ "${DOUBLE_NO_BACKUP:-0}" != 1 ]]; then
    _double_registered() {
        local path="$1"
        [[ -f "$BACKUP_DIR/index" ]] && cut -f2 "$BACKUP_DIR/index" | grep -qxF -- "$path"
    }

    backup_register() {
        local module="$1" path n
        shift
        mkdir -p "$BACKUP_DIR/blobs"
        touch "$BACKUP_DIR/index"
        for path in "$@"; do
            printf 'backup_register %s %s\n' "$module" "$path" >>"$MOCK_LOG"
            [[ -f "$BACKUP_DIR/fail_register" ]] && return 1
            _double_registered "$path" && continue
            n="$(wc -l <"$BACKUP_DIR/index")"
            if [[ -L "$path" ]]; then
                printf '%s\t%s\tlink\t%s\n' "$module" "$path" "$(readlink -- "$path")" >>"$BACKUP_DIR/index"
            elif [[ -f "$path" ]]; then
                cp -p -- "$path" "$BACKUP_DIR/blobs/$n"
                printf '%s\t%s\tfile\t%s\n' "$module" "$path" "$n" >>"$BACKUP_DIR/index"
            elif [[ ! -e "$path" ]]; then
                printf '%s\t%s\tabsent\t-\n' "$module" "$path" >>"$BACKUP_DIR/index"
            else
                return 1
            fi
        done
    }

    atomic_write() {
        local path="$1" mode="$2" tmp
        shift 3
        printf 'atomic_write %s %s\n' "$path" "$mode" >>"$MOCK_LOG"
        if ! _double_registered "$path"; then
            printf 'atomic_write: FOUT: %s niet geregistreerd\n' "$path" >&2
            return 1
        fi
        if [[ -L "$path" ]]; then
            return 1
        fi
        tmp="$(dirname -- "$path")/.$(basename -- "$path").primous-tmp-$$"
        cat >"$tmp"
        chmod "$mode" "$tmp"
        if (($# > 0)) && ! "$@" "$tmp"; then
            rm -f -- "$tmp"
            return 1
        fi
        mv -f -- "$tmp" "$path"
    }

    backup_restore() {
        local module="$1" i m path kind ref tmp
        local -a lines=()
        [[ -f "$BACKUP_DIR/index" ]] || return 0
        mapfile -t lines <"$BACKUP_DIR/index"
        for ((i = ${#lines[@]} - 1; i >= 0; i--)); do
            IFS=$'\t' read -r m path kind ref <<<"${lines[i]}"
            [[ "$m" == "$module" ]] || continue
            if [[ "$kind" == file ]]; then
                cp -p -- "$BACKUP_DIR/blobs/$ref" "$path"
            elif [[ "$kind" == link ]]; then
                tmp="$path.primous-restore"
                ln -s -- "$ref" "$tmp"
                mv -f -T -- "$tmp" "$path"
            else
                rm -f -- "$path"
            fi
        done
    }
fi
