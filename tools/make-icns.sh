#!/bin/zsh
# MiBuds — 由 1024 母版生成 AppIcon.icns
#
#   tools/make-icns.sh
#
# 母版来自 `swift tools/make-icon.swift`，此处只负责按 Apple 要求的
# 十个尺寸缩放并打包。产物 Resources/AppIcon.icns 入库，
# 因此日常构建不需要重新生成图标。
set -euo pipefail
cd "$(dirname "$0")/.."

SRC="Resources/AppIcon-1024.png"
OUT="Resources/AppIcon.icns"
SET="build/AppIcon.iconset"

if [[ ! -f "$SRC" ]]; then
  echo "缺少母版 $SRC，先运行：swift tools/make-icon.swift Resources" >&2
  exit 1
fi

rm -rf "$SET"
mkdir -p "$SET"

for spec in "16 icon_16x16" "32 icon_16x16@2x" "32 icon_32x32" "64 icon_32x32@2x" \
            "128 icon_128x128" "256 icon_128x128@2x" "256 icon_256x256" \
            "512 icon_256x256@2x" "512 icon_512x512" "1024 icon_512x512@2x"; do
  size="${spec%% *}"
  name="${spec##* }"
  sips -z "$size" "$size" "$SRC" --out "$SET/$name.png" >/dev/null
done

iconutil -c icns "$SET" -o "$OUT"
rm -rf "$SET"

echo "已生成 $OUT（$(du -h "$OUT" | cut -f1)）"
