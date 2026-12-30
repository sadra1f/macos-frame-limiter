#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

./scripts/build.sh >/dev/null

for dylib in frame_limiter.dylib frame_limiter_opengl.dylib; do
  lipo "build/$dylib" -verify_arch arm64 x86_64
  codesign --verify --all-architectures "build/FrameLimiter.app/Contents/Resources/$dylib"
  echo "ok: $dylib ships arm64 and x86_64"
done

if otool -L build/frame_limiter.dylib | grep 'OpenGL.framework' >/dev/null; then
  echo "the Metal dylib unexpectedly links OpenGL" >&2
  exit 1
fi
