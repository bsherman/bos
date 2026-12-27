#!/usr/bin/bash

set -eou pipefail

# Changes
case "${IMAGE}" in
"bluefin"*)
    echo "::group:: ===Desktop Changes==="
    /ctx/build_scripts/desktop-changes.sh
    echo "::endgroup::"

    echo "::group:: ===Desktop Packages==="
    /ctx/build_scripts/desktop-packages.sh
    echo "::endgroup::"
    ;;
"bazzite"*)
    echo "::group:: ===Desktop Changes==="
    /ctx/build_scripts/desktop-changes.sh
    echo "::endgroup::"

    echo "::group:: ===Desktop Packages==="
    /ctx/build_scripts/desktop-packages.sh
    echo "::endgroup::"
    ;;
"ucore"*)
    # server-sysexts.sh checks that no package has replaced the base's glibc.
    BASE_GLIBC="$(rpm -q glibc)"
    export BASE_GLIBC

    echo "::group:: ===Server Changes==="
    /ctx/build_scripts/server-changes.sh
    echo "::endgroup::"
    ;;
esac

# Common
if [[ "${IMAGE}" == ucore-nano ]]; then
    echo "::group:: ===Nano Packages==="
    /ctx/build_scripts/server-nano.sh
else
    echo "::group:: ===Server Packages==="
    /ctx/build_scripts/server-packages.sh
fi
echo "::endgroup::"

#echo "::group:: ===Branding Changes==="
#/ctx/build_scripts/branding.sh
#echo "::endgroup::"

echo "::group:: ===Shared Changes==="
/ctx/build_scripts/shared-changes.sh
echo "::endgroup::"

if [[ "${IMAGE}" == ucore* ]]; then
    echo "::group:: ===Extension Definitions==="
    /ctx/build_scripts/server-sysexts.sh
    echo "::endgroup::"
fi

echo "::group:: ===Container Signing==="
/ctx/build_scripts/signing.sh
echo "::endgroup::"

# Clean Up
echo "::group:: ===Cleanup==="
/ctx/build_scripts/cleanup.sh
echo "::endgroup::"
