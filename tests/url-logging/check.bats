#!/usr/bin/env bats

setup() {
  export URL_FIXTURE="$BATS_TEST_TMPDIR"
  export PATH="$URL_FIXTURE/bin:$PATH"
  mkdir -p "$URL_FIXTURE"/{bin,Documents,Library/Preferences}
  printf '%s\n' '{ CFBundleDisplayName = "a-Shell mini"; }' > "$URL_FIXTURE/Info.plist"
  printf '%s\n' '{ AppleLanguages = (en); }' > "$URL_FIXTURE/Library/Preferences/.GlobalPreferences.plist"
  cat > "$URL_FIXTURE/bin/xcrun" <<'XCRUN'
#!/bin/bash
set -eu
case "$2" in
  list) jq -n --arg p "$URL_FIXTURE" '{devices:{fixture:[{udid:"fixture",dataPath:$p}]}}' ;;
  get_app_container) printf '%s\n' "$URL_FIXTURE" ;;
  launch) sleep 15 >/dev/null 2>&1 & printf 'local.fixture: %s\n' "$!" ;;
  openurl) printf '%s' "${4##*%20}" > "$URL_FIXTURE/destination" ;;
  spawn) printf 'We received an URL in openURLContexts: URI_LOG_%%s_OK URI_LOG_%%25s_OK\n' ;;
esac
XCRUN
  cat > "$URL_FIXTURE/bin/axe" <<'AXE'
#!/bin/bash
set -eu
case "$1" in
  describe-ui)
    if [[ ! -e $URL_FIXTURE/first ]]; then touch "$URL_FIXTURE/first"; exit 1; fi
    if [[ ! -e $URL_FIXTURE/unrelated ]]; then
      touch "$URL_FIXTURE/unrelated"
      label='Open in “Other app”?'
    else
      touch "$URL_FIXTURE/expected"
      label='Open in “a-Shell mini”?'
    fi
    jq -n --arg label "$label" '{type:"Sheet",AXLabel:$label,children:[{type:"Button",AXLabel:"Open",enabled:true,frame:{x:100,y:200,width:40,height:20}}]}' ;;
  tap)
    printf '%s\n' "$*" >> "$URL_FIXTURE/taps"
    [[ -e $URL_FIXTURE/expected && $* == 'tap --udid fixture -x 120 -y 210' ]]
    printf 'URI_LOG_%%s_OK\n' > "$(< "$URL_FIXTURE/destination")" ;;
esac
AXE
  chmod +x "$URL_FIXTURE/bin/"{xcrun,axe}
}

@test "URL probe waits for the exact app confirmation after a transient AX error" {
  run sh "$BATS_TEST_DIRNAME/check.sh" fixture local.fixture --confirm-open
  [ "$status" -eq 0 ]
  [[ $output = *URL_LOGGING_PASS* ]]
  [ "$(< "$URL_FIXTURE/taps")" = 'tap --udid fixture -x 120 -y 210' ]
}
