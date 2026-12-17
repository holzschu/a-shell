#!/bin/sh
# The caller selects the real Bash or Zsh binary.
set -eu
# Bash and Zsh both report a failure from any segment with pipefail.
# shellcheck disable=SC3040
set -o pipefail

if [ "${1:-}" = external ]; then
    printf 'pipe\n' | (cat | cat)
    exit
fi
(
    cd sub
    printf '3\n' >&3
    printf '4\n' >&4
    printf '5\n' >&5
    printf '6\n' >&6
    printf '7\n' >&7
    printf '8\n' >&8
    printf '9\n' >&9
    cd ..
    printf 'parent\n' >&4
) 3>fd3 4>fd4 5>fd5 6>fd6 7>fd7 8>fd8 9>fd9

emit() {
    printf 'out\n'
    printf 'err\n' >&2
}
emit > merged 2>&1
# The reversed order deliberately keeps stderr on the subshell output.
# shellcheck disable=SC2069
(emit 2>&1 >stdout) >stderr
forward_line() {
    IFS= read -r line
    printf '%s\n' "$line"
}
pipeline_state=parent
# The nested pipeline must leave its parent's variable unchanged.
# shellcheck disable=SC2030
printf 'pipe\n' | (
    pipeline_state=child
    forward_line | forward_line
) >pipeline
# shellcheck disable=SC2031
[ "$pipeline_state" = parent ]
printf 'ok shell-redirections\n'
