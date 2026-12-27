#!/usr/bin/env bash

set ${SET_X:+-x} -eou pipefail

# These extensions require nano's SYSEXT_LEVEL, so only nano may offer them.
# Renovate updates this revision; see .github/renovate.json.
bos_sysexts_rev="438949f632e2d4066c54a1180823f8ef1153bb94"

defs=/usr/lib/sysupdate.bos.d
workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT

/ctx/build_scripts/github-release-url.sh \
    bsherman/bos-sysexts \
    --snapshot "${bos_sysexts_rev}" \
    -o "${workdir}/bos-sysexts.tar.gz"
tar -xzf "${workdir}/bos-sysexts.tar.gz" -C "${workdir}" --strip-components=1

install -d "${defs}"
install -m 0644 "${workdir}"/sysupdate.bos.d/*.feature \
    "${workdir}"/sysupdate.bos.d/*.transfer "${defs}/"

# updex must offer exactly what this revision lists for nano, all disabled.
# Each line of the list is "<extension> <architectures> <features...>".
echo "Checking bOS extension definitions..."
offered="$(updex features list --component bos --json)"
diff -u --label extensions.list --label updex \
    <(grep -v '^#' "${workdir}/extensions.list" |
        while read -r extension _ features; do
            for feature in ${features}; do
                echo "${feature} ${extension} off"
            done
        done | sort) \
    <(jq -r '.[] | .name as $feature
        | (if .enabled then "on" else "off" end) as $state
        | (.transfers // ["(nothing)"])[]
        | "\($feature) \(.) \($state)"' <<<"${offered}" | sort)
