#!/usr/bin/env python3
"""生成安装器背景图与 App 图标（可重复运行，输出到 packaging/ 与 packaging/resources/）"""
import math, os, shutil, subprocess
from PIL import Image, ImageDraw, ImageFilter, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))
RES = os.path.join(HERE, "resources")
os.makedirs(RES, exist_ok=True)

NOTE_FONT = "/System/Library/Fonts/Apple Symbols.ttf"

def vgrad(size, c1, c2):
    w, h = size
    base = Image.new("RGB", (1, h))
    px = base.load()
    for y in range(h):
        t = y / max(1, h - 1)
        px[0, y] = tuple(int(round(c1[i] + (c2[i] - c1[i]) * t)) for i in range(3))
    return base.resize((w, h))

def dgrad(size, c1, c2):
    w, h = size
    base = Image.new("RGB", (w, h))
    px = base.load()
    for y in range(h):
        for x in range(0, w):
            pass
    # 逐行插值再与水平方向混合
    for y in range(h):
        ty = y / max(1, h - 1)
        for x in range(w):
            tx = x / max(1, w - 1)
            t = (tx + ty) / 2
            px[x, y] = tuple(int(round(c1[i] + (c2[i] - c1[i]) * t)) for i in range(3))
    return base

def gradient_diag(size, c1, c2):
    # 快速对角渐变：生成小图再放大
    n = 256
    sm = Image.new("RGB", (n, n))
    px = sm.load()
    for y in range(n):
        for x in range(n):
            t = (x + y) / (2 * (n - 1))
            px[x, y] = tuple(int(round(c1[i] + (c2[i] - c1[i]) * t)) for i in range(3))
    return sm.resize(size, Image.BICUBIC)

def soft_layer(size, blobs, blur):
    layer = Image.new("RGBA", size, (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    for (cx, cy, r, color) in blobs:
        d.ellipse((cx - r, cy - r, cx + r, cy + r), fill=color)
    return layer.filter(ImageFilter.GaussianBlur(blur))

def paste_glyph(canvas, ch, cx, cy, size, angle, color, alpha=255):
    font = ImageFont.truetype(NOTE_FONT, int(size))
    bbox = font.getbbox(ch)
    gw, gh = bbox[2] - bbox[0], bbox[3] - bbox[1]
    pad = int(size * 0.35)
    glyph = Image.new("RGBA", (gw + pad * 2, gh + pad * 2), (0, 0, 0, 0))
    gd = ImageDraw.Draw(glyph)
    gd.text((pad - bbox[0], pad - bbox[1]), ch, font=font, fill=color + (alpha,))
    if angle:
        glyph = glyph.rotate(angle, resample=Image.BICUBIC, expand=True)
    # 居中贴到画布
    px = int(round(cx - glyph.width / 2))
    py = int(round(cy - glyph.height / 2))
    canvas.alpha_composite(glyph, (px, py))

def make_background(variant="light"):
    """设计稿坐标系 620x420，先按 4x 绘制再缩到目标尺寸，保证边缘平滑。
    light: 淡黄底 + 琥珀音符；dark: 暖棕底（供系统深色模式安装器使用，白字可读）。"""
    S = 4
    W, H = 620 * S, 420 * S
    if variant == "light":
        c_grad = ((255, 250, 226), (255, 236, 178))
        blobs = [
            (540 * S, 64 * S, 185 * S, (255, 214, 120, 115)),
            (70 * S, 400 * S, 170 * S, (255, 226, 158, 105)),
            (315 * S, 440 * S, 150 * S, (255, 244, 205, 95)),
            (610 * S, 390 * S, 120 * S, (250, 204, 102, 85)),
        ]
        disc_fill = (255, 252, 238, 140)
        rings = (214, 154, 44)
        hole = (212, 142, 28, 185)
        notes = [
            ("♫", 495, 100, 104, -7, (176, 106, 16), 220),
            ("♪", 578, 236, 62, 8, (214, 146, 36), 200),
            ("♬", 444, 336, 58, -5, (226, 160, 52), 215),
            ("♩", 84, 342, 60, 10, (206, 138, 32), 185),
            ("♪", 58, 74, 36, -12, (236, 178, 78), 215),
            ("♫", 198, 60, 30, 6, (238, 186, 94), 225),
            ("♪", 392, 388, 26, 12, (240, 192, 108), 230),
            ("♩", 156, 394, 24, -8, (233, 176, 78), 205),
            ("♪", 606, 356, 30, 10, (226, 164, 62), 200),
        ]
        dots = [
            (420, 52, 4, (226, 164, 62, 190)),
            (600, 128, 3, (244, 196, 108, 210)),
            (48, 250, 3, (226, 164, 62, 160)),
            (360, 322, 3, (255, 255, 255, 230)),
            (520, 382, 4, (226, 164, 62, 160)),
        ]
        suffix = ""
    else:
        c_grad = ((58, 44, 26), (30, 22, 14))
        blobs = [
            (540 * S, 64 * S, 185 * S, (196, 132, 36, 120)),
            (70 * S, 400 * S, 170 * S, (150, 96, 24, 110)),
            (315 * S, 440 * S, 150 * S, (96, 68, 32, 100)),
            (610 * S, 390 * S, 120 * S, (170, 112, 32, 90)),
        ]
        disc_fill = (255, 232, 180, 26)
        rings = (236, 180, 84)
        hole = (236, 180, 84, 190)
        notes = [
            ("♫", 495, 100, 104, -7, (255, 214, 128), 220),
            ("♪", 578, 236, 62, 8, (245, 198, 108), 205),
            ("♬", 444, 336, 58, -5, (238, 188, 96), 210),
            ("♩", 84, 342, 60, 10, (226, 174, 86), 190),
            ("♪", 58, 74, 36, -12, (206, 158, 78), 200),
            ("♫", 198, 60, 30, 6, (190, 146, 72), 200),
            ("♪", 392, 388, 26, 12, (168, 128, 62), 190),
            ("♩", 156, 394, 24, -8, (182, 140, 68), 190),
            ("♪", 606, 356, 30, 10, (200, 152, 74), 195),
        ]
        dots = [
            (420, 52, 4, (244, 196, 108, 190)),
            (600, 128, 3, (244, 196, 108, 190)),
            (48, 250, 3, (230, 180, 96, 150)),
            (360, 322, 3, (255, 255, 255, 120)),
            (520, 382, 4, (230, 180, 96, 150)),
        ]
        suffix = "-darkAqua"

    bg = gradient_diag((W, H), c_grad[0], c_grad[1]).convert("RGBA")

    # 柔和色块
    bg.alpha_composite(soft_layer((W, H), blobs, blur=64 * S))

    # 右侧淡淡的唱片圆环
    layer = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    cx, cy = 516 * S, 208 * S
    d.ellipse((cx - 138 * S, cy - 138 * S, cx + 138 * S, cy + 138 * S), fill=disc_fill)
    for r, a in [(138, 95), (112, 62), (86, 52), (60, 42)]:
        d.ellipse((cx - r * S, cy - r * S, cx + r * S, cy + r * S), outline=rings + (a,), width=max(2, int(1.4 * S)))
    d.ellipse((cx - 15 * S, cy - 15 * S, cx + 15 * S, cy + 15 * S), fill=hole)
    d.ellipse((cx - 4 * S, cy - 4 * S, cx + 4 * S, cy + 4 * S), fill=(255, 255, 255, 230))
    bg.alpha_composite(layer)

    # 音符：右侧与角落点缀，中间偏左留给安装器文字
    art = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    for ch, x, y, sz, ang, col, a in notes:
        paste_glyph(art, ch, x * S, y * S, sz * S, ang, col, a)
    bg.alpha_composite(art)

    # 细小的装饰圆点
    dots_layer = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    dd = ImageDraw.Draw(dots_layer)
    for (x, y, r, col) in dots:
        dd.ellipse(((x - r) * S, (y - r) * S, (x + r) * S, (y + r) * S), fill=col)
    bg.alpha_composite(dots_layer)

    out2x = bg.resize((1240, 840), Image.LANCZOS).convert("RGB")
    out2x.save(os.path.join(RES, f"background{suffix}@2x.png"), "PNG")
    out1x = bg.resize((620, 420), Image.LANCZOS).convert("RGB")
    out1x.save(os.path.join(RES, f"background{suffix}.png"), "PNG")

def rounded_mask(size, box, radius, ss=4):
    m = Image.new("L", (size[0] * ss, size[1] * ss), 0)
    d = ImageDraw.Draw(m)
    d.rounded_rectangle([box[0] * ss, box[1] * ss, box[2] * ss, box[3] * ss], radius=radius * ss, fill=255)
    return m.resize(size, Image.LANCZOS)

def sparkle(canvas, cx, cy, r, color, alpha=255):
    """四角星闪光"""
    layer = Image.new("RGBA", canvas.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    pts = []
    for i in range(8):
        ang = math.pi / 4 * i - math.pi / 2
        rad = r if i % 2 == 0 else r * 0.27
        pts.append((cx + math.cos(ang) * rad, cy + math.sin(ang) * rad))
    d.polygon(pts, fill=color + (alpha,))
    canvas.alpha_composite(layer)

def make_icon():
    N = 1024
    SS = 2
    W = N * SS
    # 圆角矩形背景（macOS 风格留边）
    inset = 64 * SS
    radius = 228 * SS
    box = (inset, inset, W - inset, W - inset)
    mask = Image.new("L", (W, W), 0)
    md = ImageDraw.Draw(mask)
    md.rounded_rectangle(box, radius=radius, fill=255)

    # 淡黄渐变底：奶油黄 -> 暖蜂蜜黄
    grad = gradient_diag((W, W), (255, 247, 205), (255, 214, 116)).convert("RGBA")
    # 右上柔光 & 左下暖光
    grad.alpha_composite(soft_layer((W, W), [
        (W * 0.74, W * 0.22, W * 0.36, (255, 255, 255, 95)),
        (W * 0.16, W * 0.86, W * 0.34, (255, 190, 104, 70)),
    ], blur=70 * SS))

    # 中央大音符（暖琥珀色 + 柔和底影）
    art = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    paste_glyph(art, "♫", W * 0.49, W * 0.51, 470 * SS, -6, (150, 86, 6), 95)
    shadow = art.filter(ImageFilter.GaussianBlur(18 * SS))
    clipped = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    clipped.paste(shadow, (0, 12 * SS), shadow)
    grad.alpha_composite(clipped)

    art2 = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    paste_glyph(art2, "♫", W * 0.49, W * 0.495, 470 * SS, -6, (170, 100, 12), 250)
    grad.alpha_composite(art2)

    # 周边小音符点缀
    art3 = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    paste_glyph(art3, "♬", W * 0.75, W * 0.245, 150 * SS, 10, (224, 150, 34), 230)
    paste_glyph(art3, "♪", W * 0.755, W * 0.73, 165 * SS, 12, (198, 120, 18), 235)
    paste_glyph(art3, "♩", W * 0.255, W * 0.735, 120 * SS, -10, (232, 166, 54), 225)
    grad.alpha_composite(art3)

    # 闪光小星星，让画面更灵动
    sparkle(grad, W * 0.28, W * 0.255, 46 * SS, (255, 255, 255), 235)
    sparkle(grad, W * 0.70, W * 0.50, 28 * SS, (255, 252, 235), 220)
    sparkle(grad, W * 0.22, W * 0.52, 20 * SS, (255, 255, 255), 190)

    # 顶部高光边
    rim = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    rd = ImageDraw.Draw(rim)
    rd.rounded_rectangle((box[0] + 4 * SS, box[1] + 4 * SS, box[2] - 4 * SS, box[3] - 4 * SS),
                         radius=radius - 4 * SS, outline=(255, 255, 255, 150), width=5 * SS)
    grad.alpha_composite(rim)

    icon = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    icon.paste(grad, (0, 0), mask)

    # 阴影（置于透明底上）
    shadow_mask = Image.new("L", (W, W), 0)
    smd = ImageDraw.Draw(shadow_mask)
    smd.rounded_rectangle((box[0], box[1] + 14 * SS, box[2], box[3] + 14 * SS), radius=radius, fill=105)
    sh = Image.new("RGBA", (W, W), (96, 66, 18, 0))
    sh.putalpha(shadow_mask.filter(ImageFilter.GaussianBlur(18 * SS)))
    final = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    final.alpha_composite(sh)
    final.alpha_composite(icon)
    icon1024 = final.resize((1024, 1024), Image.LANCZOS)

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
        icon1024.resize((px, px), Image.LANCZOS).save(os.path.join(iconset, name))
    icns = os.path.join(HERE, "AppIcon.icns")
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", icns], check=True)
    shutil.rmtree(iconset)

def make_dmg_background():
    """DMG 窗口背景：淡黄底 + 左右留出图标位置 + 中间箭头 + 底部提示文字"""
    S = 4
    W, H = 600 * S, 400 * S
    bg = gradient_diag((W, H), (255, 250, 226), (255, 236, 178)).convert("RGBA")
    bg.alpha_composite(soft_layer((W, H), [
        (520 * S, 50 * S, 160 * S, (255, 214, 120, 105)),
        (60 * S, 360 * S, 150 * S, (255, 226, 158, 105)),
        (300 * S, 400 * S, 160 * S, (255, 244, 205, 95)),
        (590 * S, 360 * S, 110 * S, (250, 204, 102, 85)),
    ], blur=60 * S))

    # 角落音符点缀（中间留给图标和箭头）
    art = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    for ch, x, y, sz, ang, col, a in [
        ("♫", 48, 56, 48, -8, (214, 148, 40), 205),
        ("♪", 555, 60, 34, 10, (228, 168, 62), 200),
        ("♬", 554, 338, 42, -4, (220, 156, 48), 195),
        ("♪", 58, 340, 36, 8, (236, 180, 80), 205),
        ("♩", 292, 66, 30, -6, (240, 196, 108), 190),
        ("♪", 300, 348, 26, 10, (238, 188, 96), 190),
    ]:
        paste_glyph(art, ch, x * S, y * S, sz * S, ang, col, a)
    bg.alpha_composite(art)

    # 中间引导箭头
    d = ImageDraw.Draw(bg)
    ax0, ax1, ay = 236 * S, 362 * S, 190 * S
    amber = (198, 130, 26, 225)
    d.line([(ax0, ay), (ax1, ay)], fill=amber, width=6 * S)
    d.ellipse((ax0 - 7 * S, ay - 7 * S, ax0 + 7 * S, ay + 7 * S), fill=amber)
    d.polygon([(ax1 + 22 * S, ay), (ax1 - 4 * S, ay - 16 * S), (ax1 - 4 * S, ay + 16 * S)], fill=amber)

    # 底部提示文字
    try:
        font = ImageFont.truetype("/System/Library/Fonts/Hiragino Sans GB.ttc", 16 * S)
    except Exception:
        font = ImageFont.truetype("/System/Library/Fonts/STHeiti Medium.ttc", 16 * S)
    text = "把 AlbumSaver 拖到 Applications 文件夹里安装"
    bbox = font.getbbox(text)
    tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
    td = ImageDraw.Draw(bg)
    td.text(((W - tw) / 2 - bbox[0], 305 * S - bbox[1]), text, font=font, fill=(122, 82, 18, 235))

    bg.resize((1200, 800), Image.LANCZOS).convert("RGB").save(os.path.join(RES, "dmg-background@2x.png"), "PNG")
    bg.resize((600, 400), Image.LANCZOS).convert("RGB").save(os.path.join(RES, "dmg-background.png"), "PNG")

if __name__ == "__main__":
    make_background("light")
    make_background("dark")
    make_icon()
    make_dmg_background()
    print("assets generated")
