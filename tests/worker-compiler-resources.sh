#!/bin/bash
# Exercise the worker resource build phase with the stock Full and Mini catalogs.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/worker-compiler-resources.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT

generate() {
    SRCROOT="$PWD" ASHELL_WORKER_COMMAND_CATALOG="$1/commandDictionary.plist" \
        TARGET_BUILD_DIR="$work" UNLOCALIZED_RESOURCES_FOLDER_PATH="$1" \
        DERIVED_FILE_DIR="$work/$1-derived" ASHELL_WORKER_HOST_IDENTIFIER="org.example.$1" \
        /bin/bash ShellWorkers/resources.sh
}

generate Resources
generate Resources_mini

for command in cc clang ar ranlib; do
    full="$work/Resources"
    mini="$work/Resources_mini"
    case "$command" in
        ar|ranlib) expected='["@rpath/ar.framework/ar","main","","file"]' ;;
        *) expected="[\"MAIN\",\"ashell_worker_$command\",\"\",\"file\"]" ;;
    esac
    if ! plutil -extract "$command" json -o - "$full/commandDictionary.plist" |
        jq -e --argjson expected "$expected" '. == $expected' >/dev/null; then
        echo "FAIL Full does not register $command in the worker" >&2
        exit 1
    fi
    placeholder="$full/bin/$command"
    if [[ ! -f "$placeholder" || -L "$placeholder" || -s "$placeholder" || ! -x "$placeholder" ]]; then
        echo "FAIL Full $command is missing an empty executable placeholder" >&2
        exit 1
    fi
    if [[ $(PATH="$full/bin" /bin/dash -c 'command -v "$1"' dash "$command") != "$placeholder" ]]; then
        echo "FAIL Dash cannot resolve the Full $command placeholder" >&2
        exit 1
    fi
    if plutil -extract "$command" json -o - "$mini/commandDictionary.plist" >/dev/null 2>&1 ||
        [[ -e "$mini/bin/$command" || -L "$mini/bin/$command" ]] ||
        PATH="$mini/bin" /bin/dash -c 'command -v "$1"' dash "$command" >/dev/null; then
        echo "FAIL Mini exposes $command" >&2
        exit 1
    fi
done
printf 'PASS Full registers cc, clang, ar and ranlib with executable placeholders while Mini omits them\n'
