#!/bin/sh
# Builds MicroscopeConnect.app next to this script.
set -e
cd "$(dirname "$0")"
T=$(mktemp -d); APP="$T/MicroscopeConnect.app"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"; cp AppIcon.icns "$APP/Contents/Resources/"
swiftc -O -swift-version 5 -target arm64-apple-macos14 Sources/*.swift -o "$APP/Contents/MacOS/MicroscopeConnect"
U=$(brew --prefix libusb)
cp LICENSE "$APP/Contents/Resources/"; cp "$U/COPYING" "$APP/Contents/Resources/libusb-LICENSE"
clang -O2 -target arm64-apple-macos14 Helper/helper.c -I"$U/include/libusb-1.0" "$U/lib/libusb-1.0.a" -framework IOKit -framework CoreFoundation -framework Security -o "$APP/Contents/MacOS/microscope-helper"
codesign --force -s - "$APP/Contents/MacOS/microscope-helper"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.loupe.microscope</string>
<key>CFBundleName</key><string>MicroscopeConnect</string>
<key>CFBundleExecutable</key><string>MicroscopeConnect</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSCameraUsageDescription</key><string>MicroscopeConnect shows the picture from your USB microscope.</string>
<key>NSLocalNetworkUsageDescription</key><string>MicroscopeConnect connects to your microscope over Wi-Fi.</string>
</dict></plist>
P
codesign --force -s - "$APP"
rm -rf MicroscopeConnect.app; mv "$APP" .; rm -rf "$T"
echo "Built $(pwd)/MicroscopeConnect.app"
