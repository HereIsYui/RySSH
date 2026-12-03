#!/bin/sh
here=$(dirname "$0")
if [ -n "$RYSSH_PASSWORD_ACCOUNT" ] && "$here/local-password-askpass.sh" "$@"; then exit 0; fi
exec "$here/../../../MacOS/RySSH" --ssh-askpass "$1"
