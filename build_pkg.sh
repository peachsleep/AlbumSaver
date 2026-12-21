#!/bin/bash
# 打出可分发的 .pkg 安装包（含自定义安装界面）。
# 默认生成适合 GitHub 等渠道直接分发的版本（App ad-hoc 签名，未公证）：
# 用户首次安装需在 系统设置 → 隐私与安全性 里点“仍要打开”放行一次，详见 packaging/INSTALL.txt。
# 用法:
#   ./build_pkg.sh                      # GitHub 分发版（无需开发者账号）
#   APP_SIGN_IDENTITY="Developer ID Application: XXX (TEAMID)" \
#   INSTALLER_IDENTITY="Developer ID Installer: XXX (TEAMID)" \
#   NOTARY_PROFILE="albumsaver-notary" \
#   ./build_pkg.sh                      # 有开发者账号时的签名 + 公证版本
# 可选环境变量: SKIP_BUILD=1（复用已有 build/AlbumSaver.app）、VERSION=1.0.0
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${VERSION:-1.0.0}"
APP_SIGN_IDENTITY="${APP_SIGN_IDENTITY:-}"
INSTALLER_IDENTITY="${INSTALLER_IDENTITY:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

if [ "${SKIP_BUILD:-0}" != "1" ]; then
  ./build_app.sh
fi
APP="build/AlbumSaver.app"
[ -d "$APP" ] || { echo "找不到 $APP，请先执行 ./build_app.sh"; exit 1; }

# 1) 用 Developer ID Application 签 App 及内置 helper bundle（Hardened Runtime）
if [ -n "$APP_SIGN_IDENTITY" ]; then
  echo "==> 签名 App: $APP_SIGN_IDENTITY"
  codesign --force --timestamp --options runtime \
    --entitlements packaging/AlbumSaver.entitlements \
    --sign "$APP_SIGN_IDENTITY" "$APP/Contents/Resources/libMRRead.bundle"
  codesign --force --timestamp --options runtime \
    --entitlements packaging/AlbumSaver.entitlements \
    --sign "$APP_SIGN_IDENTITY" "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"
else
  echo "==> GitHub 分发模式：App 使用 ad-hoc 签名（未公证，用户首次安装需按《安装说明》放行一次）"
fi

# 2) 生成组件包（payload: /Applications/AlbumSaver.app）+ 预安装脚本
STAGE=build/pkg-stage
rm -rf "$STAGE" build/pkg dist
mkdir -p "$STAGE/Applications" build/pkg dist
ditto "$APP" "$STAGE/Applications/AlbumSaver.app"
pkgbuild --root "$STAGE" --scripts packaging/scripts \
  --identifier local.albumsaver.pkg --version "$VERSION" \
  --install-location / --ownership recommended build/pkg/AlbumSaver.pkg

# 3) 组装带自定义界面（背景图 / 欢迎页 / 完成页 / 系统版本检查）的安装包
OUT="dist/AlbumSaver-${VERSION}.pkg"
productbuild --distribution packaging/Distribution.xml \
  --resources packaging/resources \
  --package-path build/pkg "$OUT"

# 4) 用 Developer ID Installer 签安装包
if [ -n "$INSTALLER_IDENTITY" ]; then
  echo "==> 签名 pkg: $INSTALLER_IDENTITY"
  productsign --sign "$INSTALLER_IDENTITY" --timestamp "$OUT" "dist/.AlbumSaver-${VERSION}-signed.pkg"
  mv "dist/.AlbumSaver-${VERSION}-signed.pkg" "$OUT"
else
  echo "==> GitHub 分发模式：pkg 未签名（安装脚本会自动清理 App 的隔离属性）"
fi

# 5) 公证并 staple（这样别人双击即可安装，无需手动绕过 Gatekeeper）
if [ -n "$NOTARY_PROFILE" ] && [ -n "$APP_SIGN_IDENTITY" ] && [ -n "$INSTALLER_IDENTITY" ]; then
  echo "==> 公证（可能需要几分钟）..."
  xcrun notarytool submit "$OUT" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$OUT"
  xcrun stapler validate "$OUT"
else
  echo "==> 未设置开发者签名，跳过公证（GitHub 分发模式正常）"
fi

# 6) 附带安装说明并打一个方便 GitHub Release 上传的 zip
cp packaging/INSTALL.txt "dist/安装说明.txt"
ZIP="dist/AlbumSaver-${VERSION}.zip"
rm -f "$ZIP"
python3 - "$ZIP" "$OUT" "dist/安装说明.txt" <<'PY'
import os, sys, zipfile
out = sys.argv[1]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for p in sys.argv[2:]:
        z.write(p, os.path.basename(p))
PY

echo "==> 完成: ${OUT}"
echo "==> 发布压缩包: ${ZIP}（内含安装包与《安装说明》）"
pkgutil --check-signature "$OUT" || true
