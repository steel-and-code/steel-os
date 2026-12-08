#!/usr/bin/env bash
# Based on Bazzite (github.com/ublue-os/bazzite), Apache-2.0. Modified for Steel OS by Steel & Code (STEEL-35).

set -exo pipefail

source /etc/os-release

# Remove all versionlocks, in order to avoid dependency issues
dnf -qy versionlock clear

# Install Anaconda
dnf install -qy --enable-repo=fedora-cisco-openh264 --allowerasing firefox anaconda-live libblockdev-{btrfs,lvm,dm}

mkdir -p /var/lib/rpm-state # Needed for Anaconda Web UI

# Steel OS: no Fedora Bugzilla in the installer's "Installation failed" box.
# The installer asks for a Bugzilla API key whenever the live system's
# os-release names bugzilla.redhat.com as its BUG_REPORT_URL, and the install
# above can bring Fedora's release files back. Point every os-release copy at
# steel-os.org and drop the Bugzilla product lines; the box then shows the
# error and steel-os.org, and steel-os-install-failed adds Report a problem.
for f in /usr/lib/os-release /etc/os-release; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    sed -i -e '/^REDHAT_BUGZILLA_/d' -e '/^REDHAT_SUPPORT_/d' "$f"
    if grep -q '^BUG_REPORT_URL=' "$f"; then
        sed -i 's|^BUG_REPORT_URL=.*|BUG_REPORT_URL="https://steel-os.org"|' "$f"
    else
        echo 'BUG_REPORT_URL="https://steel-os.org"' >>"$f"
    fi
done
if grep -rqs 'bugzilla' /usr/lib/os-release /etc/os-release; then
    echo "Steel OS: os-release still names Bugzilla; the installer would ask for a Bugzilla key" >&2
    exit 1
fi
grep -h '^BUG_REPORT_URL=' /usr/lib/os-release /etc/os-release

# Steel OS: a real /mnt on the installer USB stick, or every install fails at
# its end. The installer mounts the new system at /mnt/sysroot and then runs
# "systemd-tmpfiles --create --boot --root=/mnt/sysroot". In the image /mnt is
# a symlink to var/mnt, so that root resolves to /var/mnt/sysroot while the
# paths stay under /mnt/sysroot; since Fedora 45, systemd-tmpfiles refuses to
# label them and exits with code 73 ("PayloadInstallationError: The command
# 'systemd-tmpfiles --create --boot ...'"). Seen on Steel OS 1.3.5 and 1.3.10,
# December 2026; other Fedora 45 based systems hit and fixed the same thing.
# The live session only: the installed system keeps its own /mnt symlink.
if [[ -L /mnt ]]; then
    rm /mnt
    mkdir -m 0755 /mnt
fi
if [[ -L /mnt || ! -d /mnt ]]; then
    echo "Steel OS: /mnt is not a real directory; installs would fail at systemd-tmpfiles" >&2
    exit 1
fi

# Steel OS: a readable copy of the installer's logs in /run/steel-os-install-logs,
# so Report a problem can attach them (steel-os-install-logs-copy).
chmod 0755 /usr/libexec/steel-os-install-logs-copy /usr/bin/steel-os-secure-boot-question
systemctl enable steel-os-install-logs.service

# Steel OS (STEEL-35): "Use entire disk" preselected and "Finish" on the last
# installer screen. See installer/patch-anaconda-webui.py.
python3 /src/patch-anaconda-webui.py /usr/share/cockpit/anaconda-webui

# Utilities for displaying a dialog prompting users to review secure boot documentation
dnf install -qy --setopt=install_weak_deps=0 qrencode yad

# Variables
imageref="$(podman images --format '{{ index .Names 0 }}\n' 'steel-os*' | head -1)"
imageref="${imageref##*://}"
imageref="${imageref%%:*}"
imagetag="$(podman images --format '{{ .Tag }}\n' "$imageref" | head -1)"
sbkey='https://github.com/ublue-os/akmods/raw/main/certs/public_key.der'
SECUREBOOT_KEY="/usr/share/ublue-os/sb_pubkey.der"
SECUREBOOT_DOC_URL="https://steel-os.org"
SECUREBOOT_DOC_URL_QR="/usr/share/ublue-os/secure_boot_qr.png"

# Steel OS anaconda profile
: ${VARIANT_ID:?}

echo "Steel OS release $VERSION_ID ($VERSION_CODENAME)" >/etc/system-release

# Secureboot Key Fetch
mkdir -p /usr/share/ublue-os
curl -Lo /usr/share/ublue-os/sb_pubkey.der "$sbkey"

# Default Kickstart
cat <<EOF >>/usr/share/anaconda/interactive-defaults.ks

# Create log directory
%pre
mkdir -p /tmp/anacoda_custom_logs
%end

# Check if there is a bitlocker partition and ask the user to disable it
%pre --erroronfail --log=/tmp/anacoda_custom_logs/detect_bitlocker.log
DOCS_QR=/tmp/detect_bitlocker_qr.png
IS_BITLOCKER=\$(lsblk -o FSTYPE --json | jq '.blockdevices | map(select(.fstype == "BitLocker")) | . != []')
{ WARNING_MSG="\$(</dev/stdin)"; } << 'WARNINGEOF'
<span size="x-large">Windows Bitlocker partition detected</span>

It might interrupt the installation process.
In such case, please, do <b>one</b> of the following:
    a) Disconnect its storage drive.
    b) Disable Bitlocker in Windows.
    c) Delete it with a disk tool, if you no longer need it.

Do you wish to continue?
WARNINGEOF

if [[ \$IS_BITLOCKER =~ true ]]; then
    qrencode -o \$DOCS_QR "https://www.wikihow.com/Turn-Off-BitLocker"
    _EXITLOCK=1
    _RETCODE=0
    while [[ \$_EXITLOCK -ne 0 ]]; do
        run0 --user=liveuser yad \
            --on-top \
            --timeout=10 \
            --image=\$DOCS_QR \
            --text="\$WARNING_MSG" \
            --button="Yes, I'm aware, continue":0 --button="Cancel installation":10
        _RETCODE=\$?
        case \$_RETCODE in
            0) _EXITLOCK=0; ;;
            10) _EXITLOCK=0; pkill liveinst; pkill firefox; exit 0 ;;
        esac
    done
fi
%end

# Steel OS: with Secure Boot on, explain the blue key screen before installing
# and ask for its one-time password (steelos recommended); the key enrollment
# at the end of the install uses it. Never stops the install: steelos if the
# question can't be shown.
%pre --log=/tmp/anacoda_custom_logs/secure-boot-question.log
rm -f /run/steel-os-secure-boot-password /run/steel-os-secure-boot-off
if [[ -d /sys/firmware/efi ]] && LC_ALL=C mokutil --sb-state 2>/dev/null | grep -qi "SecureBoot enabled"; then
    # The live desktop's screen, so the window shows (run0 starts it clean).
    uid="\$(id -u liveuser)"
    pw="\$(run0 --user=liveuser --setenv=XDG_RUNTIME_DIR=/run/user/\$uid --setenv=WAYLAND_DISPLAY=wayland-0 \
        --setenv=DISPLAY=:0 --setenv=DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/\$uid/bus \
        /usr/bin/steel-os-secure-boot-question 2>/dev/null | tail -n 1)"
    # "I don't want Secure Boot": no key; the installed window reminds them to
    # turn it off in the firmware before the first start.
    if [[ "\$pw" == "OFF" ]]; then
        touch /run/steel-os-secure-boot-off
        echo "Secure Boot not wanted: no key, reminder to turn it off"
        exit 0
    fi
    [[ "\$pw" =~ ^[A-Za-z0-9]{4,32}\$ ]] || pw="steelos"
    printf '%s\n' "\$pw" > /run/steel-os-secure-boot-password
    chmod 0644 /run/steel-os-secure-boot-password
    echo "Secure Boot password chosen (\${#pw} characters)"
else
    echo "Secure Boot is off: no question"
fi
%end

# Remove the efi dir, must match efi_dir from the profile config
%pre-install --erroronfail
rm -rf /mnt/sysroot/boot/efi/EFI/fedora
%end

# Relabel the boot partition for the
%pre-install --erroronfail --log=/tmp/anacoda_custom_logs/repartitioning.log
set -x
xboot_dev=\$(findmnt -o SOURCE --nofsroot --noheadings -f --target /mnt/sysroot/boot)
if [[ -z \$xboot_dev ]]; then
  echo "ERROR: xboot_dev not found"
  exit 1
fi
e2label "\$xboot_dev" "bazzite_xboot"
%end

# Open a dialog with the installation logs
%onerror
run0 --user=liveuser yad \
    --timeout=0 \
    --text-info \
    --no-buttons \
    --width=600 \
    --height=400 \
    --text="The installation stopped with an error. Steel OS is not installed yet. Please send this with Report a problem in the start menu." \
    < /tmp/anaconda.log
%end

ostreecontainer --url=$imageref:$imagetag --transport=containers-storage --no-signature-verification
%include /usr/share/anaconda/post-scripts/install-configure-upgrade.ks
%include /usr/share/anaconda/post-scripts/disable-fedora-flatpak.ks
%include /usr/share/anaconda/post-scripts/install-flatpaks.ks
%include /usr/share/anaconda/post-scripts/restore-selinux-labels.ks
%include /usr/share/anaconda/post-scripts/secureboot-enroll-key.ks
%include /usr/share/anaconda/post-scripts/secureboot-docs.ks
%include /usr/share/anaconda/post-scripts/steel-os-installed.ks

EOF

# Signed Images
cat <<EOF >>/usr/share/anaconda/post-scripts/install-configure-upgrade.ks
%post --erroronfail --log=/tmp/anacoda_custom_logs/bootc-switch.log
bootc switch --mutate-in-place --enforce-container-sigpolicy --transport registry $imageref:$imagetag
%end
EOF

# Enroll Secureboot Key
cat <<EOF >>/usr/share/anaconda/post-scripts/secureboot-enroll-key.ks
%post --erroronfail --nochroot --log=/tmp/anacoda_custom_logs/secureboot-enroll-key.log
set -oue pipefail

# The password chosen before the install (steel-os-secure-boot-question).
ENROLLMENT_PASSWORD="\$(head -n 1 /run/steel-os-secure-boot-password 2>/dev/null || true)"
[[ "\$ENROLLMENT_PASSWORD" =~ ^[A-Za-z0-9]{4,32}\$ ]] || ENROLLMENT_PASSWORD="steelos"
readonly ENROLLMENT_PASSWORD
readonly SECUREBOOT_KEY="$SECUREBOOT_KEY"

if [[ ! -d "/sys/firmware/efi" ]]; then
	echo "EFI mode not detected. Skipping key enrollment."
	exit 0
fi

if [[ ! -f "\$SECUREBOOT_KEY" ]]; then
	echo "Secure boot key not provided: \$SECUREBOOT_KEY"
	exit 0
fi

SYS_ID="\$(cat /sys/devices/virtual/dmi/id/product_name)"
if [[ ":Jupiter:Galileo:" =~ ":\$SYS_ID:" ]]; then
	echo "Steam Deck hardware detected. Skipping key enrollment."
	exit 0
fi

# Secure Boot off: every driver loads without the key, so skip the blue key
# screen at the next start. Turned on later? Steel OS Help, "A blue screen
# after installing", has the one command that brings the screen back.
if ! LC_ALL=C mokutil --sb-state 2>/dev/null | grep -qi "SecureBoot enabled"; then
	echo "Secure Boot is off. Skipping key enrollment."
	exit 0
fi

# The person chose "I don't want Secure Boot" and will turn it off.
if [[ -e /run/steel-os-secure-boot-off ]]; then
	echo "Secure Boot not wanted. Skipping key enrollment."
	exit 0
fi

mokutil --timeout -1 || :
echo -e "\$ENROLLMENT_PASSWORD\n\$ENROLLMENT_PASSWORD" | mokutil --import "\$SECUREBOOT_KEY" || :
%end
EOF

cat <<EOF >>/usr/share/anaconda/post-scripts/secureboot-docs.ks
%post --nochroot --log=/tmp/anacoda_custom_logs/secureboot-docs.log
SECUREBOOT_KEY="$SECUREBOOT_KEY"
SECUREBOOT_DOC_URL="$SECUREBOOT_DOC_URL"
SECUREBOOT_DOC_URL_QR="$SECUREBOOT_DOC_URL_QR"

# The "Steel OS is installed" box (steel-os-install-done) reads these marks:
#   steel-os-secure-boot-key          the blue key screen will appear: show its steps
#   steel-os-secure-boot-key-enrolled the PC already trusts the key: nothing to do
#   steel-os-secure-boot-key-failed   Secure Boot on but the key is not queued:
#                                     try again, else explain (no "bad shim signature" surprise)
state="\$(LC_ALL=C mokutil -t "\$SECUREBOOT_KEY" 2>&1 || true)"
echo "mokutil -t: \$state"
if grep -q "is already in the enrollment request" <<<"\$state"; then
    touch /run/steel-os-secure-boot-key
elif grep -q "is already enrolled" <<<"\$state"; then
    touch /run/steel-os-secure-boot-key-enrolled
elif [[ -e /run/steel-os-secure-boot-off ]]; then
    : # the installed window reminds them to turn Secure Boot off
elif [[ -d /sys/firmware/efi ]] && LC_ALL=C mokutil --sb-state 2>/dev/null | grep -qi "SecureBoot enabled"; then
    touch /run/steel-os-secure-boot-key-failed
fi
%end
EOF

qrencode -o "$SECUREBOOT_DOC_URL_QR" "$SECUREBOOT_DOC_URL"

# TODO (@Zeglius): Hide grub by default and set timeout to 5 seconds
# # Hide grub by default and set timeout to 5 seconds
# mkdir -p /boot/grub2
# cat >>/boot/grub2/grub.cfg <<'EOF'

# # Setup for liveisos
# set menu_auto_hide=2
# set timeout_style=hidden
# set timeout=5
# EOF

### Livecds runtime tweaks ###

# Disable services
(
    set +e
    for s in \
        rpm-ostree-countme.service \
        steel-os-flatpak-install.service \
        steel-os-signed-updates.service \
        steel-os-graphics-check.service \
        steel-os-urgent-update.timer \
        steel-os-app-updates.timer \
        tailscaled.service \
        bazzite-hardware-setup.service \
        ublue-hardware-setup.service \
        bootloader-update.service \
        brew-upgrade.timer \
        brew-update.timer \
        brew-setup.service \
        rpm-ostreed-automatic.timer \
        uupd.timer \
        ublue-guest-user.service \
        ublue-os-media-automount.service \
        ublue-system-setup.service \
        bazzite-flatpak-manager.service \
        ublue-flatpak-manager.service \
        flatpak-add-fedora-repos.service \
        greenboot-set-rollback-trigger.service \
        greenboot-healthcheck.service \
        input-remapper.service \
        switcheroo-control.service \
        check-sb-key.service; do
        if systemctl list-unit-files "$s" >/dev/null 2>&1; then
            systemctl disable "$s"
        fi
    done

    for s in \
        podman-auto-update.timer \
        steel-os-app-updates.timer \
        steel-os-update-notice.timer \
        steel-shield-weekly.timer \
        bazzite-user-setup.service \
        ublue-user-setup.service; do
        if systemctl --global list-unit-files "$s" >/dev/null 2>&1; then
            systemctl --global disable "$s"
        fi
    done
)

### Desktop-enviroment specific tweaks ###
# Setup script to show dialog popups at login

# Use GSK_RENDERER=gl for nvidia, workaround for GTK apps not opening.
if [[ $imageref == *-nvidia* ]]; then
    mkdir -p /etc/environment.d /etc/skel/.config/environment.d
    echo "GSK_RENDERER=gl" >>/etc/environment.d/99-nvidia-fix.conf
    echo "GSK_RENDERER=gl" >>/etc/skel/.config/environment.d/99-nvidia-fix.conf
fi

# Reenable nouveau
if [[ $imageref == *-nvidia* ]]; then
    for pkg in nvidia-gpu-firmware mesa-vulkan-drivers; do
        dnf -yq reinstall --allowerasing $pkg ||
            dnf -yq install --allowerasing $pkg
    done
    # Ensure nouveau vulkan icds exist
    (
        shopt -u nullglob
        ls /usr/share/vulkan/icd.d/nouveau_icd.*.json >/dev/null
    ) || {
        echo >&2 "::error::No nouveau vulkan icds found at /usr/share/vulkan/icd.d/nouveau_icd.*.json"
        exit 1
    }
fi

# Determine desktop environment. Must match one of /usr/libexec/livesys/sessions.d/livesys-{desktop_env}
# See https://github.com/ublue-os/titanoboa/blob/6c2e8ba58c7534b502081fe24363d2a60e7edca9/Justfile#L199-L213
desktop_env=""
_session_file="$(find /usr/share/wayland-sessions/ /usr/share/xsessions \
    -maxdepth 1 -type f -not -name '*gamescope*.desktop' -and -name '*.desktop' -printf '%P' -quit)"
case $_session_file in
budgie*) desktop_env=budgie ;;
cosmic*) desktop_env=cosmic ;;
gnome*) desktop_env=gnome ;;
plasma*) desktop_env=kde ;;
sway*) desktop_env=sway ;;
xfce*) desktop_env=xfce ;;
esac

# Install conky to display hardware information on the desktop
# Excluded from GNOME for the time being
if [[ $desktop_env == kde ]]; then
    dnf install -qy --setopt=install_weak_deps=0 conky
fi

# Don't start Steam at login
rm -vf /etc/skel/.config/autostart/steam*.desktop

# Remove packages that shouldn't be used in a live session
# Steel OS: the App Store (bazaar) stays, so people can look around before
# installing; anything installed in the live session is gone after restarting.
dnf -yq remove steam lutris waydroid || :

# Don't check for verified image
rm -vf /etc/profile.d/verify_motd.sh

# Steel OS: the live session uses the Steel OS wallpaper from the image (STEEL-31).

# Enable on-screen keyboard
if [[ $imageref == *-deck* ]]; then
    # Enable keyboard here
    if [[ $desktop_env == gnome ]]; then
        echo >>/etc/skel/.bash_profile \
            "gsettings set org.gnome.desktop.a11y.applications screen-keyboard-enabled true >/dev/null 2>&1 || :"
        rm -rf /usr/share/gnome-shell/extensions/block-caribou-36@lxylxy123456.ercli.dev
    elif [[ $desktop_env == kde ]]; then
        mv /usr/share/ublue-os/backup/com.github.maliit.keyboard.desktop \
            /usr/share/applications/com.github.maliit.keyboard.desktop || :
    fi
fi

# Change default pins for KDE
if [[ $desktop_env == kde ]]; then
    sed -i '/const allPanels/,$d' /usr/share/plasma/layout-templates/org.kde.plasma.desktop.defaultPanel/contents/layout.js
    sed -i '$r /usr/share/plasma/shells/org.kde.plasma.desktop/contents/updates/bazzite-pins.js' /usr/share/plasma/layout-templates/org.kde.plasma.desktop.defaultPanel/contents/layout.js
fi

# Don't start the fedora-welcome app (gnome only)
if [[ $desktop_env == gnome ]]; then
    sed -i 's@\[Desktop Entry\]@\[Desktop Entry\]\nHidden=true@g' /usr/share/anaconda/gnome/org.fedoraproject.welcome-screen.desktop || :
fi

rm -f /usr/share/applications/bbrew.desktop /usr/share/applications/bazzite-steam*.desktop
rm -f /usr/bin/rpm-ostree # Should never under any circumstance be ran on the live ISO

# Set new background for GNOME
if [[ $desktop_env == gnome ]]; then
    glib-compile-schemas /usr/share/glib-2.0/schemas
fi

# Install Gparted
dnf -yq install gparted

###############################

# Steel OS: the first-login setup ("Welcome to Steel OS", security questions,
# apps) is for the installed system. In the live session it popped up on top
# of the installer.
rm -f /etc/skel/.config/autostart/steel-os-setup.desktop

# Steel OS: log the live user straight in. The installed system uses SDDM, but
# the Plasma Login Manager package is still present, so livesys-kde writes its
# autologin to /etc/plasmalogin.conf. With SDDM running the live session never
# started (a black screen after the boot logo). The live session therefore uses
# Plasma Login Manager, as Bazzite's does; SDDM also gets the autologin in case
# that package is ever removed. None of this reaches the installed system.
if [[ $desktop_env == kde ]]; then
    if [[ -f /usr/lib/systemd/system/plasmalogin.service ]]; then
        ln -sf /usr/lib/systemd/system/plasmalogin.service /etc/systemd/system/display-manager.service
    fi
    mkdir -p /etc/sddm.conf.d
    printf '[Autologin]\nUser=liveuser\nSession=plasma.desktop\n' >/etc/sddm.conf.d/zz-steel-os-live.conf
    echo "Steel OS live session login manager: $(readlink -f /etc/systemd/system/display-manager.service)"
fi
