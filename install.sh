#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
TARGET="/Applications/PadLink.app"
AGENT="com.wsj.padlink.agent"
PLIST="$HOME/Library/LaunchAgents/$AGENT.plist"
UID_NUM="$(id -u)"

# 给程序留个标记：它退出时会读这个文件，把退出原因记成「安装脚本覆盖更新」
# 用当前用户的私有临时目录，不再占用全局 /tmp 的固定文件名。
TMP_ROOT="${TMPDIR:-/tmp}"
FLAG="$TMP_ROOT/padlink-installing.flag"
FORCE_FLAG="$TMP_ROOT/padlink-force-quit.flag"
touch "$FLAG"

# 只认 /Applications 里的这个可执行文件；不要用宽泛的 pkill -f 误伤别的 PadLink。
padlink_running() {
  pgrep -f "$TARGET/Contents/MacOS/PadLink" >/dev/null 2>&1
}

# 顺序很关键：先让程序自己正常退出（这样它会清掉「正在运行」标记、写下退出原因），
# 再让 launchd 卸载任务。反过来的话 bootout 会直接 SIGTERM 杀掉进程，
# 退出回调来不及跑：日志里会误记成「系统注销/关机」，下次启动还会误报「上次是异常退出」。
FORCED=0

# 先确认要装的包里真有可执行文件，避免编译失败时把正在用的旧版删了（今天就这么断过一次）
if [ ! -x "$ROOT/PadLink.app/Contents/MacOS/PadLink" ]; then
  echo "==> 包里没有可执行文件（$ROOT/PadLink.app/Contents/MacOS/PadLink），先跑 build.sh 再装" >&2
  exit 1
fi

rm -f "$FORCE_FLAG"   # 清掉上次可能遗留的升级标记

if padlink_running; then
  echo "==> 请正在运行的 PadLink 自己退出"
  osascript -e 'tell application "PadLink" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 12); do
    padlink_running || break
    sleep 0.5
  done
  # 退出瞬间 launchd 可能已经把它拉起（实测相差 60 毫秒）：等一拍再确认，
  # 否则会在覆盖文件的同时启动，系统判签名失效直接 SIGKILL，留下一条假的“崩溃报告”
  sleep 1
fi

# 还活着，多半是 launchd 的 KeepAlive 又把它拉起来了：先停任务，别跟覆盖安装抢时间
if padlink_running; then
  if launchctl print "gui/$UID_NUM/$AGENT" >/dev/null 2>&1; then
    echo "==> 退出后又被 KeepAlive 拉起，先卸载 launchd 任务"
    launchctl bootout "gui/$UID_NUM/$AGENT" >/dev/null 2>&1 || true
  fi
  sleep 1
fi

# 仍然活着（不是 launchd 起的实例）：发 TERM，并等它真的消失再动文件
if padlink_running; then
  echo "==> 还没退出，改用强制结束"
  # 留个标记：下次启动认得出这是升级流程，不会误报「上次是异常退出」
  touch "$FORCE_FLAG"
  pkill -TERM -f "$TARGET/Contents/MacOS/PadLink" || true
  FORCED=1
  for _ in $(seq 1 10); do
    padlink_running || break
    sleep 0.5
  done
  # 还没走就硬杀：进程活着时覆盖二进制，系统会判签名失效当场 SIGKILL，
  # 退出清理（销毁虚拟屏、取消镜像）就全跳过，只能兜到这里
  if padlink_running; then
    echo "==> 仍在运行，强制杀死"
    pkill -9 -f "$TARGET/Contents/MacOS/PadLink" || true
    sleep 1
  fi
fi

# 只有「没优雅退出、被强杀」时才卸载任务（KeepAlive 会把它拉起来，不先卸掉会跟安装打架）。
# 优雅退出的话任务保持登记不变——每卸载再装一次，系统都会当成「新增后台项目」，
# 于是每次装完都弹一个「登录项 1 个通知」，BTM 里还会越积越多重复条目。
if [ "$FORCED" -eq 1 ] && launchctl print "gui/$UID_NUM/$AGENT" >/dev/null 2>&1; then
  echo "==> 卸载 launchd 任务"
  launchctl bootout "gui/$UID_NUM/$AGENT" >/dev/null 2>&1 || true
fi

echo "==> 安装到 $TARGET"
rm -rf "$TARGET"
ditto "$ROOT/PadLink.app" "$TARGET"
# 从浏览器下载的包会带隔离属性，留着就会在首次启动时被 Gatekeeper 拦成「无法打开」（1.8.41）
xattr -dr com.apple.quarantine "$TARGET" >/dev/null 2>&1 || true
# 覆盖完先让文件落盘、确认签名完好，再拉起：启动得太早会撞上“签名正在变”而被 SIGKILL
sync
if ! codesign --verify --strict "$TARGET" >/dev/null 2>&1; then
  echo "==> 新包签名校验未通过，按临时签名重签一次"
  codesign --force --deep --sign - --identifier com.wsj.padlink "$TARGET" >/dev/null 2>&1 || true
fi
sleep 0.6

# 开机自启从 1.8.38 起改用系统「登录项 → 打开时」（SMAppService.mainApp）。
# 安装脚本不再自己写 LaunchAgent：两套通道同时登记会互相拆台（1.8.41）。
# 这里只做清理：把旧版本留下的 plist 与看门狗删干净。
LEGACY_AGENT="$PLIST"
LEGACY_WATCHDOG="$HOME/Library/LaunchAgents/com.wsj.padlink.watchdog.plist"
for LEGACY in "$LEGACY_AGENT" "$LEGACY_WATCHDOG"; do
  [ -f "$LEGACY" ] || continue
  launchctl bootout "gui/$UID_NUM/$(basename "$LEGACY" .plist)" >/dev/null 2>&1 || true
  rm -f "$LEGACY"
  echo "==> 清掉旧版自启文件 $(basename "$LEGACY")"
done
rm -f "$HOME/Library/Application Support/PadLink/watchdog.sh"

echo "==> 启动"
# 登录项由 App 自己在启动时补登记（LoginItem.restoreIfWanted），这里只负责把 App 拉起来
open "$TARGET"

# 兜底：换过二进制后第一次启动偶尔会被 AMFI 判“签名正在变”当场杀掉（会留一份
# Code Signature Invalid 报告，看着像崩溃其实不是）。这里确认它真的活着，没活就再开一次。
sleep 6
if ! pgrep -x PadLink >/dev/null 2>&1; then
  echo "==> 首次启动没起来（签名校验瞬时失败），再启动一次"
  open "$TARGET"
  sleep 2
fi
if ! pgrep -x PadLink >/dev/null 2>&1; then
  echo "!! 仍未启动，请手动打开 /Applications/PadLink.app" >&2
fi

rm -f "$FLAG"

echo "完成。菜单栏应出现 PadLink 图标；首次使用请按 README 完成权限与显示器菜单设置。"
