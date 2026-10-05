# A minimal SSH server whose only job is to tunnel to the database.
# Built here rather than taken from an image so every setting is visible in this
# directory. Rebuild regularly for OpenSSH security updates: docs/runbook-bastion.md.
FROM alpine:3.24.2

# One shared account for everyone. Who connected is recorded by key
# fingerprint in the log, and the database login is personal anyway.
# Alpine creates accounts locked ("!"), which sshd refuses even for key logins;
# "*" means "no password", which is what we want.
RUN apk add --no-cache openssh-server \
 && adduser -D -s /bin/sh tunnel \
 && sed -i 's/^tunnel:!/tunnel:*/' /etc/shadow

COPY sshd_config /etc/ssh/sshd_config
COPY --chmod=755 authorized-keys.sh entrypoint.sh /usr/local/bin/

EXPOSE 2222
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
