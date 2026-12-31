#!/bin/sh
# Checks that HEAD is ready to be tagged vVERSION: build.zig.zon has the
# version, the install examples name it, and CHANGELOG.md and the site's
# release log have an entry for it
# dated the day HEAD was committed (in some time zone, so a commit late in
# the evening may carry the next day). release.yml runs it on the tag; run
# it before tagging: sh tools/check-release.sh X.Y.Z
set -eu
[ $# -eq 1 ] || { echo "usage: $0 X.Y.Z" >&2; exit 2; }
version=$1
# It goes into sed's patterns: digits, dots and a plain pre-release only.
printf '%s\n' "$version" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?' ||
    { echo "error: $version is not X.Y.Z" >&2; exit 2; }
fail=0
error() { echo "::error file=$1::$2"; fail=1; }

zon=$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' build.zig.zon)
[ "$zon" = "$version" ] || error build.zig.zon "the version is $zon, not $version"

# HEAD's day, from the earliest time zone (UTC-12) to the latest (UTC+14).
# The two can be two days apart, with UTC's day between them.
t=$(git log -1 --format=%ct HEAD)
day() { TZ=$1 date -d "@$t" +%F 2>/dev/null || TZ=$1 date -r "$t" +%F; }
earliest=$(day Etc/GMT+12)
utc=$(day UTC)
latest=$(day Etc/GMT-14)

check_date() { # file, date found
    if [ -z "$2" ]; then
        error "$1" "no entry for $version"
    elif [ "$2" != "$earliest" ] && [ "$2" != "$utc" ] && [ "$2" != "$latest" ]; then
        error "$1" "$version is dated $2; HEAD was committed on $earliest to $latest"
    fi
}
re=$(printf '%s' "$version" | sed 's/\./\\./g')
check_date CHANGELOG.md \
    "$(sed -n "s/^## \[$re\] - \([0-9-]*\)\$/\1/p" CHANGELOG.md)"
check_date site/content/log.smd \
    "$(sed -n "s/^# \[v$re\].*data('date', *'\([0-9-]*\)').*/\1/p" site/content/log.smd)"

# The install examples name it (README.md's stayed at 0.8.0 for a while).
for f in README.md install.sh bindings/go/README.md; do
    grep -q "$re" "$f" || error "$f" "its examples don't name $version"
done

exit "$fail"
