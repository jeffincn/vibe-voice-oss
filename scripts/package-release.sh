#!/bin/zsh
# Build, package, checksum, and strictly verify the 6 GitHub release assets.
#
# Always zips from build-app.sh's local staging directory (--norsrc, xattr-free)
# so File Provider metadata under ~/Documents can never leak ._ sidecars or
# com.apple.FinderInfo into Linghan-vX.Y.Z.zip.
set -euo pipefail

ROOT="${0:A:h:h}"
APP_PLIST="$ROOT/Resources/Voice/Info.plist"
IMK_PLIST="$ROOT/Sources/InputMethod/InputMethodInfo.plist"

APP_SHORT_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PLIST")
IMK_SHORT_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$IMK_PLIST")

if [[ "$APP_SHORT_VERSION" != "$IMK_SHORT_VERSION" ]]; then
    echo "error: version mismatch between Voice ($APP_SHORT_VERSION) and InputMethod ($IMK_SHORT_VERSION)" >&2
    exit 1
fi

TAG="${1:-v${APP_SHORT_VERSION}}"
if [[ ! "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: release tag must look like vX.Y.Z, got '$TAG'" >&2
    exit 1
fi
if [[ "${TAG#v}" != "$APP_SHORT_VERSION" ]]; then
    echo "error: tag '$TAG' does not match Info.plist version '$APP_SHORT_VERSION'" >&2
    exit 1
fi

OUT_DIR="${2:-$ROOT/dist/release-$TAG}"
STAGE_DIR=$(mktemp -d)
trap 'rm -rf "$STAGE_DIR"' EXIT

STAGE_ZIP="$STAGE_DIR/Linghan-$TAG.zip"
echo "Building and packaging signed release $TAG..."
VIBE_VOICE_EXPORT_ZIP="$STAGE_ZIP" zsh "$ROOT/scripts/build-app.sh"

mkdir -p "$OUT_DIR"
cp -f "$STAGE_ZIP" "$OUT_DIR/Linghan-$TAG.zip"
cp -f "$ROOT/dist/Linghan.pkg" "$OUT_DIR/Linghan-$TAG.pkg"
cp -f "$ROOT/dist/VibeVoiceInputMethod.pkg" "$OUT_DIR/Linghan-InputMethod-$TAG.pkg"

# Generate the exact per-asset .sha256 files expected by scripts/verify-release.sh
# and .github/workflows/release.yml.
(
    cd "$OUT_DIR"
    for file in "Linghan-$TAG.zip" "Linghan-$TAG.pkg" "Linghan-InputMethod-$TAG.pkg"; do
        shasum -a 256 "$file" > "$file.sha256"
    done
)

# Inspect the staged zip in a clean local temp directory to confirm a persistent
# Apple Team ID (never ad-hoc) and run the exact CI verification gate.
VERIFY_APP_DIR="$STAGE_DIR/inspect"
mkdir -p "$VERIFY_APP_DIR"
/usr/bin/ditto -x -k "$OUT_DIR/Linghan-$TAG.zip" "$VERIFY_APP_DIR"
CODESIGN_INFO=$(/usr/bin/codesign -dvvv "$VERIFY_APP_DIR/Linghan.app" 2>&1)
DETECTED_TEAM=$(printf '%s\n' "$CODESIGN_INFO" | sed -n 's/^TeamIdentifier=//p' | head -n 1)
DETECTED_AUTHORITY=$(printf '%s\n' "$CODESIGN_INFO" | sed -n 's/^Authority=//p' | head -n 1)

if [[ ! "$DETECTED_TEAM" =~ ^[A-Z0-9]{10}$ ]]; then
    echo "error: refusing to package release without a valid 10-character Apple TeamIdentifier (got '$DETECTED_TEAM')" >&2
    exit 1
fi
if [[ -n "${LINGHAN_RELEASE_TEAM_ID:-}" && "$LINGHAN_RELEASE_TEAM_ID" != "$DETECTED_TEAM" ]]; then
    echo "error: signing TeamIdentifier '$DETECTED_TEAM' does not match LINGHAN_RELEASE_TEAM_ID '$LINGHAN_RELEASE_TEAM_ID'" >&2
    exit 1
fi

LINGHAN_RELEASE_TEAM_ID="$DETECTED_TEAM" zsh "$ROOT/scripts/verify-release.sh" "$TAG" "$OUT_DIR"

echo ""
echo "Release $TAG ready in: $OUT_DIR"
echo "  Signing authority : $DETECTED_AUTHORITY"
echo "  TeamIdentifier    : $DETECTED_TEAM"
echo "  Upload all 6 files to the GitHub draft release for $TAG:"
for file in \
    "Linghan-$TAG.zip" \
    "Linghan-$TAG.zip.sha256" \
    "Linghan-$TAG.pkg" \
    "Linghan-$TAG.pkg.sha256" \
    "Linghan-InputMethod-$TAG.pkg" \
    "Linghan-InputMethod-$TAG.pkg.sha256"; do
    echo "    - $OUT_DIR/$file"
done
