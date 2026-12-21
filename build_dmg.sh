#!/bin/bash
# 打出适合 GitHub 等渠道直接分发的 .dmg（拖拽安装，无需安装器）。
# 内容：AlbumSaver.app + Applications 快捷方式 + 定制窗口背景（淡黄音符主题）。
# 用户打开 dmg 后把 App 拖进 Applications 即可；删除时直接拖进废纸篓。
# 用法: ./build_dmg.sh           # 重新构建 App 并打 dmg
#       SKIP_BUILD=1 ./build_dmg.sh  # 复用已有 build/AlbumSaver.app
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${VERSION:-1.0.0}"

if [ "${SKIP_BUILD:-0}" != "1" ]; then
  ./build_app.sh
fi
APP="build/AlbumSaver.app"
[ -d "$APP" ] || { echo "找不到 $APP，请先执行 ./build_app.sh"; exit 1; }
[ -f packaging/resources/dmg-background.png ] || python3 packaging/make_assets.py

mkdir -p dist
OUT="dist/AlbumSaver-${VERSION}.dmg"
rm -f "$OUT"

python3 - "$VERSION" "$APP" "$OUT" <<'PY'
import os, sys, dmgbuild

version, app, out = sys.argv[1:4]
root = os.getcwd()
settings = {
    "files": [app],
    "symlinks": {"Applications": "/Applications"},
    "icon_locations": {
        "AlbumSaver.app": (150, 190),
        "Applications": (450, 190),
    },
    "background": os.path.join(root, "packaging/resources/dmg-background.png"),
    "window_rect": ((260, 180), (600, 400)),
    "default_view": "icon-view",
    "icon_size": 96,
    "text_size": 14,
    "label_pos": "bottom",
    "show_status_bar": False,
    "show_toolbar": False,
    "show_pathbar": False,
    "show_sidebar": False,
    "show_icon_preview": False,
    "show_item_info": False,
    "icon": os.path.join(root, "packaging/AppIcon.icns"),
    "hide_extensions": ["AlbumSaver.app"],
    "format": "UDZO",
    "filesystem": "HFS+",
}
dmgbuild.build_dmg(out, "AlbumSaver", settings=settings)
print("dmg written:", out)
PY

# 附带安装说明，并打一个方便 GitHub Release 上传的 zip（内含 dmg 与说明）
cp packaging/INSTALL.txt "dist/安装说明.txt"
ZIP="dist/AlbumSaver-${VERSION}-mac.zip"
rm -f "$ZIP"
python3 - "$ZIP" "$OUT" "dist/安装说明.txt" <<'PY'
import os, sys, zipfile
out = sys.argv[1]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for p in sys.argv[2:]:
        z.write(p, os.path.basename(p))
PY

echo "==> 完成: ${OUT}"
echo "==> 发布压缩包: ${ZIP}（内含 dmg 与《安装说明》）"
hdiutil imageinfo "$OUT" | grep -E "Format|Checksum Type" | head -4 || true
