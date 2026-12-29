#!/bin/bash
# The TUI on reference/issuez-test, from a Debug build.
#
#   ./tui-test.sh                 as it is
#   ./tui-test.sh star            the star notice within half a minute, as for
#                                 a new user; with gh as it is logged in (an
#                                 account that starred already sees nothing)
#   ./tui-test.sh star-browser    the same without gh: the click opens the browser
#   ./tui-test.sh star-ssh        without gh, over "ssh": the URL shows instead
#
# The star modes keep the TUI's state file (tui.zon) under a fresh HOME,
# printed at the end; git and gh keep reading your own configuration.
set -e
mise x -- zig build
cd reference/issuez-test

case "${1:-}" in
"") exec ../../zig-out/bin/git-issue tui ;;
star | star-browser | star-ssh) ;;
*)
    echo "usage: $0 [star | star-browser | star-ssh]" >&2
    exit 2
    ;;
esac

home=$(mktemp -d)
env=(GIT_ISSUE_STAR_NOW=1 HOME="$home" XDG_CONFIG_HOME="$home/.config")
[ -f "$HOME/.gitconfig" ] && env+=(GIT_CONFIG_GLOBAL="$HOME/.gitconfig")
if [ "$1" = star ]; then
    env+=(GH_CONFIG_DIR="${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gh}")
else
    env+=(GH_CONFIG_DIR=/nonexistent GH_TOKEN= GITHUB_TOKEN=)
fi
[ "$1" = star-ssh ] && env+=(SSH_TTY=/dev/null)
env "${env[@]}" ../../zig-out/bin/git-issue tui || true
file=$(find "$home" -name tui.zon)
echo "--- ${file:-tui.zon (not written)}"
[ -n "$file" ] && cat "$file"
