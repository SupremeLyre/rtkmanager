#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build/native/rtk_core-macos"

cmake -S "$ROOT_DIR/native/rtk_core" -B "$BUILD_DIR" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES="${CMAKE_OSX_ARCHITECTURES:-arm64;x86_64}" \
  -DRTK_CORE_BUILD_TESTS=ON

cmake --build "$BUILD_DIR" --config Release --parallel
ctest --test-dir "$BUILD_DIR" --output-on-failure
echo "Built: $BUILD_DIR/librtk_core.dylib"
