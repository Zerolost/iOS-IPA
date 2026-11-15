from PIL import Image, ImageDraw, ImageFilter
import os

SRC = "/tmp/icon_src.png"
OUT = "/var/minis/workspace/TelegramRouter/Resources/IconSources"
S = 1024

src = Image.open(SRC).convert("RGBA")
big = src.resize((S, S), Image.LANCZOS).filter(
    ImageFilter.UnsharpMask(radius=1.2, percent=55, threshold=2))

COLOR = (255, 255, 255, 255)
DEFAULT_POS = (0.5, 0.5)


def base(hexify):
    img = Image.new("RGBA", (S, S), hexify)
    return img


def with_glow(alpha, radius_px, strength, tint):
    """把 alpha 外扩成柔光层，让暗色主体能从深底里浮出来"""
    grown = alpha.filter(ImageFilter.MaxFilter(9))          # 外扩约 4px
    g = grown.filter(ImageFilter.GaussianBlur(radius_px))
    # 只保留原图外的部分
    outer = g.point(lambda v: int(v * strength))
    glow = Image.new("RGBA", (S, S), tint[:3] + (0,))
    glow.putalpha(outer)
    return glow


# ---------------- Any：白底直接合成 ----------------
any_img = base((255, 255, 255, 255))
any_img.alpha_composite(big)
any_img.convert("RGB").save(os.path.join(OUT, "AppIcon-Any.png"), "PNG", optimize=True)

# ---------------- Dark：深底直接合成（透明区透出深底）----------------
# 底色比纯黑亮一点，保证主体暗部（lum≈79）仍可分辨
DARK = (22, 32, 54, 255)
dark = base(DARK)

# 顶部微光（仍在透明区里，不遮挡主体）
glow_bg = Image.new("RGBA", (S, S), (0, 0, 0, 0))
gd = ImageDraw.Draw(glow_bg)
gd.ellipse((-S * 0.30, -S * 0.40, S * 0.90, S * 0.60), fill=(56, 150, 255, 60))
gd.ellipse((S * 0.50, S * 0.55, S * 1.35, S * 1.35), fill=(120, 80, 235, 42))
glow_bg = glow_bg.filter(ImageFilter.GaussianBlur(S * 0.10))
dark.alpha_composite(glow_bg)

alpha = big.getchannel("A")

# 轮廓光：让黑色部分从深底分离
soft = with_glow(alpha, radius_px=S * 0.012, strength=0.42, tint=(180, 210, 255))
dark.alpha_composite(soft)

# 原图直接叠上去 —— 透明区域自然透出深底与光晕
dark.alpha_composite(big)
dark.convert("RGB").save(os.path.join(OUT, "AppIcon-Dark.png"), "PNG", optimize=True)

# ---------------- Tinted：灰度 + 保留 alpha ----------------
px = big.load()
tinted = Image.new("RGBA", (S, S), (0, 0, 0, 0))
tp = tinted.load()
for y in range(S):
    for x in range(S):
        r, g, b, a = px[x, y]
        if a == 0:
            continue
        lum = (r * 299 + g * 587 + b * 114) // 1000
        lum = min(255, int(lum * 0.72 + 70))
        tp[x, y] = (lum, lum, lum, a)
tinted.save(os.path.join(OUT, "AppIcon-Tinted.png"), "PNG", optimize=True)

# ---------------- 校验 ----------------
def rep(name):
    im = Image.open(os.path.join(OUT, name))
    rgb = im.convert("RGB")
    p = rgb.load()
    # 主体暗部区域（原图不透明且暗）在成品上的对比
    src_px = big.load()
    diffs = []
    for y in range(0, S, 6):
        for x in range(0, S, 6):
            r, g, b, a = src_px[x, y]
            if a > 240:
                lum = (r * 299 + g * 587 + b * 114) / 1000
                if lum < 90:
                    pr, pg, pb = p[x, y]
                    bl = (pr * 299 + pg * 587 + pb * 114) / 1000
                    diffs.append(abs(bl - lum))
    avg = sum(diffs) / len(diffs) if diffs else 0
    corner = p[8, 8]
    print(f"{name:22s} {im.size} {im.mode:5s} corner={corner} 暗部保留偏差={avg:.0f}")

for f in ["AppIcon-Any.png", "AppIcon-Dark.png", "AppIcon-Tinted.png"]:
    rep(f)
