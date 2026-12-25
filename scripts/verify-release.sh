#!/bin/zsh
# Verify the exact files to publish, including both installer payloads.
set -euo pipefail
: "${LINGHAN_RELEASE_TEAM_ID:?Set LINGHAN_RELEASE_TEAM_ID to the trusted Apple team ID}"
[[ "$LINGHAN_RELEASE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || exit 1
tag="${1:?Pass the release tag, e.g. v0.9.4}"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
cd "${2:?Pass the directory containing the release assets}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# A checksum supplied with a download is not a signing identity.
for file in "Linghan-$tag.zip" "Linghan-$tag.pkg" "Linghan-InputMethod-$tag.pkg"; do
    actual=$(shasum -a 256 "$file")
    [[ "$actual" == "$(<"$file.sha256")" ]] || { echo "Checksum mismatch: $file" >&2; exit 1; }
done
# Reject archives polluted with macOS AppleDouble sidecars (._*), __MACOSX,
# or unexpected top-level entries that break strict verification or unpacking.
zip_entries=$(/usr/bin/unzip -Z -1 "Linghan-$tag.zip")
[[ -n "$zip_entries" ]] || { echo "Empty release archive: Linghan-$tag.zip" >&2; exit 1; }
while IFS= read -r entry; do
    if [[ "$entry" != Linghan.app/* || "$entry" == *"/._"* || "$entry" == "._"* || "$entry" == __MACOSX/* ]]; then
        echo "Disallowed entry in Linghan-$tag.zip: $entry" >&2
        exit 1
    fi
done <<< "$zip_entries"

ditto -x -k "Linghan-$tag.zip" "$work/zip"
pkgutil --expand-full "Linghan-$tag.pkg" "$work/both"
pkgutil --expand-full "Linghan-InputMethod-$tag.pkg" "$work/ime"

verify() {
    local app="$1" identifier="$2"
    local rule="anchor apple generic and identifier \"$identifier\" and certificate leaf[subject.OU] = \"$LINGHAN_RELEASE_TEAM_ID\""
    codesign --verify --deep --strict -R="$rule" "$app"
    [[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" == "${tag#v}" ]]
}

ime="VibeVoiceInputMethod.app"
for app in "$work/zip/Linghan.app" "$work/both/LinghanApp.pkg/Payload/Linghan.app"; do
    verify "$app" app.vibevoice.oss.macos
    verify "$app/Contents/Library/Input Methods/$ime" app.vibevoice.oss.inputmethod.pinyin
done
verify "$work/both/VibeVoiceInputMethod.pkg/Payload/$ime" app.vibevoice.oss.inputmethod.pinyin
verify "$work/ime/Payload/$ime" app.vibevoice.oss.inputmethod.pinyin
echo "Verified $tag: archive and installer payloads match the expected version, IDs and Apple team."
