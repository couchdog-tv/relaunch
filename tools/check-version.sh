#!/bin/sh
# That the release's version is said the same everywhere: relaunch.sh's second line and its RELAUNCH_RELEASE, and
# gradle.properties' version (the jar's manifest). With a tag (v1.2.3), that it's that version too. CI and each release.
set -eu
cd "$(dirname "$0")/.."
version=$(sed -n 's/^version=//p' gradle.properties)
[ -n "$version" ] || { echo "gradle.properties says no version" >&2; exit 1; }
header=$(sed -n '2s/^# relaunch \([^ ]*\) .*/\1/p' relaunch.sh)
release=$(sed -n 's/^RELAUNCH_RELEASE=//p' relaunch.sh)
[ "$header" = "$version" ] || { echo "relaunch.sh's second line says $header, gradle.properties $version" >&2; exit 1; }
[ "$release" = "$version" ] || { echo "relaunch.sh's RELAUNCH_RELEASE is $release, gradle.properties $version" >&2; exit 1; }
if [ $# -gt 0 ]; then
    [ "$1" = "v$version" ] || { echo "the tag is $1, and this is version $version" >&2; exit 1; }
fi
echo "version $version"
