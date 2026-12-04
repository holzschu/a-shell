#!/bin/sh
set -eu

repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
if [ $# -eq 0 ]; then
	# a-Shell and a-Shell mini bundle separate copies of pkg.
	for script in "$repo/Resources/bin/pkg" "$repo/Resources_mini/bin/pkg"; do
		sh "$0" "$script"
	done
	exit 0
fi
pkg=$1
scratch=$(mktemp -d "${TMPDIR:-/tmp}/ashell-pkg-test.XXXXXX")
cd "$scratch"
trap 'rm -f app/bin/curl app/bin/grep app/bin/mkdir app/bin/rmdir app/bin/sh app/bin/rm app/bin/cat catalog/list catalog/packages/sg catalog/packages/sg-extra home/installed; rmdir app/bin app catalog/packages catalog home worker "$scratch"' 0
mkdir -p app/bin catalog/packages home worker
for tool in curl grep mkdir rmdir sh rm cat; do
	ln -s "$(command -v "$tool")" "app/bin/$tool"
done
printf 'sg\nsg-extra\n' > catalog/list
printf '%s\n' 'printf "installed\n" > "$HOME/installed"' > catalog/packages/sg
export APPDIR="$scratch/app" HOME="$scratch/home" TMPDIR="$scratch/worker" PKG_SERVER="file://$scratch/catalog"

sh "$pkg" install sg
grep -qx installed home/installed
test ! -e home/tmp
test -z "$(ls -A worker)"

printf '%s\n' 'exit 3' > catalog/packages/sg
printf '%s\n' 'test "${0##*/}" = sg-extra && printf "continued\n" > "$HOME/installed"' > catalog/packages/sg-extra
if sh "$pkg" install sg sg-extra; then
	echo 'pkg reported success after the package script failed' >&2
	exit 1
fi
grep -qx continued home/installed
test -z "$(ls -A worker)"

rm home/installed
sh -ec 'mkdir "$TMPDIR/ashell-pkg.$$"; printf "%s\n" "ashell-pkg.$$" > home/installed; exec sh "$1" install sg-extra' sh "$pkg"
stale=$(ls -A worker)
case $stale in ashell-pkg.*) ;; *) exit 1 ;; esac
rmdir "worker/$stale"
grep -qx continued home/installed
if output=$(TMPDIR="$scratch/missing" sh "$pkg" install sg-extra 2>&1); then
	echo 'pkg reported success without a usable temp directory' >&2
	exit 1
fi
printf '%s\n' "$output" | grep -Fq 'pkg: cannot create staging directory '
printf 'PKG_WORKER_TEMP_PASS\n'
