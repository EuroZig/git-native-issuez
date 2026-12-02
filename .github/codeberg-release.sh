#!/usr/bin/env bash
# The minimal builds and SHA256SUMS of the GitHub releases named (v0.6.0
# ...) as releases of codeberg.org/EuroZig/issuez-sync, tagged
# git-native-issuez-v<version>: issuez-sync installs them from there when
# GitHub is down. Binaries only, no source code. Each is checked against
# SHA256SUMS before it goes up; a release a stopped run left without all
# its files gets the rest. Needs GH_TOKEN (reading) and CODEBERG_TOKEN
# (writing that repository).
set -euo pipefail

src=EuroZig/git-native-issuez
api=https://codeberg.org/api/v1/repos/EuroZig/issuez-sync
auth=(-H "Authorization: token $CODEBERG_TOKEN")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
command -v sha256sum >/dev/null || sha256sum() { shasum -a 256 "$@"; }

for tag in "$@"; do
    [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "::error::not a release: $tag"; exit 1; }
    copy=git-native-issuez-$tag
    dir="$tmp/$tag"
    mkdir -p "$dir"
    gh release download "$tag" -R "$src" -D "$dir" -p 'git-native-issuez-*-minimal-*' -p SHA256SUMS
    (cd "$dir" && for f in git-native-issuez-*-minimal-*; do
        want=$(awk -v f="$f" '$2 == f || $2 == "*" f { print $1 }' SHA256SUMS)
        got=$(sha256sum "$f" | cut -d' ' -f1)
        [[ "$want" =~ ^[0-9a-f]{64}$ ]] && [ "$want" = "$got" ] ||
            { echo "::error::$tag: $f does not match SHA256SUMS"; exit 1; }
    done)

    code=$(curl -sS "${auth[@]}" -o "$tmp/release.json" -w '%{http_code}' \
        "$api/releases/tags/$copy")
    if [ "$code" = 404 ]; then
        notes="The CLI-only (minimal) builds of git-native-issuez ${tag#v} and their"
        notes+=" SHA256SUMS, copied from https://github.com/$src/releases/tag/$tag,"
        notes+=" where they are built and signed. issuez-sync installs them from"
        notes+=" here when GitHub is down. No source code here: see GitHub."
        jq -n --arg t "$copy" --arg n "git-native-issuez ${tag#v}" --arg b "$notes" \
            '{tag_name: $t, target_commitish: "main", name: $n, body: $b}' |
            curl -fsS "${auth[@]}" -H 'Content-Type: application/json' \
                -X POST "$api/releases" -d @- >"$tmp/release.json"
        echo "Made the release $copy"
    elif [ "$code" != 200 ]; then
        echo "::error::$copy: HTTP $code"
        cat "$tmp/release.json"
        exit 1
    fi
    id=$(jq -r .id "$tmp/release.json")
    for f in "$dir"/*; do
        name=$(basename "$f")
        jq -e --arg n "$name" '[.assets[]?.name] | index($n)' "$tmp/release.json" >/dev/null &&
            continue
        curl -fsS "${auth[@]}" -X POST "$api/releases/$id/assets?name=$name" \
            -F "attachment=@$f" >/dev/null
        echo "  uploaded $name"
    done
done
