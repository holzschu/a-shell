#!/bin/sh
# Run in a-Shell with Bash and Zsh installed. Pass cloud to include iCloud.
set -eu
marker=$(mktemp "$HOME/Documents/.worker-cwd.XXXXXX")
trap 'rm -f "$marker"' EXIT
printf '%s\n' host-directory > "$marker"
for shell in bash zsh; do
    command "$shell" -c '
        cd && [ "$PWD" = "$HOME" ] &&
        command grep -qx host-directory "Documents/$1" &&
        { command ls . >/dev/null || echo "HOME listing failed ($?)" >&2; } &&
        command uname -s >/dev/null && echo HOME_OK
    ' "$shell" "${marker##*/}"
    if [ "${1-}" = cloud ]; then
        command "$shell" -c '
            command ls ~cloud >/dev/null &&
            expected=$(command stat -f "%d:%i" ~cloud) && [ -n "$expected" ] &&
            cd ~cloud && actual=$(command stat -f "%d:%i" .) &&
            [ "$actual" = "$expected" ] &&
            [ "$PWD" = ~cloud ] && command uname -s >/dev/null &&
            command ls . >/dev/null && echo CLOUD_OK
        '
    fi
done
