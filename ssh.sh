#!/usr/bin/env sh
# Never prompt: the guest is a local throwaway VM whose host key changes on every
# rebuild, so don't check or save it. BatchMode fails instead of asking for a password.
ssh -i ./config/id_ed25519 -p 2221 \
  -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null \
  -o LogLevel=ERROR \
  -o BatchMode=yes \
  root@localhost
