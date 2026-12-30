#!/bin/bash
set -euo pipefail

app=${1:?signed arm64 Simulator app required}
catalog=${2:?local package catalog required}
out=${3:?new receipt directory required}
here=$(cd "${0%/*}" && pwd -P)
mkdir "$out"
sim=
fixture=
cleanup() {
    local status=$?
    trap - EXIT
    if [[ -n "$fixture" && -d "$fixture/receipts" ]]; then
        ditto "$fixture/receipts" "$out/guest" || status=1
    fi
    if [[ -n "$sim" ]]; then
        xcrun simctl shutdown "$sim" || true
        xcrun simctl delete "$sim" || status=1
    fi
    exit "$status"
}
trap cleanup EXIT

bundle=$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")
case ${app##*/}:$bundle in
    a-Shell.app:AsheKube.app.a-Shell|a-Shell-mini.app:AsheKube.app.a-Shell-mini) ;;
    *) echo "Unexpected app: $app ($bundle)" >&2; exit 2 ;;
esac
runtime=$(xcrun simctl list runtimes available -j | jq -er '
    [.runtimes[] | select(.isAvailable and (.identifier | startswith("com.apple.CoreSimulator.SimRuntime.iOS-")))]
    | sort_by(.version | split(".") | map(tonumber)) | last | .identifier
')
sim=$(xcrun simctl create "POSIX ${app##*/}" com.apple.CoreSimulator.SimDeviceType.iPhone-17 "$runtime")
{
    printf 'test_revision=%s\nbundle=%s\nsimulator=%s\nruntime=%s\n' \
        "$(git rev-parse HEAD)" "$bundle" "$sim" "$runtime"
    xcodebuild -version
} > "$out/app"
xcrun simctl boot "$sim"
xcrun simctl bootstatus "$sim" -b
xcrun simctl install "$sim" "$app"
data=$(xcrun simctl get_app_container "$sim" "$bundle" data)
fixture="$data/Documents/posix-smoke"
mkdir -p "$data/Documents"
mkdir "$fixture"
ditto "$catalog" "$fixture/catalog"
cp "$here/simulator-guest.sh" "$fixture/run.sh"

# Only the fresh simulator owns this startup profile. URL launches can require confirmation.
profile="$data/Documents/.profile"
[[ ! -e "$profile" && ! -L "$profile" ]] || exit 1
printf '%s\n' 'dash posix-smoke/run.sh posix-smoke' > "$profile"
xcrun simctl launch "$sim" "$bundle"
deadline=$((SECONDS + 90))
until [[ -f "$fixture/receipts/result" ]]; do
    if (( SECONDS >= deadline )); then
        echo "Timed out waiting for $bundle's POSIX receipt" >&2
        exit 1
    fi
    sleep 1
done

receipt="$fixture/receipts"
printf 'complete\n' | cmp - "$receipt/result"
printf 'posix-fds\n' | cmp - "$receipt/packages"
test -f "$data/Documents/.pkg/posix-fds"
test -x "$data/Documents/bin/posix-fds.wasm"
test -f "$receipt/pkg.stderr"
test ! -s "$receipt/pkg.stderr"
cmp "$catalog/posix-fds.wasm" "$data/Documents/bin/posix-fds.wasm"
shasum -a 256 < "$data/Documents/bin/posix-fds.wasm" > "$out/installed.sha256"
test -d "$receipt/absolute-dir"
test -d "$fixture/launch/relative-dir"
for label in runtime-exit absolute-home fd-launches; do
    expected=0
    if [[ "$label" == runtime-exit ]]; then expected=23; fi
    printf '%s\n' "$expected" | cmp - "$receipt/$label.status"
    printf 'ok %s\n' "$label" | cmp - "$receipt/$label.stdout"
    test -f "$receipt/$label.stderr"
    test ! -s "$receipt/$label.stderr"
done
printf 'PASS %s (%s)\n' "$bundle" "$runtime"
