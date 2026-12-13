#!/usr/bin/env bats

setup() {
  producer="$BATS_TEST_DIRNAME/../ci/native-frameworks.sh"
  root="$BATS_TEST_TMPDIR/checkout"
  mkdir -p "$root/ci" "$root/bin" "$root/sdk/iphoneos" "$root/sdk/iphonesimulator"
  cp "$producer" "$root/ci/native-frameworks.sh"
  export SDK_ROOT="$root/sdk" CURL_MARK="$root/download-started"
  export PATH="$root/bin:$PATH"
  printf '%s\n' '#!/bin/bash' '[[ $1 == --sdk && $3 == --show-sdk-path ]] || exit 2' 'printf "%s\n" "$SDK_ROOT/$2"' >"$root/bin/xcrun"
  printf '%s\n' '#!/bin/bash' 'touch "$CURL_MARK"' 'exit 79' >"$root/bin/curl"
  chmod +x "$root/bin/"*
}

sdk_floor() {
  printf '{"SupportedTargets":{"%s":{"MinimumDeploymentTarget":"%s"}}}\n' "$1" "$2" >"$SDK_ROOT/$1/settings.json"
  plutil -convert xml1 -o "$SDK_ROOT/$1/SDKSettings.plist" "$SDK_ROOT/$1/settings.json"
}

@test "producer refuses an incompatible Simulator SDK before downloading ios_system" {
  sdk_floor iphoneos 14.0
  sdk_floor iphonesimulator 15.0
  run bash "$root/ci/native-frameworks.sh" fd
  [ "$status" -eq 2 ]
  [[ "$output" == *'iphonesimulator SDK requires iOS 15.0'*'ios_system 14.0'*'DEVELOPER_DIR'* ]]
  [ ! -e "$CURL_MARK" ]
}

@test "producer leaves compatible deployment pins unchanged and reaches the download" {
  sdk_floor iphoneos 13.10
  sdk_floor iphonesimulator 14.0
  run bash "$root/ci/native-frameworks.sh" fd
  [ "$status" -eq 79 ]
  [ -f "$CURL_MARK" ]
}
