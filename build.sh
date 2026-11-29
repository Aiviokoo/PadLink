#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/PadLink.app"
BIN="$APP/Contents/MacOS/PadLink"

VERSION="$(grep -o 'let kAppVersion = "[^"]*"' "$ROOT/src/main.swift" | head -1 | sed -E 's/.*"(.*)"/\1/')"
BUILD_NUM="$(grep -o 'let kAppBuild = "[^"]*"' "$ROOT/src/main.swift" | head -1 | sed -E 's/.*"(.*)"/\1/')"
if [ -z "$VERSION" ] || [ -z "$BUILD_NUM" ]; then
  echo "!! 读不到版本号：src/main.swift 里要有 kAppVersion 和 kAppBuild"; exit 1
fi
echo "==> 本次版本 ${VERSION} (build ${BUILD_NUM})，版本号只在源码里写一次"

echo "==> 清理旧产物"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "==> 编译 Objective-C（虚拟显示器私有接口封装）"
mkdir -p "$ROOT/build"
clang -fobjc-arc -O2 -mmacosx-version-min=14.0 -c "$ROOT/src/VirtualDisplay.m" -o "$ROOT/build/VirtualDisplay.o"

echo "==> 编译 Swift"
swiftc -swift-version 5 -O -target arm64-apple-macos14.0 \
  "$ROOT/src/main.swift" "$ROOT/src/App.swift" "$ROOT/src/VirtualDisplay.swift" "$ROOT/src/NetworkWatch.swift" "$ROOT/src/SelfCheck.swift" "$ROOT/src/MultiIPad.swift" \
  "$ROOT/build/VirtualDisplay.o" \
  -o "$BIN" \
  -framework AppKit \
  -framework ApplicationServices \
  -framework IOKit \
  -framework ServiceManagement \
  -framework LocalAuthentication \
  -framework CoreGraphics \
  -framework Network

# 向 App 包内放文件：先删旧文件，若仍被系统临时拦住就重试几次
put_file() {
  local src="$1" dst="$2" i=0
  rm -f "$dst"
  while [ $i -lt 6 ]; do
    if cp "$src" "$dst" 2>/dev/null; then return 0; fi
    i=$((i+1)); sleep 0.5
  done
  cp "$src" "$dst"
}

echo "==> 写入 Info.plist"
cat > "$ROOT/build/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>PadLink</string>
    <key>CFBundleDisplayName</key>
    <string>PadLink</string>
    <key>CFBundleIdentifier</key>
    <string>com.wsj.padlink</string>
    <key>CFBundleExecutable</key>
    <string>PadLink</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUM}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright (C) 2026 Aiviokoo · GNU GPL v3.0</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>PadLink 需要操作系统菜单来发起随航连接。</string>
</dict>
</plist>
PLIST
put_file "$ROOT/build/Info.plist" "$APP/Contents/Info.plist"

printf 'APPL????' > "$ROOT/build/PkgInfo"
put_file "$ROOT/build/PkgInfo" "$APP/Contents/PkgInfo"

echo "==> 拷入应用图标"
if [ -f "$ROOT/assets/AppIcon.icns" ]; then
  put_file "$ROOT/assets/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
else
  echo "!! 缺少 assets/AppIcon.icns，将退回系统符号图标"
fi

echo "==> 拷入打赏二维码"
# 码是静态图，随包走；运行时不做任何联网请求。
mkdir -p "$APP/Contents/Resources/donate"
for f in wechat alipay; do
  if [ -f "$ROOT/assets/donate/$f.png" ]; then
    put_file "$ROOT/assets/donate/$f.png" "$APP/Contents/Resources/donate/$f.png"
  else
    echo "!! 缺少 assets/donate/$f.png，打赏窗口会显示「码缺失」"
  fi
done

echo "==> 拷入许可证全文"
# 设置窗「关于」→「许可证」直接打开本地这份，不联网。
if [ -f "$ROOT/LICENSE" ]; then
  put_file "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE.txt"
else
  echo "!! 缺少 LICENSE，关于区的许可证按钮会退回打开仓库链接"
fi

echo "==> 放入兼容登录项配置（实际运行改用 ~/Library/LaunchAgents 的传统 plist）"
# 包内这份 plist 只给旧版 SMAppService 注册状态查询/迁移用；App 运行时会把
# 它切换到传统 LaunchAgent，避免本机自签名包的 LWCR 校验失败（78: EX_CONFIG）。
# 绝对路径与 install.sh 的 /Applications 安装位置一致。
mkdir -p "$APP/Contents/Library/LaunchAgents"
cat > "$ROOT/build/com.wsj.padlink.agent.plist" <<AGENTPLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.wsj.padlink.agent</string>
    <key>BundleProgram</key><string>Contents/MacOS/PadLink</string>
    <key>Program</key><string>/Applications/PadLink.app/Contents/MacOS/PadLink</string>
    <key>ProgramArguments</key><array><string>/Applications/PadLink.app/Contents/MacOS/PadLink</string></array>
    <key>AssociatedBundleIdentifiers</key><array><string>com.wsj.padlink</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>ProcessType</key><string>Interactive</string>
    <key>Nice</key><integer>-10</integer>
    <key>ThrottleInterval</key><integer>1</integer>
</dict>
</plist>
AGENTPLIST
put_file "$ROOT/build/com.wsj.padlink.agent.plist" "$APP/Contents/Library/LaunchAgents/com.wsj.padlink.agent.plist"

echo "==> 代码签名"
# 优先用本机已有的持续证书（重装后辅助功能授权不会失效）；
# 没有证书时退回 ad-hoc 签名，保证任何人 clone 下来都能构建出自己的可用副本。
# 想固定授权不丢失：在「钥匙串访问」里自建一张代码签名证书，然后
#   PADLINK_SIGN_ID="你的证书名" ./build.sh
SIGN_ID="${PADLINK_SIGN_ID:-PadLink Local Signer}"
# 自签名证书单独放在一个钥匙串里，但不放进用户钥匙串搜索列表：
# 那样开机时别的进程（如 homed）碰到它就会弹解锁窗口。
# 这里显式指定钥匙串，查身份和签名都不依赖搜索列表。
KC="${PADLINK_KEYCHAIN:-$HOME/Library/Keychains/padlink-signing.keychain-db}"
if [ -f "$KC" ]; then
  # find-identity 只认位置参数，codesign 才用 --keychain
  ID_SRC="$KC"; KC_FLAG="--keychain $KC"
else
  ID_SRC=""; KC_FLAG=""
fi
if security find-identity -v -p codesigning $ID_SRC 2>/dev/null | grep -q "$SIGN_ID"; then
  codesign --force --deep --sign "$SIGN_ID" $KC_FLAG --identifier com.wsj.padlink "$APP"
  echo "    已用 $SIGN_ID 签名"
else
  if [ -f "$KC" ]; then echo "    注意：找到 $KC，但里面没有可用身份，可能钥匙串锁着，先解锁再构建"; fi
  codesign --force --deep --sign - --identifier com.wsj.padlink "$APP"
  echo "    未找到「$SIGN_ID」，已退回 ad-hoc 签名"
  echo "    提示：ad-hoc 签名的副本每次重新构建都要重新勾一次辅助功能授权"
fi

echo "==> 校验"
plutil -lint "$APP/Contents/Info.plist"
codesign --verify --strict "$APP" && echo "签名自检通过"

echo "==> 完成：$APP"
