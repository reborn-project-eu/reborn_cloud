#!/bin/sh
# Create the server's host key on first start; it lives in a volume, so it
# survives rebuilds and the fingerprint people have accepted stays valid.
set -e
key=/etc/ssh/hostkeys/ssh_host_ed25519_key
[ -f "$key" ] || ssh-keygen -q -t ed25519 -N '' -C bastion -f "$key"
echo "bastion host key: $(ssh-keygen -lf "$key.pub")"
exec /usr/sbin/sshd -D -e
