#!/usr/bin/env bats
# Unittests voor lib/py/policy.py en het centrale beleid in policy/ (issue #7, B1).

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    POLICY=(python3 -I "$ROOT/lib/py/policy.py")
    F="$BATS_TEST_TMPDIR/policy.json"
}

ubuntu() { printf '%s\n' "$1" >"$F"; }

@test "centrale lijst: 22.04 en 24.04 ondersteund, 26.04 kandidaat, 20.04 uitgesloten" {
    run "${POLICY[@]}" ubuntu-list "$ROOT/policy/ubuntu-support.json"
    [ "$status" -eq 0 ]
    [ "$output" = $'22.04\n24.04' ]
    run "${POLICY[@]}" ubuntu-status "$ROOT/policy/ubuntu-support.json" 24.04
    [ "$output" = "supported" ]
    run "${POLICY[@]}" ubuntu-status "$ROOT/policy/ubuntu-support.json" 26.04
    [ "$output" = "candidate" ]
    run "${POLICY[@]}" ubuntu-status "$ROOT/policy/ubuntu-support.json" 20.04
    [ "$output" = $'excluded\ttechnische beperkingen (B1)' ]
    run "${POLICY[@]}" ubuntu-status "$ROOT/policy/ubuntu-support.json" 25.10
    [ "$output" = "unknown" ]
}

@test "kandidaten gelden nooit als ondersteund" {
    run "${POLICY[@]}" ubuntu-list "$ROOT/policy/ubuntu-support.json" candidates
    [ "$output" = "26.04" ]
    run "${POLICY[@]}" ubuntu-list "$ROOT/policy/ubuntu-support.json" supported
    [[ "$output" != *"26.04"* ]]
}

@test "dubbele sleutel wordt geweigerd" {
    ubuntu '{"schema_version": 1, "supported": ["24.04"], "supported": ["20.04"], "candidates": [], "excluded": {}}'
    run "${POLICY[@]}" ubuntu-status "$F" 24.04
    [ "$status" -eq 1 ]
    [[ "$output" == *"dubbele sleutel 'supported'"* ]]
}

@test "onbekende sleutel, NaN en verkeerde schemaversie worden geweigerd" {
    ubuntu '{"schema_version": 1, "supported": ["24.04"], "candidates": [], "excluded": {}, "extra": 1}'
    run "${POLICY[@]}" ubuntu-status "$F" 24.04
    [ "$status" -eq 1 ]
    [[ "$output" == *"onbekende sleutel(s): extra"* ]]
    printf '{"schema_version": 1, "min_free_mib": {"/": NaN}}\n' >"$F"
    run "${POLICY[@]}" disk-limits "$F"
    [ "$status" -eq 1 ]
    ubuntu '{"schema_version": 2, "supported": ["24.04"], "candidates": [], "excluded": {}}'
    run "${POLICY[@]}" ubuntu-status "$F" 24.04
    [ "$status" -eq 1 ]
    ubuntu '{"schema_version": true, "supported": ["24.04"], "candidates": [], "excluded": {}}'
    run "${POLICY[@]}" ubuntu-status "$F" 24.04
    [ "$status" -eq 1 ]
}

@test "alleen LTS-versies (JJ.04) en geen versie in twee lijsten" {
    ubuntu '{"schema_version": 1, "supported": ["24.10"], "candidates": [], "excluded": {}}'
    run "${POLICY[@]}" ubuntu-status "$F" 24.10
    [ "$status" -eq 1 ]
    ubuntu '{"schema_version": 1, "supported": ["24.04"], "candidates": ["24.04"], "excluded": {}}'
    run "${POLICY[@]}" ubuntu-status "$F" 24.04
    [ "$status" -eq 1 ]
    [[ "$output" == *"zowel in 'supported' als in 'candidates'"* ]]
    ubuntu '{"schema_version": 1, "supported": [], "candidates": [], "excluded": {}}'
    run "${POLICY[@]}" ubuntu-status "$F" 24.04
    [ "$status" -eq 1 ]
}

@test "symlink, te groot of ontbrekend beleidsbestand wordt geweigerd" {
    ln -s "$ROOT/policy/ubuntu-support.json" "$BATS_TEST_TMPDIR/link.json"
    run "${POLICY[@]}" ubuntu-status "$BATS_TEST_TMPDIR/link.json" 24.04
    [ "$status" -eq 1 ]
    head -c 70000 /dev/zero | tr '\0' ' ' >"$F"
    run "${POLICY[@]}" ubuntu-status "$F" 24.04
    [ "$status" -eq 1 ]
    [[ "$output" == *"te groot"* ]]
    run "${POLICY[@]}" ubuntu-status "$BATS_TEST_TMPDIR/bestaat-niet.json" 24.04
    [ "$status" -eq 1 ]
}

@test "schijfruimte: centrale voorlopige grenswaarden" {
    run "${POLICY[@]}" disk-limits "$ROOT/policy/preflight.json"
    [ "$status" -eq 0 ]
    [ "$output" = $'/\t2048\n/var\t4096\n/boot\t300' ]
}

@test "schijfruimte: ongeldige paden en waarden worden geweigerd" {
    printf '{"schema_version": 1, "min_free_mib": {"var": 10}}\n' >"$F"
    run "${POLICY[@]}" disk-limits "$F"
    [ "$status" -eq 1 ]
    printf '{"schema_version": 1, "min_free_mib": {"/../etc": 10}}\n' >"$F"
    run "${POLICY[@]}" disk-limits "$F"
    [ "$status" -eq 1 ]
    printf '{"schema_version": 1, "min_free_mib": {"/": 1.5}}\n' >"$F"
    run "${POLICY[@]}" disk-limits "$F"
    [ "$status" -eq 1 ]
    printf '{"schema_version": 1, "min_free_mib": {"/": true}}\n' >"$F"
    run "${POLICY[@]}" disk-limits "$F"
    [ "$status" -eq 1 ]
}

@test "verkeerd gebruik geeft exitcode 2" {
    run "${POLICY[@]}" bestaat-niet "$F"
    [ "$status" -eq 2 ]
    run "${POLICY[@]}" ubuntu-list "$ROOT/policy/ubuntu-support.json" onzin
    [ "$status" -eq 2 ]
}
