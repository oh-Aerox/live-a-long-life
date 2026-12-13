#!/bin/bash
# Mac 安装包：构建 release 并打成 dmg（打开后把"长命百岁"拖到"应用程序"）。
#   ./scripts/mac-dmg.sh            # 版本号取 pubspec.yaml 的 version
#   ./scripts/mac-dmg.sh 0.4.0      # 指定版本号（不改 pubspec）
# 产物在 app/build/macos/dmg/。
#
# 只含 arm64（原因见 mac-build.sh），Intel 机器上打不开。包是本机签名，没有
# 开发者证书签名和公证：别的 Mac 上首次打开会被拦下，要右键选"打开"，或在
# "系统设置 → 隐私与安全性"里点"仍要打开"。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/scripts/mac-build.sh" --no-launch

cd "$ROOT/app"
PUBSPEC_VERSION="$(sed -n 's/^version: *//p' pubspec.yaml)"
VERSION="${1:-${PUBSPEC_VERSION%%+*}}"
NAME="长命百岁"
APP="build/macos/Build/Products/Release/live_a_long_life.app"
OUT_DIR="build/macos/dmg"
DMG="$OUT_DIR/$NAME-$VERSION-arm64.dmg"

# 暂存目录：应用（换成中文名，签名不含包名，不受影响）加"应用程序"的替身。
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
# ditto 保留扩展属性和符号链接，cp -R 可能弄坏框架里的签名。
ditto "$APP" "$STAGE/$NAME.app"
ln -s /Applications "$STAGE/应用程序"
codesign --verify --deep --strict "$STAGE/$NAME.app"

mkdir -p "$OUT_DIR"
rm -f "$DMG"
# 新版 macOS 提示 hdiutil create 已过时、改用 diskutil image，但后者老系统
# 上没有；hdiutil 仍然可用，只滤掉这条提示。
hdiutil create -volname "$NAME" -srcfolder "$STAGE" -fs HFS+ \
  -format UDZO -ov "$DMG" 2> >(grep -v "is deprecated" >&2) >/dev/null
hdiutil verify "$DMG" >/dev/null 2>&1

echo "==> 完成：app/${DMG}（$(du -h "$DMG" | cut -f1 | tr -d ' ')）"
