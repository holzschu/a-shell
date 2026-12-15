#!/bin/bash
# App Store ingestion rejects Nvim.framework when its Info.plist lacks
# CFBundleShortVersionString, or when a framework holds a file it classifies as
# code but that is not signed (it flagged runtime files that file(1) reports as
# "script text executable"). Requires stock macOS tools; no Neovim build.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd -P)
fixture=$(mktemp -d)
trap 'rm -r "${fixture:?}"' EXIT
cache="$fixture/cache"
output="$fixture/payload"

mkdir -p "$cache/Nvim.framework" "$cache/NvimCommand.framework" \
  "$cache/neovim-0.12.6/runtime/doc" "$cache/luajit-fbb36bb6bfa88716a47c58bcf9ce9f2ef752abac" \
  "$cache/deps/build/src/lpeg"
printf 'framework fixture\n' >"$cache/Nvim.framework/Nvim"
printf 'framework fixture\n' >"$cache/NvimCommand.framework/NvimCommand"
# The same opening that file(1) classifies as a Python script in doc/if_pyth.txt.
printf '#!/usr/bin/env python3\nimport vim\nprint(vim.current.buffer)\n' \
  >"$cache/neovim-0.12.6/runtime/doc/if_pyth.txt"
printf "%s\n" "*pane-help-test* Check that :help can find the packaged topic." >"$cache/neovim-0.12.6/runtime/doc/pane.txt"
printf 'license\n' >"$cache/neovim-0.12.6/LICENSE.txt"
printf 'copyright\n' >"$cache/luajit-fbb36bb6bfa88716a47c58bcf9ce9f2ef752abac/COPYRIGHT"
printf '<html></html>\n' >"$cache/deps/build/src/lpeg/lpeg.html"
for dep in libuv lua_compat53 luv treesitter treesitter_c treesitter_lua \
  treesitter_markdown treesitter_query treesitter_vim treesitter_vimdoc unibilium utf8proc; do
  mkdir -p "$cache/deps/build/src/$dep"
  printf 'license\n' >"$cache/deps/build/src/$dep/LICENSE"
done
file -b "$cache/neovim-0.12.6/runtime/doc/if_pyth.txt" | grep -Fq 'script text executable' || {
  printf 'Fixture is not classified as a script by file(1).\n' >&2
  exit 1
}

/usr/bin/env -i HOME="$fixture" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
  NVIM_IOS_CACHE="$cache" NVIM_IOS_SDK=iphoneos NVIM_IOS_ARCH=arm64 \
  /bin/bash "$repo/utils/a-shell/neovim-port/build.sh" payload "$output" >"$fixture/log" 2>&1 || {
  printf 'payload failed:\n' >&2
  cat "$fixture/log" >&2
  exit 1
}

status=0
for image in Nvim NvimCommand; do
  version=$(plutil -extract CFBundleShortVersionString raw "$output/Frameworks/$image.framework/Info.plist" 2>/dev/null) || version=
  if [[ $version != 0.12.6 ]]; then
    printf '%s.framework/Info.plist: CFBundleShortVersionString is %s, expected 0.12.6\n' "$image" "${version:-missing}" >&2
    status=1
  fi
done
while IFS= read -r -d '' path; do
  [[ $path = */Nvim.framework/Nvim || $path = */NvimCommand.framework/NvimCommand ]] && continue
  if file -b "$path" | grep -Fq executable; then
    printf 'Unsigned code-like file inside a framework: %s\n' "${path#"$output"/}" >&2
    status=1
  fi
done < <(find "$output/Frameworks" -type f -print0)
if ! cmp -s "$cache/neovim-0.12.6/runtime/doc/if_pyth.txt" "$output/nvim/doc/if_pyth.txt"; then
  printf 'Runtime is missing from %s\n' "nvim" >&2
  status=1
fi
if ! grep -q "^pane-help-test[[:space:]]pane.txt[[:space:]]" "$output/nvim/doc/tags"; then
  printf "Packaged Neovim help index is missing the test topic\n" >&2
  status=1
fi
exit "$status"
