#!/usr/bin/env bats
# Unittests voor configuratieback-ups, atomair schrijven en herstel (issue #10):
# lib/backup.sh en lib/py/backup.py. Alle paden liggen in $BATS_TEST_TMPDIR; de
# back-upopslag wordt uitsluitend via PRIMOUS_TEST_ROOT omgeleid. nft, systemd-run
# en systemctl zijn nep-commando's uit tests/mocks (behalve de test met echte nft
# in een eigen netwerk-namespace, die wordt overgeslagen als dat niet kan).

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    export PRIMOUS_TEST_ROOT="$BATS_TEST_TMPDIR/root"
    export PRIMOUS_RUN_ID="20261208T080000Z-0123abcd"
    export MOCK_LOG="$BATS_TEST_TMPDIR/calls.log"
    export MOCK_STATE="$BATS_TEST_TMPDIR/state"
    mkdir -p "$MOCK_STATE"
    : >"$MOCK_LOG"
    PATH="$ROOT/tests/mocks:$PATH"
    ETC="$BATS_TEST_TMPDIR/etc"
    mkdir -m 0755 "$ETC"
    BACKUPS="$PRIMOUS_TEST_ROOT/var/lib/primous/backups"
    RUN_DIR="$BACKUPS/$PRIMOUS_RUN_ID"
    CLI=(python3 -I "$ROOT/lib/py/backup.py")
    ME="$(id -un):$(id -gn)"
    # shellcheck source=/dev/null # lib/backup.sh wordt apart gecontroleerd
    source "$ROOT/lib/backup.sh"
    printf 'table inet filter {\n}\n' >"$MOCK_STATE/ruleset"
}

mode_of() { stat -c '%a' "$1"; }
mtime_of() { stat -c '%Y' "$1"; }
no_tmp_left() {
    if compgen -G "$1/.*.primous-tmp-*" >/dev/null; then
        echo "tijdelijk bestand achtergebleven in $1" >&2
        return 1
    fi
}

# Generieke testmodule: registreert, schrijft twee configuraties, laadt en
# verifieert. FAULT bepaalt de geïnjecteerde fout: install, validate, load, verify.
generic_apply() {
    local fault="${1:-}"
    backup_register generic "$ETC/generic.conf" "$ETC/generic.d.conf" || return 1
    printf 'nieuw=1\n' | atomic_write "$ETC/generic.conf" 0640 "$ME" || return 1
    if [[ "$fault" == validate ]]; then
        printf 'kapot\n' | atomic_write "$ETC/generic.d.conf" 0644 "$ME" grep -q '^ok' || return 1
    elif [[ "$fault" == install ]]; then
        printf 'ok\n' | atomic_write "$ETC/generic.d.conf" 0644 "$ME" false || return 1
    else
        printf 'ok\n' | atomic_write "$ETC/generic.d.conf" 0644 "$ME" || return 1
    fi
    [[ "$fault" != load ]] || return 1
    [[ "$fault" != verify ]] || return 1
}

setup_generic_originals() {
    printf 'oud=1\n' >"$ETC/generic.conf"
    chmod 0604 "$ETC/generic.conf"
    touch -d '2020-01-02 03:04:05' "$ETC/generic.conf"
    ORIG_MTIME="$(mtime_of "$ETC/generic.conf")"
}

assert_generic_restored() {
    [ "$(cat "$ETC/generic.conf")" = "oud=1" ]
    [ "$(mode_of "$ETC/generic.conf")" = "604" ]
    [ "$(mtime_of "$ETC/generic.conf")" = "$ORIG_MTIME" ]
    [ ! -e "$ETC/generic.d.conf" ]
    no_tmp_left "$ETC"
}

# --- registreren en opslag -------------------------------------------------------

@test "registreren: inhoud en metadata bewaard; opslag 0700, bestanden 0600" {
    printf 'oud\n' >"$ETC/a.conf"
    chmod 0640 "$ETC/a.conf"
    run backup_register mod "$ETC/a.conf"
    [ "$status" -eq 0 ]
    [[ "$output" == *"INFO [backup] back-up (bestand, original) voor mod: $ETC/a.conf"* ]]
    for d in "$PRIMOUS_TEST_ROOT/var/lib/primous" "$BACKUPS" "$RUN_DIR" "$RUN_DIR/blobs"; do
        [ "$(mode_of "$d")" = "700" ]
    done
    while IFS= read -r f; do
        [ "$(mode_of "$f")" = "600" ] || {
            echo "niet 0600: $f"
            return 1
        }
    done < <(find "$BACKUPS" -type f)
    [ "$(cat "$RUN_DIR/blobs/000001")" = "oud" ]
    python3 -I - "$RUN_DIR/manifest.json" "$ETC/a.conf" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
e = m["entries"][0]
assert m["schema_version"] == 1 and m["run_id"] == "20261208T080000Z-0123abcd"
assert e["path"] == sys.argv[2] and e["state"] == "file" and e["mode"] == "0640"
assert e["point"] == "original" and e["module"] == "mod" and e["size"] == 4
PY
}

@test "registreren: herhaald idempotent; eerste toestand blijft, andere module krijgt tussentijds herstelpunt" {
    printf 'v1\n' >"$ETC/a.conf"
    backup_register mod "$ETC/a.conf"
    printf 'v2\n' >"$ETC/a.conf"
    run backup_register mod "$ETC/a.conf"
    [ "$status" -eq 0 ]
    [[ "$output" == *"eerste toestand blijft bewaard"* ]]
    run backup_register ander "$ETC/a.conf"
    [[ "$output" == *"(bestand, intermediate) voor ander"* ]]
    printf 'v3\n' >"$ETC/a.conf"
    run backup_restore ander
    [ "$status" -eq 0 ]
    [ "$(cat "$ETC/a.conf")" = "v2" ]
    run backup_restore_all
    [ "$status" -eq 0 ]
    [ "$(cat "$ETC/a.conf")" = "v1" ]
    [[ "$output" == *"WARN [backup] hersteld: $ETC/a.conf (mod, original); teruggezet naar de oorspronkelijke toestand"*"mogelijk minder strikt"* ]]
}

@test "registreren: zonder run-ID, ongeldige module, relatief pad, map of '..' geweigerd" {
    mkdir "$ETC/map"
    run env -u PRIMOUS_RUN_ID bash -c "source '$ROOT/lib/backup.sh'; backup_register mod '$ETC/a.conf'"
    [ "$status" -ne 0 ]
    [[ "$output" == *"run-ID"* ]]
    run backup_register 'Mod!' "$ETC/a.conf"
    [ "$status" -ne 0 ]
    run backup_register mod etc/a.conf
    [ "$status" -ne 0 ]
    run backup_register mod "$ETC/../etc/a.conf"
    [ "$status" -ne 0 ]
    run backup_register mod "$ETC/map"
    [ "$status" -ne 0 ]
    [[ "$output" == *"alleen gewone bestanden en symlinks"* ]]
}

@test "registreren: onveilige rechten of symlink in de opslag worden geweigerd" {
    printf 'x\n' >"$ETC/a.conf"
    backup_register mod "$ETC/a.conf"
    chmod 0755 "$BACKUPS"
    run backup_register mod2 "$ETC/a.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"onveilige rechten"* ]]
    chmod 0700 "$BACKUPS"
    mv "$RUN_DIR" "$BATS_TEST_TMPDIR/elders"
    ln -s "$BATS_TEST_TMPDIR/elders" "$RUN_DIR"
    run backup_restore mod
    [ "$status" -ne 0 ]
    [[ "$output" == *"symlink"* ]]
}

# --- atomair schrijven -------------------------------------------------------------

@test "atomic_write: schrijft met modus en eigenaar; weigert zonder registratie" {
    run bash -c "source '$ROOT/lib/backup.sh'; printf 'x\n' | atomic_write '$ETC/nieuw.conf' 0644 '$ME'"
    [ "$status" -ne 0 ]
    [[ "$output" == *"roep eerst backup_register aan"* ]]
    [ ! -e "$ETC/nieuw.conf" ]
    backup_register mod "$ETC/nieuw.conf"
    printf 'inhoud\n' | atomic_write "$ETC/nieuw.conf" 0640 "$ME"
    [ "$(cat "$ETC/nieuw.conf")" = "inhoud" ]
    [ "$(mode_of "$ETC/nieuw.conf")" = "640" ]
    [ "$(stat -c '%u:%g' "$ETC/nieuw.conf")" = "$(id -u):$(id -g)" ]
    no_tmp_left "$ETC"
}

@test "atomic_write: validatiecommando krijgt het tijdelijke bestand met de juiste modus" {
    backup_register mod "$ETC/a.conf"
    check() { [[ "$(stat -c '%a' "$1")" == 640 && "$(cat "$1")" == goed && "$(dirname "$1")" == "$ETC" ]]; }
    printf 'goed' | atomic_write "$ETC/a.conf" 0640 "$ME" check
    [ "$(cat "$ETC/a.conf")" = "goed" ]
}

@test "atomic_write: mislukte validatie laat het doel intact en geen tijdelijk bestand achter" {
    printf 'oud\n' >"$ETC/a.conf"
    backup_register mod "$ETC/a.conf"
    run bash -c "source '$ROOT/lib/backup.sh'; printf 'fout\n' | atomic_write '$ETC/a.conf' 0644 '$ME' grep -q goed"
    [ "$status" -eq 1 ]
    [[ "$output" == *"validatie van de nieuwe inhoud"*"niets gewijzigd"* ]]
    [ "$(cat "$ETC/a.conf")" = "oud" ]
    no_tmp_left "$ETC"
}

@test "atomic_write: ongeldige modus of eigenaar geweigerd" {
    backup_register mod "$ETC/a.conf"
    run bash -c "source '$ROOT/lib/backup.sh'; printf 'x' | atomic_write '$ETC/a.conf' 4755 '$ME'"
    [ "$status" -ne 0 ]
    run bash -c "source '$ROOT/lib/backup.sh'; printf 'x' | atomic_write '$ETC/a.conf' 0644 'geen-gebruiker-xyz:root'"
    [ "$status" -ne 0 ]
    run bash -c "source '$ROOT/lib/backup.sh'; printf 'x' | atomic_write '$ETC/a.conf' 0644 'root;id:root'"
    [ "$status" -ne 0 ]
    [ ! -e "$ETC/a.conf" ]
    no_tmp_left "$ETC"
}

@test "symlinkaanval: atomic_write schrijft nooit via een symlink" {
    printf 'geheim\n' >"$BATS_TEST_TMPDIR/slachtoffer"
    ln -s "$BATS_TEST_TMPDIR/slachtoffer" "$ETC/a.conf"
    backup_register mod "$ETC/a.conf"
    run bash -c "source '$ROOT/lib/backup.sh'; printf 'aanval\n' | atomic_write '$ETC/a.conf' 0644 '$ME'"
    [ "$status" -ne 0 ]
    [[ "$output" == *"symlink"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/slachtoffer")" = "geheim" ]
    [ -L "$ETC/a.conf" ]
    no_tmp_left "$ETC"
}

@test "symlinkaanval: symlink die tijdens de validatie wordt geplaatst, wordt geweigerd" {
    printf 'geheim\n' >"$BATS_TEST_TMPDIR/slachtoffer"
    backup_register mod "$ETC/a.conf"
    swap() { ln -s "$BATS_TEST_TMPDIR/slachtoffer" "$ETC/a.conf"; }
    run atomic_write "$ETC/a.conf" 0644 "$ME" swap <<<"aanval"
    [ "$status" -ne 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/slachtoffer")" = "geheim" ]
    no_tmp_left "$ETC"
}

@test "atomic_write: onveilige doelmap (schrijfbaar voor anderen) geweigerd" {
    mkdir -m 0777 "$ETC/open"
    chmod 0777 "$ETC/open"
    run backup_register mod "$ETC/open/a.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"onveilige map"* ]]
}

@test "onderbroken toepassing: doel intact; achtergebleven tijdelijk bestand wordt bij herstel opgeruimd" {
    printf 'oud\n' >"$ETC/a.conf"
    backup_register mod "$ETC/a.conf"
    # De validatie doodt de uitvoerende shell (SIGKILL), alsof de run wegvalt.
    run bash -c "source '$ROOT/lib/backup.sh'; printf 'half\n' | atomic_write '$ETC/a.conf' 0644 '$ME' bash -c 'kill -KILL \$PPID'"
    [ "$status" -eq 137 ]
    [ "$(cat "$ETC/a.conf")" = "oud" ]
    compgen -G "$ETC/.a.conf.primous-tmp-*"
    run backup_restore mod
    [ "$status" -eq 0 ]
    [[ "$output" == *"achtergebleven tijdelijk bestand opgeruimd"* ]]
    no_tmp_left "$ETC"
    [ "$(cat "$ETC/a.conf")" = "oud" ]
}

# --- foutinjectie met een generieke testconfiguratie ---------------------------------

@test "foutinjectie: validatiefout -> oorspronkelijke bestanden en afwezigheid hersteld" {
    setup_generic_originals
    run generic_apply validate
    [ "$status" -ne 0 ]
    run backup_restore generic
    [ "$status" -eq 0 ]
    assert_generic_restored
}

@test "foutinjectie: installatiefout -> hersteld" {
    setup_generic_originals
    run generic_apply install
    [ "$status" -ne 0 ]
    run backup_restore generic
    [ "$status" -eq 0 ]
    assert_generic_restored
}

@test "foutinjectie: laadfout -> hersteld" {
    setup_generic_originals
    run generic_apply load
    [ "$status" -ne 0 ]
    [ "$(cat "$ETC/generic.d.conf")" = "ok" ]
    run backup_restore generic
    [ "$status" -eq 0 ]
    assert_generic_restored
}

@test "foutinjectie: verificatiefout -> hersteld en status 'restored' (deployment geblokkeerd)" {
    setup_generic_originals
    run backup_recovery_status
    [ "$status" -eq 0 ]
    [ "$output" = "none" ]
    run generic_apply verify
    [ "$status" -ne 0 ]
    backup_restore generic
    assert_generic_restored
    run backup_recovery_status
    [ "$status" -ne 0 ]
    [ "$output" = "restored" ]
    run backup_recovery_json
    [ "$status" -eq 0 ]
    python3 -I -c 'import json,sys; r=json.loads(sys.argv[1]); assert {x["action"] for x in r} == {"restored","removed"}, r' "$output"
}

@test "herstel: symlink (bijv. resolv.conf) wordt als symlink teruggezet" {
    ln -s ../run/stub-resolv.conf "$ETC/resolv.conf"
    backup_register dns "$ETC/resolv.conf"
    rm "$ETC/resolv.conf"
    printf 'nameserver 127.0.0.1\n' >"$ETC/resolv.conf"
    run backup_restore dns
    [ "$status" -eq 0 ]
    [ "$(readlink "$ETC/resolv.conf")" = "../run/stub-resolv.conf" ]
}

@test "herstel: door de run aangemaakte map wordt verwijderd als die leeg is" {
    backup_register mod "$ETC/nieuw.d/a.conf"
    mkdir -m 0755 "$ETC/nieuw.d"
    printf 'x\n' | atomic_write "$ETC/nieuw.d/a.conf" 0644 "$ME"
    run backup_restore mod
    [ "$status" -eq 0 ]
    [ ! -e "$ETC/nieuw.d" ]
}

@test "herstelprobleem: niet-nul, duidelijke melding, overige onderdelen wel hersteld" {
    printf 'oud\n' >"$ETC/a.conf"
    printf 'oud-b\n' >"$ETC/b.conf"
    backup_register mod "$ETC/a.conf" "$ETC/b.conf"
    rm "$ETC/a.conf"
    mkdir "$ETC/a.conf"
    printf 'nieuw\n' >"$ETC/b.conf"
    run backup_restore mod
    [ "$status" -eq 1 ]
    [[ "$output" == *"ERROR [backup] herstel mislukt: $ETC/a.conf"*"handmatig herstel nodig"* ]]
    [[ "$output" == *"herstel onvolledig"* ]]
    [ "$(cat "$ETC/b.conf")" = "oud-b" ]
    run backup_recovery_status
    [ "$status" -ne 0 ]
    [ "$output" = "restore_failed" ]
}

@test "herstelprobleem: gemanipuleerde back-up (controlesom) wordt niet teruggezet" {
    printf 'oud\n' >"$ETC/a.conf"
    backup_register mod "$ETC/a.conf"
    printf 'nieuw\n' >"$ETC/a.conf"
    printf 'vals\n' >"$RUN_DIR/blobs/000001"
    run backup_restore mod
    [ "$status" -eq 1 ]
    [[ "$output" == *"controlesom"* ]]
    [ "$(cat "$ETC/a.conf")" = "nieuw" ]
}

@test "eigenaar: herstel naar een andere eigenaar (alleen als root; anders VM-test #25)" {
    [[ $EUID -eq 0 ]] || skip "vereist root; volledige eigenaarstests in de VM-test (#25)"
    printf 'oud\n' >"$ETC/a.conf"
    chown nobody:nogroup "$ETC/a.conf" 2>/dev/null || chown 65534:65534 "$ETC/a.conf"
    backup_register mod "$ETC/a.conf"
    printf 'nieuw\n' | atomic_write "$ETC/a.conf" 0600 0:0
    [ "$(stat -c '%u' "$ETC/a.conf")" = "0" ]
    backup_restore mod
    [ "$(stat -c '%u:%g' "$ETC/a.conf")" = "65534:65534" ]
}

# --- firewall (bestaande configuratie, nep-nft) ------------------------------------------

# Firewallstroom zoals apply_firewall_default_deny in bootstrap.sh, maar via lib/backup.sh.
firewall_apply() {
    local conf="$ETC/nftables.conf" rules="$ETC/inet-filter.rules"
    backup_register firewall "$conf" "$rules" || return 1
    backup_register_nft firewall || return 1
    atomic_write "$rules" 0600 "$ME" <"$ROOT/files/nftables/inet-filter.rules" || return 1
    printf 'flush ruleset\ninclude "%s"\n' "$rules" |
        atomic_write "$conf" 0755 "$ME" nft -c -f || return 1
    nft -f "$conf" || return 1
    nft list ruleset >"$BATS_TEST_TMPDIR/actief.txt" || return 1
    grep 'hook input' "$BATS_TEST_TMPDIR/actief.txt" | grep -q 'policy drop' || return 1
}

setup_firewall_originals() {
    printf 'flush ruleset\ninclude "/etc/oud.rules"\n' >"$ETC/nftables.conf"
    chmod 0755 "$ETC/nftables.conf"
    printf 'table inet filter {\n\tchain input {\n\t\ttype filter hook input priority filter; policy accept;\n\t}\n}\n' \
        >"$MOCK_STATE/ruleset"
    cp "$MOCK_STATE/ruleset" "$BATS_TEST_TMPDIR/ruleset.orig"
    cp "$ETC/nftables.conf" "$BATS_TEST_TMPDIR/conf.orig"
}

@test "firewall: laadfout -> bestanden, afwezigheid en actieve ruleset hersteld" {
    setup_firewall_originals
    touch "$MOCK_STATE/nft_load_fails"
    run firewall_apply
    [ "$status" -ne 0 ]
    run backup_restore firewall
    [ "$status" -eq 0 ]
    cmp "$BATS_TEST_TMPDIR/conf.orig" "$ETC/nftables.conf"
    [ ! -e "$ETC/inet-filter.rules" ]
    cmp "$BATS_TEST_TMPDIR/ruleset.orig" "$MOCK_STATE/ruleset"
    # Het laden mislukte, dus de actieve ruleset was nog de oorspronkelijke.
    [[ "$output" == *"ongewijzigd (al in de bewaarde toestand): nftables:ruleset"* ]]
}

@test "firewall: verificatiefout na laden (geen policy drop) -> actieve ruleset hersteld" {
    setup_firewall_originals
    touch "$MOCK_STATE/nft_no_policy"
    run firewall_apply
    [ "$status" -ne 0 ]
    run cmp -s "$BATS_TEST_TMPDIR/ruleset.orig" "$MOCK_STATE/ruleset"
    [ "$status" -ne 0 ]
    rm "$MOCK_STATE/nft_no_policy"
    run backup_restore firewall
    [ "$status" -eq 0 ]
    grep -q '^nft -c -f .*nft-restore-' "$MOCK_LOG"
    [[ "$output" == *"hersteld: nftables:ruleset"* ]]
    cmp "$BATS_TEST_TMPDIR/ruleset.orig" "$MOCK_STATE/ruleset"
    cmp "$BATS_TEST_TMPDIR/conf.orig" "$ETC/nftables.conf"
}

@test "firewall: syntaxfout -> niets gewijzigd behalve wat al geschreven was; herstel volledig" {
    setup_firewall_originals
    touch "$MOCK_STATE/nft_check_fails"
    run firewall_apply
    [ "$status" -ne 0 ]
    cmp "$BATS_TEST_TMPDIR/conf.orig" "$ETC/nftables.conf"
    run backup_restore firewall
    [ "$status" -eq 0 ]
    [ ! -e "$ETC/inet-filter.rules" ]
}

@test "firewall: herstel van de ruleset mislukt -> niet-nul en handmatige stap gemeld" {
    setup_firewall_originals
    touch "$MOCK_STATE/nft_no_policy"
    run firewall_apply
    [ "$status" -ne 0 ]
    touch "$MOCK_STATE/nft_load_fails_always"
    run backup_restore firewall
    [ "$status" -eq 1 ]
    [[ "$output" == *"herstel mislukt: nftables:ruleset"*"handmatig herstel nodig"* ]]
    cmp "$BATS_TEST_TMPDIR/conf.orig" "$ETC/nftables.conf"
    run "${CLI[@]}" show "$PRIMOUS_RUN_ID"
    [[ "$output" == *"ONVOLLEDIG"* ]]
}

@test "firewall: ruleset niet leesbaar -> back-up mislukt (geen wijziging toegestaan)" {
    touch "$MOCK_STATE/nft_list_fails"
    run backup_register_nft firewall
    [ "$status" -ne 0 ]
    [[ "$output" == *"ruleset kon niet worden gelezen"* ]]
}

@test "firewall: echte nft in een eigen netwerk-namespace (zonder hostwijziging)" {
    command -v nft >/dev/null || skip "nft niet geïnstalleerd"
    command -v unshare >/dev/null || skip "unshare niet beschikbaar"
    local path_no_mocks="${PATH#"$ROOT/tests/mocks:"}"
    unshare -rn env PATH="$path_no_mocks" nft list ruleset >/dev/null 2>&1 ||
        skip "geen netwerk-namespace mogelijk zonder hostwijziging (vereist #25)"
    # shellcheck disable=SC2016 # bewust: de bash in de namespace expandeert
    run unshare -rn env PATH="$path_no_mocks" bash -c '
        set -euo pipefail
        source "$1/lib/backup.sh"
        etc="$2"
        printf "table inet filter {\n\tchain input {\n\t\ttype filter hook input priority filter; policy accept;\n\t}\n}\n" >"$etc/basis.nft"
        nft -f "$etc/basis.nft"
        nft list ruleset >"$etc/voor.txt"
        backup_register firewall "$etc/inet-filter.rules"
        backup_register_nft firewall
        atomic_write "$etc/inet-filter.rules" 0600 0:0 <"$1/files/nftables/inet-filter.rules"
        printf "flush ruleset\ninclude \"%s\"\n" "$etc/inet-filter.rules" >"$etc/laad.nft"
        nft -f "$etc/laad.nft"
        nft list ruleset >"$etc/actief.txt"
        grep -q "policy drop" "$etc/actief.txt"
        backup_restore firewall
        nft list ruleset >"$etc/na.txt"
        cmp "$etc/voor.txt" "$etc/na.txt"
        [[ ! -e "$etc/inet-filter.rules" ]]
    ' _ "$ROOT" "$ETC"
    echo "$output"
    [ "$status" -eq 0 ]
}

# --- tijdgestuurd herstel (testabstractie: nep-systemd-run/systemctl) ----------------------

fire_timer() {
    local -a cmd
    mapfile -d '' cmd <"$MOCK_STATE/units/primous-rollback-$PRIMOUS_RUN_ID.cmd"
    "${cmd[@]}"
}

@test "rollback_arm: plant een systemd-timer met een kopie van het herstelprogramma" {
    printf 'oud\n' >"$ETC/a.conf"
    backup_register mod "$ETC/a.conf"
    touch "$MOCK_STATE/timer_manual"
    run rollback_arm 120 mod
    [ "$status" -eq 0 ]
    grep -q "^systemd-run .*--unit=primous-rollback-$PRIMOUS_RUN_ID .*--on-active=120s .*-I $RUN_DIR/restore.py restore --run-dir $RUN_DIR --module mod --reason timer" "$MOCK_LOG"
    [ "$(mode_of "$RUN_DIR/restore.py")" = "600" ]
    cmp "$ROOT/lib/py/backup.py" "$RUN_DIR/restore.py"
}

@test "rollback: timer gaat af -> hersteld; disarm meldt niet-nul; verdere wijziging geweigerd" {
    printf 'oud\n' >"$ETC/a.conf"
    backup_register mod "$ETC/a.conf"
    touch "$MOCK_STATE/timer_manual"
    rollback_arm 60 mod
    printf 'nieuw\n' | atomic_write "$ETC/a.conf" 0644 "$ME"
    run fire_timer
    [ "$status" -eq 0 ]
    [ "$(cat "$ETC/a.conf")" = "oud" ]
    run rollback_disarm
    [ "$status" -eq 3 ]
    [[ "$output" == *"al uitgevoerd"* ]]
    run atomic_write "$ETC/a.conf" 0644 "$ME" <<<"later"
    [ "$status" -ne 0 ]
    [ "$(cat "$ETC/a.conf")" = "oud" ]
}

@test "rollback: disarm vóór het aflopen -> timer gestopt en herstel doet niets" {
    printf 'oud\n' >"$ETC/a.conf"
    backup_register mod "$ETC/a.conf"
    touch "$MOCK_STATE/timer_manual"
    rollback_arm 60 mod
    printf 'nieuw\n' | atomic_write "$ETC/a.conf" 0644 "$ME"
    run rollback_disarm
    [ "$status" -eq 0 ]
    grep -qx "systemctl stop primous-rollback-$PRIMOUS_RUN_ID.timer" "$MOCK_LOG"
    # Ook als de timer toch nog start (race), herstelt hij niets meer.
    run fire_timer
    [ "$status" -eq 0 ]
    [ "$(cat "$ETC/a.conf")" = "nieuw" ]
    run backup_recovery_status
    [ "$output" = "none" ]
}

@test "rollback: werkt na verlies van de uitvoerende sessie (losgekoppeld, zonder netwerk)" {
    printf 'oud\n' >"$ETC/a.conf"
    backup_register mod "$ETC/a.conf"
    echo 1 >"$MOCK_STATE/timer_delay"
    # De sessie stelt de timer in, wijzigt het bestand en wordt dan hard afgebroken.
    run bash -c "source '$ROOT/lib/backup.sh'; rollback_arm 30 mod; printf 'nieuw\n' | atomic_write '$ETC/a.conf' 0644 '$ME'; kill -KILL \$\$"
    [ "$status" -eq 137 ]
    local i
    for i in $(seq 1 100); do
        [[ -f "$MOCK_STATE/units/primous-rollback-$PRIMOUS_RUN_ID.timer.rc" ]] && break
        sleep 0.1
    done
    [ "$(cat "$MOCK_STATE/units/primous-rollback-$PRIMOUS_RUN_ID.timer.rc")" = "0" ]
    [ "$(cat "$ETC/a.conf")" = "oud" ]
    run backup_recovery_status
    [ "$output" = "restored" ]
}

@test "rollback_arm: mislukte timer, te korte termijn of niets geregistreerd -> niet-nul" {
    printf 'oud\n' >"$ETC/a.conf"
    run rollback_arm 60 mod
    [ "$status" -ne 0 ]
    backup_register mod "$ETC/a.conf"
    run rollback_arm 5 mod
    [ "$status" -ne 0 ]
    run rollback_arm 60 ander
    [ "$status" -ne 0 ]
    touch "$MOCK_STATE/systemd_run_fails"
    run rollback_arm 60 mod
    [ "$status" -ne 0 ]
    [[ "$output" == *"voer de wijziging niet uit"* ]]
    rm "$MOCK_STATE/systemd_run_fails"
    touch "$MOCK_STATE/timer_manual"
    run rollback_arm 60 mod
    [ "$status" -eq 0 ]
    run rollback_arm 60 mod
    [ "$status" -ne 0 ]
    [[ "$output" == *"al een tijdgestuurd herstel actief"* ]]
}

# --- offline herstel-CLI -------------------------------------------------------------------

@test "herstel-CLI: list, show en restore per run-ID zonder lib/backup.sh en zonder run-context" {
    setup_generic_originals
    run generic_apply verify
    run env -i PATH="$PATH" PRIMOUS_TEST_ROOT="$PRIMOUS_TEST_ROOT" "${CLI[@]}" list
    [ "$status" -eq 0 ]
    [[ "$output" == *"$PRIMOUS_RUN_ID"*"modules: generic"*"herstel: none"* ]]
    run env -i PATH="$PATH" PRIMOUS_TEST_ROOT="$PRIMOUS_TEST_ROOT" "${CLI[@]}" show "$PRIMOUS_RUN_ID"
    [ "$status" -eq 0 ]
    [[ "$output" == *"oorspronkelijk afwezig"* ]]
    run env -i PATH="$PATH" PRIMOUS_TEST_ROOT="$PRIMOUS_TEST_ROOT" "${CLI[@]}" restore --run-id "$PRIMOUS_RUN_ID" --all
    [ "$status" -eq 0 ]
    assert_generic_restored
    run env -i PATH="$PATH" PRIMOUS_TEST_ROOT="$PRIMOUS_TEST_ROOT" "${CLI[@]}" status --run-id "$PRIMOUS_RUN_ID"
    [ "$status" -eq 1 ]
    [ "$output" = "restored" ]
}

@test "herstel-CLI: werkt zonder netwerk (eigen netwerk-namespace zonder interfaces)" {
    command -v unshare >/dev/null || skip "unshare niet beschikbaar"
    # -c: eigen gebruiker blijft zichzelf, zodat eigenaar en groep kloppen.
    unshare -cn true 2>/dev/null || skip "geen netwerk-namespace mogelijk zonder hostwijziging (vereist #25)"
    setup_generic_originals
    run generic_apply load
    run unshare -cn env -i PATH="$PATH" PRIMOUS_TEST_ROOT="$PRIMOUS_TEST_ROOT" "${CLI[@]}" restore --run-id "$PRIMOUS_RUN_ID" --module generic
    echo "$output"
    [ "$status" -eq 0 ]
    assert_generic_restored
}

@test "herstel-CLI: onbekend run-ID of ongeldige invoer -> niet-nul" {
    run "${CLI[@]}" restore --run-id 20990101T000000Z-deadbeef --all
    [ "$status" -ne 0 ]
    run "${CLI[@]}" show '../../etc'
    [ "$status" -ne 0 ]
    [[ "$output" == *"ongeldig"* ]]
    run "${CLI[@]}" restore --run-id "$PRIMOUS_RUN_ID"
    [ "$status" -ne 0 ]
}

# --- bewaarbeleid ----------------------------------------------------------------------------

@test "bewaarbeleid: houdt de laatste N uitvoeringen, de huidige en onvolledig herstelde" {
    printf 'x\n' >"$ETC/a.conf"
    local i id
    for i in $(seq 10 21); do
        id="20261208T0800${i}Z-0123abcd"
        PRIMOUS_RUN_ID="$id" backup_register mod "$ETC/a.conf"
    done
    # Oudste uitvoering met onvolledig herstel blijft bewaard.
    PRIMOUS_RUN_ID=20261208T080010Z-0123abcd backup_register mod2 "$ETC/y.conf"
    mkdir "$ETC/y.conf"
    run env PRIMOUS_RUN_ID=20261208T080010Z-0123abcd bash -c "source '$ROOT/lib/backup.sh'; backup_restore mod2"
    [ "$status" -ne 0 ]
    run env PRIMOUS_RUN_ID=20261208T080011Z-0123abcd bash -c "source '$ROOT/lib/backup.sh'; backup_prune 3"
    [ "$status" -eq 0 ]
    run ls "$BACKUPS"
    [ "${#lines[@]}" -eq 5 ]
    [[ "$output" == *"20261208T080010Z"* ]] # onvolledig herstel
    [[ "$output" == *"20261208T080011Z"* ]] # huidige uitvoering
    [[ "$output" == *"20261208T080019Z"* && "$output" == *"20261208T080020Z"* && "$output" == *"20261208T080021Z"* ]]
}

# --- logging ---------------------------------------------------------------------------------

@test "logging: gebruikt log_info/log_warn/log_error van #11 als die geladen zijn" {
    log_info() { echo "LOGINFO $*"; }
    log_warn() { echo "LOGWARN $*"; }
    log_error() { echo "LOGERROR $*"; }
    run backup_register mod "$ETC/a.conf"
    [[ "$output" == "LOGINFO back-up (afwezigheid, original) voor mod: $ETC/a.conf" ]]
    run backup_register 'X' "$ETC/a.conf"
    [[ "$output" == LOGERROR* ]]
}
