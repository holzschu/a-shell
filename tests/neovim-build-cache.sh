#!/bin/bash
# Requires Xcode with macOS and iPhoneOS SDKs; no Neovim build or internet access is needed.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd -P)
fixture=$(mktemp -d)
server_pid=
trap 'if [[ -n $server_pid ]]; then kill "$server_pid" 2>/dev/null || :; wait "$server_pid" 2>/dev/null || :; fi; rm -r "${fixture:?}"' EXIT
cache="$fixture/cache"
output="$fixture/payload"

check_missing_framework() {
  local image=$1 status=0
  /usr/bin/env -i HOME="$fixture" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    NVIM_IOS_CACHE="$cache" NVIM_IOS_SDK=iphoneos NVIM_IOS_ARCH=arm64 \
    /bin/bash "$repo/utils/a-shell/neovim-port/build.sh" payload "$output" \
    >"$fixture/log" 2>&1 || status=$?
  if [[ $status != 1 || -e $output ]] ||
    ! grep -Fq "Missing $cache/$image.framework/$image; run 'build.sh native' with the same cache, SDK and architecture first." "$fixture/log"; then
    printf 'Expected missing %s before creating the payload (exit %s).\n' "$image" "$status" >&2
    cat "$fixture/log" >&2
    return 1
  fi
}

check_missing_framework Nvim
mkdir -p "$cache/Nvim.framework" "$cache/NvimCommand.framework"
printf 'framework fixture\n' >"$cache/Nvim.framework/Nvim"
check_missing_framework NvimCommand
: >"$cache/NvimCommand.framework/NvimCommand"
check_missing_framework NvimCommand

# With only stock macOS tools, native must name the first missing prerequisite.
mkdir -p "$fixture/sdk/ios_system.framework/Headers"
touch "$fixture/sdk/ios_system.framework/Headers/ios_spawn.h"
status=0
/usr/bin/env -i HOME="$fixture" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
  NVIM_IOS_CACHE="$fixture/native-cache" NVIM_IOS_SDK=iphoneos NVIM_IOS_ARCH=arm64 \
  NVIM_IOS_FRAMEWORKS="$fixture/sdk" \
  /bin/bash "$repo/utils/a-shell/neovim-port/build.sh" native \
  >"$fixture/log" 2>&1 || status=$?
if [[ $status != 1 || -e $fixture/native-cache ]] ||
  ! grep -Fxq 'Missing required build tool: cmake (check PATH)' "$fixture/log"; then
  printf 'Expected native to report missing cmake before creating the cache (exit %s).\n' "$status" >&2
  cat "$fixture/log" >&2
  exit 1
fi

# Serve small archives containing intentionally incompatible sources. The real
# curl reads the fixture config unless native disables it; no request leaves loopback.
mkdir -p "$fixture/tools" "$fixture/home" "$fixture/sources/neovim-0.12.6" \
  "$fixture/sources/luajit-fbb36bb6bfa88716a47c58bcf9ce9f2ef752abac"
tar -czf "$fixture/archive.tar.gz" -C "$fixture/sources" .
printf 'netrc-optional\n' >"$fixture/home/.curlrc"
(umask 077; printf 'machine 127.0.0.1 login fixture password fixture\n' >"$fixture/home/.netrc")
/usr/bin/perl - "$fixture" <<'PERL' &
use strict;
use warnings;
use IO::Socket::INET;
my $root = shift;
my $listener = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5)
    or die "Listen: $!";
open my $archive, '<:raw', "$root/archive.tar.gz" or die "Archive: $!";
my $body = do { local $/; <$archive> };
open my $port, '>', "$root/port.tmp" or die "Port: $!";
print {$port} $listener->sockport;
close $port or die "Close port: $!";
rename "$root/port.tmp", "$root/port" or die "Publish port: $!";
while (my $client = $listener->accept) {
    my $request = <$client> // '';
    my $denied = $request =~ m{^GET /denied };
    while (my $header = <$client>) {
        last if $header eq "\r\n";
        $denied ||= $header =~ /^Authorization:/i;
    }
    if ($denied) {
        print {$client} "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    } else {
        print {$client} "HTTP/1.1 200 OK\r\nContent-Length: ", length($body),
            "\r\nConnection: close\r\n\r\n", $body;
    }
    close $client;
}
PERL
server_pid=$!
for ((i=0; i<100; i++)); do
  [[ -f $fixture/port ]] && break
  sleep 0.05
done
if [[ ! -f $fixture/port ]]; then
  printf 'Loopback HTTP fixture did not start.\n' >&2
  exit 1
fi

# Redirect only the pinned URLs, preserving curl's option order and behavior.
cat >"$fixture/tools/curl" <<'BASH'
#!/bin/bash
set -euo pipefail
args=()
for arg; do
  case "$arg" in
    https://codeload.github.com/neovim/neovim/tar.gz/refs/tags/*) arg="$BASE_URL/neovim" ;;
    https://github.com/luajit/luajit/archive/*) arg="$BASE_URL/$LUAJIT_ROUTE" ;;
    *://*) exit 2 ;;
  esac
  args+=("$arg")
done
exec /usr/bin/curl "${args[@]}"
BASH
for tool in cmake ninja luajit; do
  ln -s /usr/bin/false "$fixture/tools/$tool"
done
printf '#!/bin/bash\n/bin/cat >/dev/null\n' >"$fixture/tools/shasum"
printf '#!/bin/bash\n/bin/echo "fixture 99999999 0 99999999"\n' >"$fixture/tools/df"
chmod +x "$fixture/tools/curl" "$fixture/tools/shasum" "$fixture/tools/df"
run_native() {
  /usr/bin/env -i HOME="$fixture/home" CURL_HOME="$fixture/home" \
    PATH="$fixture/tools:/usr/bin:/bin:/usr/sbin:/sbin" \
    BASE_URL="http://127.0.0.1:$(<"$fixture/port")" LUAJIT_ROUTE="$1" \
    NVIM_IOS_CACHE="$2" NVIM_IOS_SDK=iphoneos NVIM_IOS_ARCH=arm64 \
    NVIM_IOS_FRAMEWORKS="$fixture/sdk" \
    /bin/bash "$repo/utils/a-shell/neovim-port/build.sh" native >"$fixture/log" 2>&1
}

status=0
run_native luajit "$fixture/patch-cache" || status=$?
if [[ $status != 1 || -e $fixture/patch-cache/Nvim.framework ]] ||
  ! cmp -s "$fixture/archive.tar.gz" "$fixture/patch-cache/source.tar.gz" ||
  ! cmp -s "$fixture/archive.tar.gz" "$fixture/patch-cache/luajit.tar.gz" ||
  ! grep -Fq 'Cannot apply luajit.patch to ' "$fixture/log"; then
  printf 'Expected both archives to download before the incompatible LuaJIT patch (exit %s).\n' "$status" >&2
  cat "$fixture/log" >&2
  exit 1
fi

status=0
run_native denied "$fixture/denied-cache" || status=$?
if [[ $status != 22 || -e $fixture/denied-cache/luajit.tar.gz ]] ||
  ! grep -Fxq 'Download failed: https://github.com/luajit/luajit/archive/fbb36bb6bfa88716a47c58bcf9ce9f2ef752abac.tar.gz (HTTP 401)' "$fixture/log"; then
  printf 'Expected native to report the failed download URL and HTTP 401 (exit %s).\n' "$status" >&2
  cat "$fixture/log" >&2
  exit 1
fi

# Use a real Makefile and the direct Xcode clang, which does not supply a
# default macOS SDK. The tiny LuaJIT fixture compiles only a host executable.
lj=luajit-fbb36bb6bfa88716a47c58bcf9ce9f2ef752abac
mkdir -p "$fixture/host-tools" "$fixture/host-sources/$lj/src" \
  "$fixture/host-sources/neovim-0.12.6/cmake.deps"
# Supply the upstream patch's line offset and context; this file isn't compiled.
for ((i=1; i<40; i++)); do printf '\n'; done >"$fixture/host-sources/$lj/src/lib_os.c"
cat >>"$fixture/host-sources/$lj/src/lib_os.c" <<'C'
LJLIB_CF(os_execute)
{
#if LJ_NO_SYSTEM
#if LJ_52
  errno = ENOSYS;
  return luaL_fileresult(L, 0, NULL);
#endif
}
C
printf '#include <stdio.h>\nint main(void) { return puts("host compiler works") < 0; }\n' \
  >"$fixture/host-sources/$lj/src/host.c"
cat >"$fixture/host-sources/$lj/src/Makefile" <<'MAKE'
libluajit.a:
	$(HOST_CC) host.c -o host-probe
	./host-probe
	touch $@ lua.h lauxlib.h lualib.h luaconf.h luajit.h
MAKE
cat >"$fixture/host-tools/clang" <<'BASH'
#!/bin/bash
if [[ $IMPLICIT_HOST_SDK == yes ]]; then
  exec /usr/bin/clang "$@"
fi
exec "$(xcrun --sdk macosx --find clang)" "$@"
BASH

# Exercise both LuaJIT architectures without requiring Rosetta. Code generation
# loads nlua0 into this interpreter, not into CMake or the parent shell.
cat >"$fixture/host-tools/luajit" <<'BASH'
#!/bin/bash
printf '%s' "$LUAJIT_ARCH"
BASH

# Replace the expensive external CMake build with a local dependency fixture.
# The host configure has no Luv by default and resolves the supplied prefix.
cat >"$fixture/host-tools/cmake" <<'BASH'
#!/bin/bash
set -euo pipefail
case "$LUAJIT_ARCH" in
  arm64) expected_arch=arm64 ;;
  x64) expected_arch=x86_64 ;;
esac
case "$1:$2" in
  -S:*/cmake.deps)
    test "$SDKROOT" = "$(xcrun --sdk macosx --show-sdk-path)"
    for arg; do
      case "$arg" in
        -DCMAKE_OSX_ARCHITECTURES=*) deps_arch=${arg#*=} ;;
        -DDEPS_CMAKE_CACHE_ARGS=-DCMAKE_OSX_ARCHITECTURES:STRING=*) lpeg_arch=${arg##*=} ;;
      esac
    done
    test "${deps_arch:-}" = "$expected_arch" || { echo 'Host deps architecture did not match LuaJIT' >&2; exit 1; }
    test "${lpeg_arch:-}" = "$expected_arch" || { echo 'ExternalProject architecture did not match LuaJIT' >&2; exit 1; }
    mkdir -p "$4"
    touch "$4/host-deps-configured"
    ;;
  --build:*/host-deps)
    test -f "$2/host-deps-configured"
    test "$HOST_CFLAGS:$HOST_LDFLAGS:$TARGET_FLAGS" = "-arch $expected_arch:-arch $expected_arch:-arch $expected_arch"
    mkdir -p "$2/usr/lib" "$2/usr/include"
    touch "$2/usr/lib/libluv.a" "$2/usr/include/luv.h"
    ;;
  -S:*)
    prefix=
    for arg; do
      case "$arg" in
        -DDEPS_PREFIX=*) prefix=${arg#*=} ;;
        -DCMAKE_OSX_ARCHITECTURES=*) host_arch=${arg#*=} ;;
      esac
    done
    test "${host_arch:-}" = "$expected_arch" || { echo 'Host module architecture did not match LuaJIT' >&2; exit 1; }
    if [[ -z $prefix || ! -f $prefix/lib/libluv.a || ! -f $prefix/include/luv.h ]]; then
      echo 'Could NOT find Luv (missing: LUV_LIBRARY LUV_INCLUDE_DIR)' >&2
      exit 1
    fi
    mkdir -p "$4"
    touch "$4/host-configured"
    ;;
  --build:*/host)
    test -f "$2/host-configured"
    echo 'Host nlua0 fixture reached'
    exit 42  # Stop at the host build; never enter the iOS dependency build.
    ;;
  *) exit 2 ;;
esac
BASH
chmod +x "$fixture/host-tools/clang" "$fixture/host-tools/cmake" "$fixture/host-tools/luajit"
failures=0
for lua_arch in arm64 x64; do
  implicit_sdk=no
  [[ $lua_arch != arm64 ]] || implicit_sdk=yes
  host_cache="$fixture/host-cache-$lua_arch"
  mkdir "$host_cache"
  cp -R "$fixture/host-sources/." "$host_cache"
  touch "$host_cache/source.tar.gz" "$host_cache/luajit.tar.gz"
  status=0
  /usr/bin/env -i HOME="$fixture/home" PATH="$fixture/host-tools:$fixture/tools:/usr/bin:/bin:/usr/sbin:/sbin" \
    IMPLICIT_HOST_SDK="$implicit_sdk" LUAJIT_ARCH="$lua_arch" CMAKE_OSX_ARCHITECTURES=unexpected \
    NVIM_IOS_CACHE="$host_cache" \
    NVIM_IOS_SDK=iphoneos NVIM_IOS_ARCH=arm64 NVIM_IOS_FRAMEWORKS="$fixture/sdk" \
    /bin/bash "$repo/utils/a-shell/neovim-port/build.sh" native >"$fixture/log" 2>&1 || status=$?
  if [[ $status != 42 ]] || ! grep -Fxq 'host compiler works' "$fixture/log" ||
    ! grep -Fxq 'Host nlua0 fixture reached' "$fixture/log"; then
    printf 'Expected host compilation and nlua0 for LuaJIT %s (implicit SDK %s, exit %s).\n' "$lua_arch" "$implicit_sdk" "$status" >&2
    cat "$fixture/log" >&2
    failures=1
  fi
done
exit "$failures"
