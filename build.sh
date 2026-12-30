#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT/build"
APP_BUNDLE="$BUILD_DIR/FastSpot.app"
INSTALL_PATH="/Applications/FastSpot.app"
VERSION="2.2.0"

DO_INSTALL=1
DO_DMG=0
for arg in "$@"; do
    case "$arg" in
        --no-install) DO_INSTALL=0 ;;
        --dmg) DO_DMG=1 ;;
        *)
            echo "Usage: $0 [--no-install] [--dmg]" >&2
            exit 1
            ;;
    esac
done

rm -rf "$BUILD_DIR"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

echo "[1/3] Compiling FastSpot $VERSION (Pure Swift -O -wmo: CoreAudio Tap + NEON EQ + AirPlay 2)..."
swiftc -O -whole-module-optimization \
    -parse-as-library \
    -target arm64-apple-macosx14.2 \
    -framework AppKit \
    -framework SwiftUI \
    -framework CoreAudio \
    -framework AudioToolbox \
    -framework CryptoKit \
    -framework Accelerate \
    -framework Network \
    -framework ServiceManagement \
    -framework Combine \
    "$ROOT/Sources/FastSpotIcon.swift" \
    "$ROOT/Sources/EqualizerDSP.swift" \
    "$ROOT/Sources/AirPlay2Client.swift" \
    "$ROOT/Sources/ProcessAudioCapture.swift" \
    "$ROOT/Sources/AudioRouterEngine.swift" \
    "$ROOT/Sources/MenuBarPopoverView.swift" \
    "$ROOT/Sources/FastSpotApp.swift" \
    -o "$APP_BUNDLE/Contents/MacOS/FastSpot"

echo "[2/3] Copying resources & generating WaveBolt AppIcon.icns..."
cp "$ROOT/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

ICONSET="$BUILD_DIR/AppIcon.iconset"
mkdir -p "$ICONSET"
swift - <<SWIFT "$ICONSET"
import AppKit

let outDir = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

for (px, name) in sizes {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let rect = NSRect(x: 0, y: 0, width: px, height: px)
    let inset = CGFloat(px) * 0.08
    let bgRect = rect.insetBy(dx: inset, dy: inset)
    let radius = bgRect.width * 0.225
    let path = NSBezierPath(roundedRect: bgRect, xRadius: radius, yRadius: radius)

    let grad = NSGradient(starting: NSColor(calibratedRed: 0.11, green: 0.84, blue: 0.45, alpha: 1.0),
                          ending: NSColor(calibratedRed: 0.04, green: 0.47, blue: 0.25, alpha: 1.0))!
    grad.draw(in: path, angle: -90)

    if let ctx = NSGraphicsContext.current?.cgContext {
        let glyphRect = bgRect.insetBy(dx: bgRect.width * 0.15, dy: bgRect.height * 0.15)
        let s = min(glyphRect.width, glyphRect.height)
        let ox = glyphRect.minX + (glyphRect.width - s) / 2.0 - s * 0.017
        let oy = glyphRect.minY + (glyphRect.height - s) / 2.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * s, y: oy + y * s)
        }

        ctx.saveGState()
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        let boltPts: [CGPoint] = [
            pt(0.455, 0.875),
            pt(0.115, 0.485),
            pt(0.325, 0.485),
            pt(0.225, 0.125),
            pt(0.565, 0.515),
            pt(0.355, 0.515),
        ]
        let radii: [CGFloat] = [
            s * 0.032, s * 0.036, s * 0.015,
            s * 0.032, s * 0.036, s * 0.015,
        ]
        let boltPath = CGMutablePath()
        for i in 0..<boltPts.count {
            let prev = boltPts[(i - 1 + boltPts.count) % boltPts.count]
            let curr = boltPts[i]
            let next = boltPts[(i + 1) % boltPts.count]
            if i == 0 {
                boltPath.move(to: CGPoint(x: (prev.x + curr.x) / 2.0, y: (prev.y + curr.y) / 2.0))
            }
            boltPath.addArc(tangent1End: curr, tangent2End: next, radius: radii[i])
        }
        boltPath.closeSubpath()
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.addPath(boltPath)
        ctx.fillPath()

        let arcCenter = pt(0.40, 0.50)
        ctx.setLineCap(.round)
        ctx.setLineWidth(max(1.35, s * 0.088))
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.beginPath()
        ctx.addArc(center: arcCenter, radius: s * 0.305, startAngle: -36.0 * .pi / 180.0, endAngle: 36.0 * .pi / 180.0, clockwise: false)
        ctx.strokePath()
        ctx.beginPath()
        ctx.addArc(center: arcCenter, radius: s * 0.475, startAngle: -41.0 * .pi / 180.0, endAngle: 41.0 * .pi / 180.0, clockwise: false)
        ctx.strokePath()
        ctx.restoreGState()
    }

    NSGraphicsContext.restoreGraphicsState()
    if let png = rep.representation(using: .png, properties: [:]) {
        try! png.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
    }
}
SWIFT
iconutil -c icns "$ICONSET" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

echo "[3/3] Ad-hoc codesigning FastSpot.app..."
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

if [ "$DO_INSTALL" -eq 1 ]; then
    echo "Installing to $INSTALL_PATH..."
    pkill -x FastSpot 2>/dev/null || true
    sleep 0.4
    rm -rf "$INSTALL_PATH"
    cp -R "$APP_BUNDLE" "$INSTALL_PATH"
    codesign --verify --deep --strict "$INSTALL_PATH"
    echo "Done! Installed: $INSTALL_PATH"
else
    echo "Done! Built: $APP_BUNDLE"
fi

if [ "$DO_DMG" -eq 1 ]; then
    DMG_STAGE="$BUILD_DIR/dmg-stage"
    DMG_PATH="$BUILD_DIR/FastSpot-${VERSION}-arm64.dmg"
    rm -rf "$DMG_STAGE" "$DMG_PATH"
    mkdir -p "$DMG_STAGE"
    cp -R "$APP_BUNDLE" "$DMG_STAGE/"
    ln -s /Applications "$DMG_STAGE/Applications"
    hdiutil create -volname "FastSpot" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_PATH" >/dev/null
    rm -rf "$DMG_STAGE"
    echo "Packaged DMG: $DMG_PATH"
fi
