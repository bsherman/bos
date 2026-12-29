#!/usr/bin/env bash

set ${SET_X:+-x} -eou pipefail

# Leave future sysexts out of nano even before they are available. Keep
# ZFS in the base for now so existing data pools still work.
packages=(tailscale)
if [[ "$(rpm -E '%{_arch}')" == x86_64 ]]; then
    packages+=(intel-compute-runtime)
fi

# DNF also removes dependencies that no installed package still needs.
"${DNF}" remove -y --setopt=clean_requirements_on_remove=True "${packages[@]}"
rm -f /etc/yum.repos.d/tailscale.repo

# The libvirt sysext needs this SELinux policy for virtual TPMs. A sysext only
# adds to /usr, so it cannot install the policy. The package requires swtpm.
"${DNF}" install -y swtpm-selinux

# Wi-Fi and its firmware must be in the image: drivers can ask for firmware
# before extensions are merged, and a host with only Wi-Fi could not download
# them. These are the packages uCore's install-ucore.sh adds for Wi-Fi, plus
# three that they pull in and Wi-Fi needs.
wifi_packages=(
    NetworkManager-wifi
    atheros-firmware
    brcmfmac-firmware
    iwlegacy-firmware
    iwlwifi-dvm-firmware
    iwlwifi-mld-firmware
    iwlwifi-mvm-firmware
    mt7xxx-firmware
    nxpwireless-firmware
    realtek-firmware
    tiwilink-firmware
    wireless-regdb
    wpa_supplicant
)
"${DNF}" install -y "${wifi_packages[@]}"

# Let extensions require nano and its Fedora release.
echo "SYSEXT_LEVEL=ucore-$(rpm -E %fedora)" >> /usr/lib/os-release

for package in "${packages[@]}"; do
    if rpm -q "$package" >/dev/null; then
        echo "Unexpected package in ucore-nano: $package" >&2
        exit 1
    fi
done

echo "Checking required ucore-nano packages..."
rpm -q bootc podman cockpit-system cockpit-ostree firewalld tuned \
    open-vm-tools qemu-guest-agent zfs kmod-zfs ublue-os-ucore-addons \
    ublue-os-signing "${wifi_packages[@]}"
rpm -q --whatprovides kernel-uname-r

# The swtpm-selinux scriptlet ignores errors.
echo "Checking required SELinux modules..."
for module in swtpm swtpm_libvirt swtpm_svirt; do
    if ! semodule -lfull | grep -E "^200 +$module +pp"; then
        echo "Missing SELinux module in ucore-nano: $module" >&2
        exit 1
    fi
done
