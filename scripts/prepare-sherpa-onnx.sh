#!/usr/bin/env zsh
# Download and verify the pinned sherpa-onnx macOS arm64 C API shared runtime.
# Target: Vendor/sherpa-onnx/{lib,include}
set -euo pipefail

ROOT="${0:A:h:h}"
SHERPA_VERSION="v2.0.4"
ARCHIVE_NAME="sherpa-onnx-${SHERPA_VERSION}-osx-arm64-shared-no-tts-lib.tar.bz2"
ARCHIVE_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/${SHERPA_VERSION}/${ARCHIVE_NAME}"
ARCHIVE_SHA256="2862e2cbd00c5a94e1a939b48f56b9d15f3a7361535e63deb92937d1928539b5"
HEADER_URL="https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/${SHERPA_VERSION}/sherpa-onnx/c-api/c-api.h"

TARGET_DIR="${VIBE_VOICE_SHERPA_PREFIX:-$ROOT/Vendor/sherpa-onnx}"
LIB_DIR="$TARGET_DIR/lib"
INC_DIR="$TARGET_DIR/include/sherpa-onnx/c-api"

if [[ -f "$LIB_DIR/libsherpa-onnx-c-api.dylib" && -f "$LIB_DIR/libonnxruntime.dylib" && -f "$INC_DIR/c-api.h" ]]; then
    echo "sherpa-onnx ${SHERPA_VERSION} already prepared at $TARGET_DIR"
    exit 0
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> Downloading sherpa-onnx ${SHERPA_VERSION} (${ARCHIVE_NAME})…"
curl -fL --retry 3 -o "$TMP_DIR/$ARCHIVE_NAME" "$ARCHIVE_URL"

ACTUAL_SHA256=$(shasum -a 256 "$TMP_DIR/$ARCHIVE_NAME" | awk '{print $1}')
if [[ "$ACTUAL_SHA256" != "$ARCHIVE_SHA256" ]]; then
    echo "error: SHA-256 mismatch for $ARCHIVE_NAME" >&2
    echo "  expected: $ARCHIVE_SHA256" >&2
    echo "  actual:   $ACTUAL_SHA256" >&2
    exit 1
fi

echo "==> Extracting runtime libraries…"
tar -xjf "$TMP_DIR/$ARCHIVE_NAME" -C "$TMP_DIR"
EXTRACTED="$TMP_DIR/${ARCHIVE_NAME%.tar.bz2}"

mkdir -p "$LIB_DIR" "$INC_DIR"
cp -f "$EXTRACTED/lib/libsherpa-onnx-c-api.dylib" "$LIB_DIR/libsherpa-onnx-c-api.dylib"
cp -f "$EXTRACTED/lib/libonnxruntime.dylib" "$LIB_DIR/libonnxruntime.dylib"
chmod u+rw "$LIB_DIR/libsherpa-onnx-c-api.dylib" "$LIB_DIR/libonnxruntime.dylib"

if [[ ! -f "$INC_DIR/c-api.h" ]]; then
    echo "==> Fetching c-api.h (${SHERPA_VERSION})…"
    curl -fL --retry 3 -o "$INC_DIR/c-api.h" "$HEADER_URL"
fi

echo "==> Prepared sherpa-onnx ${SHERPA_VERSION} at $TARGET_DIR"
ls -lh "$LIB_DIR" "$INC_DIR"
