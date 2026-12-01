#!/bin/sh
# The container's entry point: `issuez-host setup` as the git user, then
# sshd. Setup is safe on every start; the first one needs the admin, from
# ISSUEZ_ADMIN_EMAIL and ISSUEZ_ADMIN_KEY (an authorized_keys line).
set -eu

mkdir -p /data
# The volume may come from the host, owned by anyone: git runs everything.
if [ "$(stat -c %U /data)" != git ]; then
    chown -R git:git /data
fi

su-exec git /usr/local/bin/issuez-host setup

# sshd needs an absolute path to re-execute itself.
exec /usr/sbin/sshd -D -e "$@"
