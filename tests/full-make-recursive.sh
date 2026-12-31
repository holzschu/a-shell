#!/bin/sh
# Run in a fresh directory in Full with an absolute path to the GNU Make guest.
# dash full-make-recursive.sh wasmkit "$PWD/gnu-make.wasm"
set -eu
export MAKE_TMPDIR=.
export MAKE="$* SHELL=dash"
mkdir project
mkdir project/include
printf '%s\n' 'outside' > outside
cd project
printf '%s\n' 'stamp := project' > config.status
cat > Makefile <<'MAKEFILE'
inside outside:
	@cd include && $(MAKE) nested-$@
MAKEFILE
cat > include/Makefile <<'MAKEFILE'
nested-inside nested-outside:
	@$(MAKE) $(@:nested-%=%)
ifeq ($(MAKECMDGOALS),inside)
include ../config.status
inside: ../config.status
	@test "$(stamp)" = project && echo parent-ok
else
outside: ../../outside
	@echo unexpected-access
endif
MAKEFILE

"$@" -j1 SHELL=dash inside > inside.out 2> inside.err
grep -qx parent-ok inside.out
if "$@" -j1 SHELL=dash outside > outside.out 2> outside.err; then
    echo 'Unexpected access above project' >&2
    exit 1
fi
grep -F '../../outside: Operation not permitted' outside.err
echo 'PASS recursive Make'
