#!/usr/bin/env bash
# Print an SSH agent socket whose agent holds a key.
# keychain's agent comes first: it lives as long as the machine, while sshd's
# forwarded sockets in ~/.ssh/agent die with their login, which can be a
# second-long `ssh -A` from another machine. Those are the fallback (newest
# first; sshd can leave dead ones behind, so each is tried), e.g. after a
# reboot before the keychain is unlocked.
set -euo pipefail

for sock in "$HOME"/.keychain/*.s $(ls -t "$HOME"/.ssh/agent/s.* 2>/dev/null); do
  if SSH_AUTH_SOCK=$sock ssh-add -l >/dev/null 2>&1; then
    echo "$sock"
    exit 0
  fi
done
exit 1
