#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

test_root="$(mktemp -d "${TMPDIR:-/tmp}/framelimiter-test.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT

test_home="$test_root/home"
test_app="$test_root/IntelGame.app"
mkdir -p "$test_home" "$test_app/Contents/MacOS"

plist="$test_app/Contents/Info.plist"
plutil -create xml1 "$plist"
plutil -insert CFBundleExecutable -string IntelGame "$plist"
plutil -insert CFBundleIdentifier -string com.example.intel-game "$plist"
plutil -insert CFBundlePackageType -string APPL "$plist"

printf 'int main(void) { return 0; }\n' |
    clang -arch x86_64 -x c - -o "$test_app/Contents/MacOS/IntelGame"
codesign --force --sign - "$test_app" >/dev/null

./scripts/build.sh >/dev/null
wrapper="$test_app/Contents/MacOS/IntelGame"
before="$(shasum "$wrapper")"
expect_usage_error() {
    local rc=0
    HOME="$test_home" ./scripts/install-lsenv.sh install "$test_app" "$@" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 2 ]; then
        echo "expected usage error for $*, got exit $rc" >&2
        exit 1
    fi
}
expect_usage_error --backend
expect_usage_error --backend=
expect_usage_error --backend=unknown
expect_usage_error --unknown
expect_usage_error 80fps --backend opengl
expect_usage_error -1
expect_usage_error 80 --backend metal extra
[ "$(shasum "$wrapper")" = "$before" ]
[ ! -e "$wrapper.real" ]
[ ! -e "$test_home/.framelimiter.fps" ]
[ ! -e "$test_home/.framelimiter" ]
echo "ok: invalid arguments rejected before installation"

if ! install_output="$(HOME="$test_home" ./scripts/install-lsenv.sh install "$test_app" 30 2>&1)"; then
    echo "$install_output" >&2
    exit 1
fi

archs="$(lipo -archs "$test_app/Contents/MacOS/IntelGame")"
case " $archs " in
  *" x86_64 "*) ;;
  *) echo "installed wrapper cannot launch as x86_64: $archs" >&2; exit 1 ;;
esac

echo "ok: installer preserves Intel launch compatibility"

bundled_installer="$PWD/build/FrameLimiter.app/Contents/Resources/install-lsenv.sh"
original="$(shasum "$wrapper.real")"
HOME="$test_home" "$bundled_installer" install "$test_app" --backend=opengl >/dev/null
[ "$(lipo -archs "$wrapper")" = x86_64 ]
grep -aFq 'frame_limiter_opengl.dylib' "$wrapper"
test -f "$test_home/.framelimiter/frame_limiter.dylib"
test -f "$test_home/.framelimiter/frame_limiter_opengl.dylib"
[ "$(cat "$test_home/.framelimiter.fps")" = 30 ]
if arch -x86_64 /usr/bin/true 2>/dev/null; then
    HOME="$test_home" "$wrapper"
    grep -q 'OpenGL backend enabled' "$test_home/.framelimiter.log"
fi

HOME="$test_home" "$bundled_installer" install "$test_app" >/dev/null
grep -aFq 'frame_limiter_opengl.dylib' "$wrapper"
HOME="$test_home" "$bundled_installer" status "$test_app" | grep -F 'backend: opengl' >/dev/null

HOME="$test_home" "$bundled_installer" install "$test_app" 80 --backend metal >/dev/null
if grep -aFq 'frame_limiter_opengl.dylib' "$wrapper"; then
    echo "the Metal wrapper still selects OpenGL" >&2
    exit 1
fi
[ "$(shasum "$wrapper.real")" = "$original" ]
echo "ok: packaged installer selects and preserves an OpenGL backend for Intel games"
