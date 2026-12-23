#!/usr/bin/env bash

set ${SET_X:+-x} -eou pipefail

echo "Changes shared between Desktop and Server..."

/ctx/build_scripts/github-release-install.sh frostyard/updex "$(uname -m).rpm"

# copy system files
rsync -rvK /ctx/system_files/shared/ /

systemctl preset reload-sysext.service updex-update.timer
