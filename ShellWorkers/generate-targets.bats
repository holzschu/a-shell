#!/usr/bin/env bats

setup() {
  project="$BATS_TEST_TMPDIR/project"
  source_root="$BATS_TEST_DIRNAME/.."
  mkdir -p "$project"/{ShellWorkers,a-Shell.xcodeproj,Resources_mini/Settings.bundle}
  cp "$source_root/ShellWorkers/generate-targets.sh" "$project/ShellWorkers/"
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
