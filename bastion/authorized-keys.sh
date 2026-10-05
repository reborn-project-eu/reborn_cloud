#!/bin/sh
# Called by sshd at every login attempt; prints the public keys allowed in.
# Each /keys/*.pub file is one person's key. Nothing is cached, so adding or
# deleting a file takes effect at the next login, without a restart.
cat /keys/*.pub 2>/dev/null
exit 0
