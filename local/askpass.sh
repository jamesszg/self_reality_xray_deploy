#!/bin/sh
# SSH_ASKPASS helper: prints the password supplied through $VPS_SSH_PASS.
# The password itself is never stored on disk.
printf '%s\n' "$VPS_SSH_PASS"
