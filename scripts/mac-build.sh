#!/bin/bash
# 构建 Mac 端 release 版（只打本机 arm64）并启动：
#   ./scripts/mac-build.sh
#   ./scripts/mac-build.sh --no-launch   # 只构建，不退出旧版也不启动（打 dmg 用）
# 不直接用 flutter build macos --release：新版 Xcode 的 lipo -verify_arch
# 只接受一个架构，Flutter 3.38 打通用包时一次传 "arm64 x86_64"，校验必然失败。
# 改为先生成配置，再用 xcodebuild 只构建 arm64。
set -euo pipefail

cd "$(dirname "$0")/../app"

flutter build macos --release --config-only >/dev/null
(cd macos && xcodebuild -workspace Runner.xcworkspace -scheme Runner \
  -configuration Release -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath ../build/macos \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build -quiet)

APP="build/macos/Build/Products/Release/live_a_long_life.app"
if [ "${1:-}" = "--no-launch" ]; then
  echo "==> 已构建 $APP"
  exit 0
fi
# 已在运行的旧版先退出，否则 open 只会把旧窗口叫到前台。
osascript -e 'tell application id "com.hounaikuo.livealonglife" to quit' 2>/dev/null || true
for _ in $(seq 20); do pgrep -qf "live_a_long_life.app/Contents/MacOS" || break; sleep 0.5; done
open "$APP"
echo "==> 已启动 $APP"
