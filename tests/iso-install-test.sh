#!/usr/bin/bash
# Steel OS installer test: install every new installer in a virtual machine
# before it reaches the download page.
#
# Boots the installer ISO the way a PC boots it from a USB stick (UEFI, Secure
# Boot on with Microsoft's keys, as PCs come from the shop), installs Steel OS
# to an empty disk with the installer's own steps (the live USB's kickstart:
# the Steel OS image inside the ISO, the Secure Boot key, the post-install
# scripts), then starts the installed system with Secure Boot still on and
# checks it:
#   - the install finished without an installer error
#   - the Secure Boot key was queued for the blue key screen
#   - the installed system starts (with the key trusted, as after the blue
#     screen) and is not the live USB again
#   - it follows ghcr.io/steel-and-code/steel-os:latest for its updates
#
# Usage: tests/iso-install-test.sh <installer.iso> <output dir>
# Needs: qemu-system-x86_64, OVMF, xorriso, mtools, sfdisk, socat, ssh, jq,
# openssl, virt-fw-vars (pip: virt-firmware), KVM.
#
# Adapted from Cosmic Blue's tests/vm-iso-install-test.sh and tests/vm-lib.sh
# (github.com/cosmic-blue-os/cosmic-blue), Apache-2.0. Modified for Steel OS
# by Steel & Code: Steel OS's live USB and checks, the Secure Boot question,
# the key trusted for the installed boot.
set -euo pipefail
trap 'echo "::error::Command failed at line ${LINENO}: ${BASH_COMMAND}"; [[ -n "${OUT:-}" ]] && echo "Test step failed at line ${LINENO}: ${BASH_COMMAND}" >> "${OUT}/errors.txt" || true' ERR

ISO="$(realpath "$1")"
OUT="$(realpath -m "$2")"
IMAGE_REF="${IMAGE_REF:-ghcr.io/steel-and-code/steel-os:latest}"
INSTALL_TIMEOUT=$(( 90 * 60 ))
SSH_PORT=2222
TEST_USER=tester
TEST_PASSWORD=steelos-test
WORK="$(mktemp -d -p "${RUNNER_TEMP:-/var/tmp}" steel-os-iso-test.XXXXXX)"
mkdir -p "${OUT}"
errors=0

log() { echo "::notice::$*"; }
# Errors also go to errors.txt in the results: the team alert quotes them.
fail() { echo "::error::$*"; echo "$*" >> "${OUT}/errors.txt"; exit 1; }
error() { echo "::error::$*"; echo "$*" >> "${OUT}/errors.txt"; errors=1; }

cleanup() {
    if [[ -f "${WORK}/qemu.pid" ]]; then
        sudo kill "$(cat "${WORK}/qemu.pid")" 2>/dev/null || kill "$(cat "${WORK}/qemu.pid")" 2>/dev/null || true
    fi
    rm -rf "${WORK}"
}
trap cleanup EXIT

# Commands in the virtual machine, as root over SSH
vm() {
    ssh -q -i "${WORK}/id_ed25519" -p "${SSH_PORT}" \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o ConnectTimeout=5 -o BatchMode=yes root@127.0.0.1 "$@"
}
vm_running() { [[ -f "${WORK}/qemu.pid" ]] && kill -0 "$(cat "${WORK}/qemu.pid")" 2>/dev/null; }

# Screenshot of the virtual screen, in OUT
screenshot() {
    echo "screendump ${OUT}/$1.png -f png" | socat - UNIX-CONNECT:"${WORK}/monitor.sock" >/dev/null 2>&1 || true
    sleep 2
}

# UEFI with Secure Boot on and Microsoft's keys. The UEFI variables (boot
# entries, the queued key) are kept from one start to the next, as on a PC.
OVMF_CODE="" OVMF_VARS=""
for f in /usr/share/OVMF/OVMF_CODE_4M.secboot.fd /usr/share/edk2/ovmf/OVMF_CODE.secboot.fd; do
    [[ -f "$f" ]] && { OVMF_CODE="$f"; break; }
done
for f in /usr/share/OVMF/OVMF_VARS_4M.ms.fd /usr/share/edk2/ovmf/OVMF_VARS.secboot.fd; do
    [[ -f "$f" ]] && { OVMF_VARS="$f"; break; }
done
[[ -n "${OVMF_CODE}" && -n "${OVMF_VARS}" ]] || fail "OVMF Secure Boot firmware not found"
cp "${OVMF_VARS}" "${WORK}/vars.fd"

# Usage: vm_start <serial log name> [more QEMU arguments]
vm_start() {
    local serial="$1"; shift
    rm -f "${WORK}/qemu.pid"
    qemu-system-x86_64 \
        -machine q35,smm=on,accel=kvm -cpu host -smp 4 -m "${VM_MEMORY}" \
        -global driver=cfi.pflash01,property=secure,value=on \
        -global ICH9-LPC.disable_s3=1 \
        -drive if=pflash,format=raw,readonly=on,file="${OVMF_CODE}" \
        -drive if=pflash,format=raw,file="${WORK}/vars.fd" \
        -drive file="${WORK}/disk.raw",format=raw,if=virtio \
        -netdev user,id=net0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22 \
        -device virtio-net-pci,netdev=net0 \
        -device virtio-vga,xres=1920,yres=1080 \
        -display none \
        -serial file:"${OUT}/${serial}" \
        -monitor unix:"${WORK}/monitor.sock",server,nowait \
        -smbios "type=11,value=io.systemd.credential:ssh.authorized_keys.root=${PUBKEY}" \
        -pidfile "${WORK}/qemu.pid" -daemonize \
        "$@"
}

vm_wait_ssh() {
    local name="$1" deadline=$(( SECONDS + 900 ))
    until vm true 2>/dev/null; do
        if (( SECONDS > deadline )) || ! vm_running; then
            screenshot "${name}"
            tail -n 60 "${OUT}/${2}" || true
            fail "The virtual machine did not answer within 15 minutes (see ${name}.png and ${2})"
        fi
        sleep 10
    done
}

ssh-keygen -q -t ed25519 -N '' -f "${WORK}/id_ed25519"
PUBKEY="$(cat "${WORK}/id_ed25519.pub")"

# 1. A copy of the ISO whose boot menu adds a serial console and SSH, and
# starts at once. The signed boot files (shim, GRUB, kernel) are untouched,
# so Secure Boot checks them as on a PC. The menu is in the ISO and in its
# EFI partition; every copy that starts the live system is edited.
log "Preparing a copy of ${ISO##*/} with a serial console and SSH"
mkdir -p "${WORK}/cfg"
mapfile -t cfgs < <(xorriso -indev "${ISO}" -find / -type f \( -name grub.cfg -or -name BOOT.conf \) 2>/dev/null \
    | tr -d "'" | grep '^/' || true)
echo "Boot menus in the ISO: ${cfgs[*]:-none}"
maps=()
for c in "${cfgs[@]}"; do
    local_cfg="${WORK}/cfg/$(tr / _ <<< "$c")"
    xorriso -osirrox on -indev "${ISO}" -extract "$c" "${local_cfg}" 2>/dev/null
    grep -q 'root=live:' "${local_cfg}" || continue
    sed -i -E -e 's/^set timeout=.*/set timeout=1/' \
        -e '/root=live:/{s/ (quiet|rhgb)( |$)/\2/g; s/ (quiet|rhgb)( |$)/\2/g; s/ *$/ console=tty0 console=ttyS0,115200 systemd.wants=sshd.service/}' \
        "${local_cfg}"
    maps+=(-map "${local_cfg}" "$c")
done
(( ${#maps[@]} )) || fail "No live boot entry found in the ISO's boot menus"
LIVE_ISO="${WORK}/live.iso"
xorriso -indev "${ISO}" -outdev "${LIVE_ISO}" -boot_image any replay "${maps[@]}" 2>&1 | grep -vE 'UPDATE :' || true
# The EFI partition (GPT or MBR), addressed by its byte offset for mtools
esp_start="$(sfdisk --json "${LIVE_ISO}" 2>/dev/null | jq -r '.partitiontable.partitions[]
    | select(.type == "C12A7328-F81F-11D2-BA4B-00A0C93EC93B" or .type == "ef") | .start' | head -n 1)"
if [[ -n "${esp_start}" ]]; then
    esp="${LIVE_ISO}@@$(( esp_start * 512 ))"
    mdir -/ -b -i "${esp}" ::/ 2>/dev/null | sed 's/^/EFI partition: /' || true
    for f in $(mdir -/ -b -i "${esp}" ::/ 2>/dev/null | sed 's/^:://' | grep -iE '/(grub\.cfg|boot\.conf)$' || true); do
        mcopy -n -i "${esp}" "::${f}" "${WORK}/cfg/esp.cfg"
        if grep -q 'root=live:' "${WORK}/cfg/esp.cfg"; then
            sed -i -E -e 's/^set timeout=.*/set timeout=1/' \
                -e '/root=live:/{s/ (quiet|rhgb)( |$)/\2/g; s/ (quiet|rhgb)( |$)/\2/g; s/ *$/ console=tty0 console=ttyS0,115200 systemd.wants=sshd.service/}' \
                "${WORK}/cfg/esp.cfg"
            mcopy -o -i "${esp}" "${WORK}/cfg/esp.cfg" "::${f}"
            echo "Edited ${f} in the EFI partition"
        fi
    done
fi
# The ISO itself isn't needed any more: room on the runner's disk
rm -f "${ISO}"

# 2. Start the live USB, as a person does
truncate -s 64G "${WORK}/disk.raw"
VM_MEMORY=10240
log "Starting the live USB with Secure Boot on"
vm_start serial-live.log -drive file="${LIVE_ISO}",media=cdrom,readonly=on
vm_wait_ssh 00-live-no-answer serial-live.log
vm 'cat /proc/cmdline'
live_sb="$(vm 'mokutil --sb-state' 2>&1 || true)"
echo "Live USB: ${live_sb}"
grep -q 'SecureBoot enabled' <<< "${live_sb}" || error "The live USB did not start with Secure Boot on (${live_sb})"
# The desktop as a person sees it
for _ in $(seq 1 30); do vm 'pgrep -x plasmashell' >/dev/null 2>&1 && break; sleep 10; done
sleep 30
screenshot 01-live-desktop
# The key the installer queues; the installed boot trusts it below, as after
# the blue key screen
vm 'cat /usr/share/ublue-os/sb_pubkey.der' > "${WORK}/sb_pubkey.der"
[[ -s "${WORK}/sb_pubkey.der" ]] || error "The live USB has no Secure Boot key (/usr/share/ublue-os/sb_pubkey.der)"

# 3. Install. The kickstart includes the live USB's own installer steps
# (interactive-defaults.ks, written by installer/titanoboa_hook_postrootfs.sh)
# and gives the answers a person gives in the installer: the whole disk, a
# user. Only for the test: SSH and the serial console on the installed
# system, and a record of the install read after it starts.
cat > "${WORK}/ks.cfg" <<EOF
%include /usr/share/anaconda/interactive-defaults.ks

lang en_US.UTF-8
keyboard --xlayouts='us'
timezone America/Phoenix --utc
ignoredisk --only-use=vda
zerombr
clearpart --all --initlabel --disklabel=gpt
autopart
user --name=${TEST_USER} --password=${TEST_PASSWORD} --plaintext --groups=wheel --gecos="Steel OS test"
services --enabled=sshd
bootloader --append="console=tty0 console=ttyS0,115200"
poweroff

# Runs after the installer's own steps: writes down what they did
# (/root/install-result.txt) and waits, at most 10 minutes, until the test has
# read it and the installer logs (/root/install-result-read), before the
# installer powers the machine off. Then the key request is withdrawn: the
# test can't type the password on the blue screen, so the installed boot
# trusts the key in the firmware instead.
%post --nochroot --log=/tmp/anacoda_custom_logs/zz-test-record.log
{
    echo "installed-mark: \$([ -e /run/steel-os-installed ] && echo yes || echo no)"
    echo "sb-state: \$(mokutil --sb-state 2>&1 | head -n 1)"
    echo "password-file: \$(cat /run/steel-os-secure-boot-password 2>/dev/null || echo none)"
    echo "key-test: \$(mokutil -t /usr/share/ublue-os/sb_pubkey.der 2>&1 | head -n 1)"
    echo "marks: \$(ls /run/steel-os-secure-boot-* 2>/dev/null | xargs -r -n1 basename | tr '\n' ' ')"
} > /root/install-result.tmp
mv /root/install-result.tmp /root/install-result.txt
for i in \$(seq 1 120); do [ -e /root/install-result-read ] && break; sleep 5; done
mokutil --revoke-import 2>/dev/null || :
%end
EOF
# The Secure Boot question normally waits for a click in the live desktop
# (installer/system_files/shared/usr/bin/steel-os-secure-boot-question): the
# test answers it with the recommended password.
cat > "${WORK}/sb-answer" <<'EOF'
#!/usr/bin/bash
echo steelos
EOF
# The installer button runs Anaconda's web interface in the live session.
# The same Anaconda with the same kickstart runs here on the command line,
# unattended: same image, steps and post-install scripts.
cat > "${WORK}/install.sh" <<'EOF'
#!/usr/bin/bash
unset WAYLAND_DISPLAY DISPLAY
pkill -f anaconda || true
anaconda-cleanup anaconda 2>/dev/null || true
exec dbus-run-session -- anaconda --cmdline --kickstart=/root/ks.cfg
EOF
vm 'cat > /root/ks.cfg' < "${WORK}/ks.cfg"
vm 'cat > /root/install.sh && chmod +x /root/install.sh' < "${WORK}/install.sh"
vm 'cat > /root/sb-answer && chmod +x /root/sb-answer && mount --bind /root/sb-answer /usr/bin/steel-os-secure-boot-question' < "${WORK}/sb-answer"

collect_live_logs() {
    mkdir -p "${OUT}/installer-logs"
    vm 'tar -cz -C / root/install.log root/ks.cfg $(cd / && ls -d tmp/*.log tmp/anaconda-tb-* tmp/anacoda_custom_logs 2>/dev/null)' \
        | tar -xz -C "${OUT}/installer-logs" 2>/dev/null || true
    vm 'journalctl -b --no-pager' > "${OUT}/journal-live.log" 2>/dev/null || true
    vm 'for f in /root/install.log /tmp/anaconda.log /tmp/program.log /tmp/storage.log /tmp/packaging.log; do
            [ -f "$f" ] && { echo "== $f"; tail -n 40 "$f"; }; done' || true
}

log "Installing Steel OS from the live USB"
started=${SECONDS}
vm 'systemd-run --unit=steel-os-test-install --service-type=exec \
    -p StandardOutput=file:/root/install.log -p StandardError=file:/root/install.log \
    /root/install.sh'
last_progress=""
result=""
# Anaconda powers the virtual machine off when the install succeeds
while vm_running; do
    if (( SECONDS - started > INSTALL_TIMEOUT )); then
        screenshot 02-install-timeout
        collect_live_logs
        fail "The install did not finish within $(( INSTALL_TIMEOUT / 60 )) minutes"
    fi
    if vm 'ls /tmp/anaconda-tb-* >/dev/null 2>&1 || grep -q "running handleException" /tmp/anaconda.log' 2>/dev/null; then
        sleep 20
        screenshot 02-install-error
        collect_live_logs
        vm 'for f in /tmp/anaconda-tb-*; do [ -f "$f" ] && { echo "== $f"; head -n 120 "$f"; }; done' || true
        fail "The installer stopped with an error: this installer would fail for everyone (traceback above, logs in the test results)"
    fi
    state="$(vm 'systemctl show -p ActiveState --value steel-os-test-install' 2>/dev/null || true)"
    if [[ "${state}" == failed || "${state}" == inactive ]]; then
        sleep 30
        vm_running || break
        screenshot 02-install-stopped
        collect_live_logs
        fail "The installer stopped without finishing (${state}); logs in the test results"
    fi
    # The last install step wrote down what the installer did: read it and
    # the installer logs, then let the installer finish
    if [[ -z "${result}" ]] && vm 'test -s /root/install-result.txt' 2>/dev/null; then
        result="$(vm 'cat /root/install-result.txt' || true)"
        echo "What the installer did:"
        echo "${result}"
        collect_live_logs >/dev/null
        vm 'touch /root/install-result-read' || true
    fi
    progress="$(vm 'tail -n 1 /tmp/anaconda.log' 2>/dev/null | cut -c 1-200 || true)"
    if [[ -n "${progress}" && "${progress}" != "${last_progress}" ]]; then
        echo "[$(( (SECONDS - started) / 60 )) min] ${progress}"
        last_progress="${progress}"
    fi
    sleep 20
done
log "Install finished in $(( (SECONDS - started) / 60 )) minutes"

# 4. Start the installed system, Secure Boot still on. A person types the
# password on the blue key screen once; here the same key goes straight into
# the firmware's trusted list (db), so the installed system must start with it
# or the test fails, as a PC would show "bad shim signature".
openssl x509 -inform der -in "${WORK}/sb_pubkey.der" -out "${WORK}/sb_pubkey.pem"
virt-fw-vars --input "${WORK}/vars.fd" --output "${WORK}/vars-key.fd" \
    --add-db 4b8f1f5e-7f1c-4b1e-9d51-5e2f2a7d4c11 "${WORK}/sb_pubkey.pem"
mv "${WORK}/vars-key.fd" "${WORK}/vars.fd"
VM_MEMORY=4096
log "Starting the installed system"
vm_start serial-installed.log
# The first start sets this PC's hardware settings and restarts once by
# itself (bazzite-hardware-setup), as on a real PC. Check only once a start
# has finished and the system stayed up.
settled=0
for attempt in 1 2 3 4; do
    vm_wait_ssh 03-installed-no-answer serial-installed.log
    boot1="$(vm 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)"
    vm 'timeout 600 systemctl is-system-running --wait' >/dev/null 2>&1 || true
    sleep 60
    boot2="$(vm 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)"
    if [[ -n "${boot1}" && "${boot1}" == "${boot2}" ]]; then
        settled=1
        break
    fi
    echo "The installed system restarted by itself (start ${attempt}); waiting for it again"
done
(( settled )) || fail "The installed system kept restarting by itself"

# 5. Checks
if vm 'grep -q "rd.live.image" /proc/cmdline'; then
    fail "The live USB started again instead of the installed system"
fi
sb="$(vm 'mokutil --sb-state' 2>&1 || true)"
echo "Installed system: ${sb}"
grep -q 'SecureBoot enabled' <<< "${sb}" || error "The installed system did not start with Secure Boot on (${sb})"

[[ -n "${result}" ]] || error "The installer's record of the install is missing (the last install step did not run)"
grep -q '^installed-mark: yes' <<< "${result}" \
    || error "The installer did not mark the install as finished (no \"Steel OS is installed\" window for the person)"
grep -q '^key-test: .*already in the enrollment request' <<< "${result}" \
    || error "The Secure Boot key was not queued: people would see \"bad shim signature\" after installing"
grep -q '^password-file: steelos$' <<< "${result}" \
    || error "The Secure Boot password chosen before the install was not used"

booted="$(vm 'bootc status --json' | jq -r '.status.booted.image.image | "\(.transport) \(.image)"' 2>/dev/null || true)"
echo "Following: ${booted}"
[[ "${booted}" == "registry ${IMAGE_REF}" ]] \
    || error "The installed system follows '${booted}', not '${IMAGE_REF}': it would get no updates"
vm "id -nG ${TEST_USER} | grep -qw wheel" || error "The user made in the installer is missing or not an administrator"

# Not failures, but shown: services that did not start
for _ in $(seq 1 18); do
    s="$(vm 'systemctl is-system-running' 2>/dev/null || true)"
    [[ "$s" == starting ]] || break
    sleep 10
done
vm 'systemctl --failed --no-legend' | sed 's/^/::warning::Installed system: service did not start: /' || true
sleep 30
screenshot 04-installed-first-start
vm 'journalctl -b --no-pager' > "${OUT}/journal-installed.log" 2>/dev/null || true

(( errors == 0 )) || fail "Installer test failed: this installer is not published (details above; screenshots and logs in the test results)"
log "Installer test passed: Steel OS installed and started with Secure Boot on"
