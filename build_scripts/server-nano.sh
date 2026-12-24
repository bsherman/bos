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
    ublue-os-signing
rpm -q --whatprovides kernel-uname-r
