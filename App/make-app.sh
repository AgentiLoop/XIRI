#!/bin/zsh
# Builds .build/XIRI.app for this Mac. It is signed for local use only; to give
# it to others, set SIGN_ID to a Developer ID identity and notarize it.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
app=.build/XIRI.app work=.build/app-icon
rm -rf $app $work
mkdir -p $app/Contents/{MacOS,Resources} $work/AppIcon.iconset
cat > $work/draw.swift <<'SWIFT'
import AppKit
let arguments = CommandLine.arguments, picture = NSImage(contentsOfFile: arguments[1])!
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = points * scale
        let pixels = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: pixels)
        picture.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.current!.flushGraphics()
        let name = "icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
        try pixels.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: arguments[2] + "/" + name))
    }
}
SWIFT
swiftc $work/draw.swift -o $work/draw
$work/draw App/AppIcon.svg $work/AppIcon.iconset
iconutil -c icns $work/AppIcon.iconset -o $app/Contents/Resources/AppIcon.icns
cp App/Info.plist $app/Contents/
cp .build/release/xiri $app/Contents/MacOS/
cp LICENSE NOTICE $app/Contents/Resources/
if [[ -n ${SIGN_ID:-} ]]; then
    cat > $work/entitlements.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.device.audio-input</key><true/></dict></plist>
PLIST
    codesign --force --options runtime --timestamp --sign "$SIGN_ID" --entitlements $work/entitlements.plist $app
else
    codesign --force --sign - $app
fi
codesign --verify --strict $app
print "Built $PWD/$app"
