#!/bin/bash
# 本地自检：产物、README 截图、关键约束。
# CI 和本地跑的是同一个脚本，避免两处逻辑漂移。
#
#   make check        # 构建 + 自检
#   bash tools/check.sh   # 只自检，不构建
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

fail=0
step() { printf '\n== %s ==\n' "$1"; }
ok()   { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=1; }

step "构建产物"
if [ -x build/MiBuds.app/Contents/MacOS/MiBuds ]; then
  ok "build/MiBuds.app/Contents/MacOS/MiBuds"
else
  bad "没有产物，先 make build"
fi

step "README 引用的截图"
while read -r f; do
  if [ -f "$f" ]; then ok "$f"; else bad "缺图 $f（跑一次 make shot）"; fi
done < <(grep -o 'docs/images/[a-z0-9-]*\.png' README.md | sort -u)

step "应用图标"
# 图标既要打进 bundle，也要被 Info.plist 指到，缺任一项 Finder 只会显示通用图标
if [ -f Resources/AppIcon-1024.png ]; then
  ok "Resources/AppIcon-1024.png（README 引用）"
else
  bad "缺图标母版，跑一次 make icon"
fi
if [ -f build/MiBuds.app/Contents/Resources/AppIcon.icns ]; then
  ok "AppIcon.icns 已打包"
else
  bad "bundle 内缺少 AppIcon.icns"
fi
icon_key=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' \
             build/MiBuds.app/Contents/Info.plist 2>/dev/null)
if [ "$icon_key" = "AppIcon" ]; then
  ok "CFBundleIconFile = AppIcon"
else
  bad "CFBundleIconFile 不是 AppIcon（实际：${icon_key:-空}）"
fi

step "关键约束（见 AGENTS.md）"
# C1 控制通道不得固定 28，必须走 ControlChannelQuery
if grep -Rn "withChannelID: *28" Sources/ 2>/dev/null; then
  bad "C1 疑似把控制通道固定为 28"
else
  ok "C1 控制通道未写死"
fi

# C3 未连接时不保留菜单栏槽位：不用 isVisible 淡化、不用 length = 0 折叠，而是移除项目
if grep -Rn "\.isVisible *=" Sources/ | grep -i statusitem | grep -Ev '^([^:]+:)?[0-9]+:[[:space:]]*//'; then
  bad "C3 菜单栏项目不应使用 isVisible"
else
  ok "C3 未使用 isVisible"
fi
if grep -Rn "\.length *= *0" Sources/ | grep -Ev '^([^:]+:)?[0-9]+:[[:space:]]*//' | grep -q .; then
  bad "C3 仍用 length = 0 折叠（会留下可点击的空白槽位）"
else
  ok "C3 未用 length = 0 折叠"
fi
if grep -q "removeStatusItem" Sources/AppDelegate.swift; then
  ok "C3 未连接时移除菜单栏项目"
else
  bad "C3 未找到 removeStatusItem"
fi

# C2 电量须在子进程读取
if grep -q "mibudsBatteryFromChild" Sources/BudsLink.swift; then
  ok "C2 降级态电量走子进程"
else
  bad "C2 未找到 --battery-json 子进程读数"
fi

# C7 刷新为一次性事务
if grep -q "armRefresh" Sources/BudsLink.swift; then
  ok "C7 刷新有完成信号"
else
  bad "C7 未找到 armRefresh"
fi

# C11 连接发现由系统连接事件驱动（轮询仅作兜底）
if grep -q "registerConnectEvent" Sources/BudsLink.swift; then
  ok "C11 已注册蓝牙连接事件"
else
  bad "C11 未找到 registerConnectEvent"
fi

# C8 断连由系统断连事件驱动（轮询仅作兜底）
if grep -q "registerDisconnectEvent" Sources/BudsLink.swift; then
  ok "C8 已登记设备断连事件"
else
  bad "C8 未找到 registerDisconnectEvent"
fi

printf '\n'
if [ $fail -eq 0 ]; then echo "全部通过"; exit 0; else echo "有检查未通过"; exit 1; fi
