#!/bin/bash
set -euo pipefail

# 只负责“收集并压缩”，不负责编译和安装。
# 每次新建唯一临时目录、写新版本名，不删旧目录、不覆盖旧 zip；
# 这样打包阶段不会触发“删除/覆盖”确认。
ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/PadLink.app"
VERSION="$(grep -o 'let kAppVersion = "[^"]*"' "$ROOT/src/main.swift" | head -1 | sed -E 's/.*"(.*)"/\1/')"
BUILD_NUM="$(grep -o 'let kAppBuild = "[^"]*"' "$ROOT/src/main.swift" | head -1 | sed -E 's/.*"(.*)"/\1/')"

# 只打对外文档，不把内部笔记、测试报告和历史 md 一起塞进包里。
DOCS=(
  README.md
  CHANGELOG.md
  使用说明.md
  LICENSE
  PRIVACY.md
  CONTRIBUTING.md
  docs/CLA.md
  docs/install-gatekeeper.png
)

if [ ! -x "$APP/Contents/MacOS/PadLink" ]; then
  echo "!! 找不到可执行文件：$APP/Contents/MacOS/PadLink；先跑 ./build.sh" >&2
  exit 1
fi
if [ -z "$VERSION" ] || [ -z "$BUILD_NUM" ]; then
  echo "!! 读不到版本号：src/main.swift 里要有 kAppVersion 和 kAppBuild" >&2
  exit 1
fi
if ! codesign --verify --strict "$APP" >/dev/null 2>&1; then
  echo "!! PadLink.app 签名校验未通过，拒绝打包；先修签名，不要发坏包" >&2
  exit 1
fi

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/padlink-package-${VERSION}-b${BUILD_NUM}.XXXXXX")"
DEST="$STAGE/PadLink-$VERSION"
mkdir -p "$DEST/文档"

cp -R "$APP" "$DEST/PadLink.app"
cp -R "$ROOT/src" "$DEST/src"
cp -R "$ROOT/scripts" "$DEST/scripts"
cp "$ROOT/build.sh" "$ROOT/install.sh" "$ROOT/package.sh" "$ROOT/Makefile" "$DEST/"
for doc in "${DOCS[@]}"; do
  if [ ! -f "$ROOT/$doc" ]; then
    echo "!! 缺少文档：$doc" >&2
    exit 1
  fi
  if [ "${doc##*.}" = "png" ]; then
    mkdir -p "$DEST/文档/docs"
    cp "$ROOT/$doc" "$DEST/文档/docs/"
  else
    cp "$ROOT/$doc" "$DEST/文档/"
  fi
done

OUT="$ROOT/PadLink-${VERSION}-b${BUILD_NUM}.zip"
if [ -e "$OUT" ]; then
  OUT="$ROOT/PadLink-${VERSION}-b${BUILD_NUM}-$(date +%Y%m%d-%H%M%S).zip"
fi

cd "$STAGE"
zip -r -X "$OUT" "PadLink-$VERSION" >/dev/null
cd "$ROOT"

echo "==> 完成：$OUT"
echo "==> 临时目录保留：$STAGE"
ls -lh "$OUT"
shasum -a 256 "$OUT"

# ---- dmg：双击打开、拖进 Applications 即可安装（1.8.47 起带窗口内引导） ----
# 背景与 Finder 图标位置都随包生成：背景用固定底图 + 当前版本徽章，布局用预置 .DS_Store。
# 不再放 安装说明.txt；用户装完打开 PadLink，App 会提示退出安装包并移到废纸篓。
# 实测 macOS 不会在拖入或推出时自己弹「移到废纸篓」确认，所以清包交给 App 首次启动提示（1.8.48）。
DMG_STAGE="$STAGE/dmg"
mkdir -p "$DMG_STAGE/.background"
cp -R "$APP" "$DMG_STAGE/PadLink.app"
ln -s /Applications "$DMG_STAGE/Applications"

for f in "$ROOT/assets/dmg-background.png" "$ROOT/assets/dmg-ds-store"; do
  if [ ! -f "$f" ]; then
    echo "!! 缺少 DMG 版式文件：$f" >&2
    exit 1
  fi
done
BG_TOOL="$STAGE/make-dmg-background"
if ! xcrun swiftc -O "$ROOT/scripts/make-dmg-background.swift" -o "$BG_TOOL"; then
  echo "!! 生成 DMG 背景失败：swiftc 编译 scripts/make-dmg-background.swift 不通过" >&2
  exit 1
fi
"$BG_TOOL" "$ROOT/assets/dmg-background.png" "$VERSION" "$DMG_STAGE/.background/background.png"
cp "$ROOT/assets/dmg-ds-store" "$DMG_STAGE/.DS_Store"

DMG_OUT="$ROOT/PadLink-${VERSION}-b${BUILD_NUM}.dmg"
if [ -e "$DMG_OUT" ]; then
  DMG_OUT="$ROOT/PadLink-${VERSION}-b${BUILD_NUM}-$(date +%Y%m%d-%H%M%S).dmg"
fi
echo "==> 生成 dmg"
# 固定卷名 PadLink：预置 .DS_Store 里的背景别名才能跨版本复用；版本号在右上角徽章和文件名里。
hdiutil create -quiet -volname "PadLink" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_OUT"
ls -lh "$DMG_OUT"
shasum -a 256 "$DMG_OUT"
