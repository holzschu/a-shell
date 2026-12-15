#!/usr/bin/env bats

setup() {
  project="$BATS_TEST_TMPDIR/project"
  source_root="$BATS_TEST_DIRNAME/.."
  mkdir -p "$project"/{ShellWorkers,a-Shell.xcodeproj,Resources_mini/Settings.bundle,a-Shell,Settings.bundle}
  cp "$source_root/ShellWorkers/generate-targets.sh" "$project/ShellWorkers/"
  cp "$source_root/a-Shell/Info.plist" "$project/a-Shell/"
  cp "$source_root/Settings.bundle/Root.plist" "$project/Settings.bundle/"
  cp "$source_root/a-Shell-mini-Info.plist" "$project/"
  cp "$source_root/a-Shell.xcodeproj/project.pbxproj" "$project/a-Shell.xcodeproj/"
  cp "$source_root/Resources_mini/Settings.bundle/Root.plist" "$project/Resources_mini/Settings.bundle/"
}

check_graph() {
  local expected=$1 count
  count=$(plutil -extract ShellWorkerCount raw -o - "$project/a-Shell-mini-Info.plist")
  [ "$count" -eq "$expected" ]
  plutil -convert json -o - "$project/a-Shell.xcodeproj/project.pbxproj" | jq -e --argjson count "$expected" '
    .objects as $o | $o[.rootObject] as $project |
    ($o | to_entries | map(select(.value.isa == "PBXNativeTarget" and (.value.name | test("^ShellWorker[A-Z]$"))))) as $workers |
    ($o[] | select(.isa == "PBXNativeTarget" and .name == "a-Shell-mini")) as $host |
    ($workers | map(.key) | sort) as $targetIDs |
    ($workers | map(.value.productReference) | sort) as $productIDs |
    ($workers | map(.value.name + ".appex") | sort) as $productNames |
    ([$host.dependencies[] | $o[.] | select($o[.target].name | strings | test("^ShellWorker[A-Z]$"))]) as $deps |
    ([$o | to_entries[] | select(.value.isa == "PBXContainerItemProxy" and (.value.remoteInfo | strings | test("^ShellWorker[A-Z]$"))) | .key] | sort) as $proxies |
    ($host.buildPhases[] | $o[.] | select(.name == "Embed Shell Workers")) as $embed |
    ($targetIDs | length) == $count and
    ([$project.targets[] | select($o[.].name | strings | test("^ShellWorker[A-Z]$"))] | sort) == $targetIDs and
    ($deps | map(.target) | sort) == $targetIDs and
    ($deps | map(.targetProxy) | sort) == $proxies and
    all($deps[]; .target == $o[.targetProxy].remoteGlobalIDString) and
    ([$o[] | select(.isa == "PBXGroup") | .children[] | select($o[.].path | strings | test("^ShellWorker[A-Z]\\.appex$"))] | sort) == $productIDs and
    ([$o[] | .path | strings | select(test("^ShellWorker[A-Z]\\.appex$"))] | sort) == $productNames and
    ([$embed.files[] | $o[.].fileRef] | sort) == $productIDs'
}

@test "reducing and re-expanding workers preserves the Xcode graph and is idempotent" {
  run sh "$project/ShellWorkers/generate-targets.sh" 3
  [ "$status" -eq 0 ]
  check_graph 3
  run sh "$project/ShellWorkers/generate-targets.sh" 3
  [ "$status" -eq 0 ]
  [[ $output = *'project: 3 workers, no change'* ]]
  run sh "$project/ShellWorkers/generate-targets.sh" 10
  [ "$status" -eq 0 ]
  check_graph 10
  run sh "$project/ShellWorkers/generate-targets.sh" 10
  [ "$status" -eq 0 ]
  [[ $output = *'project: 10 workers, no change'* ]]
}

@test "Full embeds its own workers with its own catalog and settings" {
  for count in 2 4; do
    run sh "$project/ShellWorkers/generate-targets.sh" "$count"
    [ "$status" -eq 0 ]
    check_graph "$count"
    [ "$(plutil -extract ShellWorkerCount raw -o - "$project/a-Shell/Info.plist")" -eq "$count" ]
    plutil -convert json -o - "$project/Settings.bundle/Root.plist" | jq -e --argjson count "$count" '
      [.PreferenceSpecifiers[] | select(.Key == "worker_limit").Values] == [[range($count + 1)]]'
    plutil -convert json -o - "$project/a-Shell.xcodeproj/project.pbxproj" | jq -e --argjson count "$count" '
      .objects as $o |
      ($o[] | select(.isa == "PBXNativeTarget" and .name == "a-Shell")) as $host |
      [$host.buildPhases[] | $o[.] | select(.name == "Embed Shell Workers").files[] | $o[.].fileRef] as $products |
      [$host.dependencies[] | $o[.] | $o[.target] | select(.productType == "com.apple.product-type.extensionkit-extension")] as $workers |
      ($workers | length) == $count and ($products | unique | length) == $count and
      ($products | sort) == ([$workers[].productReference] | sort) and
      all($workers[] | $o[.buildConfigurationList].buildConfigurations[] | $o[.].buildSettings;
        (.ASHELL_WORKER_HOST_IDENTIFIER | endswith(".a-Shell")) and
        (.ASHELL_WORKER_HOST_IDENTIFIER as $hostID | .PRODUCT_BUNDLE_IDENTIFIER | startswith($hostID + ".")) and
        .ASHELL_WORKER_COMMAND_CATALOG == "Resources/commandDictionary.plist")'
  done
}

@test "Full and its embedded extensions share the app and build versions" {
  run sh "$project/ShellWorkers/generate-targets.sh" 3
  [ "$status" -eq 0 ]
  plutil -convert json -o - "$project/a-Shell.xcodeproj/project.pbxproj" | jq -e '
    .objects as $o |
    ($o[] | select(.isa == "PBXNativeTarget" and .name == "a-Shell")) as $host |
    [$host.buildPhases[] | $o[.] | select(.isa == "PBXCopyFilesBuildPhase").files[] |
      $o[.].fileRef | strings | select($o[.].path | strings | endswith(".appex"))] as $products |
    [$o[] | select(.isa == "PBXNativeTarget" and (.productReference | IN($products[])))] as $extensions |
    ($extensions | length) == 5 and
    ([$host, $extensions[]] | map(
      [$o[.buildConfigurationList].buildConfigurations[] | $o[.] |
        [.name, .buildSettings.MARKETING_VERSION, .buildSettings.CURRENT_PROJECT_VERSION]] | sort)
      | unique | length) == 1'
}

@test "an invalid count in the source plist leaves both apps unchanged" {
  for count in 0 27; do
    plutil -replace ShellWorkerCount -integer "$count" "$project/a-Shell-mini-Info.plist"
    shasum -a 256 "$project"/{a-Shell-mini-Info.plist,a-Shell/Info.plist,a-Shell.xcodeproj/project.pbxproj,Settings.bundle/Root.plist,Resources_mini/Settings.bundle/Root.plist} > "$BATS_TEST_TMPDIR/before"
    run sh "$project/ShellWorkers/generate-targets.sh"
    [ "$status" -eq 2 ]
    shasum -a 256 -c "$BATS_TEST_TMPDIR/before"
  done
}

@test "a missing worker dependency does not rewrite the project" {
  local pbxproj="$project/a-Shell.xcodeproj/project.pbxproj" dependency
  dependency=$(plutil -convert json -o - "$pbxproj" | jq -er '
    .objects as $o | $o | to_entries[] |
    select(.value.isa == "PBXTargetDependency" and $o[.value.target].name == "ShellWorkerJ") | .key')
  awk -v id="$dependency" '
    $1 == id && / = \{$/ { skip = 1 }
    skip && /^\t\t};$/ { skip = 0; next }
    !skip { print }
  ' "$pbxproj" > "$project/missing-dependency.pbxproj"
  cp "$project/missing-dependency.pbxproj" "$pbxproj"

  run sh "$project/ShellWorkers/generate-targets.sh" 9
  [ "$status" -eq 1 ]
  [[ $output = *'incomplete Xcode graph for ShellWorkerJ'* ]]
  cmp "$project/missing-dependency.pbxproj" "$pbxproj"
}

@test "an explicit count repairs a negative worker count in Full" {
  plutil -replace ShellWorkerCount -integer -1 "$project/a-Shell/Info.plist"
  run sh "$project/ShellWorkers/generate-targets.sh" 4
  [ "$status" -eq 0 ]
  [ "$(plutil -extract ShellWorkerCount raw -o - "$project/a-Shell/Info.plist")" -eq 4 ]
  check_graph 4
}
