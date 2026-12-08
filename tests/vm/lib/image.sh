# shellcheck shell=bash
# image.sh — officiële Ubuntu-cloudimages ophalen en verifiëren (issue #25).
#
# Volgorde (fail closed): SHA256SUMS en SHA256SUMS.gpg downloaden → handtekening met
# gpgv tegen de ubuntu-cloudimage-keyring controleren, met vastgepinde vingerafdruk →
# pas daarna de verwachte controlesom uit SHA256SUMS gebruiken → image downloaden (of
# uit de cache nemen) → sha256sum vergelijken. Bij iedere afwijking: weigeren.

IMAGE_BASE_URL="https://cloud-images.ubuntu.com/releases"
# "UEC Image Automatic Signing Key <cdimage@ubuntu.com>"; waargenomen voor jammy en
# noble op 2026-12-08 (docs/TESTING.md). Een sleutelrotatie vereist een bewuste wijziging.
IMAGE_SIGNING_FPR="D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81"
IMAGE_KEYRING="/usr/share/keyrings/ubuntu-cloudimage-keyring.gpg"

# Alleen de bats-tests mogen keyring en vingerafdruk omleiden.
if [[ "${PRIMOUS_VM_TEST_MODE:-}" == "1" ]]; then
    IMAGE_KEYRING="${PRIMOUS_VM_TEST_KEYRING:-$IMAGE_KEYRING}"
    IMAGE_SIGNING_FPR="${PRIMOUS_VM_TEST_FPR:-$IMAGE_SIGNING_FPR}"
fi

# Codenaam voor de downloadmap. Dit is geen ondersteuningslijst: welke versies getest
# mogen worden, bepaalt uitsluitend policy/ubuntu-support.json (B1).
image_codename() {
    case "$1" in
        22.04) echo jammy ;;
        24.04) echo noble ;;
        26.04) echo resolute ;;
        *) return 1 ;;
    esac
}

image_filename() { printf 'ubuntu-%s-server-cloudimg-amd64.img\n' "$1"; }

image__download() {
    curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 5 -o "$2" "$1"
}

# image_verify_signature SUMS SIG — exit 0 alleen bij een geldige handtekening van de
# vastgepinde sleutel. Een geldige handtekening van een andere sleutel in de keyring
# wordt ook geweigerd.
image_verify_signature() {
    local sums="$1" sig="$2" status
    [[ -f "$IMAGE_KEYRING" ]] || {
        echo "Fout: keyring $IMAGE_KEYRING ontbreekt (pakket ubuntu-keyring)." >&2
        return 1
    }
    status="$(gpgv --status-fd 1 --keyring "$IMAGE_KEYRING" "$sig" "$sums" 2>/dev/null)" || {
        echo "Fout: ongeldige of ontbrekende handtekening op SHA256SUMS." >&2
        return 1
    }
    if grep -Eq '^\[GNUPG:\] (BADSIG|ERRSIG|EXPSIG|EXPKEYSIG|REVKEYSIG)' <<<"$status"; then
        echo "Fout: handtekening op SHA256SUMS afgekeurd." >&2
        return 1
    fi
    if ! grep -Eq "^\[GNUPG:\] VALIDSIG ($IMAGE_SIGNING_FPR |.* $IMAGE_SIGNING_FPR\$)" <<<"$status"; then
        echo "Fout: SHA256SUMS is niet ondertekend met de verwachte sleutel $IMAGE_SIGNING_FPR." >&2
        return 1
    fi
}

# image_expected_sha256 SUMS BESTANDSNAAM — de controlesom uit een (geverifieerd)
# SHA256SUMS-bestand; precies één geldige regel vereist.
image_expected_sha256() {
    local sums="$1" name="$2" lines
    lines="$(awk -v n="$name" '$2 == n || $2 == "*" n { print $1 }' "$sums")"
    if [[ ! "$lines" =~ ^[0-9a-f]{64}$ ]]; then
        echo "Fout: geen eenduidige controlesom voor $name in SHA256SUMS." >&2
        return 1
    fi
    printf '%s\n' "$lines"
}

image_verify_file() {
    local file="$1" expected="$2" actual
    actual="$(sha256sum "$file" | cut -d' ' -f1)"
    if [[ "$actual" != "$expected" ]]; then
        echo "Fout: controlesom van $(basename "$file") klopt niet (verwacht $expected, gevonden $actual)." >&2
        return 1
    fi
}

# image_fetch VERSIE DOELMAP [CACHEMAP] — drukt het pad van het geverifieerde image en
# daarna de controlesom af (twee regels).
image_fetch() {
    local version="$1" dir="$2" cache="${3:-}" codename name url expected image
    codename="$(image_codename "$version")" || {
        echo "Fout: geen downloadmap bekend voor Ubuntu $version." >&2
        return 1
    }
    name="$(image_filename "$version")"
    url="$IMAGE_BASE_URL/$codename/release"
    mkdir -p "$dir"
    image__download "$url/SHA256SUMS" "$dir/SHA256SUMS" || return 1
    image__download "$url/SHA256SUMS.gpg" "$dir/SHA256SUMS.gpg" || return 1
    image_verify_signature "$dir/SHA256SUMS" "$dir/SHA256SUMS.gpg" || return 1
    expected="$(image_expected_sha256 "$dir/SHA256SUMS" "$name")" || return 1
    image="${cache:-$dir}/$name"
    if [[ -n "$cache" ]]; then
        mkdir -p "$cache"
        if [[ -f "$image" ]] && ! image_verify_file "$image" "$expected" 2>/dev/null; then
            echo "Gecachet image wijkt af van de actuele SHA256SUMS; opnieuw downloaden." >&2
            rm -f -- "$image"
        fi
    fi
    if [[ ! -f "$image" ]]; then
        image__download "$url/$name" "$image.part" || {
            rm -f -- "$image.part"
            return 1
        }
        mv -- "$image.part" "$image"
    fi
    image_verify_file "$image" "$expected" || {
        rm -f -- "$image"
        return 1
    }
    printf '%s\n%s\n' "$image" "$expected"
}
