# shellcheck shell=bash
# Testdouble (alleen voor tests/luks.bats) voor de toetsenbordcontrole van #15
# (voorgestelde interface locale_keyboard_initramfs_check: retour 0 als de indeling van
# console en initramfs overeenkomt met de gevalideerde indeling; stdout: de indeling).
# PRIMOUS_TEST_KEYBOARD: ok (standaard), fail of absent (functie niet gedefinieerd).

if [[ "${PRIMOUS_TEST_KEYBOARD:-ok}" != "absent" ]]; then
    locale_keyboard_initramfs_check() {
        [[ "${PRIMOUS_TEST_KEYBOARD:-ok}" == "ok" ]] || return 1
        printf 'us (intl)\n'
    }
fi
