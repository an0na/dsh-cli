#!/bin/zsh
# 重建并打包 DSH CLI.app（无需 Xcode，仅需 Command Line Tools）
# 图标资源取自 dsh 安装目录的官方 web 前端 dist（icon-maskable-512.png / favicon-dark.svg）
set -e
cd "$(dirname "$0")"
mkdir -p build
swiftc -O -parse-as-library -o build/DSHCLI Sources/DSHCLI/*.swift
APP="DSH CLI.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/DSHCLI "$APP/Contents/MacOS/DSHCLI"
cp resources/AppIcon.icns \
   resources/dsh-icon-512.png \
   resources/dsh-whale.png \
   "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>DSHCLI</string>
    <key>CFBundleIdentifier</key><string>com.shifeng.dsh-cli</string>
    <key>CFBundleName</key><string>DSH CLI</string>
    <key>CFBundleDisplayName</key><string>DSH CLI</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>1.6</string>
    <key>CFBundleShortVersionString</key><string>1.6</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSMinimumSystemVersion</key><string>12.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
codesign --force --sign - "$APP"
echo "built: $(pwd)/$APP"
