#!/bin/bash
set -e
cd "$(dirname "$0")"

# 同时构建 Apple Silicon (arm64) 与 Intel (x86_64), 合成通用二进制
swift build -c release --disable-sandbox --triple arm64-apple-macosx15.0
swift build -c release --disable-sandbox --triple x86_64-apple-macosx15.0

VERSION="1.0.0"
APP=build/AlbumSaver.app
rm -rf $APP
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
lipo -create \
  .build/arm64-apple-macosx/release/AlbumSaver \
  .build/x86_64-apple-macosx/release/AlbumSaver \
  -output $APP/Contents/MacOS/AlbumSaver

# MediaRemote 读取 helper: 由系统 perl 加载, 用于 macOS 15.4+ 读取 QQ音乐/网易云音乐 的正在播放信息
clang -bundle -fobjc-arc -arch arm64 -arch x86_64 \
  -framework Foundation -framework AppKit -framework CoreFoundation \
  Sources/MediaRemoteHelper/mrhelper.m -o $APP/Contents/Resources/libMRRead.bundle
cp Sources/MediaRemoteHelper/mrhelper.pl $APP/Contents/Resources/
cp packaging/AppIcon.icns $APP/Contents/Resources/AppIcon.icns
mkdir -p $APP/Contents/Resources/zh-Hans.lproj
printf '"__unused__" = "__unused__";\n' > $APP/Contents/Resources/zh-Hans.lproj/Localizable.strings

cat > $APP/Contents/Info.plist <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.albumsaver</string>
<key>CFBundleName</key><string>AlbumSaver</string>
<key>CFBundleDisplayName</key><string>AlbumSaver</string>
<key>CFBundleExecutable</key><string>AlbumSaver</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.music</string>
<key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
<key>CFBundleLocalizations</key><array><string>zh-Hans</string></array>
<key>NSHumanReadableCopyright</key><string>Copyright © 2026 AlbumSaver</string>
<key>NSAppleEventsUsageDescription</key><string>读取并控制音乐软件正在播放的曲目、封面与播放状态</string>
<key>NSHighResolutionCapable</key><true/>
<key>LSUIElement</key><true/>
</dict></plist>
P

codesign --force --sign - $APP/Contents/Resources/libMRRead.bundle
codesign --force --sign - $APP
echo built $APP
