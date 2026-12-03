#!/bin/sh
# The reference setup in docs/mirror.md and the site's mirroring guide
# copies .gitissuez and .github/workflows/issuez.yml word for word: each
# copy must still be what the files say. Run from the repository's root.
set -eu
wf=.github/workflows/issuez.yml
[ -f "$wf" ] || { echo "no $wf: nothing to check"; exit 0; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
for doc in docs/mirror.md site/content/docs/guides/mirror.smd; do
    # The first ```ini and ```yaml blocks after the reference setup's heading.
    awk -v dir="$tmp" '
        /[Tt]he reference setup/ && !seen { seen = 1 }
        seen && /^```ini$/ && !ini { into = dir "/ini"; ini = 1; next }
        seen && /^```yaml$/ && !yaml { into = dir "/yaml"; yaml = 1; next }
        into && /^```$/ { into = ""; next }
        into { print > into }
    ' "$doc"
    diff -u .gitissuez "$tmp/ini" || { echo "::error file=$doc::its .gitissuez differs from .gitissuez"; fail=1; }
    diff -u "$wf" "$tmp/yaml" || { echo "::error file=$doc::its workflow differs from $wf"; fail=1; }
    rm -f "$tmp/ini" "$tmp/yaml"
done
exit "$fail"
