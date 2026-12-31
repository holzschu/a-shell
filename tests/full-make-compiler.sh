#!/bin/sh
# Copy this script and full-make-compiler.mk to a fresh directory in Documents.
# In the Full prompt, record `clang -dumpmachine` and `cc -dumpmachine` first.
# Then run from the same directory:
#   dash full-make-compiler.sh wasmkit "$HOME/Documents/bin/gnu-make.wasm"
# macOS control: pass the absolute path to native gmake as the runner.
# Use absolute paths for any file operands of the runner (the probe changes cwd).
set -eu

if [ "$#" -eq 0 ]; then
    printf 'usage: %s MAKE_RUNNER [ARG ...]\n' "$0" >&2
    exit 64
fi

case "$0" in
    */*) here=${0%/*} ;;
    *) here=. ;;
esac
fixture=$(cd "$here" && pwd -P)/full-make-compiler.mk

run=1
while [ -e "full-make-compiler.$run" ]; do
    run=$((run + 1))
done
work="full-make-compiler.$run"
(umask 077 && mkdir "$work")
cd "$work"
printf 'Receipts in %s\n' "$PWD"
export TMPDIR="$PWD" LC_ALL=C
cp "$fixture" Makefile

mkdir 'recipe dir'
printf '%s\n' 'int main(void) { return 0; }' > plain.c
cp plain.c 'recipe dir/source file.c'
printf '%s\n' '#error FULL_MAKE_COMPILER_EXPECTED_FAILURE' > 'recipe dir/bad.c'

failed=0
record() {
    row=$1 expected=$2
    shift 2
    code=0
    "$@" > "$row.out" 2> "$row.err" || code=$?
    printf '%s %s\n' "$row" "$code" >> status
    if [ "$code" -ne "$expected" ]; then
        failed=1
    fi
}

record runner 0 "$@" --version
record dash-control 0 "$@" -j1 SHELL=dash dash-control
record direct-version 0 "$@" -j1 direct-version
record shell-version 0 "$@" -j1 SHELL=dash shell-version
for target in direct-clang direct-cc; do
    record "$target" 0 "$@" -j1 "$target"
done
for target in sed-control shell-clang shell-cc link; do
    record "$target" 0 "$@" -j1 SHELL=dash "$target"
done
record invalid 2 "$@" -j1 SHELL=dash invalid
record direct-unknown 2 "$@" -j1 direct-unknown
record shell-unknown 2 "$@" -j1 SHELL=dash shell-unknown

for target in direct-unknown shell-unknown; do
    if ! grep -Fq 'ashell-make-compiler-unknown-command' "$target.err" ||
        ! grep -q 'Error 127$' "$target.err"; then
        failed=1
    fi
done

# Check the default seen by a Make child before any worker adjusts its environment.
case " ${ASHELL_HOST_COMMANDS-} " in
    *" cc "*|*" clang "*)
        printf '%s\n' 'Full still selects the text relay for compiler recipes' >&2
        failed=1 ;;
esac

if [ "$failed" -eq 0 ] && grep -q '^GNU Make ' runner.out &&
    grep -qx 'shell-sed-ok' sed-control.out &&
    grep -qx 'dash-started' dash-control.out &&
    grep -Eq '^(Apple )?clang version ' direct-version.out &&
    grep -Eq '^(Apple )?clang version ' shell-version.out &&
    [ -s clang-direct.o ] && [ -s cc-direct.o ] &&
    [ -s 'recipe dir/clang result.o' ] && [ -s 'recipe dir/cc result.o' ] &&
    [ -s 'recipe dir/linked program' ] && [ ! -e 'recipe dir/bad.o' ] &&
    grep -q 'FULL_MAKE_COMPILER_EXPECTED_FAILURE' invalid.err && grep -q 'Error 1$' invalid.err; then
    printf 'PASS\n' >> status
    cat status
else
    printf 'FAIL\n' >> status
    cat status >&2
    exit 1
fi
