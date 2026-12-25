#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
# Finder only localizes a bundle whose filename matches the base display name.
APP_NAME="${VIBE_VOICE_APP_NAME:-Linghan}"
EXECUTABLE_NAME="VibeVoiceOSS"
INPUT_METHOD_EXECUTABLE="VibeVoiceInputMethod"
INPUT_METHOD_BUNDLE_NAME="VibeVoiceInputMethod.app"
INPUT_METHOD_BUNDLE_ID="app.vibevoice.oss.inputmethod.pinyin"
INPUT_METHOD_PKG_ID="$INPUT_METHOD_BUNDLE_ID"
INPUT_METHOD_PKG="$ROOT/dist/VibeVoiceInputMethod.pkg"
ICON_NAME="VibeVoiceOSS"
RIME_PREFIX="${VIBE_VOICE_RIME_PREFIX:-/opt/homebrew/opt/librime}"
SHERPA_PREFIX="${VIBE_VOICE_SHERPA_PREFIX:-$ROOT/Vendor/sherpa-onnx}"

if [[ ! -f "$RIME_PREFIX/include/rime_api.h" || ! -f "$RIME_PREFIX/lib/librime.1.dylib" ]]; then
    echo "error: librime is required to build the pinyin input method." >&2
    echo "  Install it with: brew install librime" >&2
    exit 1
fi
export VIBE_VOICE_RIME_PREFIX="$RIME_PREFIX"

if [[ ! -f "$SHERPA_PREFIX/lib/libsherpa-onnx-c-api.dylib" || ! -f "$SHERPA_PREFIX/lib/libonnxruntime.dylib" || ! -f "$SHERPA_PREFIX/include/sherpa-onnx/c-api/c-api.h" ]]; then
    VIBE_VOICE_SHERPA_PREFIX="$SHERPA_PREFIX" zsh "$ROOT/scripts/prepare-sherpa-onnx.sh"
fi
export VIBE_VOICE_SHERPA_PREFIX="$SHERPA_PREFIX"

# The name is interpolated into paths that get rm -rf'd, including one under
# /Applications, so it has to stay a plain bundle name.
if [[ -z "$APP_NAME" || "$APP_NAME" == */* || "$APP_NAME" == .* ]]; then
    echo "error: VIBE_VOICE_APP_NAME must be a plain bundle name, got '$APP_NAME'" >&2
    exit 1
fi

APP="$ROOT/dist/${APP_NAME}.app"
IDENTITY="${CODESIGN_IDENTITY:-}"
LOCAL_SIGNING_IDENTITY="Vibe Voice OSS Local Code Signing"
STAGING_DIR=$(mktemp -d)
STAGED_APP="$STAGING_DIR/${APP_NAME}.app"
trap 'rm -rf "$STAGING_DIR"' EXIT

cd "$ROOT"
swift build -c release --disable-automatic-resolution --product "$EXECUTABLE_NAME"
swift build -c release --disable-automatic-resolution --product "$INPUT_METHOD_EXECUTABLE"
swift "$ROOT/scripts/generate-icon.swift" "$ROOT/Resources/Voice/${ICON_NAME}.icns"

# Compile MLX Metal shaders into default.metallib (required by MLX GPU runtime).
METALLIB="$ROOT/.build/release/default.metallib"
if [[ ! -f "$METALLIB" ]] || [[ "$ROOT/.build/checkouts/mlx-swift/Package.swift" -nt "$METALLIB" ]]; then
    echo "Compiling MLX Metal shaders..."
    CMLX="$ROOT/.build/checkouts/mlx-swift/Source/Cmlx"
    METAL_DIR="$CMLX/mlx-generated/metal"
    KERNEL_INCLUDE="$CMLX/mlx/mlx/backend/metal/kernels"
    STEEL_INCLUDE="$CMLX/mlx/mlx/backend/metal/kernels/steel"
    MLX_INCLUDE="$CMLX/mlx"
    AIR_DIR=$(mktemp -d)
    trap 'rm -rf "$AIR_DIR" "$STAGING_DIR"' EXIT
    metal_count=0
    air_count=0
    for f in "$METAL_DIR"/*.metal(N); do
        metal_count=$((metal_count + 1))
        base=$(basename "$f" .metal)
        xcrun metal -c -I "$KERNEL_INCLUDE" -I "$STEEL_INCLUDE" -I "$MLX_INCLUDE" \
            -std=metal3.2 -target air64-apple-macos15.0 \
            "$f" -o "$AIR_DIR/$base.air"
        air_count=$((air_count + 1))
    done
    if (( metal_count == 0 )); then
        echo "error: no .metal sources under $METAL_DIR" >&2
        exit 1
    fi
    if (( air_count == 0 )); then
        echo "error: Metal compile produced no .air files (is Metal Toolchain installed?)" >&2
        echo "  Install with: xcodebuild -downloadComponent MetalToolchain" >&2
        exit 1
    fi
    xcrun metallib "$AIR_DIR"/*.air -o "$METALLIB"
    rm -rf "$AIR_DIR"
    echo "MLX metallib compiled: $(du -h "$METALLIB" | cut -f1)"
fi

mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources" "$STAGED_APP/Contents/Frameworks"
cp "$ROOT/.build/release/${EXECUTABLE_NAME}" "$STAGED_APP/Contents/MacOS/${EXECUTABLE_NAME}"
cp -f "$SHERPA_PREFIX/lib/libsherpa-onnx-c-api.dylib" "$STAGED_APP/Contents/Frameworks/libsherpa-onnx-c-api.dylib"
cp -f "$SHERPA_PREFIX/lib/libonnxruntime.dylib" "$STAGED_APP/Contents/Frameworks/libonnxruntime.dylib"
install_name_tool -delete_rpath "$SHERPA_PREFIX/lib" "$STAGED_APP/Contents/MacOS/${EXECUTABLE_NAME}" 2>/dev/null || true
# Place metallib inside a flat .bundle matching SWIFTPM_BUNDLE ("mlx-swift_Cmlx")
# so MLX's load_swiftpm_library() finds it via NS::Bundle::mainBundle()->bundleURL().
MLX_BUNDLE="$STAGED_APP/Contents/Resources/mlx-swift_Cmlx.bundle"
mkdir -p "$MLX_BUNDLE"
cp "$METALLIB" "$MLX_BUNDLE/default.metallib"
cp "$ROOT/Resources/Voice/Info.plist" "$STAGED_APP/Contents/Info.plist"
for lproj in "$ROOT/Resources/Voice"/*.lproj(N); do
    ditto "$lproj" "$STAGED_APP/Contents/Resources/${lproj:t}"
done
cp "$ROOT/Resources/Voice/${ICON_NAME}.icns" "$STAGED_APP/Contents/Resources/${ICON_NAME}.icns"
if [[ -d "$ROOT/Resources/Voice/SileroVAD/silero_vad.mlpackage" ]]; then
    VAD_DEST="$STAGED_APP/Contents/Resources/SileroVAD"
    mkdir -p "$VAD_DEST"
    xcrun coremlcompiler compile "$ROOT/Resources/Voice/SileroVAD/silero_vad.mlpackage" "$VAD_DEST"
fi
if [[ -d "$ROOT/Resources/InputMethod/Lexicon" ]]; then
    ditto "$ROOT/Resources/InputMethod/Lexicon" "$STAGED_APP/Contents/Resources/Lexicon"
fi

# Bundle the InputMethodKit server inside the app and also install it at the
# user-level input-method location. The nested executable is signed separately
# before the outer application is sealed (codesign --deep is never used to sign).
IMK_STAGED="$STAGED_APP/Contents/Library/Input Methods/$INPUT_METHOD_BUNDLE_NAME"
mkdir -p "$IMK_STAGED/Contents/MacOS" "$IMK_STAGED/Contents/Resources"
cp "$ROOT/.build/release/${INPUT_METHOD_EXECUTABLE}" "$IMK_STAGED/Contents/MacOS/${INPUT_METHOD_EXECUTABLE}"
cp "$ROOT/Sources/InputMethod/InputMethodInfo.plist" "$IMK_STAGED/Contents/Info.plist"
printf 'APPL????' > "$IMK_STAGED/Contents/PkgInfo"
cp "$ROOT/Resources/Voice/${ICON_NAME}.icns" "$IMK_STAGED/Contents/Resources/Linghan.icns"
swift "$ROOT/scripts/generate-input-method-menu-icon.swift" "$IMK_STAGED/Contents/Resources/LinghanTemplate.pdf"
# Without these the input source list falls back to showing the raw mode identifier.
for lproj in "$ROOT/Sources/InputMethod"/*.lproj(N); do
    ditto "$lproj" "$IMK_STAGED/Contents/Resources/${lproj:t}"
done
if [[ -d "$ROOT/Resources/InputMethod/RimeData" ]]; then
    ditto "$ROOT/Resources/InputMethod/RimeData" "$IMK_STAGED/Contents/Resources/RimeData"
fi
if [[ -d "$ROOT/Resources/InputMethod/Lexicon" ]]; then
    ditto "$ROOT/Resources/InputMethod/Lexicon" "$IMK_STAGED/Contents/Resources/Lexicon"
    if [[ ! -f "$IMK_STAGED/Contents/Resources/Lexicon/associations.ngram.bin" ]]; then
        echo "warning: associations.ngram.bin missing from bundle Lexicon/" >&2
    fi
fi
# Build the published model spec with the target SDK. A missing model can
# fall back at runtime, but a release must pass actual packaged inference.
RANKER="$IMK_STAGED/Contents/Resources/CandidateRanker"
mkdir -p "$RANKER"
xcrun coremlcompiler compile "$ROOT/Resources/InputMethod/CandidateRanker/VibeCandidateRanker.mlmodel" "$RANKER"
if [[ -d "$ROOT/Resources/InputMethod/AssociationRanker/VibeAssociationRanker.mlpackage" ]]; then
    ASSOC_RANKER="$IMK_STAGED/Contents/Resources/AssociationRanker"
    mkdir -p "$ASSOC_RANKER"
    xcrun coremlcompiler compile "$ROOT/Resources/InputMethod/AssociationRanker/VibeAssociationRanker.mlpackage" "$ASSOC_RANKER"
    if [[ ! -d "$ASSOC_RANKER/VibeAssociationRanker.mlmodelc" ]]; then
        echo "error: VibeAssociationRanker.mlmodelc failed to compile" >&2
        exit 1
    fi
fi
if [[ -d "$ROOT/Resources/InputMethod/TinyAssociationLM/VibeTinyAssociationLM.mlpackage" ]]; then
    TINY_LM="$IMK_STAGED/Contents/Resources/TinyAssociationLM"
    mkdir -p "$TINY_LM"
    xcrun coremlcompiler compile "$ROOT/Resources/InputMethod/TinyAssociationLM/VibeTinyAssociationLM.mlpackage" "$TINY_LM"
    if [[ -f "$ROOT/Resources/InputMethod/TinyAssociationLM/vocab.json" ]]; then
        cp "$ROOT/Resources/InputMethod/TinyAssociationLM/vocab.json" "$TINY_LM/vocab.json"
    fi
    if [[ ! -d "$TINY_LM/VibeTinyAssociationLM.mlmodelc" ]]; then
        echo "error: VibeTinyAssociationLM.mlmodelc failed to compile" >&2
        exit 1
    fi
fi

# Follow the linked libraries instead of copying every alias from a fixed
# list of Homebrew formulae. Include transitive dependencies of the plugins.
IMK_FRAMEWORKS="$IMK_STAGED/Contents/Frameworks"
IMK_PLUGINS="$IMK_STAGED/Contents/Resources/RimeData/rime-plugins"
NOTICES="$IMK_STAGED/Contents/Resources/Licenses"
mkdir -p "$IMK_FRAMEWORKS" "$IMK_PLUGINS" "$NOTICES"
binaries=("$IMK_STAGED/Contents/MacOS/$INPUT_METHOD_EXECUTABLE")
for plugin in "$RIME_PREFIX/lib/rime-plugins"/*.dylib(N); do
    cp -L "$plugin" "$IMK_PLUGINS/${plugin:t}"
    binaries+=("$IMK_PLUGINS/${plugin:t}")
done

for (( i=1; i<=${#binaries}; ++i )); do
    binary="${binaries[i]}"
    chmod u+rw "$binary"
    relative="@loader_path/../Frameworks"
    if [[ "$binary" == "$IMK_PLUGINS"/* ]]; then
        relative="@loader_path/../../Frameworks"
    elif [[ "$binary" == "$IMK_FRAMEWORKS"/* ]]; then
        relative="@loader_path"
    fi
    if [[ "$binary" == *.dylib ]]; then
        install_name_tool -id "@rpath/${binary:t}" "$binary"
    fi
    while IFS= read -r dependency; do
        case "$dependency" in
            /System/*|/usr/lib/*|@loader_path/*) continue ;;
            @rpath/librime.1.dylib) original="$RIME_PREFIX/lib/librime.1.dylib" ;;
            @rpath/*) continue ;;
            /*) original="$dependency" ;;
            *) continue ;;
        esac
        name="${original:t}"
        if [[ ! -f "$IMK_FRAMEWORKS/$name" ]]; then
            cp -L "$original" "$IMK_FRAMEWORKS/$name"
            binaries+=("$IMK_FRAMEWORKS/$name")
            prefix="${original:h:h}"
            if [[ -f "$prefix/include/lua/lua.h" ]]; then
                sed -n '/^\* Copyright/,/^\*\*\*/p' "$prefix/include/lua/lua.h" > "$NOTICES/lua-LICENSE"
            fi
            for notice in "$prefix"/{LICENSE*,COPYING*}(N.); do
                cp "$notice" "$NOTICES/${prefix:t}-${notice:t}"
            done
        fi
        install_name_tool -change "$dependency" "$relative/$name" "$binary"
    done < <(otool -L "$binary" | sed -n '2,$ s/^[[:space:]]*\(.*\.dylib\) (compatibility .*/\1/p')
done

xattr -cr "$STAGED_APP"
if [[ -z "$IDENTITY" ]]; then
    IDENTITY=$(security find-identity -v -p codesigning \
        | sed -n "s/.*\"\(${LOCAL_SIGNING_IDENTITY}\)\".*/\1/p" \
        | head -n 1)
fi
if [[ -z "$IDENTITY" ]]; then
    # Sort so the same certificate is always picked when several are installed;
    # a drifting identity re-triggers Keychain/Accessibility permission prompts.
    IDENTITY=$(security find-identity -v -p codesigning \
        | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' \
        | sort \
        | head -n 1)
fi

# --deep is deprecated for signing (it is still the right flag for verification).
# Sign nested libraries and IMK first, then seal the outer bundle.
SIGN_ARGS=(--force --timestamp=none)
IMK_ENTITLEMENTS="$ROOT/Resources/InputMethod/VibeVoiceInputMethod.entitlements"
if [[ ! -f "$IMK_ENTITLEMENTS" ]]; then
    echo "error: missing input method entitlements file: $IMK_ENTITLEMENTS" >&2
    exit 1
fi
IMK_SIGN_ARGS=(--force --timestamp=none --options runtime --entitlements "$IMK_ENTITLEMENTS")
ENTITLEMENTS="$ROOT/Resources/Voice/${EXECUTABLE_NAME}.entitlements"
DYLIB_SIGN_ARGS=(--force --timestamp=none)
if [[ -z "${VIBE_VOICE_SKIP_HARDENED_RUNTIME:-}" ]]; then
    # The hardened runtime stops other processes from injecting code into the app
    # or reading the memory that holds decrypted API keys, and is a prerequisite
    # for notarization. It also denies the microphone and Apple Events unless the
    # entitlements request them. Set VIBE_VOICE_SKIP_HARDENED_RUNTIME=1 to bisect
    # a launch failure back to this.
    if [[ ! -f "$ENTITLEMENTS" ]]; then
        echo "error: missing entitlements file: $ENTITLEMENTS" >&2
        exit 1
    fi
    SIGN_ARGS+=(--options runtime --entitlements "$ENTITLEMENTS")
    DYLIB_SIGN_ARGS+=(--options runtime)
    echo "Hardened runtime: enabled"
else
    echo "Hardened runtime: disabled (VIBE_VOICE_SKIP_HARDENED_RUNTIME set)"
fi

if [[ -n "$IDENTITY" ]]; then
    for nested_binary in "$IMK_FRAMEWORKS"/*.dylib(N) "$IMK_STAGED/Contents/Resources/RimeData/rime-plugins"/*.dylib(N); do
        [[ -f "$nested_binary" ]] && codesign "${IMK_SIGN_ARGS[@]}" --sign "$IDENTITY" "$nested_binary"
    done
    codesign "${IMK_SIGN_ARGS[@]}" --sign "$IDENTITY" "$IMK_STAGED"
    for app_dylib in "$STAGED_APP/Contents/Frameworks"/*.dylib(N); do
        [[ -f "$app_dylib" ]] && codesign "${DYLIB_SIGN_ARGS[@]}" --sign "$IDENTITY" "$app_dylib"
    done
    codesign "${SIGN_ARGS[@]}" --sign "$IDENTITY" "$STAGED_APP"
    echo "Signed with: $IDENTITY"
else
    for nested_binary in "$IMK_FRAMEWORKS"/*.dylib(N) "$IMK_STAGED/Contents/Resources/RimeData/rime-plugins"/*.dylib(N); do
        [[ -f "$nested_binary" ]] && codesign "${IMK_SIGN_ARGS[@]}" --sign - "$nested_binary"
    done
    codesign "${IMK_SIGN_ARGS[@]}" --sign - "$IMK_STAGED"
    for app_dylib in "$STAGED_APP/Contents/Frameworks"/*.dylib(N); do
        [[ -f "$app_dylib" ]] && codesign "${DYLIB_SIGN_ARGS[@]}" --sign - "$app_dylib"
    done
    codesign "${SIGN_ARGS[@]}" --sign - "$STAGED_APP"
    echo "Warning: no persistent code-signing identity found; permissions may reset after rebuild."
fi
codesign --verify --deep --strict "$STAGED_APP"

# Export a clean, xattr-free release archive directly from the local staging
# directory before File Provider under ~/Documents can attach Finder metadata.
if [[ -n "${VIBE_VOICE_EXPORT_ZIP:-}" ]]; then
    ZIP_CLEAN_DIR="$STAGING_DIR/zip-clean"
    mkdir -p "$ZIP_CLEAN_DIR" "${VIBE_VOICE_EXPORT_ZIP:h}"
    COPYFILE_DISABLE=1 /usr/bin/ditto --norsrc "$STAGED_APP" "$ZIP_CLEAN_DIR/${APP_NAME}.app"
    for sidecar in "$ZIP_CLEAN_DIR"/**/._*(ND); do
        rm -f "$sidecar"
    done
    /usr/bin/xattr -cr "$ZIP_CLEAN_DIR/${APP_NAME}.app"
    codesign --verify --deep --strict "$ZIP_CLEAN_DIR/${APP_NAME}.app"
    rm -f "$VIBE_VOICE_EXPORT_ZIP"
    COPYFILE_DISABLE=1 /usr/bin/ditto -c -k --norsrc --keepParent \
        "$ZIP_CLEAN_DIR/${APP_NAME}.app" \
        "$VIBE_VOICE_EXPORT_ZIP"
    echo "Exported clean archive: $VIBE_VOICE_EXPORT_ZIP"
fi

# Exercise the signed, self-contained InputMethodKit bundle rather than only
# the SwiftPM build product. This catches packaged librime ABI, dependency,
# hardened-runtime, and RimeData failures before the broken input method is
# copied to dist/ or installed for the user.
"$IMK_STAGED/Contents/MacOS/${INPUT_METHOD_EXECUTABLE}" --rime-smoke

# Build a standard macOS installer package for the input method. Installing it
# system-wide under /Library/Input Methods lets Text Input Sources discover it
# through the same path used by production input methods such as Squirrel.
PKG_ROOT="$STAGING_DIR/pkg-root"
PKG_SCRIPTS="$STAGING_DIR/pkg-scripts"
PKG_RAW="$STAGING_DIR/VibeVoiceInputMethod-raw.pkg"
PKG_UNSIGNED="$STAGING_DIR/VibeVoiceInputMethod-unsigned.pkg"
PKG_REPACKED="$STAGING_DIR/pkg-repacked"
PKG_EXPANDED="$STAGING_DIR/pkg-expanded"
PKG_COMPONENTS="$STAGING_DIR/pkg-components.plist"
IMK_SHORT_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
    "$IMK_STAGED/Contents/Info.plist")
IMK_BUILD_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' \
    "$IMK_STAGED/Contents/Info.plist")
PKG_VERSION="${IMK_SHORT_VERSION}.${IMK_BUILD_VERSION}"

mkdir -p "$PKG_ROOT" "$PKG_SCRIPTS" "$ROOT/dist"
cp "$ROOT/scripts/input-method-pkg/preinstall" "$PKG_SCRIPTS/preinstall"
cp "$ROOT/scripts/input-method-pkg/postinstall" "$PKG_SCRIPTS/postinstall"
chmod 755 "$PKG_SCRIPTS/preinstall" "$PKG_SCRIPTS/postinstall"
COPYFILE_DISABLE=1 ditto --norsrc \
    "$IMK_STAGED" \
    "$PKG_ROOT/$INPUT_METHOD_BUNDLE_NAME"
# A managed workspace may synthesize AppleDouble sidecars while copying. They
# are real payload files, not xattrs, and make strict code-signature validation
# fail after installation.
for sidecar in "$PKG_ROOT"/**/._*(ND); do
    rm -f "$sidecar"
done

# PackageKit otherwise searches the disk for an existing bundle with the same
# identifier and relocates this payload to that old path. That would preserve
# the former ~/Library/Input Methods installation instead of installing at the
# system input-method path.
pkgbuild --analyze --root "$PKG_ROOT" "$PKG_COMPONENTS"
/usr/libexec/PlistBuddy -c 'Set :0:BundleIsRelocatable false' "$PKG_COMPONENTS"
/usr/libexec/PlistBuddy -c 'Set :0:BundleIsVersionChecked true' "$PKG_COMPONENTS"
/usr/libexec/PlistBuddy -c 'Set :0:BundleHasStrictIdentifier true' "$PKG_COMPONENTS"
/usr/libexec/PlistBuddy -c 'Set :0:BundleOverwriteAction upgrade' "$PKG_COMPONENTS"

pkgbuild \
    --root "$PKG_ROOT" \
    --scripts "$PKG_SCRIPTS" \
    --component-plist "$PKG_COMPONENTS" \
    --identifier "$INPUT_METHOD_PKG_ID" \
    --version "$PKG_VERSION" \
    --install-location "/Library/Input Methods" \
    --ownership recommended \
    "$PKG_RAW"

# InputMethodKit processes from the old login session may retain stale bundle
# metadata. Squirrel's production package requires logout for the same reason.
pkgutil --expand "$PKG_RAW" "$PKG_REPACKED"
/usr/bin/perl -0pi -e \
    's/postinstall-action="none"/postinstall-action="logout"/' \
    "$PKG_REPACKED/PackageInfo"
[[ "$(<"$PKG_REPACKED/PackageInfo")" == *'postinstall-action="logout"'* ]]
pkgutil --flatten "$PKG_REPACKED" "$PKG_UNSIGNED"

INSTALLER_IDENTITY="${PRODUCTSIGN_IDENTITY:-}"
if [[ -z "$INSTALLER_IDENTITY" ]]; then
    INSTALLER_IDENTITY=$(security find-identity -v -p basic \
        | sed -n 's/.*"\(\(Developer ID Installer\|Mac Installer Distribution\):[^"]*\)".*/\1/p' \
        | sort \
        | head -n 1)
fi
rm -f "$INPUT_METHOD_PKG"
UNIFIED_PKG="$ROOT/dist/${APP_NAME}.pkg"
UNIFIED_PACKAGES="$STAGING_DIR/packages"
mkdir -p "$UNIFIED_PACKAGES"
cp -f "$PKG_UNSIGNED" "$UNIFIED_PACKAGES/VibeVoiceInputMethod.pkg"

if [[ -n "$INSTALLER_IDENTITY" ]]; then
    productsign --sign "$INSTALLER_IDENTITY" "$PKG_UNSIGNED" "$INPUT_METHOD_PKG"
    echo "Installer signed with: $INSTALLER_IDENTITY"
else
    mv "$PKG_UNSIGNED" "$INPUT_METHOD_PKG"
    echo "Warning: no Installer signing identity found; generated an unsigned local .pkg."
fi

# Fully expanding validates both the flat package archive and its payload.
pkgutil --expand-full "$INPUT_METHOD_PKG" "$PKG_EXPANDED"
test -f "$PKG_EXPANDED/PackageInfo"
test -f "$PKG_EXPANDED/Scripts/postinstall"
PKG_PAYLOAD_IMK="$PKG_EXPANDED/Payload/$INPUT_METHOD_BUNDLE_NAME"
test -d "$PKG_PAYLOAD_IMK"
codesign --verify --deep --strict "$PKG_PAYLOAD_IMK"

# Build a unified single-step installer containing both Linghan.app and the
# Pinyin input method so first-time users only run one package.
APP_SHORT_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
    "$STAGED_APP/Contents/Info.plist")
APP_BUILD_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' \
    "$STAGED_APP/Contents/Info.plist")
APP_PKG_VERSION="${APP_SHORT_VERSION}.${APP_BUILD_VERSION}"
APP_PKG_ROOT="$STAGING_DIR/app-pkg-root"
APP_COMPONENTS="$STAGING_DIR/app-components.plist"
UNIFIED_UNSIGNED="$STAGING_DIR/${APP_NAME}-unsigned.pkg"
UNIFIED_EXPANDED="$STAGING_DIR/unified-expanded"
DISTRIBUTION_XML="$STAGING_DIR/distribution.xml"

mkdir -p "$APP_PKG_ROOT"
COPYFILE_DISABLE=1 ditto --norsrc "$STAGED_APP" "$APP_PKG_ROOT/${APP_NAME}.app"
for sidecar in "$APP_PKG_ROOT"/**/._*(ND); do
    rm -f "$sidecar"
done

pkgbuild --analyze --root "$APP_PKG_ROOT" "$APP_COMPONENTS"
/usr/libexec/PlistBuddy -c 'Set :0:BundleIsRelocatable false' "$APP_COMPONENTS"
/usr/libexec/PlistBuddy -c 'Set :0:BundleIsVersionChecked true' "$APP_COMPONENTS"
/usr/libexec/PlistBuddy -c 'Set :0:BundleHasStrictIdentifier true' "$APP_COMPONENTS"
/usr/libexec/PlistBuddy -c 'Set :0:BundleOverwriteAction upgrade' "$APP_COMPONENTS"

pkgbuild \
    --root "$APP_PKG_ROOT" \
    --component-plist "$APP_COMPONENTS" \
    --identifier "app.vibevoice.oss.macos" \
    --version "$APP_PKG_VERSION" \
    --install-location "/Applications" \
    --ownership recommended \
    "$UNIFIED_PACKAGES/LinghanApp.pkg"

cat > "$DISTRIBUTION_XML" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Linghan / 灵翰</title>
    <options customize="allow" require-scripts="false" hostArchitectures="arm64"/>
    <choices-outline>
        <line choice="app.vibevoice.oss.macos.choice"/>
        <line choice="app.vibevoice.oss.inputmethod.choice"/>
    </choices-outline>
    <choice id="app.vibevoice.oss.macos.choice" title="Linghan" description="Menu bar dictation app installed to /Applications/Linghan.app" selected="true" enabled="false">
        <pkg-ref id="app.vibevoice.oss.macos"/>
    </choice>
    <choice id="app.vibevoice.oss.inputmethod.choice" title="Linghan Pinyin Input Source" description="System Pinyin input source installed to /Library/Input Methods/VibeVoiceInputMethod.app" selected="true" enabled="true">
        <pkg-ref id="app.vibevoice.oss.inputmethod.pinyin"/>
    </choice>
    <pkg-ref id="app.vibevoice.oss.macos" version="${APP_PKG_VERSION}" onConclusion="none">LinghanApp.pkg</pkg-ref>
    <pkg-ref id="app.vibevoice.oss.inputmethod.pinyin" version="${PKG_VERSION}" onConclusion="logout">VibeVoiceInputMethod.pkg</pkg-ref>
</installer-gui-script>
EOF

productbuild \
    --distribution "$DISTRIBUTION_XML" \
    --package-path "$UNIFIED_PACKAGES" \
    "$UNIFIED_UNSIGNED"

rm -f "$UNIFIED_PKG"
if [[ -n "$INSTALLER_IDENTITY" ]]; then
    productsign --sign "$INSTALLER_IDENTITY" "$UNIFIED_UNSIGNED" "$UNIFIED_PKG"
else
    mv "$UNIFIED_UNSIGNED" "$UNIFIED_PKG"
fi

pkgutil --expand-full "$UNIFIED_PKG" "$UNIFIED_EXPANDED"
test -f "$UNIFIED_EXPANDED/Distribution"
UNIFIED_APP_PAYLOAD="$UNIFIED_EXPANDED/LinghanApp.pkg/Payload/${APP_NAME}.app"
UNIFIED_IMK_PAYLOAD="$UNIFIED_EXPANDED/VibeVoiceInputMethod.pkg/Payload/$INPUT_METHOD_BUNDLE_NAME"
test -d "$UNIFIED_APP_PAYLOAD"
test -d "$UNIFIED_IMK_PAYLOAD"
codesign --verify --deep --strict "$UNIFIED_APP_PAYLOAD"
codesign --verify --deep --strict "$UNIFIED_IMK_PAYLOAD"

# Keep old development paths usable without registering a second application.
# Never replace an unrelated app that happens to have the new product name.
prepare_destination() {
    local target="$1" bundle_id
    if [[ "$APP_NAME" == Linghan && ( -e "$target" || -L "$target" ) ]]; then
        bundle_id=$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist" 2>/dev/null || true)
        if [[ -L "$target" || "$bundle_id" != app.vibevoice.oss.macos ]]; then
            echo "error: refusing to replace unrelated destination: $target" >&2
            return 1
        fi
    fi
    rm -rf "$target"
}

link_legacy_path() {
    local directory="$1" legacy="$1/Vibe Voice OSS.app" bundle_id
    [[ "$APP_NAME" == Linghan ]] || return 0
    if [[ -L "$legacy" ]]; then
        [[ "$(readlink "$legacy")" == Linghan.app ]] || return 0
    else
        if [[ -e "$legacy" ]]; then
            bundle_id=$(plutil -extract CFBundleIdentifier raw "$legacy/Contents/Info.plist" 2>/dev/null || true)
            [[ "$bundle_id" == app.vibevoice.oss.macos ]] || return 0
            "$LSREGISTER" -u "$legacy" >/dev/null 2>&1 || true
            mv "$legacy" "$STAGING_DIR/old-${directory:t}.app"
        fi
        ln -s Linghan.app "$legacy"
    fi
    chflags -h hidden "$legacy"
}

LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
prepare_destination "$APP"
mkdir -p "${APP:h}"
ditto "$STAGED_APP" "$APP"
link_legacy_path "${APP:h}"

# CI packaging only needs dist/; set VIBE_VOICE_SKIP_INSTALL=1 to skip /Applications.
if [[ -n "${VIBE_VOICE_SKIP_INSTALL:-}" ]]; then
    xattr -cr "$APP"
    codesign --verify --deep --strict "$APP"
    echo "$APP"
    echo "$INPUT_METHOD_PKG"
    exit 0
fi

# Keep /Applications copy in sync for Launch-at-Login and menu-bar daily use.
APPLICATIONS_APP="/Applications/${APP_NAME}.app"
prepare_destination "$APPLICATIONS_APP"
ditto "$APP" "$APPLICATIONS_APP"
xattr -cr "$APPLICATIONS_APP"
if [[ -n "$IDENTITY" ]]; then
    codesign "${SIGN_ARGS[@]}" --sign "$IDENTITY" "$APPLICATIONS_APP"
else
    codesign "${SIGN_ARGS[@]}" --sign - "$APPLICATIONS_APP"
fi

# Documents may be managed by File Provider, which can attach Finder metadata
# immediately after copying. Remove it and verify the sealed bundle before returning.
for bundle in "$APP" "$APPLICATIONS_APP"; do
    for attempt in 1 2 3; do
        xattr -cr "$bundle"
        if codesign --verify --deep --strict "$bundle" 2>/dev/null; then
            break
        fi
        if [[ "$attempt" == 3 ]]; then
            # File Provider may reattach FinderInfo/fpfs xattrs between the
            # cleanup and verification calls. Verify an xattr-free copy in a
            # local temp directory so a managed workspace cannot make an
            # otherwise valid signed build fail nondeterministically.
            if [[ "$bundle" == "$APP" ]]; then
                VERIFY_DIR=$(mktemp -d)
                VERIFY_BUNDLE="$VERIFY_DIR/$(basename "$bundle")"
                ditto --norsrc "$bundle" "$VERIFY_BUNDLE"
                xattr -cr "$VERIFY_BUNDLE"
                codesign --verify --deep --strict --verbose=2 "$VERIFY_BUNDLE"
                rm -rf "$VERIFY_DIR"
                echo "Warning: File Provider metadata remains on $bundle; verified an xattr-free copy instead."
            else
                codesign --verify --deep --strict --verbose=2 "$bundle"
            fi
        fi
        sleep 0.2
    done
done
link_legacy_path /Applications
"$LSREGISTER" -f "$APPLICATIONS_APP"

# Day-to-day iteration: once the .pkg has registered the input method under
# /Library/Input Methods, overwrite that copy from this build and restart the
# process. First-time install still needs the .pkg; set
# VIBE_VOICE_SKIP_IMK_REFRESH=1 to leave the live input method untouched.
if [[ -z "${VIBE_VOICE_SKIP_IMK_REFRESH:-}" ]]; then
    zsh "$ROOT/scripts/refresh-input-method.sh" \
        "$APPLICATIONS_APP/Contents/Library/Input Methods/$INPUT_METHOD_BUNDLE_NAME" \
        || echo "Warning: input source refresh failed; install the .pkg and log in again." >&2
fi

echo "$APP"
echo "$APPLICATIONS_APP"
echo "$INPUT_METHOD_PKG"
echo "$UNIFIED_PKG"
