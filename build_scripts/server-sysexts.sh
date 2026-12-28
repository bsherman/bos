#!/usr/bin/env bash

set ${SET_X:+-x} -eou pipefail

# The dev extension only works with the base image's glibc.
glibc="$(rpm -q glibc)"
if [[ "${glibc}" != "${BASE_GLIBC}" ]]; then
    echo "glibc changed from ${BASE_GLIBC} to ${glibc}" >&2
    exit 1
fi

# Let extensions require uCore and its Fedora release. Nano already did this
# in server-nano.sh.
if [[ "${IMAGE}" != ucore-nano ]]; then
    echo "SYSEXT_LEVEL=ucore-$(rpm -E %fedora)" >>/usr/lib/os-release
fi

# Renovate updates this revision; see .github/renovate.json.
bos_sysexts_rev="48840becc52933d529951f0aa1d4be99f4e8fb20"

defs=/usr/lib/sysupdate.bos.d
workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT

/ctx/build_scripts/github-release-url.sh \
    bsherman/bos-sysexts \
    --snapshot "${bos_sysexts_rev}" \
    -o "${workdir}/bos-sysexts.tar.gz"
tar -xzf "${workdir}/bos-sysexts.tar.gz" -C "${workdir}" --strip-components=1

# Nano offers every extension. Other images already have packages that some of
# them would replace, so those only offer dev and debug. Both need the perl
# extension, unless the image has its own Perl, which perl would replace.
files=("${workdir}"/sysupdate.bos.d/*.{feature,transfer})
wanted="."
if [[ "${IMAGE}" != ucore-nano ]]; then
    files=("${workdir}"/sysupdate.bos.d/{dev,debug}.{feature,transfer})
    wanted="^(dev|debug) "
    if rpm -q perl-libs >/dev/null; then
        wanted+="(?!perl )"
    else
        files+=("${workdir}/sysupdate.bos.d/perl.transfer")
    fi
fi
install -d "${defs}"
install -m 0644 "${files[@]}" "${defs}/"

# updex must offer exactly what this revision lists for the wanted features,
# all disabled. Each line of the list is
# "<extension> <architectures> <features...>".
echo "Checking bOS extension definitions..."
offered="$(updex features list --component bos --json)"
diff -u --label extensions.list --label updex \
    <(grep -v '^#' "${workdir}/extensions.list" |
        while read -r extension _ features; do
            for feature in ${features}; do
                echo "${feature} ${extension} off"
            done
        done | grep -P "${wanted}" | sort) \
    <(jq -r '.[] | .name as $feature
        | (if .enabled then "on" else "off" end) as $state
        | (.transfers // ["(nothing)"])[]
        | "\($feature) \(.) \($state)"' <<<"${offered}" | sort)

# The public key that signs the bos-sysexts releases. updex reads only the
# first of these files that exists, so nothing else may provide either.
key_fingerprint="F9BADF4FAA3C481532AE7E7D6429F5D0E5DDAACA"
keyring=/usr/lib/systemd/import-pubring.gpg
for path in /etc/systemd/import-pubring.gpg "${keyring}"; do
    # -L also finds a link to a missing file, which -e does not.
    if [[ -e "${path}" || -L "${path}" ]]; then
        echo "${path} already exists: $(rpm -qf "${path}" || true)" >&2
        exit 1
    fi
done

export GNUPGHOME="${workdir}"
gpg --dearmor </ctx/bos-sysexts-signing.pub.asc >"${keyring}"
chmod 0644 "${keyring}"

# A second key, or a subkey, would add another fingerprint.
echo "Checking the extension signing key..."
diff -u --label expected --label "${keyring}" \
    <(echo "${key_fingerprint}") \
    <(gpg --show-keys --with-colons "${keyring}" |
        awk -F: '$1 == "fpr" { print $10 }')
