#!/bin/bash
set -euo pipefail

repo=$(git rev-parse --show-toplevel)
app_project="$repo/a-Shell.xcodeproj/project.pbxproj"
configs=$(plutil -convert json -o - "$app_project" | jq -er '
  .objects as $objects
  | $objects[] | select(.isa == "PBXNativeTarget" and .name == "a-Shell")
  | select(any(.buildPhases[] | $objects[.];
      .isa == "PBXCopyFilesBuildPhase" and .name == "Embed Frameworks" and (.dstSubfolderSpec | tostring) == "10"
      and any(.files[] | $objects[.];
        $objects[.fileRef // ""].path == "cpython/Python-aux/libzmq.xcframework")))
  | $objects[.buildConfigurationList].buildConfigurations
  | select(map($objects[.].name) | sort == ["Debug", "Release"])
  | .[]
') || { echo "Expected the full app's Debug and Release configurations and libzmq embed entry" >&2; exit 1; }
fixture=$(mktemp -d)
trap 'rm -r "$fixture"' EXIT
project="$fixture/Probe.xcodeproj"
mkdir -p "$project"

# Run Xcode's copy phase with the full app's setting and one XCFramework in isolation.
cat > "$project/project.pbxproj" <<'PBXPROJ'
{
  archiveVersion = 1;
  objectVersion = 60;
  rootObject = PROJECT;
  objects = {
    PROJECT = {isa = PBXProject; mainGroup = ROOT; buildConfigurationList = CONFIG; compatibilityVersion = "Xcode 9.3"; targets = (APP);};
    ROOT = {isa = PBXGroup; sourceTree = "<group>"; children = (ZMQ, MAIN, PRODUCT);};
    ZMQ = {isa = PBXFileReference; lastKnownFileType = wrapper.xcframework; sourceTree = SOURCE_ROOT; path = libzmq.xcframework;};
    MAIN = {isa = PBXFileReference; lastKnownFileType = sourcecode.c.c; sourceTree = SOURCE_ROOT; path = main.c;};
    PRODUCT = {isa = PBXFileReference; explicitFileType = wrapper.application; sourceTree = BUILT_PRODUCTS_DIR; path = Probe.app;};
    COPY = {isa = PBXBuildFile; fileRef = ZMQ; settings = {ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy);};};
    COMPILE = {isa = PBXBuildFile; fileRef = MAIN;};
    SOURCES = {isa = PBXSourcesBuildPhase; files = (COMPILE);};
    EMBED = {isa = PBXCopyFilesBuildPhase; name = "Embed Frameworks"; dstPath = ""; dstSubfolderSpec = 10; files = (COPY);};
    APP = {isa = PBXNativeTarget; name = Probe; buildPhases = (SOURCES, EMBED); buildConfigurationList = CONFIG; productReference = PRODUCT; productType = "com.apple.product-type.application";};
    CONFIG = {isa = XCConfigurationList; buildConfigurations = (RELEASE); defaultConfigurationName = Release;};
    RELEASE = {isa = XCBuildConfiguration; name = Release; buildSettings = {PRODUCT_NAME = Probe; PRODUCT_BUNDLE_IDENTIFIER = org.example.embedprobe; GENERATE_INFOPLIST_FILE = YES; IPHONEOS_DEPLOYMENT_TARGET = 15.0; SDKROOT = iphoneos; SKIP_INSTALL = NO;};};
  };
}
PBXPROJ
printf 'int main(void) { return 0; }\n' > "$fixture/main.c"
printf 'int zmq_fixture(void) { return 0; }\n' > "$fixture/zmq.c"
xcrun --sdk iphoneos clang -target arm64-apple-ios15.0 -c "$fixture/zmq.c" -o "$fixture/zmq.o"
xcrun libtool -static -o "$fixture/libzmq.a" "$fixture/zmq.o"
xcodebuild -create-xcframework -library "$fixture/libzmq.a" -output "$fixture/static.xcframework"

mkdir -p "$fixture/libzmq.framework"
xcrun --sdk iphonesimulator clang -target "$(uname -m)-apple-ios15.0-simulator" -dynamiclib \
  -install_name @rpath/libzmq.framework/libzmq "$fixture/zmq.c" -o "$fixture/libzmq.framework/libzmq"
printf '%s\n' '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>libzmq</string><key>CFBundleIdentifier</key><string>org.example.libzmq</string><key>CFBundlePackageType</key><string>FMWK</string></dict></plist>' > "$fixture/libzmq.framework/Info.plist"
xcodebuild -create-xcframework -framework "$fixture/libzmq.framework" -output "$fixture/dynamic.xcframework"

for config in $configs; do
  name=$(plutil -extract "objects.$config.name" raw -o - "$app_project")
  excludes=$(plutil -extract "objects.$config.buildSettings.EXCLUDED_SOURCE_FILE_NAMES" raw -o - "$app_project" 2>/dev/null) || excludes=
  ln -sfn "$fixture/static.xcframework" "$fixture/libzmq.xcframework"
  xcodebuild -quiet -project "$project" -scheme Probe -destination generic/platform=iOS \
    -derivedDataPath "$fixture/static-$name" -archivePath "$fixture/$name.xcarchive" \
    CODE_SIGNING_ALLOWED=NO "EXCLUDED_SOURCE_FILE_NAMES=$excludes" archive
  app="$fixture/$name.xcarchive/Products/Applications/Probe.app"
  test -d "$app"
  embedded_archive=$(find "$app" -name libzmq.a -print)
  if [[ -n "$embedded_archive" ]]; then
    echo "$name embeds libzmq.a" >&2
    exit 1
  fi

  ln -sfn "$fixture/dynamic.xcframework" "$fixture/libzmq.xcframework"
  xcodebuild -quiet -project "$project" -scheme Probe -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$fixture/dynamic-$name" "ARCHS=$(uname -m)" \
    CODE_SIGNING_ALLOWED=NO "EXCLUDED_SOURCE_FILE_NAMES=$excludes" build
  test -f "$fixture/dynamic-$name/Build/Products/Release-iphonesimulator/Probe.app/Frameworks/libzmq.framework/libzmq"
  echo "$name: static archive omitted, dynamic framework embedded"
done
