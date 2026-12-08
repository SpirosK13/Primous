#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031,SC2034
# SC2016: letterlijke $(...) zijn hier bedoeld als data; SC2030/SC2031: status en output
# van bats-run; SC2034: MODULE_ENV en RUN_OPTS worden door module_helper.bash gelezen.
# Tests voor modules/locale.sh en lib/py/regional.py (issue #15).
#
# Alles draait in een zandbak (tests/module_helper.bash): systeembestanden staan onder
# een testdoelmap, systeemcommando's zijn nep-commando's en de interfaces van #10, #11
# en #14 zijn testdubbels. Er wordt niets op de host gewijzigd.

bats_require_minimum_version 1.5.0
load module_helper

setup() {
    setup_module_sandbox locale regional.py

    # Doelsysteem zoals een verse Ubuntu-installatie met Engelse (VS) instellingen.
    mkdir -p "$TR/etc/default" "$TR/usr/share/i18n" "$TR/usr/share/zoneinfo/Europe" \
        "$TR/usr/share/zoneinfo/Etc" "$TR/usr/share/X11/xkb/rules" \
        "$TR/var/lib/locales/supported.d" "$TR/usr/lib/locale" "$TR/home/gebruiker/.config"
    printf 'en_US.UTF-8 UTF-8\nen_US ISO-8859-1\nnl_NL.UTF-8 UTF-8\nde_DE.UTF-8 UTF-8\n' \
        >"$TR/usr/share/i18n/SUPPORTED"
    local zone
    for zone in Europe/Amsterdam Europe/Berlin Etc/UTC; do
        printf 'TZif2-testzone\n' >"$TR/usr/share/zoneinfo/$zone"
    done
    printf 'geen tzif\n' >"$TR/usr/share/zoneinfo/Europe/Nep"
    cat >"$TR/usr/share/X11/xkb/rules/evdev.lst" <<'EOF'
! model
  pc104           Generic 104-key PC
  pc105           Generic 105-key PC

! layout
  us              English (US)
  de              German

! variant
  intl            us: English (US, intl., with dead keys)
  nodeadkeys      de: German (no dead keys)

! option
  compose:ralt    Right Alt
EOF
    printf 'LANG=en_US.UTF-8\nLANGUAGE=en_US:en\n' >"$TR/etc/default/locale"
    cat >"$TR/etc/default/keyboard" <<'EOF'
# KEYBOARD CONFIGURATION FILE
XKBMODEL="pc105"
XKBLAYOUT="us"
XKBVARIANT=""
XKBOPTIONS="compose:ralt"
BACKSPACE="guess"
EOF
    ln -s /usr/share/zoneinfo/Etc/UTC "$TR/etc/localtime"
    printf 'Etc/UTC\n' >"$TR/etc/timezone"
    printf '0.0 0 0.0\n0\nLOCAL\n' >"$TR/etc/adjtime"
    printf 'PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin"\n' >"$TR/etc/environment"
    printf 'LANG=nl_NL.UTF-8\n' >"$TR/home/gebruiker/.config/locale.conf"
    printf 'C\nC.utf8\nPOSIX\nen_US.utf8\n' >"$MOCK_STATE/locales"

    # Centrale standaardwaarden (zoals policy/defaults.json van #14).
    set_config locale.system en_US.UTF-8
    set_config locale.regional nl_NL.UTF-8
    set_config locale.timezone Europe/Amsterdam
    set_config locale.keyboard.layout us
    set_config locale.keyboard.variant intl
    set_config locale.keyboard.model pc105
    set_config locale.rtc_utc true
}

teardown() {
    teardown_module_sandbox
}

with_luks() {
    printf 'dm_crypt-0 UUID=1234 none luks,discard\n' >"$TR/etc/crypttab"
}

# --- contract -----------------------------------------------------------------

@test "contract: alle verplichte functies bestaan; source heeft geen uitvoer" {
    run_module true
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    run_module declare -F mod_locale_describe mod_locale_requires mod_locale_preflight \
        mod_locale_plan mod_locale_apply mod_locale_validate
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 6 ]
    run_module mod_locale_describe
    [ "$status" -eq 0 ]
    [[ "$output" == *"#15"* ]]
    run_module mod_locale_requires
    [ "$output" = "cis_baseline" ]
}

@test "beheerde paden: alle configuraties die de module kan wijzigen" {
    run_module mod_locale_managed_paths
    [ "$status" -eq 0 ]
    for p in /etc/default/locale /etc/environment /etc/default/keyboard /etc/localtime \
        /etc/timezone /etc/adjtime /etc/locale.gen /var/lib/locales/supported.d/local \
        /usr/lib/locale/locale-archive; do
        grep -qxF -- "$p" <<<"$output"
    done
}

# --- preflight en plan --------------------------------------------------------

@test "preflight en plan: standaardwaarden geven een volledig wijzigingsoverzicht zonder wijzigingen" {
    before="$(tree_state)"
    run_module mod_locale_preflight
    [ "$status" -eq 0 ]
    run_module mod_locale_plan
    [ "$status" -eq 0 ]
    [[ "$output" == *"locales genereren"* ]]
    [[ "$output" == *"/etc/default/locale"* ]]
    [[ "$output" == *"/etc/adjtime"* ]]
    [[ "$output" == *"tijdzone"* ]]
    [[ "$output" == *"/etc/default/keyboard"* ]]
    [ "$(tree_state)" = "$before" ]
    mod_not_called "locale-gen"
    mod_not_called "atomic_write"
}

# --- apply: standaardwaarden ------------------------------------------------

@test "apply: standaardwaarden worden toegepast met back-up vóór iedere wijziging" {
    run_module mod_locale_apply
    echo "$output"
    [ "$status" -eq 0 ]

    # Locales: alleen de ontbrekende locale gegenereerd.
    mod_called "locale-gen nl_NL.UTF-8"
    mod_not_called "locale-gen en_US.UTF-8"

    # /etc/default/locale: exacte inhoud, geen LC_ALL, geen LANGUAGE.
    run grep -v '^#' "$TR/etc/default/locale"
    [ "$output" = "LANG=en_US.UTF-8
LC_MESSAGES=en_US.UTF-8
LC_TIME=nl_NL.UTF-8
LC_NUMERIC=nl_NL.UTF-8
LC_MONETARY=nl_NL.UTF-8
LC_PAPER=nl_NL.UTF-8
LC_MEASUREMENT=nl_NL.UTF-8
LC_ADDRESS=nl_NL.UTF-8
LC_TELEPHONE=nl_NL.UTF-8
LC_IDENTIFICATION=nl_NL.UTF-8
LC_NAME=nl_NL.UTF-8" ]

    # Tijdzone via symlink, /etc/timezone bijgewerkt.
    [ "$(readlink "$TR/etc/localtime")" = "/usr/share/zoneinfo/Europe/Amsterdam" ]
    [ "$(cat "$TR/etc/timezone")" = "Europe/Amsterdam" ]

    # RTC-modus UTC; regels 1 en 2 ongewijzigd.
    [ "$(cat "$TR/etc/adjtime")" = "0.0 0 0.0
0
UTC" ]

    # Toetsenbord: us/intl/pc105, bestaande XKBOPTIONS en BACKSPACE behouden.
    grep -qxF 'XKBLAYOUT="us"' "$TR/etc/default/keyboard"
    grep -qxF 'XKBVARIANT="intl"' "$TR/etc/default/keyboard"
    grep -qxF 'XKBMODEL="pc105"' "$TR/etc/default/keyboard"
    grep -qxF 'XKBOPTIONS="compose:ralt"' "$TR/etc/default/keyboard"
    grep -qxF 'BACKSPACE="guess"' "$TR/etc/default/keyboard"

    # Back-up vóór iedere schrijfactie.
    local f
    for f in etc/default/locale etc/adjtime etc/default/keyboard etc/timezone; do
        reg="$(grep -nF "backup_register locale $TR/$f" "$MOCK_LOG" | head -1 | cut -d: -f1)"
        wr="$(grep -nF "atomic_write $TR/$f " "$MOCK_LOG" | head -1 | cut -d: -f1)"
        [[ -n "$reg" && -n "$wr" && "$reg" -lt "$wr" ]]
    done
    mod_called "backup_register locale $TR/etc/localtime"
    reg_gen="$(grep -nF "backup_register locale $TR/usr/lib/locale/locale-archive" "$MOCK_LOG" | cut -d: -f1)"
    gen="$(grep -nF "locale-gen" "$MOCK_LOG" | cut -d: -f1)"
    [ "$reg_gen" -lt "$gen" ]

    # Nooit de RTC beschrijven of timedatectl/hwclock gebruiken (B5, #18).
    mod_not_called "hwclock"
    mod_not_called "timedatectl"
}

@test "apply: RTC naar UTC vóór de tijdzonewijziging" {
    run_module mod_locale_apply
    [ "$status" -eq 0 ]
    adj="$(grep -nF "atomic_write $TR/etc/adjtime" "$MOCK_LOG" | cut -d: -f1)"
    tz="$(grep -nF "backup_register locale $TR/etc/localtime" "$MOCK_LOG" | cut -d: -f1)"
    [ "$adj" -lt "$tz" ]
}

@test "validate en drift: na apply alle controles geslaagd, geen drift, sectie geregistreerd" {
    run_module mod_locale_apply
    [ "$status" -eq 0 ]
    run_module mod_locale_validate
    echo "$output"
    [ "$status" -eq 0 ]
    for id in locales_generated default_locale no_permanent_lc_all timezone rtc_utc keyboard luks_keyboard_safe; do
        report_has "$id" --ok
    done
    grep -q '"section"' "$REPORT_LOG"
    run_module mod_locale_drift
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "idempotent: een tweede apply wijzigt niets" {
    run_module mod_locale_apply
    [ "$status" -eq 0 ]
    : >"$MOCK_LOG"
    before="$(tree_state)"
    run_module mod_locale_apply
    [ "$status" -eq 0 ]
    [ "$(tree_state)" = "$before" ]
    mod_not_called "atomic_write"
    mod_not_called "locale-gen"
    mod_not_called "backup_register"
}

@test "drift: afwijking wordt gemeld en door een nieuwe apply hersteld" {
    run_module mod_locale_apply
    [ "$status" -eq 0 ]
    printf 'LANG=de_DE.UTF-8\nLC_ALL=de_DE.UTF-8\n' >"$TR/etc/default/locale"
    ln -sfn /usr/share/zoneinfo/Europe/Berlin "$TR/etc/localtime"
    run_module mod_locale_drift
    [ "$status" -eq 1 ]
    [[ "$output" == *$'drift\tdefault_locale'* ]]
    [[ "$output" == *$'drift\tno_permanent_lc_all'* ]]
    [[ "$output" == *$'drift\ttimezone'* ]]
    run_module mod_locale_apply
    [ "$status" -eq 0 ]
    run_module mod_locale_drift
    [ "$status" -eq 0 ]
}

# --- lokale overrides -------------------------------------------------------

@test "override: andere regionale locale, tijdzone en indeling worden gerespecteerd" {
    set_config locale.regional de_DE.UTF-8
    set_config locale.timezone Europe/Berlin
    set_config locale.keyboard.layout de
    set_config locale.keyboard.variant nodeadkeys
    run_module mod_locale_apply
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qxF 'LC_TIME=de_DE.UTF-8' "$TR/etc/default/locale"
    grep -qxF 'LANG=en_US.UTF-8' "$TR/etc/default/locale"
    [ "$(readlink "$TR/etc/localtime")" = "/usr/share/zoneinfo/Europe/Berlin" ]
    grep -qxF 'XKBLAYOUT="de"' "$TR/etc/default/keyboard"
    grep -qxF 'XKBVARIANT="nodeadkeys"' "$TR/etc/default/keyboard"
    mod_called "locale-gen de_DE.UTF-8"
}

@test "override: lege variant (alleen indeling) is toegestaan" {
    set_config locale.keyboard.variant ""
    run_module mod_locale_apply
    [ "$status" -eq 0 ]
    grep -qxF 'XKBVARIANT=""' "$TR/etc/default/keyboard"
}

# --- negatieve tests: ongeldige gewenste waarden ----------------------------

refused_without_changes() {
    before="$(tree_state)"
    run_module mod_locale_preflight
    echo "$output"
    [ "$status" -ne 0 ]
    run_module mod_locale_apply
    [ "$status" -ne 0 ]
    [ "$(tree_state)" = "$before" ]
    mod_not_called "locale-gen"
    mod_not_called "atomic_write"
}

@test "negatief: locale zonder UTF-8 wordt geweigerd" {
    set_config locale.regional nl_NL
    refused_without_changes
}

@test "negatief: niet-ondersteunde locale wordt geweigerd" {
    set_config locale.system xx_XX.UTF-8
    refused_without_changes
}

@test "negatief: onbekende tijdzone, padtraversal en ongeldig zoneinfo-bestand" {
    set_config locale.timezone Europe/Atlantis
    refused_without_changes
    set_config locale.timezone ../../etc/shadow
    refused_without_changes
    set_config locale.timezone Europe/Nep
    refused_without_changes
}

@test "negatief: onbekende indeling, variant of model" {
    set_config locale.keyboard.variant bestaatniet
    refused_without_changes
    set_config locale.keyboard.variant intl
    set_config locale.keyboard.model 'pc105;reboot'
    refused_without_changes
}

@test "negatief: RTC in UTC is verplicht (rtc_utc false geweigerd)" {
    set_config locale.rtc_utc false
    refused_without_changes
    [[ "$output" == *"rtc_utc moet true zijn"* ]]
}

@test "negatief: shell-syntaxis in /etc/default/keyboard wordt nooit uitgevoerd of overgenomen" {
    printf 'XKBMODEL="pc105"\nXKBLAYOUT="us"\nXKBOPTIONS="$(touch /tmp/PWNED)"\n' >"$TR/etc/default/keyboard"
    run_module mod_locale_apply
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e /tmp/PWNED ]
    grep -qF 'touch /tmp/PWNED' "$TR/etc/default/keyboard"
    mod_not_called "atomic_write $TR/etc/default/keyboard"
}

@test "negatief: ongeldig /etc/adjtime wordt niet overschreven" {
    printf 'onzin\n' >"$TR/etc/adjtime"
    run_module mod_locale_preflight
    [ "$status" -ne 0 ]
    run_module mod_locale_apply
    [ "$status" -ne 0 ]
    [ "$(cat "$TR/etc/adjtime")" = "onzin" ]
}

# --- LC_ALL, RTC en persoonlijke instellingen -------------------------------

@test "LC_ALL: permanente LC_ALL in /etc/environment verwijderd, overige regels letterlijk behouden" {
    printf 'PATH="/usr/bin"\nLC_ALL=nl_NL.UTF-8\nJAVA_HOME=$HOME/jdk\n' >"$TR/etc/environment"
    run_module mod_locale_apply
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$TR/etc/environment")" = 'PATH="/usr/bin"
JAVA_HOME=$HOME/jdk' ]
}

@test "LC_ALL: in /etc/locale.conf gemeld als kritiek, bestand niet gewijzigd" {
    printf 'LC_ALL=C\n' >"$TR/etc/locale.conf"
    run_module mod_locale_apply
    [ "$status" -ne 0 ]
    run_module mod_locale_validate
    [ "$status" -eq 1 ]
    report_has no_permanent_lc_all --fail
    [ "$(cat "$TR/etc/locale.conf")" = "LC_ALL=C" ]
}

@test "RTC: zonder /etc/adjtime staat de RTC al in UTC; niets geschreven" {
    rm "$TR/etc/adjtime"
    run_module mod_locale_apply
    [ "$status" -eq 0 ]
    [ ! -e "$TR/etc/adjtime" ]
    mod_not_called "atomic_write $TR/etc/adjtime"
}

@test "persoonlijke instellingen in thuismappen worden nooit aangeraakt" {
    run_module mod_locale_apply
    [ "$status" -eq 0 ]
    [ "$(cat "$TR/home/gebruiker/.config/locale.conf")" = "LANG=nl_NL.UTF-8" ]
    mod_not_called "$TR/home"
}

# --- LUKS-buitensluiting ----------------------------------------------------

@test "LUKS: toetsenbordwijziging geblokkeerd (not_implemented), overige instellingen toegepast" {
    with_luks
    run_module mod_locale_plan
    [[ "$output" == *"NIET gewijzigd"* ]]
    run_module mod_locale_apply
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"not_implemented"* ]]
    grep -qxF 'XKBVARIANT=""' "$TR/etc/default/keyboard"
    mod_not_called "atomic_write $TR/etc/default/keyboard"
    grep -qxF 'LC_TIME=nl_NL.UTF-8' "$TR/etc/default/locale"
    run_module mod_locale_validate
    [ "$status" -eq 1 ]
    report_has luks_keyboard_safe --fail
}

@test "LUKS: indeling al zoals gewenst is veilig en slaagt" {
    with_luks
    sed -i 's/^XKBVARIANT=""/XKBVARIANT="intl"/' "$TR/etc/default/keyboard"
    run_module mod_locale_apply
    [ "$status" -eq 0 ]
    run_module mod_locale_validate
    [ "$status" -eq 0 ]
    report_has luks_keyboard_safe --ok
}

@test "LUKS: onleesbaar /etc/crypttab telt als LUKS aanwezig (fail closed)" {
    mkdir "$TR/etc/crypttab"
    run_module mod_locale_apply
    [ "$status" -eq 1 ]
    mod_not_called "atomic_write $TR/etc/default/keyboard"
}

# --- herstel ----------------------------------------------------------------

@test "herstel: backup_restore zet alle beheerde bestanden terug naar de uitgangssituatie" {
    before="$(tree_state)"
    run_module mod_locale_apply
    [ "$status" -eq 0 ]
    [ "$(tree_state)" != "$before" ]
    run_module backup_restore locale
    [ "$status" -eq 0 ]
    [ "$(tree_state)" = "$before" ]
}

@test "herstel: mislukte locale-gen stopt kritiek; herstel geeft de uitgangssituatie" {
    before="$(tree_state)"
    touch "$MOCK_STATE/locale_gen_fail"
    run_module mod_locale_apply
    [ "$status" -ne 0 ]
    mod_not_called "atomic_write"
    run_module backup_restore locale
    [ "$(tree_state)" = "$before" ]
}

@test "herstel: mislukte back-upregistratie voorkomt iedere wijziging" {
    before="$(tree_state)"
    touch "$BACKUP_DIR/fail_register"
    run_module mod_locale_apply
    [ "$status" -ne 0 ]
    [ "$(tree_state)" = "$before" ]
}

# --- ontbrekende integraties (fail closed) ----------------------------------

@test "integratie: zonder herstelinterface (#10) not_implemented en geen wijzigingen" {
    before="$(tree_state)"
    MODULE_ENV=(DOUBLE_NO_BACKUP=1)
    run_module mod_locale_apply
    [ "$status" -eq 1 ]
    [[ "$output" == *"not_implemented"* ]]
    [ "$(tree_state)" = "$before" ]
}

@test "integratie: zonder configuratie-interface (#14) faalt preflight met not_implemented" {
    MODULE_ENV=(DOUBLE_NO_CONFIG=1)
    run_module mod_locale_preflight
    [ "$status" -ne 0 ]
    [[ "$output" == *"not_implemented"* ]]
}

@test "integratie: zonder rapportinterface (#11) faalt validate met not_implemented" {
    rm "$INST/lib/py/report.py"
    run_module mod_locale_validate
    [ "$status" -ne 0 ]
    [[ "$output" == *"not_implemented"* ]]
}

@test "integratie: ontbrekende configuratiewaarde stopt preflight" {
    grep -v '^locale.timezone' "$CONFIG_TSV" >"$CONFIG_TSV.n"
    mv "$CONFIG_TSV.n" "$CONFIG_TSV"
    run_module mod_locale_preflight
    [ "$status" -ne 0 ]
}

@test "testhaak: PRIMOUS_TEST_ROOT wordt bij uitvoering als root geweigerd" {
    if ((EUID != 0)); then
        skip "alleen als root te testen"
    fi
    sandbox_ready
    run /usr/bin/env -i PATH="$BIN" PRIMOUS_ROOT="$INST" PRIMOUS_TEST_ROOT="$TR" \
        CONFIG_TSV="$CONFIG_TSV" MOCK_LOG="$MOCK_LOG" MOCK_STATE="$MOCK_STATE" \
        "$BIN/bash" -c 'set -euo pipefail; source "$1"; source "$2"; mod_locale_preflight' _ \
        "$INST/tests/module_doubles.bash" "$INST/modules/locale.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *"PRIMOUS_TEST_ROOT"* ]]
}

@test "orchestrator: core_path (#7) bepaalt de doelmap, niet PRIMOUS_TEST_ROOT" {
    MODULE_ENV=(PRIMOUS_TEST_ROOT=/bestaat/niet DOUBLE_CORE_ROOT="$TR")
    run_module mod_locale_apply
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qxF 'LC_TIME=nl_NL.UTF-8' "$TR/etc/default/locale"
}

# --- locale-onafhankelijkheid -----------------------------------------------

@test "technische uitvoer is locale- en tijdzone-onafhankelijk" {
    # Alleen stdout vergelijken: bash zelf waarschuwt op stderr voor niet-geïnstalleerde
    # locales; dat is geen uitvoer van de module.
    RUN_OPTS=(--separate-stderr)
    run_module mod_locale_plan
    plan_c="$output"
    run_module mod_locale_drift
    drift_c="$output"
    MODULE_ENV=(LANG=nl_NL.UTF-8 LC_ALL=tr_TR.UTF-8 LC_NUMERIC=de_DE.UTF-8 TZ=Asia/Tokyo LANGUAGE=nl)
    run_module mod_locale_plan
    [ "$output" = "$plan_c" ]
    run_module mod_locale_drift
    [ "$output" = "$drift_c" ]
}

@test "regional.py verify: kandidaat met LC_ALL of afwijkende waarden wordt geweigerd" {
    args=(--root "$TR" --system en_US.UTF-8 --regional nl_NL.UTF-8 --timezone Europe/Amsterdam
        --layout us --variant intl --model pc105)
    printf 'LANG=en_US.UTF-8\nLC_ALL=C\n' >"$SB/kandidaat"
    run python3 -I "$REPO/lib/py/regional.py" verify --what locale "${args[@]}" "$SB/kandidaat"
    [ "$status" -eq 1 ]
    printf '0.0 0 0.0\n0\nLOCAL\n' >"$SB/kandidaat"
    run python3 -I "$REPO/lib/py/regional.py" verify --what adjtime "${args[@]}" "$SB/kandidaat"
    [ "$status" -eq 1 ]
    run python3 -I "$REPO/lib/py/regional.py" render --what locale "${args[@]}"
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" >"$SB/kandidaat"
    run python3 -I "$REPO/lib/py/regional.py" verify --what locale "${args[@]}" "$SB/kandidaat"
    [ "$status" -eq 0 ]
}
