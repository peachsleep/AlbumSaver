#!/bin/bash
set -e
cd "$(dirname "$0")"
swift build -c release --disable-sandbox
APP=build/AlbumSaver.app
rm -rf $APP
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
cp .build/release/AlbumSaver $APP/Contents/MacOS/

# MediaRemote 读取 helper: 由系统 perl 加载, 用于 macOS 15.4+ 读取 QQ音乐/网易云音乐 的正在播放信息
clang -bundle -fobjc-arc \
  -framework Foundation -framework AppKit -framework CoreFoundation \
  Sources/MediaRemoteHelper/mrhelper.m -o $APP/Contents/Resources/libMRRead.bundle
cp Sources/MediaRemoteHelper/mrhelper.pl $APP/Contents/Resources/

cat > $APP/Contents/Info.plist <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.albumsaver</string>
<key>CFBundleName</key><string>AlbumSaver</string>
<key>CFBundleExecutable</key><string>AlbumSaver</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSAppleEventsUsageDescription</key><string>读取并控制音乐软件正在播放的曲目、封面与播放状态</string>
<key>NSHighResolutionCapable</key><true/>
<key>LSUIElement</key><true/>
</dict></plist>
P

codesign --force --sign - $APP/Contents/Resources/libMRRead.bundle
codesign --force --sign - $APP
echo built $APP
