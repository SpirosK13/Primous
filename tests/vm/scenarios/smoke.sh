# shellcheck shell=bash
# Scenario "smoke" (#25): minimale rooktest van de VM-infrastructuur en het
# bootstrapfundament van #7. Wordt door tests/vm/run.sh gesourced; de commando's
# draaien via de testinterface (vm_exec, vm_check) in de VM.
#
# Controles:
#   os-versie   de VM draait de gevraagde Ubuntu-versie
#   help        ./bootstrap.sh --help slaagt zonder root
#   version     ./bootstrap.sh --version geeft een versie (semver bij een distributiearchief)
#   preflight   een niet-ondersteunde versie (uit "excluded" van het beleid) wordt in de
#               preflight geweigerd met exitcode 3, zonder wijzigingen. Zolang #7 het
#               versiebeleid niet in de te testen tree levert: not_implemented.

# shellcheck disable=SC2034 # gelezen door run.sh
SCENARIO_DESCRIPTION="Rooktest: OS-versie, bootstrap --help/--version en preflight-weigering"
# shellcheck disable=SC2034
SCENARIO_REQUIRES=()

scenario_main() {
    local dir version_id out rc
    dir="$(printf '%q' "$VM_PRIMOUS_DIR")"

    # shellcheck disable=SC2016 # bewust: wordt in de VM geëxpandeerd
    version_id="$(vm_exec '. /etc/os-release && printf %s "$VERSION_ID"')" || version_id=""
    if [[ "$version_id" == "$VM_UBUNTU" ]]; then
        vm_check os-versie passed "VERSION_ID=$version_id"
    else
        vm_check os-versie failed "verwacht $VM_UBUNTU, gevonden '${version_id:-onbekend}'"
    fi

    if vm_exec "cd $dir && ./bootstrap.sh --help" >/dev/null; then
        vm_check help passed
    else
        vm_check help failed "bootstrap.sh --help faalde"
    fi

    if out="$(vm_exec "cd $dir && ./bootstrap.sh --version")" && [[ -n "$out" ]]; then
        if [[ "$SOURCE_DESC" == dist:* && ! "$out" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            vm_check version failed "distributiearchief zonder geldige versie: '$out'"
        else
            vm_check version passed "$out"
        fi
    else
        vm_check version failed "bootstrap.sh --version faalde"
    fi

    # Preflight-weigering (contract #7: exitcode 3, geen systeemwijzigingen).
    if ! vm_exec "test -f $dir/policy/ubuntu-support.json"; then
        vm_check preflight not_implemented "integratie pending: #7 levert policy/ubuntu-support.json en de preflight (exitcode 3)"
        return 0
    fi
    if [[ ! "${EXCLUDED_VERSION:-}" =~ ^[0-9]{2}\.04$ ]]; then
        vm_check preflight failed "geen uitgesloten versie in het beleid om de weigering mee te testen"
        return 0
    fi
    # In een eigen mount-namespace een nep-os-release met een uitgesloten versie; de rest
    # van de (wegwerp-)VM ziet die niet. Vergelijk daarna dpkg-log en /etc/primous.
    rc=0
    vm_exec_root "set -u
before=\$(stat -c %Y /var/log/dpkg.log 2>/dev/null || echo none)
had_conf=0; [ -e /etc/primous ] && had_conf=1
sed 's/^VERSION_ID=.*/VERSION_ID=\"$EXCLUDED_VERSION\"/' /usr/lib/os-release >/run/primous-test-os-release
rc=0
unshare --mount sh -c 'mount --bind /run/primous-test-os-release /usr/lib/os-release && exec $dir/bootstrap.sh' </dev/null >/dev/null 2>&1 || rc=\$?
rm -f /run/primous-test-os-release
after=\$(stat -c %Y /var/log/dpkg.log 2>/dev/null || echo none)
[ \"\$before\" = \"\$after\" ] || exit 91
[ \$had_conf -eq 1 ] || [ ! -e /etc/primous ] || exit 92
exit \$rc" || rc=$?
    case "$rc" in
        3) vm_check preflight passed "Ubuntu $EXCLUDED_VERSION geweigerd met exitcode 3" ;;
        91 | 92) vm_check preflight failed "weigering met systeemwijzigingen (code $rc)" ;;
        *) vm_check preflight failed "verwacht exitcode 3 voor Ubuntu $EXCLUDED_VERSION, kreeg $rc" ;;
    esac
}
