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
# reaches issuez-host through sshd's SetEnv. Only digits get through.
mkdir -p /etc/ssh/sshd_config.d
limit=${ISSUEZ_HOST_MAX_OBJECT_BYTES:-}
case $limit in
    '') rm -f /etc/ssh/sshd_config.d/issuez.conf ;;
    *[!0-9]*)
        echo "ISSUEZ_HOST_MAX_OBJECT_BYTES must be a number of bytes" >&2
        exit 1
        ;;
    *) echo "SetEnv ISSUEZ_HOST_MAX_OBJECT_BYTES=$limit" >/etc/ssh/sshd_config.d/issuez.conf ;;
esac

# sshd needs an absolute path to re-execute itself.
exec /usr/sbin/sshd -D -e "$@"
