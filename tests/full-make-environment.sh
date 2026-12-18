#!/bin/sh
# Run from a writable directory.
# Full: dash tests/full-make-environment.sh wasmkit /absolute/path/gnu-make.wasm
# macOS control: pass the absolute path to native GNU Make 4.4.1.
set -eu
export MAKE_TMPDIR="${MAKE_TMPDIR:-.}"

if [ "$#" -eq 0 ]; then
    printf 'usage: %s MAKE_RUNNER [ARG ...]\n' "$0" >&2
    exit 64
fi

run() {
    row=$1
    shift
    observed=$("$@" -s -j1 SHELL=dash -f -) || return "$?"
    if [ "$observed" != "$row-ok" ]; then
        printf '%s: unexpected recipe output\n' "$row" >&2
        return 1
    fi
    printf '%s\n' "$observed"
}

failed=0
printf 'all:\n\t@printf "control-ok\\n"; :\n' | run control "$@" || failed=1
{
    awk 'BEGIN {
        for (i = 1; i <= 300; i++) printf "export ASHELL_MAKE_TEST_%d := %d\n", i, i
    }'
    cat <<'MAKEFILE'
all:
	@i=1; while [ "$$i" -le 300 ]; do \
		eval "value=\$${ASHELL_MAKE_TEST_$$i}"; \
		test "$$value" = "$$i" || { printf 'export %s missing or changed\n' "$$i" >&2; exit 1; }; \
		i=$$((i + 1)); \
	done; printf 'many-ok\n'
MAKEFILE
} | run many "$@" || failed=1
{
    awk 'BEGIN {
        printf "export ASHELL_MAKE_TEST_LONG := "
        for (i = 0; i < 131072; i++) printf "x"
        print ""
    }'
    cat <<'MAKEFILE'
all:
	@test "$${#ASHELL_MAKE_TEST_LONG}" -eq 131072 || exit 1; \
	case "$$ASHELL_MAKE_TEST_LONG" in \
		*[!x]*) printf 'long export contains a non-x byte\n' >&2; exit 1 ;; \
	esac; printf 'large-ok\n'
MAKEFILE
} | run large "$@" || failed=1
exit "$failed"
