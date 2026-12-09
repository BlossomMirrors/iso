#!/usr/bin/env bash

set -eoux pipefail

# Secure boot keys. BlossomOS' signs the custom image's kernel and the
# nvidia-legacy driver; Universal Blue's signs every other image's kernel and
# kmods. The netinstall target is only picked at install time, so the enroll
# script reads the installed image's flavor and only adds BlossomOS' key where
# it's needed: Easy Anti-Cheat games refuse to start with a MOK they don't know.
sbkey='https://dev.blossomos.org/blossom/os/core/image/-/raw/release/secureboot.der'
sbkey_ublue='https://github.com/ublue-os/akmods/raw/refs/heads/main/certs/public_key.der'

IMAGE_TAG="main"
if [[ -f /app/.blossomos-image-tag ]]; then
    IMAGE_TAG="$(cat /app/.blossomos-image-tag)"
fi
# latest tags live in blossom/image-dev; the Justfile picks the repository.
IMAGE_REPO="registry.blossomos.org/blossom/image"
if [[ -f /app/.blossomos-image-repo ]]; then
    IMAGE_REPO="$(cat /app/.blossomos-image-repo)"
fi
IMAGE_REF="${IMAGE_REPO}:${IMAGE_TAG}"

LIVE_SESSION=1
if [[ -f /app/.blossomos-live ]]; then
    LIVE_SESSION="$(cat /app/.blossomos-live)"
fi

NETINSTALL=1
if [[ -f /app/.blossomos-netinstall ]]; then
    NETINSTALL="$(cat /app/.blossomos-netinstall)"
fi

# Anaconda mounts the target under /mnt/sysimage and /mnt/sysroot, but on
# this bootc based live root /mnt is a symlink to var/mnt. systemd-tmpfiles
# --root=/mnt/sysroot then resolves the root to /var/mnt/sysroot and refuses
# to relabel its own /mnt/sysroot paths ("is not under root"), so the payload
# step fails with exit code 73. A real /mnt keeps the paths resolved.
if [[ -L /mnt ]]; then
    rm /mnt
    mkdir -m 0755 /mnt
    chcon --reference=/var/mnt /mnt 2>/dev/null || true
fi

# Image signature verification (see iso_files/blossomos-verify-image), staged
# by the Justfile. The key and verifier come with the ISO rather than the
# image being installed, so a tampered image can't vouch for itself.
install -Dm0755 /app/.blossomos-integrity/blossomos-verify-image /usr/libexec/anaconda/blossomos-verify-image
install -Dm0644 /app/.blossomos-integrity/cosign.pub /usr/share/blossomos-installer/cosign.pub
mkdir -p /usr/share/blossomos-installer/sigs
cp -a /app/.blossomos-integrity/sigs/. /usr/share/blossomos-installer/sigs/

systemctl disable rpm-ostree-countme.service || true
systemctl disable tailscaled || true
systemctl disable netbird || true
systemctl disable mullvad || true
systemctl disable bootloader-update.service || true
systemctl disable brew-upgrade.timer || true
systemctl disable brew-update.timer || true
systemctl disable brew-setup.service || true
systemctl disable rpm-ostreed-automatic.timer || true
systemctl disable uupd.timer || true
systemctl disable ublue-system-setup.service || true
systemctl disable flatpak-preinstall.service || true
systemctl disable system-flatpak-setup.service || true
systemctl --global disable podman-auto-update.timer || true
systemctl --global disable ublue-user-setup.service || true
systemctl --global disable bazaar.service || true

if [[ "$LIVE_SESSION" == "0" ]]; then
    systemctl mask getty@tty6.service autovt@tty6.service
fi

SPECS=(
    "libblockdev-btrfs"
    "libblockdev-lvm"
    "libblockdev-dm"
    "firefox"
    "xkeyboard-config"
    "python3-xkbregistry"
    # blossomos-verify-image
    "openssl"
    "skopeo"
)
if [[ "$LIVE_SESSION" == "1" ]]; then
    SPECS+=("anaconda-live")
else
    SPECS+=("gnome-kiosk" "python3-pam" "pciutils")
fi

if [[ "$NETINSTALL" == "1" ]]; then
    SPECS+=(
        "tmux"
        "alsa-ucm" "alsa-utils" "alsa-sof-firmware" "pipewire-alsa"
        "iwlwifi-mvm-firmware" "iwlwifi-mld-firmware" "iwlwifi-dvm-firmware"
        "iwlegacy-firmware" "libertas-firmware"
        "bibata-cursor-themes"
        "google-noto-sans-cjk-fonts" "google-noto-sans-arabic-fonts"
        "google-noto-sans-balinese-fonts" "google-noto-sans-javanese-fonts"
        "google-noto-sans-sundanese-fonts" "google-noto-emoji-fonts"
        # WiFi support
        "NetworkManager-wifi" "wpa_supplicant" "iwd"
        "iwlwifi-dvm-firmware" "iwlwifi-mvm-firmware" "iwlwifi-mld-firmware"
    )
fi

if [[ -f /etc/os-release ]]; then
    source /etc/os-release
    if [[ -n "${VERSION_ID:-}" ]]; then
        mkdir -p /etc/dnf/vars
        echo "$VERSION_ID" > /etc/dnf/vars/releasever
    fi
fi

is_final=true
if [[ "${PRETTY_NAME:-}" =~ (Alpha|Beta|RC) ]]; then
    is_final=false
fi
printf '[Main]\nIsFinal=%s\n' "$is_final" > /.buildstamp

dnf install -y dnf5-plugins
dnf copr enable -y peterwu/rendezvous
dnf install -y "${SPECS[@]}"

if [[ "$NETINSTALL" == "1" ]]; then
    rpm --import https://repo.blossomos.org/BLOSSOMOS-GPG-KEY.pub
    tee /etc/yum.repos.d/blossom.repo <<'EOF'
[blossomos-main]
name=BlossomOS Main
baseurl=https://repo.blossomos.org/rpm/$releasever/
enabled=0
gpgcheck=1
gpgkey=https://repo.blossomos.org/BLOSSOMOS-GPG-KEY.pub
EOF
    mkdir -p /tmp/blossomui-dl
    dnf5 download --destdir=/tmp/blossomui-dl --enablerepo=blossomos-main blossomui
    (cd / && rpm2cpio /tmp/blossomui-dl/blossomui-*.rpm | cpio -idm --quiet \
        './usr/share/fonts/blossomui/aspekta/*' './usr/share/fonts/blossomui/lora/*')
    rm -rf /tmp/blossomui-dl /etc/yum.repos.d/blossom.repo
fi

shopt -s nullglob
webui_rpms=(/app/anaconda-webui-*.rpm)
shopt -u nullglob
if (( ${#webui_rpms[@]} > 0 )); then
    echo "Installing local anaconda-webui: ${webui_rpms[*]}"
    dnf install -y --nogpgcheck "${webui_rpms[@]}"
else
    echo "Build failed: no anaconda-webui RPM staged"
    exit 1
fi

if [[ "$LIVE_SESSION" == "0" ]]; then
    tee /usr/share/glib-2.0/schemas/zz1-blossomos-cursor.gschema.override <<'EOF'
[org.gnome.desktop.interface]
cursor-theme='Bibata-Modern-Classic'
cursor-size=20

# gnome-kiosk draws this behind Firefox until the installer UI appears
[org.gnome.desktop.background]
picture-uri=''
picture-uri-dark=''
picture-options='none'
color-shading-type='solid'
primary-color='#000000'
secondary-color='#000000'
EOF

    for unit in pipewire.service pipewire.socket pipewire-pulse.socket pipewire-pulse.service; do
        mkdir -p "/usr/lib/systemd/user/${unit}.d"
        tee "/usr/lib/systemd/user/${unit}.d/10-allow-root.conf" <<'EOF'
[Unit]
ConditionUser=
EOF
    done
    systemctl --global enable pipewire.socket pipewire-pulse.socket wireplumber.service

    # Don't show anaconda's tmux console on tty1 while the GUI starts; boot
    # with blossomos.tmux to get it back for debugging. Anaconda itself still
    # runs inside the detached tmux session (anaconda.service).
    mkdir -p /usr/lib/systemd/system/anaconda-tmux@.service.d
    tee /usr/lib/systemd/system/anaconda-tmux@.service.d/10-blossomos-hide.conf <<'EOF'
[Unit]
ConditionKernelCommandLine=blossomos.tmux
EOF

    # Plymouth quits before gnome-kiosk is up; keep tty1 black meanwhile
    tee /usr/lib/systemd/system/blossomos-blank-console.service <<'EOF'
[Unit]
Description=Blank the console until the installer appears
After=plymouth-quit.service plymouth-quit-wait.service
ConditionKernelCommandLine=!blossomos.tmux

[Service]
Type=oneshot
ExecStart=/usr/bin/printf '\033[2J\033[H\033[?25l'
StandardOutput=tty
TTYPath=/dev/tty1
EOF
    mkdir -p /usr/lib/systemd/system/anaconda.target.wants
    ln -sf ../blossomos-blank-console.service \
        /usr/lib/systemd/system/anaconda.target.wants/blossomos-blank-console.service

    mkdir -p /usr/share/wireplumber/wireplumber.conf.d
    tee /usr/share/wireplumber/wireplumber.conf.d/blossomos-default-volume.conf <<'EOF'
wireplumber.settings = {
  device.routes.default-sink-volume = 0.48
}
EOF
fi

glib-compile-schemas /usr/share/glib-2.0/schemas

sed -i 's|^set -eu$|set -u|' /usr/libexec/anaconda/webui-desktop
sed -i 's|DISPLAY=\$DISPLAY|DISPLAY="${DISPLAY:-}"|g' /usr/libexec/anaconda/webui-desktop
sed -i '2a exec 2>>/tmp/webui-desktop-debug.log\nset -x' /usr/libexec/anaconda/webui-desktop

if [[ "$LIVE_SESSION" == "0" ]]; then
    sed -i 's|--new-instance --profile|--new-instance --kiosk --profile|' /usr/libexec/anaconda/webui-desktop
fi

rm /usr/share/applications/org.mozilla.firefox.desktop

for theme in default live extlink; do
    theme_js="/usr/share/anaconda/firefox-theme/${theme}/user.js"
    if [[ -f "$theme_js" ]]; then
        # Firefox policies (disable translation offer and right-click menu)
        echo 'user_pref("browser.translations.enable", false);' >> "$theme_js"
        echo 'user_pref("dom.event.contextmenu.enabled", false);' >> "$theme_js"
    fi
    theme_css="/usr/share/anaconda/firefox-theme/${theme}/chrome/userChrome.css"
    if [[ -f "$theme_css" ]]; then
        # Black instead of gray while the installer page is still loading
        echo '#browser, #tabbrowser-tabpanels, .browserStack { background-color: #000 !important; }' >> "$theme_css"
    fi
done

if [[ "$LIVE_SESSION" == "1" ]]; then
    mkdir -p /etc/polkit-1/rules.d
    tee /etc/polkit-1/rules.d/00-live-installer.rules <<'EOF'
polkit.addRule(function(action, subject) {
    if (action.id === "org.freedesktop.policykit.exec" && subject.local) {
        return polkit.Result.YES;
    }
});
EOF

    mkdir -p /var/lib/livesys/livesys-session-extra.d
    tee /var/lib/livesys/livesys-session-extra.d/90-installer-session.sh <<'EOF'
#!/bin/bash
localectl set-keymap us 2>/dev/null || true
localectl set-x11-keymap us 2>/dev/null || true
EOF
    chmod +x /var/lib/livesys/livesys-session-extra.d/90-installer-session.sh

    mkdir -p /etc/xdg/autostart
    tee /etc/xdg/autostart/blossomos-liveinst-autostart.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=Install BlossomOS
Exec=/usr/bin/liveinst
NoDisplay=true
EOF
fi

# Broadcom (brcmfmac) WiFi, e.g. the BCM4364 in T2 MacBooks: association
# hangs at "Connecting..." when the firmware's own supplicant (FWSUP, bit 13)
# and SAE/WPA3 offload (bit 19) are used. Let wpa_supplicant handle the
# handshake instead. Only affects brcmfmac, so it's harmless elsewhere.
tee /etc/modprobe.d/blossomos-brcmfmac.conf <<'EOF'
options brcmfmac feature_disable=0x82000
EOF

echo "blossomos" | tee /etc/hostname

tee /etc/anaconda/profile.d/blossomos.conf <<'EOF'
[Profile]
profile_id = blossomos
base_profile = fedora

[Profile Detection]
os_id = blossomos

[Network]
default_on_boot = FIRST_WIRED_WITH_LINK

[Bootloader]
efi_dir = fedora
menu_auto_hide = True

[Storage]
default_scheme = BTRFS
btrfs_compression = zstd:1
default_partitioning =
    /     (min 1 GiB, max 70 GiB)
    /home (min 500 MiB, free 50 GiB)
    /var  (btrfs)

[User Interface]
webui_web_engine = firefox
network_required = False
hidden_spokes =
    PasswordSpoke
hidden_webui_pages =
    root-password
EOF

sed -i '/hidden_spokes =/a \    UserSpoke' /etc/anaconda/profile.d/blossomos.conf
sed -i '/hidden_webui_pages =/a \    anaconda-screen-accounts' /etc/anaconda/profile.d/blossomos.conf

if [[ "$NETINSTALL" == "0" ]]; then
    sed -i '/hidden_spokes =/a \    NetworkSpoke' /etc/anaconda/profile.d/blossomos.conf
    sed -i '/hidden_webui_pages =/a \    anaconda-screen-network' /etc/anaconda/profile.d/blossomos.conf
else
    # Require networking in netinstall
    sed -i 's/^network_required = False$/network_required = True/' /etc/anaconda/profile.d/blossomos.conf
fi

. /etc/os-release
sed -i 's/^ID=.*$/ID=blossomos/' /etc/os-release
echo "BlossomOS release $VERSION_ID ($VERSION_CODENAME)" >/etc/system-release

mkdir -p /etc/anaconda/product.d
tee /etc/anaconda/product.d/blossomos-product.conf <<'EOF'
[Product]
product_name = BlossomOS
EOF

if [[ "$LIVE_SESSION" == "0" && "$NETINSTALL" == "0" ]]; then
    kde_packages=(
        kcm-plasmalogin plasma-desktop plasma-login-manager plasma-setup
        plasma-workspace plasma-workspace-wallpapers
        NetworkManager-config-connectivity-fedora PackageKit-command-not-found
        abrt-desktop akonadi-server akonadi-server-mysql ark audiocd-kio
        aurorae bluedevil breeze-icon-theme colord-kde cups-pk-helper dolphin
        fedora-flathub-remote fedora-workstation-repositories ffmpegthumbs
        filelight firewall-config flatpak-kcm fprintd-pam
        kaccounts-integration-qt6 kaccounts-providers kcharselect kde-connect
        kde-gtk-config kde-inotify-survey kde-partitionmanager
        kde-settings-plasmalogin kde-settings-pulseaudio kdebugsettings
        kdegraphics-thumbnailers kdenetwork-filesharing kdeplasma-addons
        kdialog kdnssd kf6-baloo-file kfind khelpcenter kinfocenter kio-admin
        kio-gdrive kjournald kmenuedit konsole krdp krfb kscreen
        kscreenlocker ksshaskpass kunifiedpush kwalletmanager5 kwin kwrite
        libappindicator-gtk3 pam-kwallet phonon-qt6-backend-vlc pinentry-qt
        plasma-breeze plasma-desktop-doc plasma-discover
        plasma-discover-notifier plasma-disks plasma-drkonqi plasma-nm
        plasma-nm-l2tp plasma-nm-openconnect plasma-nm-openswan
        plasma-nm-openvpn plasma-nm-pptp plasma-nm-vpnc plasma-pa
        plasma-print-manager plasma-systemmonitor plasma-thunderbolt
        plasma-vault plasma-welcome polkit-kde samba-usershares
        signon-kwallet-extension spectacle systemd-oomd-defaults thermald
        toolbox vlc-plugin-gstreamer xwaylandvideobridge plasma-pk-updates
    )
    protected_packages=(
        anaconda-core anaconda-webui anaconda-tui libreport-anaconda
        python3-blivet python3-pyparted python3-kickstart python3-libdnf5
        python3-blockdev python3-bugzilla udisks2
    )
    protected_csv="$(IFS=,; echo "${protected_packages[*]}")"
    dnf5 remove -y "${kde_packages[@]}" --exclude="$protected_csv" \
        || echo "WARNING: KDE package removal failed, ISO will be larger than expected" >&2
fi

if [[ "$LIVE_SESSION" == "1" || "$NETINSTALL" == "0" ]]; then
    flatpak remote-add --system --if-not-exists blossomos \
        https://forge.arcstore.net/flatpak.flatpakrepo
    flatpak install --system --noninteractive -y blossomos \
        net.imput.helium \
        runtime/org.kde.KStyle.BlossomUI/x86_64/6.9 \
        runtime/org.kde.KStyle.BlossomUI/x86_64/5.15-24.08 \
        || true

    cp -a /var/lib/flatpak /var/lib/flatpak_original
fi

OSTREE_TRANSPORT="containers-storage"
if [[ "$NETINSTALL" == "1" ]]; then
    OSTREE_TRANSPORT="registry"
fi

OSTREE_DIRECTIVE="ostreecontainer --url=$IMAGE_REF --transport=$OSTREE_TRANSPORT --no-signature-verification"
if [[ "$NETINSTALL" == "1" ]]; then
    OSTREE_DIRECTIVE="ostreecontainer --url=__BLOSSOMOS_IMAGE_REF__ --transport=__BLOSSOMOS_TRANSPORT__ --no-signature-verification"

    mkdir -p /usr/libexec/anaconda
    tee /usr/libexec/anaconda/blossomos-resolve-flavor <<'PREEOF'
#!/usr/bin/bash
set -euo pipefail
declare -A blossomos_legacy_nvidia=(
        ["1340"]=1 ["1341"]=1 ["1344"]=1 ["1346"]=1 ["1347"]=1 ["1348"]=1
        ["1349"]=1 ["134b"]=1 ["134d"]=1 ["134e"]=1 ["134f"]=1 ["137a"]=1
        ["137b"]=1 ["137d"]=1 ["1380"]=1 ["1381"]=1 ["1382"]=1 ["1389"]=1
        ["1390"]=1 ["1391"]=1 ["1392"]=1 ["1393"]=1 ["1398"]=1 ["1399"]=1
        ["139a"]=1 ["139b"]=1 ["139c"]=1 ["139d"]=1 ["13ad"]=1 ["13ae"]=1
        ["13b0"]=1 ["13b1"]=1 ["13b2"]=1 ["13b3"]=1 ["13b4"]=1 ["13b6"]=1
        ["13b9"]=1 ["13ba"]=1 ["13bb"]=1 ["13bc"]=1 ["13bd"]=1 ["13be"]=1
        ["13bf"]=1 ["13c0"]=1 ["13c1"]=1 ["13c2"]=1 ["13c3"]=1 ["13c4"]=1
        ["13d7"]=1 ["13d8"]=1 ["13d9"]=1 ["13da"]=1 ["13e4"]=1 ["13e7"]=1
        ["13f0"]=1 ["13f1"]=1 ["13f2"]=1 ["13f3"]=1 ["13f8"]=1 ["13f9"]=1
        ["13fa"]=1 ["13fb"]=1 ["1401"]=1 ["1402"]=1 ["1404"]=1 ["1406"]=1
        ["1407"]=1 ["1427"]=1 ["1430"]=1 ["1431"]=1 ["1436"]=1 ["15c2"]=1
        ["15f0"]=1 ["15f1"]=1 ["15f7"]=1 ["15f8"]=1 ["15f9"]=1 ["15fa"]=1
        ["15fb"]=1 ["15fc"]=1 ["15ff"]=1 ["1613"]=1 ["1617"]=1 ["1618"]=1
        ["1619"]=1 ["161a"]=1 ["1667"]=1 ["1676"]=1 ["1725"]=1 ["172e"]=1
        ["172f"]=1 ["174d"]=1 ["174e"]=1 ["1789"]=1 ["179c"]=1 ["17c2"]=1
        ["17c8"]=1 ["17f0"]=1 ["17f1"]=1 ["17fd"]=1 ["1b00"]=1 ["1b01"]=1
        ["1b02"]=1 ["1b04"]=1 ["1b06"]=1 ["1b07"]=1 ["1b30"]=1 ["1b38"]=1
        ["1b39"]=1 ["1b70"]=1 ["1b78"]=1 ["1b80"]=1 ["1b81"]=1 ["1b82"]=1
        ["1b83"]=1 ["1b84"]=1 ["1b87"]=1 ["1ba0"]=1 ["1ba1"]=1 ["1ba2"]=1
        ["1ba9"]=1 ["1baa"]=1 ["1bad"]=1 ["1bb0"]=1 ["1bb1"]=1 ["1bb3"]=1
        ["1bb4"]=1 ["1bb5"]=1 ["1bb6"]=1 ["1bb7"]=1 ["1bb8"]=1 ["1bb9"]=1
        ["1bbb"]=1 ["1bc7"]=1 ["1be0"]=1 ["1be1"]=1 ["1c00"]=1 ["1c01"]=1
        ["1c02"]=1 ["1c03"]=1 ["1c04"]=1 ["1c06"]=1 ["1c07"]=1 ["1c09"]=1
        ["1c20"]=1 ["1c21"]=1 ["1c22"]=1 ["1c23"]=1 ["1c2d"]=1 ["1c30"]=1
        ["1c31"]=1 ["1c35"]=1 ["1c36"]=1 ["1c60"]=1 ["1c61"]=1 ["1c62"]=1
        ["1c70"]=1 ["1c81"]=1 ["1c82"]=1 ["1c83"]=1 ["1c8c"]=1 ["1c8d"]=1
        ["1c8e"]=1 ["1c8f"]=1 ["1c90"]=1 ["1c91"]=1 ["1c92"]=1 ["1c94"]=1
        ["1c96"]=1 ["1ca7"]=1 ["1ca8"]=1 ["1caa"]=1 ["1cb1"]=1 ["1cb2"]=1
        ["1cb3"]=1 ["1cb6"]=1 ["1cba"]=1 ["1cbb"]=1 ["1cbc"]=1 ["1cbd"]=1
        ["1ccc"]=1 ["1ccd"]=1 ["1cfa"]=1 ["1cfb"]=1 ["1d01"]=1 ["1d02"]=1
        ["1d10"]=1 ["1d11"]=1 ["1d12"]=1 ["1d13"]=1 ["1d16"]=1 ["1d33"]=1
        ["1d34"]=1 ["1d52"]=1 ["1d56"]=1 ["1d81"]=1 ["1d83"]=1 ["1d84"]=1
        ["1db0"]=1 ["1db1"]=1 ["1db2"]=1 ["1db3"]=1 ["1db4"]=1 ["1db5"]=1
        ["1db6"]=1 ["1db7"]=1 ["1db8"]=1 ["1dba"]=1 ["1dbd"]=1 ["1dbe"]=1
        ["1dc1"]=1 ["1df0"]=1 ["1df2"]=1 ["1df4"]=1 ["1df5"]=1 ["1df6"]=1
)
override_url=""
override_transport=""
for arg in $(cat /proc/cmdline); do
    case "$arg" in
        blossomos.oci_url=*) override_url="${arg#blossomos.oci_url=}" ;;
        blossomos.oci_transport=*) override_transport="${arg#blossomos.oci_transport=}" ;;
    esac
done

if [[ -n "$override_url" ]]; then
    final_image_ref="$override_url"
else
    suffix=""
    # Macs get the custom image, whose patched kernel drives the Apple T2
    # keyboard, Touch Bar and the Macs' WiFi; the stock kernel doesn't.
    if [[ "$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)" == "Apple Inc." ]]; then
        suffix="-custom"
    fi
    [[ -n "$suffix" ]] || for id in $(lspci -d 10de: -n 2>/dev/null | awk '{print $3}' | cut -d: -f2); do
        id="${id,,}"
        if [[ -n "${blossomos_legacy_nvidia[$id]:-}" ]]; then
            suffix="-nvidia-legacy"
            break
        elif [[ -z "$suffix" ]]; then
            suffix="-nvidia"
        fi
    done
    final_image_ref="__BASE_IMAGE_REF__${suffix}"
fi
final_transport="${override_transport:-registry}"

sed -i \
    -e "s|__BLOSSOMOS_IMAGE_REF__|${final_image_ref}|" \
    -e "s|__BLOSSOMOS_TRANSPORT__|${final_transport}|" \
    /usr/share/anaconda/interactive-defaults.ks \
    /usr/share/anaconda/post-scripts/verify-image.ks \
    /usr/share/anaconda/post-scripts/install-configure-upgrade.ks
PREEOF
    chmod +x /usr/libexec/anaconda/blossomos-resolve-flavor
    sed -i "s|__BASE_IMAGE_REF__|$IMAGE_REF|" /usr/libexec/anaconda/blossomos-resolve-flavor

    tee /usr/lib/systemd/system/blossomos-resolve-flavor.service <<'EOF'
[Unit]
Description=Resolve the BlossomOS netinstall image reference (detected hardware or blossomos.oci_url= override)
Requires=basic.target
After=basic.target
Before=anaconda.target

[Service]
Type=oneshot
ExecStart=/usr/libexec/anaconda/blossomos-resolve-flavor
RemainAfterExit=yes
EOF

    mkdir -p /usr/lib/systemd/system/anaconda.target.d
    tee /usr/lib/systemd/system/anaconda.target.d/blossomos-resolve-flavor.conf <<'EOF'
[Unit]
Wants=blossomos-resolve-flavor.service
EOF
fi

tee -a /usr/share/anaconda/interactive-defaults.ks <<EOF
%pre-install
mkdir -p /mnt/sysimage/.ostree-staging
mount --bind /mnt/sysimage/.ostree-staging /var/tmp
%end

$OSTREE_DIRECTIVE
bootloader --append="quiet splash blossomos.integrity=1"
%include /usr/share/anaconda/post-scripts/verify-image.ks
%include /usr/share/anaconda/post-scripts/install-configure-upgrade.ks
%include /usr/share/anaconda/post-scripts/disable-fedora-flatpak.ks
%include /usr/share/anaconda/post-scripts/install-flatpaks.ks
%include /usr/share/anaconda/post-scripts/configure-grub.ks
%include /usr/share/anaconda/post-scripts/secureboot-enroll-key.ks
EOF

# ostreecontainer can't check cosign signatures (--no-signature-verification
# above), so check the digest that actually got installed instead, and fail
# the install if BlossomOS didn't sign it. blossomos.insecure_image=1 skips
# this, for PXE setups serving an image without its signatures (see PXE.md).
tee /usr/share/anaconda/post-scripts/verify-image.ks <<'EOF'
%post --nochroot --erroronfail
set -euo pipefail
if grep -qw 'blossomos.insecure_image=1' /proc/cmdline; then
    echo "blossomos.insecure_image=1 set, not verifying the installed image's signature"
    exit 0
fi
repo=/mnt/sysimage/ostree/repo
commit="$(ostree rev-parse --repo="$repo" ostree/0/1/0)"
digest="$(ostree show --repo="$repo" --print-metadata-key=ostree.manifest-digest "$commit" | tr -d "'")"
/usr/libexec/anaconda/blossomos-verify-image \
    --key /usr/share/blossomos-installer/cosign.pub \
    --sigdir /usr/share/blossomos-installer/sigs \
    --image "__BLOSSOMOS_IMAGE_REF__" \
    --digest "$digest"
%end
EOF

# Track the image with signature enforcement from the start, as long as the
# installed image ships the matching containers-policy.json (images from
# before it did would otherwise be unable to update).
tee /usr/share/anaconda/post-scripts/install-configure-upgrade.ks <<'EOF'
%post --erroronfail
sigpolicy=""
image_repo="$(echo "__BLOSSOMOS_IMAGE_REF__" | sed -E 's/[:@][^/]*$//')"
if [[ "__BLOSSOMOS_TRANSPORT__" == registry ]] \
    && ! grep -qw 'blossomos.insecure_image=1' /proc/cmdline \
    && grep -qF "\"${image_repo}\"" /etc/containers/policy.json 2>/dev/null; then
    sigpolicy="--enforce-container-sigpolicy"
fi
bootc switch --mutate-in-place $sigpolicy --transport __BLOSSOMOS_TRANSPORT__ __BLOSSOMOS_IMAGE_REF__

# Integrity mode is on by default (bootloader line above), but only where it
# can hold: a signature-enforced origin, and an image that has the boot gate.
# Anywhere else it'd refuse to boot the first update that brings the gate.
if [[ -z "$sigpolicy" || ! -d /usr/lib/dracut/modules.d/98blossomos-integrity ]]; then
    echo "Not enabling BlossomOS integrity mode for this install"
    sed -i -E '/^options /s/ ?blossomos\.integrity=1//' /boot/loader/entries/*.conf 2>/dev/null || true
fi
%end
EOF

if [[ "$NETINSTALL" != "1" ]]; then
    sed -i \
        -e "s|__BLOSSOMOS_IMAGE_REF__|$IMAGE_REF|" \
        -e "s|__BLOSSOMOS_TRANSPORT__|registry|" \
        /usr/share/anaconda/post-scripts/verify-image.ks \
        /usr/share/anaconda/post-scripts/install-configure-upgrade.ks
fi

tee /usr/share/anaconda/post-scripts/disable-fedora-flatpak.ks <<'EOF'
%post --erroronfail
systemctl disable flatpak-add-fedora-repos.service
%end
EOF

if [[ "$NETINSTALL" == "1" && "$LIVE_SESSION" == "0" ]]; then
    tee /usr/share/anaconda/post-scripts/install-flatpaks.ks <<'EOF'
%post --erroronfail
systemd-tmpfiles --create
flatpak preinstall --system -y --noninteractive
curl -fsSL https://repo.blossomos.org/BLOSSOMOS-GPG-KEY.pub -o /tmp/flatpak-repo-key.asc
flatpak remote-add --system --if-not-exists \
    --gpg-import=/tmp/flatpak-repo-key.asc \
    blossomos https://forge.arcstore.net/flatpak
rm -f /tmp/flatpak-repo-key.asc
flatpak update -y
flatpak update --appstream
sync
sleep 3
flatpak install --system -y --noninteractive blossomos \
    org.freedesktop.Platform.Icontheme.BlossomUI \
    org.gtk.Gtk3theme.BlossomUI \
    org.kde.KStyle.BlossomUI//5.15-24.08 \
    org.kde.KStyle.BlossomUI//6.9 \
    org.kde.KStyle.BlossomUI//6.10 \
    org.kde.KStyle.BlossomUI//6.11
flatpak install blossomos net.imput.helium -y --noninteractive
sync
%end
EOF
else
    tee /usr/share/anaconda/post-scripts/install-flatpaks.ks <<'EOF'
%post --erroronfail --nochroot
deployment="$(ostree rev-parse --repo=/mnt/sysimage/ostree/repo ostree/0/1/0)"
target="/mnt/sysimage/ostree/deploy/default/deploy/$deployment.0/var/lib/"
mkdir -p "$target"
rsync -aAXUHKP /var/lib/flatpak_original/ "$target/flatpak"
sync
%end
EOF
fi

tee /usr/share/anaconda/post-scripts/configure-grub.ks <<'EOF'
%post --erroronfail
set -oue pipefail

grub_defaults="/etc/default/grub"
touch "$grub_defaults"

set_grub_default() {
    if grep -q "^$1=" "$grub_defaults"; then
        sed -i "s|^$1=.*|$1=$2|" "$grub_defaults"
    else
        echo "$1=$2" >>"$grub_defaults"
    fi
}

set_grub_default GRUB_ENABLE_BLSCFG true

set_grub_default GRUB_CMDLINE_LINUX_DEFAULT '"quiet splash"'
set_grub_default GRUB_GFXPAYLOAD_LINUX keep

set_grub_default GRUB_DISABLE_OS_PROBER false

self_dev="$(findmnt -no SOURCE / 2>/dev/null || true)"
self_dev="${self_dev%%[*}"
other_os="$(os-prober 2>/dev/null || true)"
if [[ -n "$self_dev" && -n "$other_os" ]]; then
    other_os="$(grep -v "^${self_dev}:" <<<"$other_os" || true)"
fi

if [[ -n "$other_os" ]]; then
    echo "Other operating systems detected, enabling the GRUB menu:"
    echo "$other_os"
    set_grub_default GRUB_TIMEOUT 5
    set_grub_default GRUB_TIMEOUT_STYLE menu
    for grubenv in /boot/grub2/grubenv /boot/efi/EFI/fedora/grubenv; do
        if [[ -f "$grubenv" ]]; then
            grub2-editenv "$grubenv" unset menu_auto_hide || true
        fi
    done
else
    set_grub_default GRUB_TIMEOUT 0
    set_grub_default GRUB_TIMEOUT_STYLE hidden
fi

grub_cfg="/boot/grub2/grub.cfg"
if [[ ! -f "$grub_cfg" ]]; then
    grub_cfg="/boot/efi/EFI/fedora/grub.cfg"
fi
grub2-mkconfig -o "$grub_cfg" || true
%end
EOF

curl -f --retry 15 -Lo /etc/sb_pubkey.der "$sbkey"
curl -f --retry 15 -Lo /etc/sb_pubkey_ublue.der "$sbkey_ublue"

tee /usr/share/anaconda/post-scripts/secureboot-enroll-key.ks <<'EOF'
%post --erroronfail --nochroot
set -oue pipefail

readonly ENROLLMENT_PASSWORD="blossomos"
readonly SECUREBOOT_KEY="/etc/sb_pubkey.der"
readonly SECUREBOOT_KEY_UBLUE="/etc/sb_pubkey_ublue.der"

if [[ ! -d "/sys/firmware/efi" ]]; then
    echo "EFI mode not detected. Skipping key enrollment."
    exit 0
fi

if [[ ! -f "$SECUREBOOT_KEY" ]]; then
    echo "Secure boot key not provided: $SECUREBOOT_KEY"
    exit 0
fi

SYS_ID="$(cat /sys/devices/virtual/dmi/id/product_name)"
if [[ ":Jupiter:Galileo:" =~ ":$SYS_ID:" ]]; then
    echo "Steam Deck hardware detected. Skipping key enrollment."
    exit 0
fi

# custom's kernel and nvidia-legacy's driver need BlossomOS' key; enroll it
# too if the flavor can't be read, since leaving it out there won't boot
FLAVOR="$(sed -n 's/.*"image-flavor": *"\([^"]*\)".*/\1/p' /mnt/sysimage/ostree/deploy/*/deploy/*/usr/share/ublue-os/image-info.json 2>/dev/null | head -n1 || :)"
KEYS=()
[[ -f "$SECUREBOOT_KEY_UBLUE" ]] && KEYS+=("$SECUREBOOT_KEY_UBLUE")
if [[ "$FLAVOR" != "main" && "$FLAVOR" != "nvidia-open" ]] || (( ${#KEYS[@]} == 0 )); then
    KEYS+=("$SECUREBOOT_KEY")
fi

mokutil --timeout -1 || :
echo -e "$ENROLLMENT_PASSWORD\n$ENROLLMENT_PASSWORD" | mokutil --import "${KEYS[@]}" || :
%end
EOF
