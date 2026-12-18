#!/bin/sh
# Run in a fresh directory with Full's llvm-22 and ashell-postlink installed.
# The optional second argument selects the command used to check each module.
set -eu

cd "$1"
run=${2:-wasmkit}
unset ASHELL_POSIX_PROFILE
clang --version
cc --version
mkdir 'project with spaces'
cd 'project with spaces'

cat > 'main file.c' <<'C'
int value(void);
int main(void) { return value() - 42; }
C
cat > 'archive member.c' <<'C'
int value(void) { return 42; }
C
clang -c 'archive member.c' -o 'archive member.o'
# An output filename can have the same spelling as the internal driver marker.
wasm-ld --no-entry 'archive member.o' -o --ashell-fork-postlink
test -s ./--ashell-fork-postlink
ar rcs 'values file.a' 'archive member.o'
clang 'main file.c' 'values file.a' -o 'ordinary file.wasm'
"$run" 'ordinary file.wasm'
ASHELL_POSIX_PROFILE=ordinary cc 'main file.c' 'values file.a' -o 'explicit ordinary.wasm'
"$run" 'explicit ordinary.wasm'

# With multiple sources the iOS driver re-enters clang for each frontend job.
ASHELL_POSIX_PROFILE=spawn clang 'main file.c' 'archive member.c' -o 'multiple inputs.wasm'
"$run" 'multiple inputs.wasm'
ASHELL_POSIX_PROFILE=spawn clang -cc1 -version

cat > clock.c <<'C'
#include <time.h>
int main(void) { return clock() == (clock_t)-1; }
C
cat > Makefile <<'MAKE'
spawn.wasm: clock.o
	$(CC) $(LDFLAGS) -o $@ clock.o $(LDLIBS)
MAKE
ASHELL_POSIX_PROFILE=spawn make
"$run" spawn.wasm

cat > 'fork source.c' <<'C'
#include <sys/wait.h>
#include <unistd.h>
int value(void);
int main(void) {
    int status;
    pid_t child = fork();
    if (child == 0)
        _exit(value() - 42);
    return child < 0 || waitpid(child, &status, 0) != child ||
           !WIFEXITED(status) || WEXITSTATUS(status) != 0;
}
C
ASHELL_POSIX_PROFILE=fork cc -Werror -c 'fork source.c' -o 'fork source.o'
ASHELL_POSIX_PROFILE=fork cc 'fork source.o' 'values file.a' -o "$PWD/fork file.wasm"
# Check the stored mode, since iOS can deny native execute access even with the bit set.
test "$(stat -f %Sp 'fork file.wasm' | cut -c 4)" = x
"$run" 'fork file.wasm'
ASHELL_POSIX_PROFILE=fork cc 'fork source.o' 'values file.a' -o /dev/null
ASHELL_POSIX_PROFILE=fork cc 'fork source.o' 'values file.a' -o - > 'fork stdout.wasm'
"$run" 'fork stdout.wasm'

if ASHELL_POSIX_PROFILE=fork cc 'fork source.o' -o 'missing file.wasm' 2> link-error.log; then
    echo 'cc accepted a missing archive' >&2
    exit 1
fi
grep -q 'undefined symbol: value' link-error.log
test ! -e 'missing file.wasm'

ASHELL_POSIX_PROFILE=fork clang -O2 'fork source.c' 'archive member.c' \
    -Wl,-Map,fork.map -o 'fork multiple inputs.wasm'
test -s fork.map
test "$(stat -f %Sp 'fork multiple inputs.wasm' | cut -c 4)" = x
"$run" 'fork multiple inputs.wasm'

# Make the output a directory while the external SDK is processing the link.
mkdir -p fixture/Library/ashell-posix-sdk/tools
cat > fixture/Library/ashell-posix-sdk/tools/ashell-postlink <<'SH'
set -eu
mkdir target.wasm
echo unrelated > target.wasm/final.wasm
cp "$1" "$2"
SH
: > fixture/Library/ashell-posix-sdk/fork.rsp
if HOME="$PWD/fixture" ASHELL_POSIX_PROFILE=fork wasm-ld "@$PWD/fixture/Library/ashell-posix-sdk/fork.rsp" --ashell-fork-postlink --no-entry 'archive member.o' -o target.wasm; then
    echo 'wasm-ld accepted a directory as its output file' >&2
    exit 1
fi
grep -Fx unrelated target.wasm/final.wasm

rc=0
ASHELL_POSIX_PROFILE=unknown cc -c 'main file.c' -o invalid.o 2> profile-error.log || rc=$?
test "$rc" -eq 2
grep -q 'ASHELL_POSIX_PROFILE must be ordinary, spawn, or fork' profile-error.log
test ! -e invalid.o
echo 'clang process link checks passed'
