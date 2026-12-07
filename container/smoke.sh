#!/bin/sh
# `zig build test-container`: starts the image with a new data volume and
# drives it over real ssh. Needs docker, ssh, ssh-keygen and git.
#
#   container/smoke.sh <git-issue> [<image>]     image default issuez-host:latest
#
# With SMOKE_PORT set, it drives a server that is already running there
# instead (SMOKE_USER, default git, and SMOKE_ADMIN_KEY, the admin's
# private key, which that server was set up with): the same checks, for
# trying sshd_config without docker.
#
# An admin creates a repository by pushing to it; a user clones it, and
# their first push registers their key; a push the policy forbids is
# refused; whoami answers over ssh.
set -eu
git_issue=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
image=${2:-issuez-host:latest}
work=$(mktemp -d)
container=
cleanup() {
    if [ -n "$container" ]; then
        docker rm -f "$container" >/dev/null 2>&1 || true
        # The volume's files belong to the container's git user.
        docker run --rm -v "$work:/w" --entrypoint rm "$image" -rf /w/data >/dev/null 2>&1 || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

ssh-keygen -q -t ed25519 -N '' -C alice -f "$work/alice"
user=${SMOKE_USER:-git}
# The server's numbers name it by its hostname: issuez:<hostname>/p#1.
# Against a running server (SMOKE_PORT), SMOKE_HOSTNAME is its hostname.
if [ -n "${SMOKE_PORT:-}" ]; then
    port=$SMOKE_PORT
    host=${SMOKE_HOSTNAME:-'[^ ]*'}
    cp "$SMOKE_ADMIN_KEY" "$work/admin"
else
    host=issues.smoke.test
    ssh-keygen -q -t ed25519 -N '' -C admin -f "$work/admin"
    mkdir "$work/data"
    container=$(docker run -d --hostname "$host" -p 127.0.0.1::22 -v "$work/data:/data" \
        -e ISSUEZ_ADMIN_EMAIL=admin@example.org \
        -e ISSUEZ_ADMIN_KEY="$(cat "$work/admin.pub")" \
        "$image")
    port=$(docker port "$container" 22/tcp | head -n1 | sed 's/.*://')
fi
url="ssh://$user@127.0.0.1:$port"

ssh_as() {
    key=$1; shift
    ssh -q -p "$port" -i "$work/$key" -o IdentitiesOnly=yes -o BatchMode=yes \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$user@127.0.0.1" "$@"
}
# git as a user: their key, their email, a clean config.
git_as() {
    key=$1; email=$2; shift 2
    GIT_SSH_COMMAND="ssh -q -i $work/$key -o IdentitiesOnly=yes -o BatchMode=yes \
-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    GIT_AUTHOR_NAME=$key GIT_AUTHOR_EMAIL=$email \
    GIT_COMMITTER_NAME=$key GIT_COMMITTER_EMAIL=$email \
    "$@"
}

# Up when ssh answers.
tries=0
until ssh_as admin help >/dev/null 2>&1; do
    tries=$((tries + 1))
    if [ $tries -ge 30 ]; then
        [ -n "$container" ] && docker logs "$container" >&2
        fail "sshd didn't come up"
    fi
    sleep 1
done
echo "ok: sshd is up on port $port"

ssh_as admin whoami | grep -q 'admin@example.org  (primary)' || fail "whoami for the admin"
echo "ok: whoami"

# The admin creates p.git by pushing an issue to it.
git_as admin admin@example.org git init -q "$work/admin-repo"
(cd "$work/admin-repo" && git_as admin admin@example.org "$git_issue" create "First" >/dev/null)
out=$(cd "$work/admin-repo" && git_as admin admin@example.org \
    git push "$url/p.git" 'refs/issues/*:refs/issues/*' 2>&1) || fail "create by push: $out"
echo "$out" | grep -q 'Created p.git' || fail "no 'Created': $out"
echo "$out" | grep -q "remote: $host#1 is issue" || fail "no number for the import: $out"
echo "ok: push-to-create, and the import gets numbers"

# A user clones it; their first push registers their key.
git_as alice alice@example.org git clone -q "$url/p.git" "$work/alice-repo" 2>/dev/null
cd "$work/alice-repo"
git_as alice alice@example.org git fetch -q origin '+refs/issues/*:refs/issues/*'
git_as alice alice@example.org "$git_issue" create "Second" >/dev/null
out=$(git_as alice alice@example.org git push origin 'refs/issues/*:refs/issues/*' 2>&1) ||
    fail "first push: $out"
echo "$out" | grep -q 'Registered your key as ID 2' || fail "no registration: $out"
echo "$out" | grep -q "remote: $host#2 is issue" || fail "no number: $out"
echo "ok: a first push registers, and its issue gets a number"

# The policy: users don't push code.
git_as alice alice@example.org git commit -q --allow-empty -m code
if out=$(git_as alice alice@example.org git push origin HEAD:refs/heads/main 2>&1); then
    fail "a user pushed code"
fi
echo "$out" | grep -q "doesn't let users do refs" || fail "wrong refusal: $out"
echo "ok: the policy refuses a code push"

ssh_as alice 'sh -c id' >/dev/null 2>&1 && fail "a shell command ran"
echo "ok: no shell"

# Attachments: git-lfs over the same ssh. git-lfs runs in a client
# container, with this git-issue (static), on the host's network.
cat >"$work/attachments.sh" <<'CLIENT'
set -eu
apk add -q git git-lfs openssh-client >/dev/null
export HOME=/tmp/home GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME"
git lfs install --skip-repo >/dev/null
as() {
    export GIT_SSH_COMMAND="ssh -q -i /w/$1 -o IdentitiesOnly=yes -o BatchMode=yes \
-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
    export GIT_AUTHOR_NAME=$1 GIT_AUTHOR_EMAIL=$2 GIT_COMMITTER_NAME=$1 GIT_COMMITTER_EMAIL=$2
}
# A 1x1 PNG.
echo iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg== |
    base64 -d >/tmp/shot.png

as alice alice@example.org
git clone -q "$URL/p.git" /tmp/a
cd /tmp/a
git issue sync origin >/dev/null
id=$(git issue create "With a screenshot" | sed 's/^Created issue //')
git issue attach add "$id" /tmp/shot.png >/dev/null
git issue sync origin >/dev/null

as admin admin@example.org
git clone -q "$URL/p.git" /tmp/b
cd /tmp/b
git issue sync origin >/dev/null
att=$(git issue attach ls "$id" | awk 'NR==1 {print $1}')
git issue attach cat "$id" "$att" >/tmp/got.png
cmp /tmp/shot.png /tmp/got.png
CLIENT
out=$(docker run --rm --network host -e URL="$url" \
    -v "$work:/w" -v "$git_issue:/usr/local/bin/git-issue:ro" \
    alpine:3.22 sh /w/attachments.sh 2>&1) || fail "attachments: $out"
echo "ok: an image goes up with git issue sync and comes down in another clone"
echo "PASS"
