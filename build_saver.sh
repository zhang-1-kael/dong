#!/bin/zsh
# 编译并安装 Dòng 屏保（.saver）
#
# 用法：
#   zsh build_saver.sh            # 编译 + 安装到 ~/Library/Screen Savers
#   zsh build_saver.sh --build    # 只编译，不安装
set -e
cd "$(dirname "$0")"

NAME="DongSaver"
BUNDLE="build/${NAME}.saver"
EXEC="$BUNDLE/Contents/MacOS/$NAME"
ARCH=$(uname -m)
TARGET="$ARCH-apple-macosx14.0"

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

echo "==> 编译屏保（$TARGET）"
swiftc -O -module-name "$NAME" -target "$TARGET" \
  -o "$EXEC" \
  Saver/DongSaverView.swift \
  -framework Cocoa -framework ScreenSaver -framework AVFoundation

echo "==> 写 Info.plist"
cat > "$BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleDisplayName</key>
	<string>Dòng</string>
	<key>CFBundleExecutable</key>
	<string>DongSaver</string>
	<key>CFBundleIdentifier</key>
	<string>com.zhanghangshuo.dong.saver</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Dòng</string>
	<key>CFBundlePackageType</key>
	<string>BNDL</string>
	<key>CFBundleSupportedPlatforms</key>
	<array>
		<string>MacOSX</string>
	</array>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSPrincipalClass</key>
	<string>DongSaverView</string>
	<key>NSHumanReadableCopyright</key>
	<string>Dòng · 动态壁纸</string>
</dict>
</plist>
PLIST

echo "==> 签名（ad-hoc）"
codesign --force --sign - --options runtime "$BUNDLE" 2>&1 | sed 's/^/    /'

if [ "$1" = "--build" ]; then
  echo "==> 仅构建：$BUNDLE"
  exit 0
fi

DEST="$HOME/Library/Screen Savers"
mkdir -p "$DEST"
rm -rf "$DEST/${NAME}.saver"
cp -R "$BUNDLE" "$DEST/"
# 系统屏保宿主对带隔离属性的 bundle 会拒绝加载
xattr -rd com.apple.quarantine "$DEST/${NAME}.saver" 2>/dev/null || true

echo "==> 已安装：$DEST/${NAME}.saver"
echo ""
echo "接着在「系统设置 → 墙纸 → 屏幕保护程序」里选 Dòng。"
echo "若列表里没出现：退出并重开系统设置，或在终端执行 killall legacyScreenSaver。"
