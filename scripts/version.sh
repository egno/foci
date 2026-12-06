#!/bin/bash
# Prints the version to build: the one saved in Resources/Info.plist, or the git tag's when they differ.
# "git describe" tells a build past a release apart from the release itself:
# 1.0.4 on the tagged commit, 1.0.4-2-g1a2b3c4 two commits later, 1.0.4-dirty with uncommitted changes.
set -euo pipefail
cd "$(dirname "$0")/.."

saved=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)
described=$(git describe --tags --match 'v[0-9]*' --dirty 2>/dev/null || true)
described=${described#v}

if [[ -n "$described" && "$described" != "$saved" ]]; then
    echo "$described"
else
    echo "$saved"
fi
