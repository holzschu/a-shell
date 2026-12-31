.PHONY: sed-control dash-control direct-version shell-version direct-clang direct-cc shell-clang shell-cc link invalid direct-unknown shell-unknown

sed-control:
	@printf 'worker=%s\n' "$${ASHELL_WORKER_PID-unset}"
	@printf 'host-commands=%s\n' "$${ASHELL_HOST_COMMANDS-unset}"
	@printf 'clang=%s cc=%s\n' "$$(command -v clang)" "$$(command -v cc)"
	@printf '%s\n' '$(shell printf "%s\n" 17 | sed -n "s/^17$$/shell-sed-ok/p")'

# Test dispatch without source files, SDK headers, or the linker.
dash-control:
	@cd 'recipe dir' && printf '%s\n' 'dash-started'

direct-version:
	@clang --version

shell-version:
	@cd 'recipe dir' && clang --version

# Make can spawn these recipes directly with its default shell settings.
direct-clang:
	@clang -c plain.c -o clang-direct.o

direct-cc:
	@cc -c plain.c -o cc-direct.o

shell-clang:
	@cd 'recipe dir' && clang -c 'source file.c' -o 'clang result.o'

shell-cc:
	@cd 'recipe dir' && cc -c 'source file.c' -o 'cc result.o'

link:
	@cd 'recipe dir' && clang 'source file.c' -o 'linked program'

invalid:
	@cd 'recipe dir' && clang -c bad.c -o bad.o

direct-unknown:
	@ashell-make-compiler-unknown-command

shell-unknown:
	@cd 'recipe dir' && ashell-make-compiler-unknown-command
