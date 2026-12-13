#!/usr/bin/env bash
# Use the real archive entry point and compile a small iOS crate in place of Codex.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/codex-toolchain.XXXXXX")
trap 'rm -r "$work"' EXIT
mkdir "$work/bin"
cat > "$work/bin/rustc" <<'SH'
#!/bin/sh
echo 'Unpinned rustc from PATH' >&2
exit 91
SH
cat > "$work/bin/cargo-probe" <<'SH'
#!/bin/bash
set -euo pipefail
if [[ $* != 'build --locked --release --target aarch64-apple-ios -p codex-ios-embedded' ]]; then
  printf 'Unexpected direct Cargo arguments: %s\n' "$*" >&2
  exit 1
fi
expected_cargo=$("$CODEX_RUSTUP" which --toolchain 1.96.1 cargo)
test "${RUSTUP_TOOLCHAIN:-}" = 1.96.1
test "${RUSTC:-}" = "$("$CODEX_RUSTUP" which --toolchain 1.96.1 rustc)"
test "${RUSTDOC:-}" = "$("$CODEX_RUSTUP" which --toolchain 1.96.1 rustdoc)"
printf '[package]\nname = "probe"\nversion = "0.1.0"\nedition = "2021"\n' > "$PROBE_DIR/Cargo.toml"
mkdir "$PROBE_DIR/src"
printf 'pub fn probe() -> usize { core::mem::size_of::<usize>() }\n' > "$PROBE_DIR/src/lib.rs"
"$expected_cargo" build --offline --manifest-path "$PROBE_DIR/Cargo.toml" --target aarch64-apple-ios
SH
chmod +x "$work/bin/"*
export PROBE_DIR="$work" CODEX_RUSTUP="${CODEX_RUSTUP:-$(command -v rustup)}"
export CODEX_BUILD_CACHE="${CODEX_BUILD_CACHE:-$work/cache}" CARGO_TARGET_DIR="$work/target"
PATH="$work/bin:$PATH" CODEX_CARGO="$work/bin/cargo-probe" ./build.sh archive device
test -s "$work/target/aarch64-apple-ios/debug/libprobe.rlib"
echo 'PASS: archive selects pinned Rustup compiler and rustdoc under a competing PATH'
