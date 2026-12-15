#!/bin/sh
set -eu
unset CDPATH
umask 077

usage() {
    cat >&2 <<'USAGE'
Usage:
  sh matrix.sh host NEW_RECEIPTS
  sh matrix.sh build NEW_INPUTS          # COMMANDS, ASHELL_SOURCE, WASI_SDK_PATH
  dash matrix.sh guest Full|Mini wasmkit|wasm INPUTS NEW_RECEIPTS
USAGE
    exit 2
}

absolute_dir() {
    (cd -- "$1" && pwd -P)
}

new_dir() {
    case $1 in -*) usage ;; esac
    mkdir -- "$1" || return
    absolute_dir "$1"
}

here=$(absolute_dir "$(dirname -- "$0")")
case ${1:-} in
    build)
        [ "$#" -eq 2 ] || usage
        : "${COMMANDS:?set COMMANDS to an a-Shell-commands SDK checkout}"
        : "${ASHELL_SOURCE:?set ASHELL_SOURCE to the process overlay checkout}"
        : "${WASI_SDK_PATH:?set WASI_SDK_PATH to WASI SDK 34}"
        sdk=$COMMANDS/rust-pkg
        if [ -n "$(git -C "$COMMANDS" status --porcelain --untracked-files=all -- rust-pkg)" ]; then
            printf "Expected committed SDK inputs in %s\n" "$sdk" >&2
            exit 2
        fi
        pin=9beee59d375b5adbdab712454e615324cb5c5ffa
        if [ "$(cat "$sdk/process-overlay-version")" != "$pin" ]; then
            printf 'Expected process overlay %s\n' "$pin" >&2
            exit 2
        fi
        git -C "$ASHELL_SOURCE" cat-file -e "$pin:wasm-process"
        if ! grep -Eq '^34\.0$' "$WASI_SDK_PATH/VERSION"; then
            printf 'Expected WASI SDK 34.0\n' >&2
            exit 2
        fi
        root=$(new_dir "$2") || exit
        bash "$sdk/build-fork.sh" "$root/probe.wasm" "$here/probe.c"
        wasm-tools validate "$root/probe.wasm"
        chmod 700 "$root/probe.wasm"
        cp "$WASI_SDK_PATH/VERSION" "$root/wasi-sdk-version"
        cp "$here/matrix.sh" "$here/redirects.sh" "$root"
        (
            cd "$root"
            git -C "$COMMANDS" rev-parse HEAD > sdk-commit
            printf '%s\n' "$pin" > overlay-commit
            shasum -a 256 matrix.sh redirects.sh probe.wasm > SHA256SUMS
        )
        printf '%s\n' 'BUILD pass probe.wasm'
        exit 0
        ;;
    host)
        [ "$#" -eq 2 ] || usage
        lane=host
        engine=libc
        root=$(new_dir "$2") || exit
        input=$root
        "${CC:-cc}" -std=c17 -O2 -Wall -Wextra -Werror "$here/probe.c" -o "$input/probe"
        probe=$input/probe
        redirects=$here/redirects.sh
        ;;
    guest)
        [ "$#" -eq 5 ] || usage
        case $2 in Full|Mini) lane=$2 ;; *) usage ;; esac
        case $3 in wasmkit|wasm) engine=$3 ;; *) usage ;; esac
        input=$(absolute_dir "$4")
        probe=$input/probe.wasm
        redirects=$input/redirects.sh
        root=$(new_dir "$5") || exit
        ;;
    *) usage ;;
esac

printf 'posix-matrix-v1\t%s\t%s\n' "$lane" "$engine" > "$root/matrix.tsv"
failures=0
count=0

record() {
    printf '%s\n' "$rc" > "$case_dir/status"
    verdict=fail
    if [ "$rc" -eq 0 ] && [ -f "$case_dir/stdout" ] && [ -f "$case_dir/stderr" ] && [ ! -s "$case_dir/stderr" ]; then
        case $label in
            bench-*)
                if awk -v method="$method" -v lane="$lane" -v label="$label" '
                    NR == 1 {
                        good = ($1 == "bench" && $2 == "method=" method &&
                                $3 == "launches=100" && $4 == "parent_bytes=8388608" &&
                                $5 ~ /^seconds=[0-9]+\.[0-9]+$/ && substr($5, 9) + 0 > 0)
                        if (lane == "host")
                            good = (good && NF == 8 && $6 ~ /^parent_peak_rss=[1-9][0-9]*$/ &&
                                    $7 ~ /^child_peak_rss=[1-9][0-9]*$/ &&
                                    $8 ~ /^rss_unit=(bytes|KiB)$/)
                        else
                            good = (good && NF == 6 && $6 == "peak_rss=unavailable")
                    }
                    NR == 2 { marker = ($0 == "ok " label) }
                    END { exit !(NR == 2 && good && marker) }
                ' "$case_dir/stdout"; then verdict=pass; fi
                ;;
            *)
                printf 'ok %s\n' "$marker" > "$case_dir/expected"
                if diff "$case_dir/expected" "$case_dir/stdout" >/dev/null; then verdict=pass; fi
                ;;
        esac
    fi
    printf '%s\t%s\t%s\n' "$label" "$verdict" "$rc" >> "$root/matrix.tsv"
    printf '%s\t%s\t%s\n' "$label" "$verdict" "$rc"
    count=$((count + 1))
    if [ "$verdict" = fail ]; then failures=$((failures + 1)); fi
}

for label in native-pipe spawn-path fork-exec errors descriptors modes signal bench-spawn bench-fork bash zsh; do
    case_dir=$root/$label
    mkdir "$case_dir" "$case_dir/work"
    cd "$case_dir/work"
    rc=0
    marker=$label
    method=
    case $label in
        bench-spawn) method=spawn ;;
        bench-fork) method=fork-exec ;;
    esac
    case $label in
        bash|zsh)
            marker=shell-redirections
            case $label in
                bash) set -- --noprofile --norc ;;
                zsh) set -- -f ;;
            esac
            if [ "$lane" = host ]; then
                env -i PATH=/usr/bin:/bin LC_ALL=C HOME="$case_dir" "/bin/$label" "$@" "$redirects" \
                    >"$case_dir/stdout" 2>"$case_dir/stderr" || rc=$?
            elif [ -f "$input/$label.wasm" ]; then
                BASH_ENV='' ENV='' ZDOTDIR="$case_dir/work" "$engine" "$input/$label.wasm" "$@" "$redirects" >"$case_dir/stdout" 2>"$case_dir/stderr" || rc=$?
            else
                printf 'Missing %s.wasm fixture\n' "$label" >"$case_dir/stderr"
                : >"$case_dir/stdout"
                rc=127
            fi
            ;;
        *)
            if [ "$lane" = host ]; then
                env -i PATH=/usr/bin:/bin LC_ALL=C "$probe" "$label" "$probe" >"$case_dir/stdout" 2>"$case_dir/stderr" || rc=$?
            else
                "$engine" "$probe" "$label" "$probe" >"$case_dir/stdout" 2>"$case_dir/stderr" || rc=$?
            fi
            ;;
    esac
    record
done

printf 'complete\t%s\t%s\n' "$count" "$failures" > "$root/result"
printf 'complete\t%s\t%s\n' "$count" "$failures"
[ "$count" -eq 11 ] && [ "$failures" -eq 0 ]
