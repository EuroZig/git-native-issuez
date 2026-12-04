# issuez-host: issuez repositories over SSH. Anyone can read; users push
# issues and comments under the posting rules.
#
# `zig build container` cross-compiles issuez-host (static, Linux) and
# builds this from a directory holding it and the files beside this one.

FROM alpine:3.22
RUN apk add --no-cache git openssh-server su-exec \
 # The one login. `*`, not alpine's locked `!`: sshd refuses locked
 # accounts even for keys.
 && adduser -D -h /home/git -s /bin/sh git \
 && echo 'git:*' | chpasswd -e \
 && rm -f /etc/ssh/ssh_host_*
# Owned by root and not writable by others: sshd checks the
# AuthorizedKeysCommand before running it.
COPY --chmod=0755 issuez-host /usr/local/bin/issuez-host
COPY --chmod=0644 sshd_config /etc/ssh/sshd_config
COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint
VOLUME /data
EXPOSE 22
ENTRYPOINT ["/usr/local/bin/entrypoint"]
