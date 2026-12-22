#!/bin/bash
# Builds Murmur.app into build.noindex/. Spotlight skips folders with that
# ending, so the only Murmur it offers is the one in /Applications.
#
#   ./build.sh            build and sign
#   ./build.sh --no-sign  build only (for a compile check; the result will not
#                         keep its permissions and should not be installed)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WHISPER="$ROOT/vendor/whisper.cpp"
BUILD="$WHISPER/build"
APP="$ROOT/build.noindex/Murmur.app"
SIGN=1
[ "${1:-}" = "--no-sign" ] && SIGN=0

if [ ! -f "$BUILD/src/libwhisper.a" ]; then
  echo "whisper.cpp is not built yet. Run:"
  echo "  ./scripts/fetch-whisper.sh"
  exit 1
fi

echo "==> Assembling bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
# The icon, already compiled, so that building needs only the command line tools.
# Its source is Resources/AppIcon.icon. After changing that, with Xcode installed:
#   xcrun actool Resources/AppIcon.icon --compile Resources --app-icon AppIcon \
#     --output-partial-info-plist /dev/null --platform macosx \
#     --minimum-deployment-target 13.0
cp "$ROOT/Resources/AppIcon.icns" "$ROOT/Resources/Assets.car" "$APP/Contents/Resources/"
# The licences of what is linked in travel with the binary.
cp "$ROOT/LICENSE" "$ROOT/THIRD-PARTY-NOTICES.md" "$APP/Contents/Resources/" 2>/dev/null || true

# Static archives. Order matters: dependents before their dependencies.
LIBS=(
  "$BUILD/src/libwhisper.a"
  "$BUILD/src/libparakeet.a"
  "$BUILD/ggml/src/libggml.a"
  "$BUILD/ggml/src/ggml-metal/libggml-metal.a"
  "$BUILD/ggml/src/ggml-blas/libggml-blas.a"
  "$BUILD/ggml/src/libggml-cpu.a"
  "$BUILD/ggml/src/libggml-base.a"
)
LINK_ARGS=()
for lib in "${LIBS[@]}"; do
  [ -f "$lib" ] && LINK_ARGS+=("$lib")
done

FRAMEWORKS=(
  Foundation AppKit AVFoundation CoreAudio CoreGraphics CoreMedia
  Metal MetalKit Accelerate ApplicationServices Carbon Security
)
FRAMEWORK_ARGS=()
for fw in "${FRAMEWORKS[@]}"; do
  FRAMEWORK_ARGS+=(-framework "$fw")
done

echo "==> Compiling Swift"
swiftc \
  -O \
  -whole-module-optimization \
  -module-name Murmur \
  -import-objc-header "$ROOT/Sources/Bridging.h" \
  -Xcc -I"$WHISPER/include" \
  -Xcc -I"$WHISPER/ggml/include" \
  "$ROOT"/Sources/*.swift \
  "${LINK_ARGS[@]}" \
  "${FRAMEWORK_ARGS[@]}" \
  -lc++ \
  -o "$APP/Contents/MacOS/Murmur"

if [ "$SIGN" = 0 ]; then
  echo "==> Built $APP (unsigned)"
  exit 0
fi

echo "==> Signing"
# A self-signed identity keeps the designated requirement constant across
# rebuilds ("identifier … and certificate leaf = H'…'"), so macOS keeps the
# Accessibility and Microphone grants. Ad-hoc signing keys the requirement to
# the cdhash instead, which changes on every build and silently revokes both.
SIGN_ID="Murmur Local Signing"
if security find-identity -p codesigning 2>/dev/null | grep -q "$SIGN_ID"; then
  echo "    (if this sits here, macOS is asking to use the signing key: choose Always Allow)"
  codesign --force --deep --sign "$SIGN_ID" "$APP"
  echo "    signed with '$SIGN_ID' (permissions persist across rebuilds)"
else
  codesign --force --deep --sign - "$APP"
  echo "    WARNING: no '$SIGN_ID' identity in the keychain, so this build is ad-hoc signed."
  echo "    It runs, but macOS will ask for Accessibility and Microphone again after"
  echo "    every rebuild. Run ./scripts/make-signing-identity.sh once to fix that."
fi

echo "==> Built $APP"
