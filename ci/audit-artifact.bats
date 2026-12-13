#!/usr/bin/env bats
# Use Foundation for both layouts. Only the Mach-O and signing tools are fixtures.
setup() {
  audit="$BATS_TEST_DIRNAME/audit-artifact.py"
  app="$BATS_TEST_TMPDIR/Mini.app"
  xc="$BATS_TEST_TMPDIR/Probe.xcframework"
  device="$xc/ios-arm64/Probe.framework"
  sim="$xc/ios-arm64_x86_64-simulator/Probe.framework"
  mkdir -p "$app/Frameworks" "$device/Notices" "$sim" "$BATS_TEST_TMPDIR/bin"
  printf license >"$device/Notices/LICENSE"
  printf '\317\372\355\376fixture' >"$device/Probe"
  chmod +x "$device/Probe"
  printf '%s\n' '{ CFBundleIdentifier = local.fixture.probe; CFBundleExecutable = Probe; CFBundlePackageType = FMWK; }' >"$device/Info.plist"
  plutil -convert xml1 "$device/Info.plist"
  cp "$device/Probe" "$device/Info.plist" "$sim/"
  printf '%s\n' '{ AvailableLibraries = ({ LibraryIdentifier = ios-arm64; LibraryPath = Probe.framework; SupportedArchitectures = (arm64); SupportedPlatform = ios; }, { LibraryIdentifier = ios-arm64_x86_64-simulator; LibraryPath = Probe.framework; SupportedArchitectures = (arm64, x86_64); SupportedPlatform = ios; SupportedPlatformVariant = simulator; }); }' >"$xc/Info.plist"
  plutil -convert xml1 "$xc/Info.plist"
  cat >"$BATS_TEST_TMPDIR/bin/xcrun" <<'XCRUN'
#!/bin/sh
case "$*" in
  lipo*simulator*) echo 'arm64 x86_64' ;;
  lipo*) echo arm64 ;;
  otool*) printf 'MH_MAGIC_64 ARM64 ALL 0x00 DYLIB 1 1 0x0\n' ;;
  vtool*simulator*) printf 'platform IOSSIMULATOR\nminos 14.0\n' ;;
  vtool*) printf 'platform IOS\nminos 14.0\n' ;;
esac
XCRUN
  printf '#!/bin/sh\nexit 0\n' >"$BATS_TEST_TMPDIR/bin/codesign"
  chmod +x "$BATS_TEST_TMPDIR/bin/"{xcrun,codesign}
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "artifact audit rejects an undiscoverable framework with an otherwise valid flat plist" {
  run uv run --offline "$audit" "$xc"
  [ "$status" -eq 0 ]
  cp -R "$device" "$app/Frameworks/"
  run uv run --offline "$audit" "$app"
  [ "$status" -eq 0 ]

  mv "$device/Notices" "$device/Resources"
  mv "$app/Frameworks/Probe.framework/Notices" "$app/Frameworks/Probe.framework/Resources"
  run uv run --offline "$audit" "$xc"
  [ "$status" -eq 1 ]
  [[ $output = *'Foundation bundle identity mismatch'*Probe.framework* ]]
  run uv run --offline "$audit" "$app"
  [ "$status" -eq 1 ]
  [[ $output = *'Foundation bundle identity mismatch'*Probe.framework* ]]
}
