#!/usr/bin/env python3
"""扁平色块猫主题资产生成（橘色猫+黑描边+耳机+音符，替代原淡黄音符主题）。
生成：AppIcon.icns（圆角 squircle 背景）+ dmg-background.png/@2x + background.png/@2x（浅色与深色）。
用法：python3 packaging/make_cat_assets.py
"""
import os, subprocess, shutil
from PIL import Image, ImageDraw, ImageChops, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))
RES = os.path.join(HERE, "resources")
CAT_SRC = os.path.join(HERE, "cat-assets", "cat_flat.png")

# 配色（避开黄色，冷灰蓝基调）
ICON_BG = (214, 222, 232)      # 图标底：柔和灰蓝，略深于纯白，让圆角清晰可见
BG_LIGHT = (238, 242, 247)     # 极浅灰蓝（DMG / 安装器浅色背景）
BG_DARK = (34, 38, 45)         # 深灰蓝（深色模式安装器背景）
INK = (52, 58, 68)             # 深灰黑（箭头/文字）

FONT_CANDIDATES = [
    "/System/Library/Fonts/Hiragino Sans GB.ttc",
    "/System/Library/Fonts/STHeiti Medium.ttc",
    "/System/Library/Fonts/PingFang.ttc",
]

def load_font(size):
    for p in FONT_CANDIDATES:
        if os.path.exists(p):
            try:
                return ImageFont.truetype(p, size)
            except Exception:
                continue
    return ImageFont.load_default()

def load_cat_alpha():
    """纯白背景扁平猫 -> 透明底。用与纯白的差异(ImageChops.difference 转灰度)作 alpha：
    白色/近白 -> 透明，彩色色块与黑描边 -> 不透明，中间平滑过渡保留抗锯齿；最后裁剪透明边。"""
    src = Image.open(CAT_SRC).convert("RGBA")
    rgb = src.convert("RGB")
    white = Image.new("RGB", rgb.size, (255, 255, 255))
    diff = ImageChops.difference(rgb, white).convert("L")  # 0=白，越大越"非白"
    alpha = diff.point(lambda p: 0 if p < 18 else (255 if p > 90 else int(255 * (p - 18) / 72)))
    src.putalpha(alpha)
    bbox = src.getbbox()
    if bbox:
        src = src.crop(bbox)
    return src

def fit_cat(cat, box_w, box_h):
    """保持宽高比，把猫缩放到正好 fit 在给定盒内。"""
    r = cat.width / max(1, cat.height)
    if r > box_w / box_h:
        w = box_w
        h = int(w / r)
    else:
        h = box_h
        w = int(h * r)
    return cat.resize((w, h), Image.LANCZOS)

def make_icon():
    N = 1024
    W = N * 4  # 4x 超采样抗锯齿
    bg = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    d = ImageDraw.Draw(bg)
    # 圆角(squircle)背景，圆角外保持透明，模拟 macOS 图标圆角
    radius = int(W * 0.21)
    d.rounded_rectangle([0, 0, W - 1, W - 1], radius=radius, fill=ICON_BG + (255,))
    cat = load_cat_alpha()
    box = int(W * 0.62)  # 猫占图标约 62%，四周留白
    cat_s = fit_cat(cat, box, box)
    bg.alpha_composite(cat_s, ((W - cat_s.width) // 2, (W - cat_s.height) // 2))
    icon = bg.resize((N, N), Image.LANCZOS)

    iconset = os.path.join(HERE, "AppIcon.iconset")
    if os.path.exists(iconset):
        shutil.rmtree(iconset)
    os.makedirs(iconset)
    specs = [
        ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
    ]
    for name, px in specs:
        icon.resize((px, px), Image.LANCZOS).save(os.path.join(iconset, name))
    icns = os.path.join(HERE, "AppIcon.icns")
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", icns], check=True)
    shutil.rmtree(iconset)
    print("icon ->", icns)

def _dmg_background_impl(scale):
    """按 scale 倍率绘制 DMG 背景，返回 Image（RGBA）。逻辑尺寸 600x400。"""
    W, H = 600 * scale, 400 * scale
    S = scale
    bg = Image.new("RGBA", (W, H), BG_LIGHT + (255,))
    cat = load_cat_alpha()
    cat_s = fit_cat(cat, int(180 * S), int(120 * S))
    bg.alpha_composite(cat_s, ((W - cat_s.width) // 2, int(34 * S)))

    d = ImageDraw.Draw(bg)
    ink = INK + (255,)
    ax0, ax1, ay = 236 * S, 362 * S, 190 * S
    d.line([(ax0, ay), (ax1, ay)], fill=ink, width=5 * S)
    d.ellipse((ax0 - 6 * S, ay - 6 * S, ax0 + 6 * S, ay + 6 * S), fill=ink)
    d.polygon([(ax1 + 20 * S, ay), (ax1 - 4 * S, ay - 15 * S), (ax1 - 4 * S, ay + 15 * S)], fill=ink)

    font = load_font(16 * S)
    text = "把 AlbumSaver 拖到 Applications 文件夹里安装"
    bbox = font.getbbox(text)
    tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
    d.text(((W - tw) / 2 - bbox[0], 306 * S - bbox[1]), text, font=font, fill=ink)
    return bg

def make_dmg_background():
    for name, scale in [("dmg-background.png", 1), ("dmg-background@2x.png", 2)]:
        _dmg_background_impl(scale).convert("RGB").save(os.path.join(RES, name), "PNG")
        print("dmg bg ->", name)

def _installer_bg_impl(dark):
    """安装器背景 620x420（浅色/深色）。猫放右下，避开中央文字。"""
    S = 4
    W, H = 620 * S, 420 * S
    bg_color = BG_DARK if dark else BG_LIGHT
    bg = Image.new("RGBA", (W, H), bg_color + (255,))
    cat = load_cat_alpha()
    cat_s = fit_cat(cat, int(150 * S), int(150 * S))
    bg.alpha_composite(cat_s, (W - cat_s.width - int(28 * S), H - cat_s.height - int(24 * S)))
    return bg

def make_installer_background():
    for dark, suffix in [(False, ""), (True, "-darkAqua")]:
        _installer_bg_impl(dark).resize((620, 420), Image.LANCZOS).convert("RGB").save(
            os.path.join(RES, f"background{suffix}.png"), "PNG")
        _installer_bg_impl(dark).resize((1240, 840), Image.LANCZOS).convert("RGB").save(
            os.path.join(RES, f"background{suffix}@2x.png"), "PNG")
        print("installer bg ->", f"background{suffix}.png / @2x")

if __name__ == "__main__":
    make_icon()
    make_dmg_background()
    make_installer_background()
    print("cat assets generated")
