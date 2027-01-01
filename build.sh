#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_BUNDLE="$PROJECT_DIR/RawHDRViewer.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cat > "$CONTENTS/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>RAW HDR Viewer</string>
    <key>CFBundleExecutable</key>
    <string>RawHDRViewer</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.hendrix.RawHDRViewer</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>RAW HDR Viewer</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>10</string>
    <key>NSHumanReadableCopyright</key>
    <string>Co-crafted by Hendrix, Gemini Neon &amp; Grok</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>RAW &amp; HDR Image</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.camera-raw-image</string>
                <string>com.sony.arw-raw-image</string>
                <string>com.adobe.raw-image</string>
                <string>public.image</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

if [[ -f "$PROJECT_DIR/Resources/AppIcon.icns" ]]; then
    cp "$PROJECT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi
if [[ -f "$PROJECT_DIR/Resources/GoogleSans-Medium.ttf" ]]; then
    cp "$PROJECT_DIR/Resources/GoogleSans-Medium.ttf" "$RESOURCES_DIR/GoogleSans-Medium.ttf"
fi

echo "Compiling RawHDRViewer (-O release optimization for Apple Silicon M4)..."
swiftc -O \
    -parse-as-library \
    "$PROJECT_DIR/Sources/Shaders.swift" \
    "$PROJECT_DIR/Sources/RAWImageLoader.swift" \
    "$PROJECT_DIR/Sources/RemoteBridgeClient.swift" \
    "$PROJECT_DIR/Sources/SDCardManager.swift" \
    "$PROJECT_DIR/Sources/BrowserDrawerPanel.swift" \
    "$PROJECT_DIR/Sources/EXIFInspectorPanel.swift" \
    "$PROJECT_DIR/Sources/InteractiveMetalCanvasView.swift" \
    "$PROJECT_DIR/Sources/MainApp.swift" \
    -framework AppKit \
    -framework Metal \
    -framework QuartzCore \
    -framework CoreImage \
    -framework CoreGraphics \
    -framework CoreText \
    -framework ImageIO \
    -framework UniformTypeIdentifiers \
    -o "$MACOS_DIR/RawHDRViewer"

codesign --force --deep -s - "$APP_BUNDLE"
echo "Build complete: $APP_BUNDLE"
