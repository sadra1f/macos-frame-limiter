#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/framelimiter-opengl.XXXXXX")"
render_pid=""
cleanup() {
    if [ -n "$render_pid" ]; then
        kill "$render_pid" 2>/dev/null || true
        wait "$render_pid" 2>/dev/null || true
    fi
    rm -rf "$test_dir"
}
trap cleanup EXIT

clang -arch "${OPENGL_TEST_ARCH:-$(uname -m)}" -O2 -Wall -Wextra -fobjc-arc \
    -Wno-deprecated-declarations -o "$test_dir/harness" tests/opengl_harness.m \
    -framework Cocoa -framework OpenGL
codesign --force --sign - "$test_dir/harness"

wait_for_sample() {
    local target="$1" interval="$2" min="$3" max="$4"
    local attempt
    for ((attempt = 0; attempt < 60; attempt++)); do
        if [ -f "$status" ] && grep -qx "target=$target" "$status" &&
           awk -v interval="$interval" -v min="$min" -v max="$max" '
               /^fps=/ { n = split($0, fields, /[= ]/); fps = fields[2]; swap = fields[n] }
               END { exit (n != 4 || swap != interval || fps < min || fps > max) }
           ' "$output"; then
            return 0
        fi
        kill -0 "$render_pid" 2>/dev/null || break
        sleep 0.1
    done
    echo "OpenGL $path: missing target=$target sample with swap interval=$interval" >&2
    cat "$output" >&2
    return 1
}

for path in cgl appkit; do
    control="$test_dir/$path.fps"
    status="$test_dir/$path.status"
    output="$test_dir/$path.log"
    env DYLD_INSERT_LIBRARIES="$PWD/build/frame_limiter_opengl.dylib" \
        FRAME_LIMIT_FPS=75 FRAME_LIMIT_REFRESH=60 FRAME_LIMIT_BG_FPS=0 \
        FRAME_LIMIT_VSYNC=-1 FRAME_LIMIT_LOG=1 FRAME_LIMIT_FILE="$control" \
        FRAME_LIMIT_STATUS_FILE="$status" "$test_dir/harness" "$path" >"$output" 2>&1 &
    render_pid=$!

    wait_for_sample 75 0 68 82
    printf '30\n' >"$control"
    wait_for_sample 30 1 25 34
    printf '75\n' >"$control"
    wait_for_sample 75 0 68 82
    printf '0\n' >"$control"
    wait_for_sample 0 1 1 10000

    case "$path" in
        cgl) grep -q 'observed via CGLFlushDrawable' "$output" ;;
        appkit) grep -q 'observed via NSOpenGLContext.flushBuffer' "$output" ;;
    esac
    kill "$render_pid" 2>/dev/null || true
    wait "$render_pid" 2>/dev/null || true
    render_pid=""
    echo "ok: OpenGL $path pacing, live cap changes, and swap interval restoration"
done
