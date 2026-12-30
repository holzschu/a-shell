#!/bin/sh
set -eu
unset CDPATH
start=$(pwd -P)

usage() {
    cat >&2 <<'USAGE'
Usage:
  sh matrix.sh host NEW_RECEIPTS
  sh matrix.sh build NEW_INPUTS          # COMMANDS, ASHELL_SOURCE, WASI_SDK_PATH
  dash matrix.sh guest Full|Mini wasmkit|wasm INPUTS NEW_RECEIPTS
USAGE
    exit 2
}

absolute_path() {
    case $1 in
        /*) printf '%s\n' "$1" ;;
        *) printf '%s/%s\n' "${start%/}" "$1" ;;
    esac
}
case ${1:-} in
    build)
        [ "$#" -eq 2 ] || usage
        umask 077
        here=$(absolute_path "$(dirname -- "$0")")
        : "${COMMANDS:?set COMMANDS to an a-Shell-commands SDK checkout}"
        : "${ASHELL_SOURCE:?set ASHELL_SOURCE to the process overlay checkout}"
        : "${WASI_SDK_PATH:?set WASI_SDK_PATH to WASI SDK 34}"
        sdk=$COMMANDS/rust-pkg
        if [ -n "$(git -C "$COMMANDS" status --porcelain --untracked-files=all -- rust-pkg)" ]; then
            printf "Expected committed SDK inputs in %s\n" "$sdk" >&2
            exit 2
        fi
        sdk_commit=$(git -C "$COMMANDS" rev-parse --verify HEAD)
        pin=$(git -C "$COMMANDS" show "$sdk_commit:rust-pkg/process-overlay-version")
        git -C "$ASHELL_SOURCE" cat-file -e "$pin:wasm-process"
        if ! grep -Eq '^34\.0$' "$WASI_SDK_PATH/VERSION"; then
            printf 'Expected WASI SDK 34.0\n' >&2
            exit 2
        fi
        root=$(absolute_path "$2")
        mkdir -m 700 -- "$root"
        bash "$sdk/build-fork.sh" "$root/probe.wasm" "$here/probe.c"
        git -C "$COMMANDS" diff --quiet "$sdk_commit" -- rust-pkg
        wasm-tools validate "$root/probe.wasm"
        chmod 700 "$root/probe.wasm"
        cp "$WASI_SDK_PATH/VERSION" "$root/wasi-sdk-version"
        cp "$here/matrix.sh" "$here/redirects.sh" "$root"
        (
            cd "$root"
            printf '%s\n' "$sdk_commit" > sdk-commit
            printf '%s\n' "$pin" > overlay-commit
            shasum -a 256 matrix.sh redirects.sh probe.wasm sdk-commit overlay-commit wasi-sdk-version > SHA256SUMS
        )
        printf '%s\n' 'BUILD pass probe.wasm'
        exit 0
        ;;
    host)
        [ "$#" -eq 2 ] || usage
        umask 077
        here=$(absolute_path "$(dirname -- "$0")")
        lane=host
        engine=libc
        root=$(absolute_path "$2")
        mkdir -m 700 -- "$root"
        input=$root
        "${CC:-cc}" -std=c17 -O2 -Wall -Wextra -Werror "$here/probe.c" -o "$input/probe"
        probe=$input/probe
        redirects=$here/redirects.sh
        ;;
    guest)
        [ "$#" -eq 5 ] || usage
        case $2 in Full|Mini) lane=$2 ;; *) usage ;; esac
        case $3 in wasmkit|wasm) engine=$3 ;; *) usage ;; esac
        input=$(absolute_path "$4")
        if [ ! -d "$input" ]; then
            printf 'Input directory does not exist: %s\n' "$input" >&2
            exit 2
        fi
        probe=$input/probe.wasm
        redirects=$input/redirects.sh
        root=$(absolute_path "$5")
        mkdir -m 700 -- "$root"
        ;;
    *) usage ;;
esac

printf 'posix-matrix-v2\t%s\t%s\n' "$lane" "$engine" > "$root/matrix.tsv"
failures=0
count=0

check_shell_bytes() {
    for output in fd3 fd4 fd5 fd6 fd7 fd8 fd9 merged stdout stderr pipeline; do
        case $output in
            fd4) set -- 4 parent ;;
            fd?) set -- "${output#fd}" ;;
            merged) set -- out err ;;
            stdout) set -- out ;;
            stderr) set -- err ;;
            pipeline) set -- pipe ;;
        esac
        printf '%s\n' "$@" > "$case_dir/expected-$output"
        if ! diff "$case_dir/expected-$output" "$case_dir/work/$output" \
            > "$case_dir/work-$output.diff" 2>&1; then
            reason="unexpected bytes in work/$output"
            return 1
        fi
    done
}

record() {
    printf '%s\n' "$rc" > "$case_dir/status"
    verdict=fail
    reason='invalid stdout'
    if [ "$rc" -ne "$expected_rc" ]; then
        reason="expected exit $expected_rc, received $rc"
    elif [ ! -f "$case_dir/stdout" ] || [ ! -f "$case_dir/stderr" ]; then
        reason='missing stdout or stderr receipt'
    elif [ -s "$case_dir/stderr" ]; then
        reason='unexpected stderr'
    else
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
                if diff "$case_dir/expected" "$case_dir/stdout" > "$case_dir/stdout.diff"; then
                    case $label in
                        bash|zsh) if check_shell_bytes; then verdict=pass; fi ;;
                        *) verdict=pass ;;
                    esac
                fi
                ;;
        esac
    fi
    printf '%s\t%s\t%s\n' "$label" "$verdict" "$rc" >> "$root/matrix.tsv"
    printf '%s\t%s\t%s\n' "$label" "$verdict" "$rc"
    count=$((count + 1))
    if [ "$verdict" = fail ]; then
        printf '%s: %s (%s)\n' "$label" "$reason" "$case_dir" >&2
        failures=$((failures + 1))
    fi
}

for label in runtime-exit native-pipe spawn-path fork-exec errors descriptors modes signal bench-spawn bench-fork bash zsh; do
    case_dir=$root/$label
    mkdir "$case_dir" "$case_dir/work"
    cd "$case_dir/work"
    if [ "$lane" != host ]; then
        mkdir bin
        guest_bin=/bin
        if [ "$engine" = wasmkit ]; then guest_bin="$(pwd -P)/bin"; fi
    fi
    rc=0
    expected_rc=0
    marker=$label
    method=
    case $label in
        runtime-exit) expected_rc=23 ;;
        bench-spawn) method=spawn ;;
        bench-fork) method=fork-exec ;;
    esac
    case $label in
        bash|zsh)
            marker=shell-redirections
            mkdir sub
            case $label in
                bash) set -- --noprofile --norc ;;
                zsh) set -- -f ;;
            esac
            if [ "$lane" = host ]; then
                env -i PATH=/usr/bin:/bin LC_ALL=C HOME="$case_dir" "/bin/$label" "$@" "$redirects" \
                    >"$case_dir/stdout" 2>"$case_dir/stderr" || rc=$?
            elif [ -f "$input/$label.wasm" ]; then
                cp "$redirects" bin/redirects.sh >"$case_dir/stdout" 2>"$case_dir/stderr" &&
                    chmod 600 bin/redirects.sh >>"$case_dir/stdout" 2>>"$case_dir/stderr" ||
                    rc=$?
                if [ "$rc" -eq 0 ]; then
                    BASH_ENV='' ENV='' ZDOTDIR=/ "$engine" "$input/$label.wasm" "$@" "$guest_bin/redirects.sh" \
                        >"$case_dir/stdout" 2>"$case_dir/stderr" || rc=$?
                fi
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
                cp "$probe" bin/probe.wasm >"$case_dir/stdout" 2>"$case_dir/stderr" &&
                    chmod 700 bin/probe.wasm >>"$case_dir/stdout" 2>>"$case_dir/stderr" ||
                    rc=$?
                if [ "$rc" -eq 0 ]; then
                    if [ "$label" = modes ]; then
                        native_mask=$(umask)
                        trap 'umask "$native_mask"' 0
                        umask 022
                    fi
                    "$engine" "$probe" "$label" "$guest_bin/probe.wasm" \
                        >"$case_dir/stdout" 2>"$case_dir/stderr" || rc=$?
                    if [ "$label" = modes ]; then
                        umask "$native_mask"
                        trap - 0
                    fi
                fi
            fi
            ;;
    esac
    record
done

printf 'complete\t%s\t%s\n' "$count" "$failures" > "$root/result"
printf 'complete\t%s\t%s\n' "$count" "$failures"
[ "$count" -eq 12 ] && [ "$failures" -eq 0 ]
