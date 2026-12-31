#!/bin/sh
# Points .github/workflows/issuez.yml (this repository's own issues,
# mirrored by issuez-sync) at git-native-issuez VERSION, and the copies of
# it in docs/mirror.md and the site's mirroring guide with it. Only once the
# release is out: the workflow's runs install the version it names. The
# release workflow runs it after publishing (its pin job); by hand, from the
# repository's root: sh tools/pin-workflow.sh X.Y.Z
set -eu
[ $# -eq 1 ] || { echo "usage: $0 X.Y.Z" >&2; exit 2; }
version=$1
# It goes into sed's replacement: digits and dots only, no pre-release
# (mirrors run releases).
printf '%s\n' "$version" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+' ||
    { echo "error: $version is not X.Y.Z" >&2; exit 2; }
for f in .github/workflows/issuez.yml docs/mirror.md site/content/docs/guides/mirror.smd; do
    grep -Eq "^ +version: '[0-9]+\.[0-9]+\.[0-9]+'\$" "$f" ||
        { echo "error: $f pins no version" >&2; exit 1; }
    sed -E "s/^( +version: ')[0-9]+\.[0-9]+\.[0-9]+('\$)/\1$version\2/" "$f" > "$f.pin"
    mv "$f.pin" "$f"
done
sh tools/check-reference-setup.sh
