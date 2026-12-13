#!/usr/bin/env bash
set -euo pipefail

# Build Krama (Release) and package a drag-and-drop macOS installer disk image (.dmg).
#
# Output:
#   dist/Krama.app
#   dist/Krama-<version>-<arch>.dmg
#   dist/Krama-<version>-<arch>.dmg.sha256
#
# Usage:
#   ./Scripts/package-dmg.sh [--version 0.1.0] [--build-number 1] [--out-dir dist] [--skip-build] [--sign-identity "-"]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

VERSION="${KRAMA_VERSION:-0.1.0}"
BUILD_NUMBER="${KRAMA_BUILD_NUMBER:-1}"
OUT_DIR="$REPO_ROOT/dist"
SKIP_BUILD=0
SIGN_IDENTITY="${KRAMA_SIGN_IDENTITY:--}"
ARCH="$(uname -m)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      VERSION="${2#v}"
      shift 2
      ;;
    --build-number)
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    --sign-identity)
      SIGN_IDENTITY="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '3,12p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

echo "==> Packaging Krama v${VERSION} (${ARCH})"

cd "$REPO_ROOT"

# Use swiftbuild when available so SwiftPM generates proper macOS app-bundle resource
# accessors (looking inside Krama.app/Contents/Resources/<Name>.bundle) instead of the
# deprecated native/llbuild flat accessor that crashes inside .app bundles.
BUILD_SYS_ARGS=(--arch "$ARCH")
if swift build --help 2>&1 | grep -q -- "--build-system"; then
  BUILD_SYS_ARGS=(--build-system swiftbuild --arch "$ARCH")
fi

if [[ "$SKIP_BUILD" -eq 0 ]]; then
  echo "==> Building Release krama binary (${BUILD_SYS_ARGS[*]:-default})..."
  swift build "${BUILD_SYS_ARGS[@]}" -c release --product krama
  echo "==> Building Release krm CLI binary (${BUILD_SYS_ARGS[*]:-default})..."
  swift build "${BUILD_SYS_ARGS[@]}" -c release --product krm
fi

BIN_DIR="$(swift build "${BUILD_SYS_ARGS[@]}" -c release --show-bin-path)"
KRAMA_BIN="$BIN_DIR/krama"
KRM_BIN="$BIN_DIR/krm"

if [[ ! -x "$KRAMA_BIN" || ! -x "$KRM_BIN" ]]; then
  echo "Error: Release binaries not found in $BIN_DIR" >&2
  exit 1
fi

APP_DIR="$OUT_DIR/Krama.app"
DMG_NAME="Krama-${VERSION}-${ARCH}.dmg"
DMG_PATH="$OUT_DIR/$DMG_NAME"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/krama-dmg-stage.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT

rm -rf "$APP_DIR" "$DMG_PATH" "${DMG_PATH}.sha256"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

echo "==> Assembling Krama.app bundle..."
cp "$KRAMA_BIN" "$APP_DIR/Contents/MacOS/krama"
cp "$KRM_BIN" "$APP_DIR/Contents/MacOS/krm"
chmod +x "$APP_DIR/Contents/MacOS/krama" "$APP_DIR/Contents/MacOS/krm"

# Copy app icons and SwiftPM resource bundles (Krama_KramaApp.bundle, Satin_Satin.bundle, etc.)
RES_SRC="$REPO_ROOT/Sources/KramaApp/Resources"
for asset in Krama.icns AppIcon.png KramaMark.png; do
  if [[ -f "$RES_SRC/$asset" ]]; then
    cp "$RES_SRC/$asset" "$APP_DIR/Contents/Resources/$asset"
  fi
done

shopt -s nullglob
for bundle in "$BIN_DIR"/*.bundle; do
  cp -R "$bundle" "$APP_DIR/Contents/Resources/"
done
shopt -u nullglob

# Guard against broken native/llbuild Bundle.module paths inside packaged .app bundles.
for required in Krama_KramaApp.bundle Satin_Satin.bundle; do
  if [[ ! -d "$APP_DIR/Contents/Resources/$required" ]]; then
    echo "Error: missing required resource bundle $required in $APP_DIR/Contents/Resources" >&2
    exit 1
  fi
done
if strings "$APP_DIR/Contents/MacOS/krama" | grep -q "could not load resource bundle:"; then
  echo "Error: krama was built with legacy llbuild Bundle.module lookup that fails inside .app bundles." >&2
  echo "Rebuild with --build-system swiftbuild." >&2
  exit 1
fi

printf 'APPL????' > "$APP_DIR/Contents/PkgInfo"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Krama</string>
  <key>CFBundleExecutable</key>
  <string>krama</string>
  <key>CFBundleIconFile</key>
  <string>Krama</string>
  <key>CFBundleIdentifier</key>
  <string>io.github.ritual-coder.krama</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Krama</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUMBER}</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.graphics-design</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key>
  <false/>
  <key>NSCameraUsageDescription</key>
  <string>Krama uses your camera for Camera In, Vision Pose tracking, and MLX matte/segmentation nodes.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>Krama uses audio inputs for real-time FFT reactivity, beat detection, Pure Data, and LTC timecode sync.</string>
  <key>NSLocalNetworkUsageDescription</key>
  <string>Krama communicates over the local network for OSC, OSCQuery, NDI, Art-Net DMX, MQTT, and local AI runtimes.</string>
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>Krama supports Bluetooth MIDI and wireless controllers.</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Krama Studio Workspace</string>
      <key>CFBundleTypeRole</key>
      <string>Editor</string>
      <key>CFBundleTypeExtensions</key>
      <array>
        <string>toml</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
PLIST

echo "==> Signing Krama.app (identity: ${SIGN_IDENTITY})..."
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "==> Staging disk image..."
cp -R "$APP_DIR" "$STAGE_DIR/Krama.app"
ln -s /Applications "$STAGE_DIR/Applications"

cat > "$STAGE_DIR/Install Krama.txt" <<'TXT'
Krama — Terminal-Native GPU Creative Studio for Apple Silicon

1. Drag Krama.app into the Applications folder.
2. Open Krama from Applications.
   (First launch note for unsigned/ad-hoc builds: if macOS Gatekeeper warns
   about an unidentified developer, right-click Krama.app -> Open, or run:
   xattr -dr com.apple.quarantine /Applications/Krama.app)
3. Optional: expose the `krm` CLI in external shells too (it already works
   automatically inside Krama's built-in terminal):
   sudo ln -sf /Applications/Krama.app/Contents/MacOS/krm /usr/local/bin/krm
TXT

echo "==> Creating ${DMG_NAME}..."
hdiutil create \
  -volname "Krama ${VERSION}" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH"

(cd "$OUT_DIR" && shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")

echo ""
echo "==> Done!"
ls -lh "$DMG_PATH" "${DMG_PATH}.sha256"
cat "${DMG_PATH}.sha256"
