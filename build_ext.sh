#!/bin/zsh
# 编译 Dòng 锁屏扩展（.appex）
#
# 只做锁屏：扩展的 PlaybackPolicy 在 alwaysPauseDesktop=true 时，
# 桌面保持暂停、只在 presentionMode == locked 时渲染。
# 桌面仍由主程序自绘，两边互不干扰。
#
# 用法：
#   zsh build_ext.sh            # 编译并嵌入 build/VideoWallpaper.app
#   zsh build_ext.sh --build    # 只编译到 build/DongLockScreen.appex
set -e
cd "$(dirname "$0")"

NAME="DongLockScreen"
BUNDLE="build/${NAME}.appex"
EXEC="$BUNDLE/Contents/MacOS/$NAME"
SDK="${VW_SDK:-/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk}"
ARCH=$(uname -m)
TARGET="$ARCH-apple-macosx26.0"

SRCS=(DongWallpaperExt/*.swift)
CSRCS=(DongWallpaperExt/*.m(N) DongWallpaperExt/*.c(N))

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

echo "==> 编译扩展（$TARGET）"
# 注意三个坑（已验证）：
# 1) 不能把 /System/Library/PrivateFrameworks 放进 -F，否则命中系统自带的
#    6.2 版 swiftmodule，本机 6.3 编译器会报 "SDK is not supported by the compiler"。
# 2) 私有框架用 -I Modules 里的 .swiftinterface 提供类型。
# 3) 链接阶段再用 -Xlinker 把私有框架 .tbd 喂给 ld，避免进入模块搜索路径。
swiftc -O -module-name "$NAME" -target "$TARGET" -sdk "$SDK" -swift-version 6 \
  -I Modules \
  -import-objc-header DongWallpaperExt/WallpaperExtension-Bridging-Header.h \
  -Xlinker -F -Xlinker "$SDK/System/Library/PrivateFrameworks" \
  -Xlinker -framework -Xlinker WallpaperExtensionKit \
  -o "$EXEC" \
  "${SRCS[@]}" "${CSRCS[@]}" 2>&1 | grep -vE "warning:|note:" || true

[ -f "$EXEC" ] || { echo "!! 编译失败"; exit 1; }

echo "==> 写 Info.plist"
cat > "$BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleDisplayName</key>
	<string>Dòng 锁屏</string>
	<key>CFBundleExecutable</key>
	<string>DongLockScreen</string>
	<key>CFBundleIdentifier</key>
	<string>com.zhanghangshuo.dong.lockscreen</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>DongLockScreen</string>
	<key>CFBundlePackageType</key>
	<string>XPC!</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleSupportedPlatforms</key>
	<array>
		<string>MacOSX</string>
	</array>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>26.0</string>
	<key>EXAppExtensionAttributes</key>
	<dict>
		<key>EXExtensionPointIdentifier</key>
		<string>com.apple.wallpaper</string>
	</dict>
	<key>NSExtension</key>
	<dict>
		<key>NSExtensionPointIdentifier</key>
		<string>com.apple.wallpaper</string>
		<key>NSExtensionPrincipalClass</key>
		<string>DongLockScreen.PhospheneWallpaper</string>
	</dict>
</dict>
</plist>
PLIST

echo "==> 写 entitlements"
ENT="build/${NAME}.entitlements"
cat > "$ENT" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.app-sandbox</key>
	<true/>
	<key>com.apple.security.cs.disable-library-validation</key>
	<true/>
</dict>
</plist>
PLIST

echo "==> 签名（ad-hoc）"
codesign --force --sign - --options runtime --entitlements "$ENT" "$BUNDLE" 2>&1 | sed 's/^/    /'

if [ "$1" = "--build" ]; then
  echo "==> 仅构建：$BUNDLE"
  exit 0
fi

APP="build/VideoWallpaper.app"
if [ -d "$APP" ]; then
  mkdir -p "$APP/Contents/Extensions"
  rm -rf "$APP/Contents/Extensions/${NAME}.appex"
  cp -R "$BUNDLE" "$APP/Contents/Extensions/"
  echo "==> 已嵌入 $APP/Contents/Extensions/${NAME}.appex（需重新签名整个 App）"
else
  echo "!! 没找到 $APP，先跑 zsh build.sh"
fi
