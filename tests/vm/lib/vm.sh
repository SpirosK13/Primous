# shellcheck shell=bash
# vm.sh — testinterface voor tijdelijke VM's (issue #25). Wordt gesourced door
# tests/vm/run.sh en tests/vm/cleanup.sh; scenario's gebruiken alleen de functies
# hieronder met het voorvoegsel vm_ (zie docs/TESTING.md#vm-testinterface).
#
# Alle toestand staat in de werkmap VM_WORK (modus 0700, op de host; nooit een
# artefact). Geheimen (Pro-token, LUKS-testpassphrase) gaan uitsluitend via stdin of
# een bestand met modus 0600 en worden geregistreerd in VM_WORK/secrets.lst, zodat
# lib/redact.py ze uit artefacten verwijdert. Ze staan nooit in argumenten of in de
# omgeving van subprocessen.
#
# Bij sourcen geen bijwerkingen behalve het zetten van standaardwaarden.

VM_LIB="${VM_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
VM_USER="primous-test"
# In de VM: map voor rapporten van scenario's (root-only, wordt verzameld en geschoond).
VM_REPORT_DIR="/var/log/primous-test"
VM_CPUS="${VM_CPUS:-2}"
VM_MEMORY_MB="${VM_MEMORY_MB:-4096}"
VM_DISK_SIZE="${VM_DISK_SIZE:-20G}"
VM_BOOT_TIMEOUT="${VM_BOOT_TIMEOUT:-600}"
VM_CMD_TIMEOUT="${VM_CMD_TIMEOUT:-3600}"
VM_POLL_INTERVAL="${VM_POLL_INTERVAL:-3}"
VM_PRO_DETACH_TIMEOUT="${VM_PRO_DETACH_TIMEOUT:-180}"

vm__log() { printf '[vm] %s\n' "$*" >&2; }
vm__py() { python3 -I "$@"; }

# GitHub Actions-annotatie als dat kan, anders gewone melding.
vm__annotate() {
    local level="$1"
    shift
    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        printf '::%s::%s\n' "$level" "$*" >&2
    else
        printf '[vm] %s: %s\n' "$level" "$*" >&2
    fi
}

vm__state() { printf '%s\n' "$VM_WORK/state/$1"; }

# Registreert een geheim (via stdin, nooit als argument) voor de artefactredactie.
vm__register_secret_stdin() {
    (
        umask 077
        cat >>"$VM_WORK/secrets.lst"
        printf '\n' >>"$VM_WORK/secrets.lst"
    )
}

vm__ssh_base() {
    local port
    port="$(cat "$VM_WORK/ssh.port")"
    VM__SSH=(ssh -F /dev/null
        -o BatchMode=yes -o IdentitiesOnly=yes
        -o IdentityFile="$VM_WORK/id_ed25519"
        -o UserKnownHostsFile="$VM_WORK/known_hosts" -o GlobalKnownHostsFile=/dev/null
        -o StrictHostKeyChecking=yes -o HostKeyAlias=primous-vm
        -o ConnectTimeout=5 -o ServerAliveInterval=10 -o ServerAliveCountMax=3
        -o LogLevel=ERROR -p "$port" "$VM_USER@127.0.0.1")
}

vm_qemu_running() {
    local pid
    [[ -s "$VM_WORK/qemu.pid" ]] || return 1
    pid="$(cat "$VM_WORK/qemu.pid")"
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null
}

# vm_exec 'SHELLCOMMANDO' — voert het commando uit als testgebruiker in de VM.
# stdin wordt doorgegeven (bijv. voor tar of een geheim); gebruik anders </dev/null.
vm_exec() {
    [[ $# -eq 1 ]] || {
        vm__log "vm_exec verwacht precies één commandoregel"
        return 2
    }
    vm__ssh_base
    timeout --kill-after=10 "$VM_CMD_TIMEOUT" "${VM__SSH[@]}" "bash -c $(printf '%q' "$1")"
}

# vm_exec_root 'SHELLCOMMANDO' — idem als root (sudo zonder wachtwoord in de testgebruiker).
vm_exec_root() {
    [[ $# -eq 1 ]] || {
        vm__log "vm_exec_root verwacht precies één commandoregel"
        return 2
    }
    vm_exec "sudo -n bash -c $(printf '%q' "$1")"
}

# vm_copy_to LOKALE_MAP VM_MAP — kopieert de inhoud van een map naar de VM.
vm_copy_to() {
    local src="$1" dst="$2"
    [[ -d "$src" ]] || return 2
    tar -C "$src" -cf - . | vm_exec "mkdir -p $(printf '%q' "$dst") && tar -C $(printf '%q' "$dst") -xf -"
}

# vm_copy_from VM_PAD LOKALE_MAP — haalt een bestand of map (als root) uit de VM.
# De lokale kopie is onbewerkt; artefacten gaan altijd via vm_collect en redactie.
vm_copy_from() {
    local src="$1" dst="$2"
    [[ "$src" == /* ]] || return 2
    mkdir -p "$dst"
    vm_exec_root "tar -C / -cf - --ignore-failed-read -- $(printf '%q' "${src#/}")" </dev/null |
        tar -C "$dst" -xf - --no-same-owner --no-same-permissions
}

# vm_collect VM_PAD — markeert een pad in de VM om na het scenario (ook bij een
# fout) geschoond als artefact mee te nemen.
vm_collect() {
    local path="$1"
    if [[ "$path" != /* || "$path" == *$'\n'* || "$path" == *..* ]]; then
        vm__log "ongeldig verzamelpad: $path"
        return 2
    fi
    printf '%s\n' "$path" >>"$VM_WORK/collect.lst"
}

# vm_check NAAM STATUS [TOELICHTING] — registreert het resultaat van één controle.
# STATUS: passed, failed, not_implemented of not_run. Een scenario zonder controles
# geldt als mislukt.
vm_check() {
    local line
    line="$(vm__py "$VM_LIB/vmctl.py" check-line "$1" "$2" "${3:-}")" || return 2
    printf '%s\n' "$line" >>"$VM_WORK/checks.jsonl"
    vm__log "controle $1: $2${3:+ ($3)}"
}

vm_boot_id() {
    vm_exec 'cat /proc/sys/kernel/random/boot_id' </dev/null
}

# vm_wait_ssh SECONDEN [OUDE_BOOT_ID] — wacht tot SSH werkt (en, met OUDE_BOOT_ID, tot
# de VM opnieuw is opgestart). Timeout of gestopte VM = fout (hangende/mislukte boot).
vm_wait_ssh() {
    local seconds="$1" old="${2:-}" deadline id
    deadline=$((SECONDS + seconds))
    while ((SECONDS < deadline)); do
        if ! vm_qemu_running; then
            vm__log "de VM draait niet meer (mislukte boot?)"
            return 1
        fi
        if id="$(VM_CMD_TIMEOUT=20 vm_boot_id 2>/dev/null)" && [[ -n "$id" ]]; then
            if [[ -z "$old" || "$id" != "$old" ]]; then
                return 0
            fi
        fi
        sleep "$VM_POLL_INTERVAL"
    done
    vm__log "timeout: de VM was na ${seconds} s niet bereikbaar via SSH (hangende boot?)"
    return 1
}

# vm_reboot [SECONDEN] — herstart de VM en wacht op een nieuwe boot (nieuw boot-ID).
vm_reboot() {
    local seconds="${1:-$VM_BOOT_TIMEOUT}" old state
    old="$(vm_boot_id)" || return 1
    vm__log "herstart (boot-ID ${old:0:8}…)"
    # De verbinding valt weg tijdens de herstart; die exitcode is niet relevant.
    vm_exec_root 'systemctl reboot' </dev/null >/dev/null 2>&1 || true
    vm_wait_ssh "$seconds" "$old" || return 1
    state="$(vm_exec "timeout $((seconds > 30 ? seconds : 30)) systemctl is-system-running --wait" </dev/null 2>/dev/null)" || true
    vm__log "systeemstatus na herstart: ${state:-onbekend}"
    [[ "$state" == "running" || "$state" == "degraded" ]]
}

# vm_net_down / vm_net_up — verbreekt of herstelt de netwerkverbinding van de VM
# (virtuele link via QMP). Het netwerk van de runner wordt nooit gewijzigd.
vm_net_down() { vm__py "$VM_LIB/vmctl.py" qmp "$VM_WORK/qmp.sock" set_link '{"name":"n0","up":false}'; }
vm_net_up() { vm__py "$VM_LIB/vmctl.py" qmp "$VM_WORK/qmp.sock" set_link '{"name":"n0","up":true}'; }

# vm_console_wait REGEX SECONDEN — wacht op tekst in het seriële consolelog
# (consolekanaal als fallback bij buitensluiting, bijv. een LUKS-prompt).
vm_console_wait() { vm__py "$VM_LIB/vmctl.py" console-wait "$VM_WORK/console.log" "$1" "$2"; }

# --- LUKS-testvolume (loopbackbestand in de VM, nooit op de host) --------------

vm__luks_name() {
    [[ "$1" =~ ^[a-z0-9-]{1,32}$ ]] || {
        vm__log "ongeldige volumenaam: $1"
        return 2
    }
}

# vm_luks_create NAAM — maakt een LUKS2-volume als bestand in de VM, opent en
# formatteert het en koppelt het aan /mnt/primous-test-NAAM. De testpassphrase is per
# run gegenereerd en gaat via stdin; uitsluitend voor tests.
vm_luks_create() {
    local name="$1"
    vm__luks_name "$name" || return 2
    [[ -s "$VM_WORK/luks-pass" ]] || {
        vm__log "geen LUKS-testpassphrase (scenario vraagt 'luks' niet aan)"
        return 2
    }
    vm_exec_root "set -euo pipefail
command -v cryptsetup >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq cryptsetup-bin </dev/null >/dev/null
install -d -m 0700 /var/lib/primous-test
truncate -s 64M /var/lib/primous-test/$name.img
cryptsetup luksFormat --type luks2 --batch-mode --pbkdf pbkdf2 --pbkdf-force-iterations 1000 --key-file=- /var/lib/primous-test/$name.img" <"$VM_WORK/luks-pass" || return 1
    vm_luks_open "$name" format
}

# vm_luks_open NAAM — ontgrendelt het volume (bijv. na een herstart) en koppelt het.
vm_luks_open() {
    local name="$1" format="${2:-}" mkfs=""
    vm__luks_name "$name" || return 2
    [[ "$format" == "format" ]] && mkfs="mkfs.ext4 -q /dev/mapper/primous-test-$name"
    vm_exec_root "set -euo pipefail
cryptsetup open --type luks2 --key-file=- /var/lib/primous-test/$name.img primous-test-$name
$mkfs
install -d -m 0700 /mnt/primous-test-$name
mount /dev/mapper/primous-test-$name /mnt/primous-test-$name" <"$VM_WORK/luks-pass"
}

# --- Ubuntu Pro (B7) ------------------------------------------------------------

# vm_pro_attach [DIENST...] — koppelt de VM aan Ubuntu Pro met een attach-config die
# via stdin naar een root-only bestand in /run gaat (nooit argv, nooit de seed) en
# direct na de koppeling wordt verwijderd. Ontkoppelen gebeurt altijd in vm_cleanup.
vm_pro_attach() {
    local token service rc=0
    [[ -n "${VM_PRO_TOKEN_FILE:-}" ]] || {
        vm__log "geen Pro-token beschikbaar"
        return 5
    }
    for service in "$@"; do
        [[ "$service" =~ ^[a-z0-9-]{1,32}$ ]] || return 2
    done
    IFS= read -r token <"$VM_PRO_TOKEN_FILE" || true
    if [[ ! "$token" =~ ^[A-Za-z0-9]{10,128}$ ]]; then
        unset token
        vm__log "het Pro-tokenbestand heeft geen geldig formaat"
        return 2
    fi
    # Markering vóór de poging: ook een half gelukte koppeling wordt ontkoppeld.
    : >"$(vm__state pro-attach-attempted)"
    {
        printf 'token: %s\n' "$token"
        printf 'enable_services:'
        if [[ $# -eq 0 ]]; then printf ' []\n'; else printf '\n'; fi
        for service in "$@"; do printf '  - %s\n' "$service"; done
    } | vm_exec_root "umask 077
install -d -m 0700 /run/primous-test $VM_REPORT_DIR
cat >/run/primous-test/attach.yaml
rc=0
pro attach --attach-config /run/primous-test/attach.yaml </dev/null >>$VM_REPORT_DIR/pro-attach.log 2>&1 || rc=\$?
rm -f /run/primous-test/attach.yaml
exit \$rc" || rc=$?
    unset token
    vm__log "pro attach: exitcode $rc (uitvoer in $VM_REPORT_DIR/pro-attach.log, geschoond als artefact)"
    vm_collect "$VM_REPORT_DIR"
    return "$rc"
}

# vm_pro_detach — ontkoppelt (idempotent). Een mislukte ontkoppeling wordt gemeld met
# de handmatige herstelstap; de run geldt dan als mislukt.
vm_pro_detach() {
    [[ -e "$(vm__state pro-attach-attempted)" ]] || return 0
    if vm_qemu_running && VM_CMD_TIMEOUT="$VM_PRO_DETACH_TIMEOUT" vm_exec_root 'pro detach --assume-yes' </dev/null >/dev/null 2>&1; then
        rm -f "$(vm__state pro-attach-attempted)"
        printf 'ok\n' >"$(vm__state pro-detach)"
        vm__log "Ubuntu Pro ontkoppeld"
        return 0
    fi
    printf 'failed\n' >"$(vm__state pro-detach)"
    vm__annotate error "Ubuntu Pro ontkoppelen mislukt; verwijder de machine handmatig in het Ubuntu Pro-dashboard (https://ubuntu.com/pro/dashboard) en controleer het aantal actieve machines."
    return 1
}

# --- Starten -------------------------------------------------------------------

# vm_prepare_workdir MAP — maakt de werkmap (0700) met de toestandsbestanden.
vm_prepare_workdir() {
    local dir="$1"
    if [[ -L "$dir" ]] || { [[ -e "$dir" ]] && [[ -n "$(ls -A "$dir" 2>/dev/null)" ]]; }; then
        vm__log "werkmap $dir is niet leeg (oude run? eerst tests/vm/cleanup.sh)"
        return 2
    fi
    (umask 077 && mkdir -p "$dir/state" "$dir/seed" "$dir/staging") || return 2
    chmod 0700 "$dir"
    (umask 077 && : >"$dir/secrets.lst" && : >"$dir/collect.lst" && : >"$dir/checks.jsonl")
    # Markering: vm_cleanup wist alleen een map die deze markering met het eigen pad heeft.
    printf '%s\n' "$dir" >"$dir/state/workdir"
    VM_WORK="$dir"
}

vm__write_seed() {
    local hostpub hostpriv clientpub
    clientpub="$(cat "$VM_WORK/id_ed25519.pub")"
    hostpub="$(cat "$VM_WORK/hostkey.pub")"
    hostpriv="$(sed 's/^/    /' "$VM_WORK/hostkey")"
    (
        umask 077
        cat >"$VM_WORK/seed/user-data" <<EOF
#cloud-config
# Tijdelijke Primous-test-VM (#25). Eenmalige sleutels per run; geen wachtwoorden.
users:
  - name: $VM_USER
    gecos: Primous VM-test (tijdelijk)
    shell: /bin/bash
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    lock_passwd: true
    ssh_authorized_keys:
      - $clientpub
disable_root: true
ssh_pwauth: false
ssh_deletekeys: true
ssh_genkeytypes: []
ssh_keys:
  ed25519_private: |
$hostpriv
  ed25519_public: $hostpub
package_update: false
package_upgrade: false
EOF
        printf 'instance-id: primous-%s\nlocal-hostname: primous-vm\n' "$VM_RUN_ID" >"$VM_WORK/seed/meta-data"
    )
    # De host-privésleutel staat in de seed; die blijft in de werkmap en wordt nooit
    # verzameld. Registreren zorgt dat hij ook nergens anders kan uitlekken.
    sed -n '2p' "$VM_WORK/hostkey" | vm__register_secret_stdin
}

# vm_start BASISIMAGE — start de VM met een overlay op het geverifieerde basisimage
# en wacht tot SSH en cloud-init klaar zijn.
vm_start() {
    local base="$1" port
    (
        umask 077
        ssh-keygen -q -t ed25519 -N '' -C primous-vm-client -f "$VM_WORK/id_ed25519" </dev/null
        ssh-keygen -q -t ed25519 -N '' -C primous-vm-host -f "$VM_WORK/hostkey" </dev/null
    ) || return 1
    printf 'primous-vm %s\n' "$(cut -d' ' -f1-2 "$VM_WORK/hostkey.pub")" >"$VM_WORK/known_hosts"
    vm__write_seed
    cloud-localds "$VM_WORK/seed.img" "$VM_WORK/seed/user-data" "$VM_WORK/seed/meta-data" || return 1
    qemu-img create -q -f qcow2 -F qcow2 -b "$base" "$VM_WORK/overlay.qcow2" "$VM_DISK_SIZE" || return 1
    port="$(vm__py "$VM_LIB/vmctl.py" free-port)" || return 1
    printf '%s\n' "$port" >"$VM_WORK/ssh.port"
    : >"$VM_WORK/console.log"
    vm__log "VM starten (${VM_CPUS} vCPU, ${VM_MEMORY_MB} MB, SSH op 127.0.0.1:$port)"
    qemu-system-x86_64 -name primous-vm-test -machine q35,accel=kvm -cpu host \
        -smp "$VM_CPUS" -m "$VM_MEMORY_MB" -display none -nodefaults -no-user-config \
        -drive "if=virtio,file=$VM_WORK/overlay.qcow2,format=qcow2" \
        -drive "if=virtio,file=$VM_WORK/seed.img,format=raw,readonly=on" \
        -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$port-:22" -device virtio-net-pci,netdev=n0 \
        -chardev "socket,id=ser0,path=$VM_WORK/serial.sock,server=on,wait=off,logfile=$VM_WORK/console.log" \
        -serial chardev:ser0 -qmp "unix:$VM_WORK/qmp.sock,server=on,wait=off" \
        -device virtio-rng-pci -daemonize -pidfile "$VM_WORK/qemu.pid" </dev/null || return 1
    vm_wait_ssh "$VM_BOOT_TIMEOUT" || return 1
    vm_exec "timeout $VM_BOOT_TIMEOUT cloud-init status --wait >/dev/null; s=\$?; [ \$s -eq 0 ] || [ \$s -eq 2 ]" </dev/null || {
        vm__log "cloud-init is niet (goed) afgerond"
        return 1
    }
    vm_exec_root "install -d -m 0700 $VM_REPORT_DIR" </dev/null
}

# --- Opruimen -----------------------------------------------------------------

vm__kill_tree() {
    local pid="$1" child
    for child in $(pgrep -P "$pid" 2>/dev/null); do
        vm__kill_tree "$child"
    done
    kill -TERM "$pid" 2>/dev/null || true
}

# vm_collect_artifacts DOELMAP — haalt de gemarkeerde paden op en schoont alles via
# lib/redact.py. Niets wordt ongeschoond in DOELMAP geschreven.
vm_collect_artifacts() {
    local dst="$1" path n=0
    local staging="$VM_WORK/staging"
    if vm_qemu_running && [[ -s "$VM_WORK/collect.lst" ]]; then
        while IFS= read -r path; do
            n=$((n + 1))
            VM_CMD_TIMEOUT=120 vm_copy_from "$path" "$staging/vm" 2>/dev/null ||
                vm__log "verzamelen van $path mislukt"
        done < <(sort -u "$VM_WORK/collect.lst")
    fi
    [[ -f "$VM_WORK/console.log" ]] && cp "$VM_WORK/console.log" "$staging/console.log"
    [[ -f "$VM_WORK/scenario.log" ]] && cp "$VM_WORK/scenario.log" "$staging/scenario.log"
    vm__py "$VM_LIB/redact.py" copy "$staging" "$dst" "$VM_WORK/secrets.lst"
}

vm__stop_qemu() {
    local pid i
    vm_qemu_running || return 0
    pid="$(cat "$VM_WORK/qemu.pid")"
    # Eerst netjes via QMP; lukt dat niet (of is er geen socket), dan TERM en zo nodig KILL.
    if ! { [[ -S "$VM_WORK/qmp.sock" ]] && vm__py "$VM_LIB/vmctl.py" qmp "$VM_WORK/qmp.sock" quit >/dev/null 2>&1; }; then
        kill -TERM "$pid" 2>/dev/null || true
    fi
    for ((i = 0; i < 50; i++)); do
        kill -0 "$pid" 2>/dev/null || return 0
        ((i == 25)) && kill -TERM "$pid" 2>/dev/null
        sleep 0.2
    done
    kill -KILL "$pid" 2>/dev/null || true
    sleep 0.5
    ! kill -0 "$pid" 2>/dev/null
}

# vm_cleanup [ARTEFACTMAP] — idempotent; ook na fouten, timeouts en annulering.
# Volgorde: artefacten verzamelen → Pro ontkoppelen → VM stoppen → werkmap wissen
# (sleutels, seed, overlay, geheimen). Exit 1 als ontkoppelen of stoppen mislukt.
vm_cleanup() {
    local artifacts="${1:-}" rc=0
    [[ -n "${VM_WORK:-}" && -d "$VM_WORK/state" ]] || return 0
    if [[ "$(cat "$VM_WORK/state/workdir" 2>/dev/null)" != "$VM_WORK" ]]; then
        vm__annotate error "$VM_WORK is geen werkmap van tests/vm; niets gewist"
        return 1
    fi
    if [[ -n "$artifacts" && ! -e "$(vm__state collected)" ]]; then
        : >"$(vm__state collected)"
        vm_collect_artifacts "$artifacts" || {
            vm__annotate warning "artefacten konden niet (volledig) geschoond worden verzameld"
            rc=1
        }
    fi
    vm_pro_detach || rc=1
    vm__stop_qemu || {
        vm__annotate error "QEMU-proces kon niet worden gestopt"
        rc=1
    }
    if [[ -e "$(vm__state pro-attach-attempted)" ]]; then
        # Niet ontkoppeld: de werkmap blijft niet bewaard (geheimen), maar de fout blijft.
        rc=1
    fi
    # shellcheck disable=SC2034 # gelezen door run.sh en cleanup.sh
    VM_CLEANUP_PRO_DETACH="$(cat "$(vm__state pro-detach)" 2>/dev/null || echo not_needed)"
    rm -rf -- "$VM_WORK"
    return "$rc"
}
