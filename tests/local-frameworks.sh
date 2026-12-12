#!/bin/bash
set -euo pipefail

repo=$(git rev-parse --show-toplevel)
fixture=$(mktemp -d)
trap 'rm -r "$fixture"' EXIT
project="$fixture/a-Shell.xcodeproj"
mkdir -p "$project/xcshareddata/xcschemes" "$fixture/Resources/Frameworks" "$fixture/cpython/XcFrameworks"
cp "$repo/a-Shell.xcodeproj/xcshareddata/xcschemes/a-Shell.xcscheme" "$project/xcshareddata/xcschemes/"
cat > "$project/project.pbxproj" <<'PBXPROJ'
{
  archiveVersion = 1;
  objectVersion = 60;
  rootObject = PROJECT;
  objects = {
    PROJECT = {isa = PBXProject; mainGroup = ROOT; buildConfigurationList = CONFIGS; compatibilityVersion = "Xcode 9.3"; targets = (22984EE922C93DBC00069497);};
    ROOT = {isa = PBXGroup; sourceTree = "<group>"; children = (FLANG, OMP, SPLIT, ALIAS, SHAPELY, SOURCE, PRODUCT);};
    FLANG = {isa = PBXFileReference; lastKnownFileType = wrapper.xcframework; sourceTree = "<group>"; path = cpython/XcFrameworks/flang_rt.xcframework;};
    OMP = {isa = PBXFileReference; lastKnownFileType = wrapper.xcframework; sourceTree = "<group>"; path = cpython/XcFrameworks/libomp.xcframework;};
    SPLIT = {isa = PBXFileReference; lastKnownFileType = wrapper.framework; sourceTree = SOURCE_ROOT; path = Resources/Frameworks/Python-pandas._libs.algos.framework;};
    ALIAS = {isa = PBXFileReference; lastKnownFileType = wrapper.framework; sourceTree = SOURCE_ROOT; path = Resources/Frameworks/PythonApandas._libs.algos.framework;};
    SHAPELY = {isa = PBXFileReference; lastKnownFileType = wrapper.framework; sourceTree = SOURCE_ROOT; path = Resources/Frameworks/Python-shapely.lib.framework;};
    SOURCE = {isa = PBXFileReference; lastKnownFileType = sourcecode.c.c; sourceTree = SOURCE_ROOT; path = main.c;};
    PRODUCT = {isa = PBXFileReference; sourceTree = BUILT_PRODUCTS_DIR; path = "a-Shell.app"; explicitFileType = wrapper.application;};
    EMBED_FLANG = {isa = PBXBuildFile; fileRef = FLANG; settings = {ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy);};};
    EMBED_OMP = {isa = PBXBuildFile; fileRef = OMP;};
    EMBED_SPLIT = {isa = PBXBuildFile; fileRef = SPLIT;};
    EMBED_ALIAS = {isa = PBXBuildFile; fileRef = ALIAS;};
    EMBED_SHAPELY = {isa = PBXBuildFile; fileRef = SHAPELY;};
    COMPILE = {isa = PBXBuildFile; fileRef = SOURCE;};
    EMBED = {isa = PBXCopyFilesBuildPhase; name = "Embed Frameworks"; dstPath = ""; dstSubfolderSpec = 10; files = (EMBED_FLANG, EMBED_OMP, EMBED_SPLIT, EMBED_ALIAS, EMBED_SHAPELY);};
    SOURCES = {isa = PBXSourcesBuildPhase; files = (COMPILE);};
    22984EE922C93DBC00069497 = {isa = PBXNativeTarget; name = "a-Shell"; buildPhases = (SOURCES, EMBED); buildConfigurationList = CONFIGS; dependencies = (); productReference = PRODUCT; productType = "com.apple.product-type.application";};
    CONFIGS = {isa = XCConfigurationList; buildConfigurations = (DEBUG); defaultConfigurationName = Debug;};
    DEBUG = {isa = XCBuildConfiguration; name = Debug; buildSettings = {PRODUCT_NAME = "a-Shell"; PRODUCT_BUNDLE_IDENTIFIER = org.example.fixture; GENERATE_INFOPLIST_FILE = YES; IPHONEOS_DEPLOYMENT_TARGET = 15.0; SDKROOT = iphoneos;};};
  };
}
PBXPROJ

printf 'int main(void) { return 0; }\n' > "$fixture/main.c"
framework() {
  local folder=$1 name=$2 bundle
  bundle="$folder/$name.framework"
  mkdir -p "$bundle"
  printf '<plist version="1.0"><dict><key>CFBundleExecutable</key><string>%s</string><key>CFBundleIdentifier</key><string>org.example.%s</string><key>CFBundlePackageType</key><string>FMWK</string></dict></plist>\n' "$name" "${name//_/-}" > "$bundle/Info.plist"
  xcrun --sdk iphonesimulator clang -target arm64-apple-ios15.0-simulator \
    -dynamiclib -install_name "@rpath/$name.framework/$name" "$fixture/main.c" -o "$bundle/$name"
}
runtime() {
  framework "$fixture" "$1"
  xcodebuild -create-xcframework -framework "$fixture/$1.framework" \
    -output "$fixture/cpython/XcFrameworks/$1.xcframework"
}
runtime libgfortran
framework "$fixture/Resources/Frameworks" Python-pandas.pandas

build() {
  xcodebuild -project "$1" -scheme a-Shell -configuration Debug -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$fixture/build-$2" ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build
}
status=0
build "$project" runtimes > "$fixture/baseline.log" 2>&1 || status=$?
[[ $status == 65 ]]
for name in flang_rt.xcframework libomp.xcframework; do
  grep -F 'error: There is no XCFramework found' "$fixture/baseline.log" | grep -F "$name"
done

# Xcode reports missing XCFramework slices during planning, before the copy tasks.
runtime flang_rt
runtime libomp
status=0
build "$project" python > "$fixture/baseline.log" 2>&1 || status=$?
[[ $status == 65 ]]
for name in Python-pandas._libs.algos.framework PythonApandas._libs.algos.framework Python-shapely.lib.framework; do
  grep -F 'error:' "$fixture/baseline.log" | grep -F "$name" || { tail -60 "$fixture/baseline.log"; exit 1; }
done
mv "$fixture/cpython/XcFrameworks/"{flang_rt,libomp}.xcframework "$fixture/"

# A present optional module for the second interpreter still gets embedded.
framework "$fixture/Resources/Frameworks" PythonApandas._libs.algos
cp "$project/project.pbxproj" "$fixture/original.pbxproj"
local_project=$(uv run "$repo/ci/build-app.py" local-project --root "$fixture")
cmp "$project/project.pbxproj" "$fixture/original.pbxproj"
cp "$local_project/project.pbxproj" "$fixture/generated.pbxproj"
uv run "$repo/ci/build-app.py" local-project --root "$fixture"
cmp "$local_project/project.pbxproj" "$fixture/generated.pbxproj"
build "$local_project" local
embedded="$fixture/build-local/Build/Products/Debug-iphonesimulator/a-Shell.app/Frameworks"
[[ -f "$embedded/libgfortran.framework/libgfortran" ]]
[[ -f "$embedded/Python-pandas.pandas.framework/Python-pandas.pandas" ]]
[[ -f "$embedded/PythonApandas._libs.algos.framework/PythonApandas._libs.algos" ]]
bundles=("$embedded"/*)
[[ ${#bundles[@]} == 3 ]]
