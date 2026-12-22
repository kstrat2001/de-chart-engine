#!/usr/bin/env bash
# Compiles Sources/DEChartEngine/Shaders/Chart.metal into a precompiled .metallib
# when Xcode optional Metal Toolchain is installed.
#
# Usage:
#   Scripts/compile-metallib.sh [macos|ios|iossimulator] [output_dir]
#
# If the Metal Toolchain is not installed on this machine, exits 0 with a message
# so local builds fall back cleanly to runtime compilation in ShaderLibrary.swift.
set -euo pipefail

PLATFORM="${1:-macos}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SOURCE="${REPO_ROOT}/Sources/DEChartEngine/Shaders/Chart.metal"
OUT_DIR="${2:-${REPO_ROOT}/Sources/DEChartEngine/Shaders}"

case "${PLATFORM}" in
  macos)
    SDK="macosx"
    STD="-std=metal4.0"
    EXTRA_FLAGS=()
    OUT_NAME="DEChartEngine-macos.metallib"
    ;;
  ios)
    SDK="iphoneos"
    STD="-std=metal4.0"
    EXTRA_FLAGS=()
    OUT_NAME="DEChartEngine-ios.metallib"
    ;;
  iossimulator)
    SDK="iphonesimulator"
    STD="-std=metal3.2"
    EXTRA_FLAGS=(-DDECHART_ALLOW_MSL3=1 -DDECHART_SIMULATOR=1)
    OUT_NAME="DEChartEngine-iossimulator.metallib"
    ;;
  *)
    echo "error: unknown platform ${PLATFORM} (expected macos, ios, or iossimulator)" >&2
    exit 1
    ;;
esac

if ! xcrun -sdk "${SDK}" metal --version >/dev/null 2>&1; then
  echo "info: Metal Toolchain not installed for ${SDK}; skipping precompiled ${OUT_NAME} (runtime compilation fallback active)."
  exit 0
fi

mkdir -p "${OUT_DIR}"
TMP_AIR="$(mktemp -t dechart_shader.XXXXXX.air)"
trap 'rm -f "${TMP_AIR}"' EXIT

xcrun -sdk "${SDK}" metal \
  -c "${SOURCE}" \
  "${STD}" \
  -ffast-math \
  -O2 \
  "${EXTRA_FLAGS[@]}" \
  -o "${TMP_AIR}"

xcrun -sdk "${SDK}" metallib "${TMP_AIR}" -o "${OUT_DIR}/${OUT_NAME}"
echo "Compiled ${OUT_DIR}/${OUT_NAME}"
