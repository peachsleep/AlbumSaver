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

def make_background(scale_out=2):
    """设计稿坐标系 620x420，先按 4x 绘制再缩到目标尺寸，保证边缘平滑"""
    S = 4
    W, H = 620 * S, 420 * S
    bg = gradient_diag((W, H), (250, 248, 255), (237, 242, 255)).convert("RGBA")

    # 柔和色块
    bg.alpha_composite(soft_layer((W, H), [
        (540 * S, 64 * S, 185 * S, (184, 178, 255, 110)),
        (70 * S, 400 * S, 170 * S, (255, 214, 196, 95)),
        (315 * S, 440 * S, 150 * S, (198, 227, 255, 85)),
        (610 * S, 390 * S, 120 * S, (223, 214, 255, 85)),
    ], blur=64 * S))

    # 右侧淡淡的唱片圆环
    layer = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    cx, cy = 516 * S, 208 * S
    d.ellipse((cx - 138 * S, cy - 138 * S, cx + 138 * S, cy + 138 * S), fill=(255, 255, 255, 118))
    for r, a in [(138, 52), (112, 36), (86, 30), (60, 24)]:
        d.ellipse((cx - r * S, cy - r * S, cx + r * S, cy + r * S), outline=(133, 124, 235, a), width=max(2, int(1.4 * S)))
    d.ellipse((cx - 15 * S, cy - 15 * S, cx + 15 * S, cy + 15 * S), fill=(108, 97, 232, 150))
    d.ellipse((cx - 4 * S, cy - 4 * S, cx + 4 * S, cy + 4 * S), fill=(255, 255, 255, 210))
    bg.alpha_composite(layer)

    # 音符：右侧与角落点缀，中间偏左留给安装器文字
    notes = [
        ("♫", 495, 100, 104, -7, (98, 88, 232), 226),
        ("♪", 578, 236, 62, 8, (138, 123, 245), 200),
        ("♬", 444, 336, 58, -5, (242, 155, 126), 226),
        ("♩", 84, 342, 60, 10, (156, 144, 242), 190),
        ("♪", 58, 74, 36, -12, (183, 174, 255), 210),
        ("♫", 198, 60, 30, 6, (200, 194, 255), 225),
        ("♪", 392, 388, 26, 12, (213, 207, 255), 230),
        ("♩", 156, 394, 24, -8, (236, 178, 158), 200),
        ("♪", 606, 356, 30, 10, (176, 168, 250), 200),
    ]
    art = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    for ch, x, y, sz, ang, col, a in notes:
        paste_glyph(art, ch, x * S, y * S, sz * S, ang, col, a)
    bg.alpha_composite(art)

    # 细小的装饰圆点
    dots = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    dd = ImageDraw.Draw(dots)
    for (x, y, r, col) in [
        (420, 52, 4, (151, 141, 244, 180)),
        (600, 128, 3, (242, 155, 126, 200)),
        (48, 250, 3, (151, 141, 244, 150)),
        (360, 322, 3, (255, 255, 255, 220)),
        (520, 382, 4, (151, 141, 244, 150)),
    ]:
        dd.ellipse(((x - r) * S, (y - r) * S, (x + r) * S, (y + r) * S), fill=col)
    bg.alpha_composite(dots)

    out2x = bg.resize((1240, 840), Image.LANCZOS).convert("RGB")
    out2x.save(os.path.join(RES, "background@2x.png"), "PNG")
    out1x = bg.resize((620, 420), Image.LANCZOS).convert("RGB")
    out1x.save(os.path.join(RES, "background.png"), "PNG")

def rounded_mask(size, box, radius, ss=4):
    m = Image.new("L", (size[0] * ss, size[1] * ss), 0)
    d = ImageDraw.Draw(m)
    d.rounded_rectangle([box[0] * ss, box[1] * ss, box[2] * ss, box[3] * ss], radius=radius * ss, fill=255)
    return m.resize(size, Image.LANCZOS)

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

    grad = gradient_diag((W, W), (124, 110, 255), (58, 46, 166)).convert("RGBA")
    # 右上柔光 & 左下暖色
    grad.alpha_composite(soft_layer((W, W), [
        (W * 0.74, W * 0.24, W * 0.34, (255, 255, 255, 52)),
        (W * 0.18, W * 0.86, W * 0.32, (255, 176, 146, 75)),
    ], blur=70 * SS))

    # 白色大音符（带柔和阴影）
    art = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    paste_glyph(art, "♫", W * 0.5, W * 0.505, 500 * SS, -6, (20, 14, 70), 120)
    shadow = art.filter(ImageFilter.GaussianBlur(16 * SS))
    clipped = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    clipped.paste(shadow, (0, 10 * SS), shadow)
    grad.alpha_composite(clipped)

    art2 = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    paste_glyph(art2, "♫", W * 0.5, W * 0.495, 500 * SS, -6, (255, 255, 255), 244)
    grad.alpha_composite(art2)

    # 小珊瑚色音符点缀
    art3 = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    paste_glyph(art3, "♪", W * 0.73, W * 0.73, 170 * SS, 12, (255, 205, 185), 235)
    grad.alpha_composite(art3)

    # 顶部高光边
    rim = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    rd = ImageDraw.Draw(rim)
    rd.rounded_rectangle((box[0] + 4 * SS, box[1] + 4 * SS, box[2] - 4 * SS, box[3] - 4 * SS),
                         radius=radius - 4 * SS, outline=(255, 255, 255, 70), width=5 * SS)
    grad.alpha_composite(rim)

    icon = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    icon.paste(grad, (0, 0), mask)

    # 阴影（置于透明底上）
    shadow_mask = Image.new("L", (W, W), 0)
    smd = ImageDraw.Draw(shadow_mask)
    smd.rounded_rectangle((box[0], box[1] + 14 * SS, box[2], box[3] + 14 * SS), radius=radius, fill=110)
    sh = Image.new("RGBA", (W, W), (20, 16, 60, 0))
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

if __name__ == "__main__":
    make_background()
    make_icon()
    print("assets generated")
