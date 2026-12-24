#!/bin/zsh
# Builds .build/XIRI.app for this Mac. It is signed for local use only, or with
# SIGN_ID, a Developer ID identity.
#   SIGN_ID=... App/make-app.sh release
# makes one to give to others in .build/distribution: notarized with the keychain
# profile NOTARY_PROFILE, stapled, and zipped beside its SHA256SUMS.txt.
set -euo pipefail
cd "$(dirname "$0")/.."
release=${1:-}
if [[ $release == release && -z ${SIGN_ID:-} ]]; then print -u2 "A release needs SIGN_ID."; exit 1; fi
swift build -c release
app=.build/XIRI.app work=.build/app-icon
[[ $release == release ]] && app=.build/distribution/XIRI.app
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
if [[ $release == release ]]; then
    version=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" App/Info.plist)
    archive=XIRI-$version-$(lipo -archs $app/Contents/MacOS/xiri).zip
    cd .build/distribution
    rm -f *.zip(N) SHA256SUMS.txt
    ditto -c -k --keepParent XIRI.app $archive
    xcrun notarytool submit $archive --keychain-profile "${NOTARY_PROFILE:-App Store Connect Profile}" --wait
    xcrun stapler staple XIRI.app
    xcrun stapler validate XIRI.app
    spctl --assess --type execute --verbose XIRI.app
    # Again, now with the ticket in the app.
    rm $archive
    ditto -c -k --keepParent XIRI.app $archive
    shasum -a 256 $archive > SHA256SUMS.txt
    print "Released $PWD/$archive"
fi
