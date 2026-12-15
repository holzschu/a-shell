#!/bin/sh
# The caller selects the real Bash or Zsh binary.
set -eu
mkdir sub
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

for fd in 3 4 5 6 7 8 9; do
    if [ "$fd" = 4 ]; then
        printf '4\nparent\n' > expected
    else
        printf '%s\n' "$fd" > expected
    fi
    diff expected "fd$fd"
done
emit() {
    printf 'out\n'
    printf 'err\n' >&2
}
emit > merged 2>&1
# The reversed order deliberately keeps stderr on the subshell output.
# shellcheck disable=SC2069
(emit 2>&1 >stdout) >stderr
printf 'out\nerr\n' >expected
diff expected merged
printf 'out\n' >expected
diff expected stdout
printf 'err\n' >expected
diff expected stderr
printf 'pipe\n' | (cat | cat) >pipeline
printf 'pipe\n' >expected
diff expected pipeline
rm expected fd3 fd4 fd5 fd6 fd7 fd8 fd9 merged stdout stderr pipeline
rmdir sub
printf 'ok shell-redirections\n'
