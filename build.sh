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
    <string>独立实现，仅供本机个人使用</string>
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

echo "==> 自签名（本机使用）"
KC="$HOME/Library/Keychains/padlink-signing.keychain-db"
SIGN_ID="PadLink Local Signer"
# 口令不写进构建脚本，避免随 zip 发给别人。
# 本机登录钥匙串里存一条 padlink-signing-password，构建时自动取；
# 换电脑或清了登录钥匙串时，仍可用 PADLINK_KEYCHAIN_PASSWORD 临时解锁。
if [ -z "${PADLINK_KEYCHAIN_PASSWORD:-}" ]; then
  PADLINK_KEYCHAIN_PASSWORD="$(security find-generic-password -s 'padlink-signing-password' -a 'padlink' -w 2>/dev/null || true)"
fi
if [ -n "${PADLINK_KEYCHAIN_PASSWORD:-}" ]; then
  security unlock-keychain -p "$PADLINK_KEYCHAIN_PASSWORD" "$KC" >/dev/null 2>&1 || true
fi
if security find-identity -v -p codesigning "$KC" | grep -q "$SIGN_ID"; then
  codesign --force --deep --sign "$SIGN_ID" --keychain "$KC" --identifier com.wsj.padlink "$APP"
else
  echo "!! 未找到固定证书，构建中止：不使用 ad-hoc 签名（会产出无效代码签名，启动即可能被系统杀掉）"
  exit 1
fi

echo "==> 校验"
plutil -lint "$APP/Contents/Info.plist"
codesign --verify --strict "$APP" && echo "签名自检通过"

echo "==> 完成：$APP"
