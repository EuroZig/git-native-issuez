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

# sshd gives sessions a bare environment: the size limit of attachments
# and the numbering switch reach issuez-host through sshd's SetEnv. Only
# digits, and on or off, get through.
mkdir -p /etc/ssh/sshd_config.d
setenv=""
limit=${ISSUEZ_HOST_MAX_OBJECT_BYTES:-}
case $limit in
    '') ;;
    *[!0-9]*)
        echo "ISSUEZ_HOST_MAX_OBJECT_BYTES must be a number of bytes" >&2
        exit 1
        ;;
    *) setenv="$setenv ISSUEZ_HOST_MAX_OBJECT_BYTES=$limit" ;;
esac
numbers=${ISSUEZ_HOST_NUMBERS:-}
case $numbers in
    '') ;;
    on | off) setenv="$setenv ISSUEZ_HOST_NUMBERS=$numbers" ;;
    *)
        echo "ISSUEZ_HOST_NUMBERS must be on or off" >&2
        exit 1
        ;;
esac
if [ -n "$setenv" ]; then
    echo "SetEnv$setenv" >/etc/ssh/sshd_config.d/issuez.conf
else
    rm -f /etc/ssh/sshd_config.d/issuez.conf
fi

# sshd needs an absolute path to re-execute itself.
exec /usr/sbin/sshd -D -e "$@"
