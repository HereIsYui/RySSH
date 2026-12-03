#!/bin/sh
case "${SSH_ASKPASS_PROMPT:-}" in confirm|none) exit 1 ;; esac
[ "$#" -eq 1 ] && [ -n "$RYSSH_PASSWORD_PROMPT" ] || exit 1
case "$1" in "$RYSSH_PASSWORD_PROMPT"|"$RYSSH_PASSWORD_PROMPT ") ;; *) exit 1 ;; esac
exec "$RYSSH_CREDENTIAL_HELPER" --ssh-credential askpass "$RYSSH_PASSWORD_ACCOUNT"
