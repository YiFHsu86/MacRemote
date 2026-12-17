#!/usr/bin/env python3
"""生成 MacRemote 图标到 Dependence/Exclusive/MacRemote/icon（iOS PNG + macOS icns）。"""
import os, subprocess, sys, tempfile
from PIL import Image, ImageDraw, ImageFilter

OUT = sys.argv[1] if len(sys.argv) > 1 else "/Users/hsu/deploy/Dependence/Exclusive/MacRemote/icon"
S = 1024

def base(rounded: bool) -> Image.Image:
    img = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    grad = Image.new("RGBA", (S, S))
    d = ImageDraw.Draw(grad)
    for y in range(S):
        t = y / S
        d.line([(0, y), (S, y)], fill=(int(28 + 30 * t), int(36 + 60 * t), int(78 + 110 * t), 255))
    mask = Image.new("L", (S, S), 0)
    m = ImageDraw.Draw(mask)
    if rounded:
        inset = 100
        m.rounded_rectangle([inset, inset, S - inset, S - inset], radius=185, fill=255)
    else:
        m.rectangle([0, 0, S, S], fill=255)
    img.paste(grad, (0, 0), mask)
    return img

def draw(img: Image.Image, scale: float):
    d = ImageDraw.Draw(img)
    c = S / 2
    def r(x): return int(c + (x - c) * scale)
    # 显示器
    d.rounded_rectangle([r(230), r(285), r(794), r(650)], radius=int(34 * scale), fill=(235, 242, 255, 255))
    d.rounded_rectangle([r(258), r(313), r(766), r(622)], radius=int(18 * scale), fill=(40, 70, 140, 255))
    d.polygon([(r(452), r(650)), (r(572), r(650)), (r(600), r(735)), (r(424), r(735))], fill=(235, 242, 255, 255))
    d.rounded_rectangle([r(380), r(728), r(644), r(758)], radius=int(14 * scale), fill=(235, 242, 255, 255))
    # 手机
    shadow = Image.new("RGBA", img.size, (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle([r(600), r(430), r(800), r(800)], radius=int(40 * scale), fill=(0, 0, 0, 140))
    img.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(18 * scale)))
    d.rounded_rectangle([r(590), r(415), r(790), r(785)], radius=int(40 * scale), fill=(20, 24, 36, 255))
    d.rounded_rectangle([r(604), r(429), r(776), r(771)], radius=int(30 * scale), fill=(255, 140, 90, 255))
    # 指针
    d.polygon([(r(420), r(400)), (r(420), r(540)), (r(455), r(505)), (r(482), r(565)), (r(505), r(555)), (r(478), r(495)), (r(525), r(492))],
              fill=(255, 255, 255, 255), outline=(30, 40, 80, 255))

os.makedirs(OUT, exist_ok=True)
ios = base(False)
draw(ios, 1.12)
ios = ios.convert("RGB")
for name, px in [("AppIcon60x60@2x", 120), ("AppIcon60x60@3x", 180), ("AppIcon76x76@2x", 152), ("AppIcon83.5x83.5@2x", 167), ("AppIcon1024", 1024)]:
    ios.resize((px, px), Image.LANCZOS).save(os.path.join(OUT, f"{name}.png"))

mac = base(True)
draw(mac, 0.82)
with tempfile.TemporaryDirectory() as tmp:
    iconset = os.path.join(tmp, "AppIcon.iconset")
    os.makedirs(iconset)
    for pt in [16, 32, 128, 256, 512]:
        for k in [1, 2]:
            suffix = "" if k == 1 else "@2x"
            mac.resize((pt * k, pt * k), Image.LANCZOS).save(os.path.join(iconset, f"icon_{pt}x{pt}{suffix}.png"))
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", os.path.join(OUT, "AppIcon.icns")], check=True)
print("icons ->", OUT)
