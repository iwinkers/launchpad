#!/bin/bash
# 构建 启动台.app（无需 Xcode，仅需 Command Line Tools）
set -e
cd "$(dirname "$0")"

# 有 Xcode 装着时 xcrun 会挑 Xcode，而 Xcode 许可未同意会挡住编译；固定用命令行工具链
export DEVELOPER_DIR=/Library/Developer/CommandLineTools

APP="启动台.app"

echo "→ 编译"
mkdir -p build
swiftc -swift-version 5 -target arm64-apple-macos14.0 -O Sources/*.swift -o build/Launchpad

echo "→ 组装 App Bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/Launchpad "$APP/Contents/MacOS/Launchpad"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/AppIcon-Dark.icns "$APP/Contents/Resources/AppIcon-Dark.icns"

# 原生外观图标：浅/深两套编进 Assets.car，由系统按外观自己挑（需要 Xcode 的 actool）
if [ -f Resources/Assets.car ]; then
  cp Resources/Assets.car "$APP/Contents/Resources/Assets.car"
  echo "  · 已入包 Assets.car（原生浅/深图标）"
fi

printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "→ 签名"
# 优先用稳定的 Apple Development 证书：完全磁盘访问/自动化等授权能跨版本保留。
# ad-hoc 签名每编译一次指纹就变，授权反复作废，表现为「每次卸载都要权限」。
SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null | grep "Apple Development" | head -1 | awk '{print $2}')
if [ -n "$SIGN_ID" ]; then
  codesign --force --deep --sign "$SIGN_ID" "$APP"
  echo "  · 稳定证书 $SIGN_ID"
else
  codesign --force --deep --sign - "$APP"
  echo "  · 无稳定证书，退回 ad-hoc"
fi

echo "✓ 完成：$(pwd)/$APP"

# 可选：./build.sh --package 编译后自动打发版 zip。
# 必须带 --keepParent：否则 ditto 会把 .app 内部内容直接归档、丢掉顶层 bundle 目录，
# 更新器解压后找不到 .app 而报「更新包里没有应用」。
if [ "$1" == "--package" ]; then
  VER=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
  ZIP="build/launchpad-$VER.zip"
  echo "→ 打发版包 $ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  echo "  · $(stat -f%z "$ZIP") 字节"
fi
