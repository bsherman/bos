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

# Tie tightly coupled extensions to nano's Fedora release.
fedora_version=$(rpm -E '%fedora')
if [[ ! "$fedora_version" =~ ^[0-9]+$ ]]; then
    printf 'Invalid Fedora version: %s\n' "$fedora_version" >&2
    exit 1
fi
os_release=/usr/lib/os-release
sed -i '/^SYSEXT_LEVEL=/d' "$os_release"
printf 'SYSEXT_LEVEL=ucore-%s\n' "$fedora_version" >> "$os_release"
grep -Fx "SYSEXT_LEVEL=ucore-$fedora_version" "$os_release"

for package in "${packages[@]}"; do
    if rpm -q "$package" >/dev/null; then
        echo "Unexpected package in ucore-nano: $package" >&2
        exit 1
    fi
done

echo "Checking required ucore-nano packages..."
rpm -q bootc podman cockpit-system cockpit-ostree firewalld tuned \
    open-vm-tools qemu-guest-agent zfs kmod-zfs ublue-os-ucore-addons \
    ublue-os-signing
rpm -q --whatprovides kernel-uname-r
