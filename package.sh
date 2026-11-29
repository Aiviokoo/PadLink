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
