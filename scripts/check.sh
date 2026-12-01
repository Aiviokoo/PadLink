#!/bin/bash
set -euo pipefail

# PadLink 本地检查：不装第三方工具，只用 macOS 自带的 bash / grep / codesign / unzip。
# 用法：
#   ./scripts/check.sh              静态检查（版本、文档、脚本语法）
#   ./scripts/check.sh --build      先编译，再检查 App 版本与签名
#   ./scripts/check.sh --package    额外检查最新 zip 的完整性

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

FAIL=0
ok()   { printf '  OK   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; FAIL=1; }
warn() { printf '  WARN %s\n' "$1"; }

DO_BUILD=0
DO_PACKAGE=0
for arg in "$@"; do
  case "$arg" in
    --build) DO_BUILD=1 ;;
    --package) DO_PACKAGE=1 ;;
    --fast) ;;
    *) echo "未知参数：$arg" >&2; exit 2 ;;
  esac
done

if [ "$DO_BUILD" -eq 1 ]; then
  echo "==> 编译"
  ./build.sh
fi

echo "==> 版本号"
VERSION="$(grep -o 'let kAppVersion = "[^"]*"' src/main.swift | head -1 | sed -E 's/.*"(.*)"/\1/')"
BUILD_NUM="$(grep -o 'let kAppBuild = "[^"]*"' src/main.swift | head -1 | sed -E 's/.*"(.*)"/\1/')"
if [ -z "$VERSION" ] || [ -z "$BUILD_NUM" ]; then
  bad "读不到 kAppVersion / kAppBuild"
  echo "检查中止：版本号都读不到，后面的文档检查没有意义。" >&2
  exit 1
fi
if ! printf '%s' "$BUILD_NUM" | grep -Eq '^[0-9]+$'; then
  bad "build 号不是纯数字：$BUILD_NUM"
else
  ok "版本 ${VERSION} / build ${BUILD_NUM}"
fi
if [ "$(grep -c '^let kAppVersion' src/main.swift)" -ne 1 ] || [ "$(grep -c '^let kAppBuild' src/main.swift)" -ne 1 ]; then
  bad "版本号定义不止一处，必须只在 src/main.swift 写一次"
else
  ok "版本号只定义一次"
fi

echo "==> 必需文件"
for f in build.sh install.sh package.sh src/main.swift src/App.swift src/Updater.swift src/VirtualDisplay.swift src/NetworkWatch.swift src/SelfCheck.swift src/MultiIPad.swift assets/AppIcon.icns assets/dmg-background.png assets/dmg-ds-store scripts/make-dmg-background.swift; do
  if [ -f "$f" ]; then ok "$f"; else bad "缺少 $f"; fi
done
# 打赏码是窗口内容的唯一来源，缺了或空了，用户看到的就是「码缺失」
for f in assets/donate/wechat.png assets/donate/alipay.png; do
  if [ -s "$f" ]; then ok "$f"; else bad "缺少或为空 $f"; fi
done

echo "==> 对外文档版本"
DOCS=(README.md CHANGELOG.md 使用说明.md)
for doc in "${DOCS[@]}"; do
  if [ ! -f "$doc" ]; then
    bad "缺少文档 $doc"
    continue
  fi
  if grep -Fq "**最后核对**：${VERSION}（build ${BUILD_NUM}）" "$doc"; then
    ok "$doc"
  else
    bad "$doc 的「最后核对」不是 ${VERSION}（build ${BUILD_NUM}）"
  fi
done
if grep -Fq "# PadLink ${VERSION}（build ${BUILD_NUM}）" README.md; then
  ok "README 标题版本"
else
  bad "README 标题版本对不上"
fi
if grep -Fq "当前版本：**${VERSION}（build ${BUILD_NUM}）**" 使用说明.md; then
  ok "使用说明当前版本"
else
  bad "使用说明当前版本对不上"
fi

echo "==> 脚本语法"
for f in build.sh install.sh package.sh scripts/check.sh scripts/git-hooks/pre-commit; do
  if [ -f "$f" ] && bash -n "$f"; then ok "$f"; else bad "$f 语法错误或不存在"; fi
done

echo "==> 发布脚本硬规矩"
if grep -Fq 'cp "$ROOT"/*.md' package.sh 2>/dev/null; then
  bad "package.sh 仍在复制全部 *.md，会把无关文档一起打包"
else
  ok "package.sh 使用文档白名单"
fi
if grep -Fq 'USE_AGENT' install.sh 2>/dev/null; then
  bad "install.sh 仍有 USE_AGENT 残留"
else
  ok "install.sh 无 USE_AGENT"
fi
# 口令本身绝不写进仓库：这里只检查「是否存在被写成字面量的赋值」，不引用口令原文。
if grep -Eq 'PADLINK_KEYCHAIN_PASSWORD="[^$]' build.sh 2>/dev/null; then
  bad "build.sh 把钥匙串口令写成了字面量，应改为从登录钥匙串读取"
else
  ok "build.sh 未写死钥匙串口令"
fi

echo "==> 启动自清隔离属性"
if grep -Fq 'clearedInstallerQuarantine = clearPadLinkInstallerQuarantine()' src/App.swift \
   && grep -Fq 'xattr' src/App.swift \
   && grep -Fq 'com.apple.quarantine' src/App.swift; then
  ok "启动链路已接入隔离属性自清"
else
  bad "启动链路缺少隔离属性自清（DMG 安装后重启会丢辅助功能授权）"
fi

if [ -d PadLink.app ]; then
  echo "==> 当前构建产物"
  APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' PadLink.app/Contents/Info.plist 2>/dev/null || true)"
  APP_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' PadLink.app/Contents/Info.plist 2>/dev/null || true)"
  if [ "$APP_VERSION" = "$VERSION" ] && [ "$APP_BUILD" = "$BUILD_NUM" ]; then
    ok "PadLink.app 版本与源码一致"
  else
    bad "PadLink.app 版本 ${APP_VERSION}/${APP_BUILD} 与源码 ${VERSION}/${BUILD_NUM} 不一致"
  fi
  if codesign --verify --strict PadLink.app >/dev/null 2>&1; then
    ok "PadLink.app 签名校验通过"
  else
    bad "PadLink.app 签名校验失败"
  fi
fi

if [ "$DO_PACKAGE" -eq 1 ]; then
  echo "==> 最新 zip"
  LATEST_ZIP="$(ls -t PadLink-*.zip 2>/dev/null | head -1 || true)"
  if [ -z "$LATEST_ZIP" ]; then
    bad "没有找到 PadLink-*.zip"
  else
    if unzip -t "$LATEST_ZIP" >/dev/null 2>&1; then
      ok "$LATEST_ZIP 压缩包完整"
    else
      bad "$LATEST_ZIP 压缩包损坏"
    fi
    echo "  SHA256 $(shasum -a 256 "$LATEST_ZIP" | awk '{print $1}')"
  fi
  echo "==> 最新 dmg"
  LATEST_DMG="$(ls -t PadLink-*.dmg 2>/dev/null | head -1 || true)"
  if [ -z "$LATEST_DMG" ]; then
    bad "没有找到 PadLink-*.dmg"
  elif hdiutil verify "$LATEST_DMG" >/dev/null 2>&1; then
    ok "$LATEST_DMG 镜像完整"
    echo "  SHA256 $(shasum -a 256 "$LATEST_DMG" | awk '{print $1}')"
  else
    bad "$LATEST_DMG 镜像损坏"
  fi
fi

echo
if [ "$FAIL" -ne 0 ]; then
  echo "检查未通过：先修上面的 FAIL 再打包。" >&2
  exit 1
fi
echo "检查通过：版本、对外文档、脚本语法、打包白名单一致。"
