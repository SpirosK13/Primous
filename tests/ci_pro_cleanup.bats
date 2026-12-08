#!/usr/bin/env bats
# Unittests voor scripts/ci-pro-cleanup.sh. sudo en pro zijn nep; het gedrag van
# pro wordt per test gestuurd via bestanden in $STATE.

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SCRIPT="$ROOT/scripts/ci-pro-cleanup.sh"
    BIN="$BATS_TEST_TMPDIR/bin"
    STATE="$BATS_TEST_TMPDIR/state"
    mkdir -p "$BIN" "$STATE"
    local tool
    for tool in bash rm python3 cat; do
        ln -s "$(command -v "$tool")" "$BIN/$tool"
    done
    cat >"$BIN/sudo" <<'MOCK'
#!/bin/bash
exec "$@"
MOCK
    # pro status: $STATE/status bevat de JSON-uitvoer, $STATE/status-fails laat
    # de statuscontrole mislukken. pro detach: $STATE/detach-fails laat het
    # ontkoppelen mislukken; $STATE/detach-noop laat de status ongewijzigd.
    cat >"$BIN/pro" <<'MOCK'
#!/bin/bash
echo "pro $*" >>"$STATE/calls"
case "$1" in
status)
    [[ -e "$STATE/status-fails" ]] && exit 1
    cat "$STATE/status"
    ;;
detach)
    [[ -e "$STATE/detach-fails" ]] && exit 1
    [[ -e "$STATE/detach-noop" ]] || echo '{"attached": false}' >"$STATE/status"
    echo "This machine is now detached."
    ;;
esac
MOCK
    chmod +x "$BIN/sudo" "$BIN/pro"
    TOKEN="$BATS_TEST_TMPDIR/pro-token"
    echo geheim >"$TOKEN"
    export STATE
}

run_cleanup() {
    run /usr/bin/env PATH="$BIN" STATE="$STATE" "$SCRIPT" "$@"
}

@test "gekoppeld: ontkoppelt, verwijdert het token en slaagt" {
    echo '{"attached": true}' >"$STATE/status"
    run_cleanup "$TOKEN"
    [ "$status" -eq 0 ]
    [ ! -e "$TOKEN" ]
    grep -qx "pro detach --assume-yes" "$STATE/calls"
    [[ "$output" == *"aantoonbaar niet aan Ubuntu Pro gekoppeld"* ]]
}

@test "niet gekoppeld: geen ontkoppelpoging en geen waarschuwing" {
    echo '{"attached": false}' >"$STATE/status"
    run_cleanup "$TOKEN"
    [ "$status" -eq 0 ]
    [ ! -e "$TOKEN" ]
    [[ "$output" != *"::error::"* ]]
    run grep -c "pro detach" "$STATE/calls"
    [ "$output" = 0 ]
}

@test "statuscontrole mislukt: toch een ontkoppelpoging; fout als de status onbekend blijft" {
    touch "$STATE/status-fails"
    run_cleanup "$TOKEN"
    [ "$status" -eq 1 ]
    [ ! -e "$TOKEN" ]
    grep -qx "pro detach --assume-yes" "$STATE/calls"
    [[ "$output" == *"::error::Ontkoppelen niet bevestigd (status: onbekend)"* ]]
}

@test "onleesbare status geldt als onbekend, niet als niet gekoppeld" {
    echo 'geen json' >"$STATE/status"
    run_cleanup "$TOKEN"
    [ "$status" -eq 0 ]
    grep -qx "pro detach --assume-yes" "$STATE/calls"
    [[ "$output" == *"Ubuntu Pro-status: onbekend"* ]]
}

@test "status zonder attached-veld geldt als onbekend" {
    echo '{"services": []}' >"$STATE/status"
    run_cleanup "$TOKEN"
    [ "$status" -eq 0 ]
    grep -qx "pro detach --assume-yes" "$STATE/calls"
}

@test "ontkoppelen mislukt: cleanup-fout, token toch verwijderd" {
    echo '{"attached": true}' >"$STATE/status"
    touch "$STATE/detach-fails"
    run_cleanup "$TOKEN"
    [ "$status" -eq 1 ]
    [ ! -e "$TOKEN" ]
    [[ "$output" == *"::error::Ontkoppelen niet bevestigd (status: ja)"* ]]
}

@test "detach meldt succes maar machine blijft gekoppeld: cleanup-fout" {
    echo '{"attached": true}' >"$STATE/status"
    touch "$STATE/detach-noop"
    run_cleanup "$TOKEN"
    [ "$status" -eq 1 ]
    [[ "$output" == *"(status: ja)"* ]]
}

@test "ontbrekend tokenbestand is geen fout" {
    echo '{"attached": false}' >"$STATE/status"
    rm -f "$TOKEN"
    run_cleanup "$TOKEN"
    [ "$status" -eq 0 ]
}

@test "zonder argument: gebruiksmelding en exitcode 2" {
    run_cleanup
    [ "$status" -eq 2 ]
    [[ "$output" == *"Gebruik:"* ]]
}
