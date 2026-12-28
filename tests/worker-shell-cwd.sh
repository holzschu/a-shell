#!/bin/sh
# Run in a-Shell with the Bash and Zsh packages installed. Pass cloud to
# include an existing iCloud bookmark. Each child must return to the shell.
set -eu
for shell in bash zsh; do
    command "$shell" -c '
        cd && [ "$PWD" = "$HOME" ] && command ls . >/dev/null &&
        command uname -s >/dev/null && echo HOME_OK
    '
    if [ "${1-}" = cloud ]; then
        command "$shell" -c '
            command ls ~cloud >/dev/null && cd ~cloud &&
            [ "$PWD" = ~cloud ] && command uname -s >/dev/null &&
            command ls . >/dev/null && echo CLOUD_OK
        '
    fi
done
