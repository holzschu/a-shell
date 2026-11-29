#!/bin/bash
# Requires Xcode with the iPhoneOS SDK; no native build or downloads are needed.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd -P)
fixture=$(mktemp -d)
trap 'rm -r "${fixture:?}"' EXIT
cache="$fixture/cache"
output="$fixture/payload"

check_missing_framework() {
  local image=$1 status=0
  /usr/bin/env -i HOME="$fixture" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    NVIM_IOS_CACHE="$cache" NVIM_IOS_SDK=iphoneos NVIM_IOS_ARCH=arm64 \
    /bin/bash "$repo/utils/a-shell/neovim-port/build.sh" payload "$output" \
    >"$fixture/log" 2>&1 || status=$?
  if [[ $status != 1 || -e $output ]] ||
    ! grep -Fq "Missing $cache/$image.framework/$image; run 'build.sh native' with the same cache, SDK and architecture first." "$fixture/log"; then
    printf 'Expected missing %s before creating the payload (exit %s).\n' "$image" "$status" >&2
    cat "$fixture/log" >&2
    return 1
  fi
}

check_missing_framework Nvim
mkdir -p "$cache/Nvim.framework" "$cache/NvimCommand.framework"
printf 'framework fixture\n' >"$cache/Nvim.framework/Nvim"
check_missing_framework NvimCommand
: >"$cache/NvimCommand.framework/NvimCommand"
check_missing_framework NvimCommand

# With only stock macOS tools, native must name the first missing prerequisite.
mkdir -p "$fixture/sdk/ios_system.framework/Headers"
touch "$fixture/sdk/ios_system.framework/Headers/ios_spawn.h"
status=0
/usr/bin/env -i HOME="$fixture" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
  NVIM_IOS_CACHE="$fixture/native-cache" NVIM_IOS_SDK=iphoneos NVIM_IOS_ARCH=arm64 \
  NVIM_IOS_FRAMEWORKS="$fixture/sdk" \
  /bin/bash "$repo/utils/a-shell/neovim-port/build.sh" native \
  >"$fixture/log" 2>&1 || status=$?
if [[ $status != 1 || -e $fixture/native-cache ]] ||
  ! grep -Fxq 'Missing required build tool: cmake (check PATH)' "$fixture/log"; then
  printf 'Expected native to report missing cmake before creating the cache (exit %s).\n' "$status" >&2
  cat "$fixture/log" >&2
  exit 1
fi
