#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
TMP_BIN="$(mktemp /tmp/RawHDRViewerTests.XXXXXX)"
trap 'rm -f "$TMP_BIN"' EXIT

echo "1) Building RawHDRViewer.app..."
"$PROJECT_DIR/build.sh"

echo "\n2) Verifying codesign integrity..."
codesign --verify --deep --strict "$PROJECT_DIR/RawHDRViewer.app"
echo "  ✅ Code signature valid"

echo "\n3) Compiling automated test suite..."
swiftc -Onone \
    -parse-as-library \
    "$PROJECT_DIR/Sources/Shaders.swift" \
    "$PROJECT_DIR/Sources/RAWImageLoader.swift" \
    "$PROJECT_DIR/Sources/RemoteBridgeClient.swift" \
    "$PROJECT_DIR/Sources/SDCardManager.swift" \
    "$PROJECT_DIR/Sources/BrowserDrawerPanel.swift" \
    "$PROJECT_DIR/Sources/EXIFInspectorPanel.swift" \
    "$PROJECT_DIR/Sources/InteractiveMetalCanvasView.swift" \
    "$PROJECT_DIR/Tests/RawHDRViewerTests.swift" \
    -framework AppKit \
    -framework Metal \
    -framework QuartzCore \
    -framework CoreImage \
    -framework CoreGraphics \
    -framework CoreText \
    -framework ImageIO \
    -framework UniformTypeIdentifiers \
    -o "$TMP_BIN"

echo "\n4) Executing Swift test suite..."
(cd "$PROJECT_DIR" && "$TMP_BIN")

if [[ -f "$PROJECT_DIR/BridgeServer/Cargo.toml" ]] && command -v cargo >/dev/null 2>&1; then
    echo "\n5) Executing Rust BridgeServer unit tests..."
    (cd "$PROJECT_DIR/BridgeServer" && cargo test)
fi
