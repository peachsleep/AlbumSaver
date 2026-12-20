#!/bin/bash
set -e
cd "$(dirname "$0")"
swift build -c release
APP=build/AlbumSaver.app
rm -rf $APP; mkdir -p $APP/Contents/MacOS
cp .build/release/AlbumSaver $APP/Contents/MacOS/
cat > $APP/Contents/Info.plist <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.albumsaver</string>
<key>CFBundleName</key><string>AlbumSaver</string>
<key>CFBundleExecutable</key><string>AlbumSaver</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSAppleEventsUsageDescription</key><string>读取 Music 正在播放的曲目和封面</string>
<key>NSHighResolutionCapable</key><true/>
<key>LSUIElement</key><true/>
</dict></plist>
P
codesign --force --sign - $APP
echo built $APP
