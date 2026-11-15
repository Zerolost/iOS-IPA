from PIL import Image, ImageDraw, ImageFilter
import math

S = 4096          # 4x 超采样
F = S // 1024.0   # 缩放因子


def sc(*v):
    return [x * F for x in v]


# ---------- 背景 ----------
def background(size):
    small = 256
    img = Image.new("RGB", (small, small), (6, 12, 24))
    px = img.load()
    cx, cy = 0.34 * small, 0.26 * small
    rmax = small * 0.95
    for y in range(small):
        for x in range(small):
            dx, dy = x - cx, y - cy
            d = math.sqrt(dx * dx + dy * dy) / rmax
            t = min(1.0, d)
            # 中心亮青蓝 -> 边缘近黑
            r = int(18 + (4 - 18) * t)
            g = int(52 + (9 - 52) * t)
            b = int(96 + (20 - 96) * t)
            px[x, y] = (r, g, b)
    img = img.resize((size, size), Image.LANCZOS)
    # 顶部柔光
    glow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    gd = ImageDraw.Draw(glow)
    gd.ellipse(sc(-0.25 * 1024, -0.42 * 1024, 0.85 * 1024, 0.55 * 1024), fill=(60, 190, 255, 70))
    gd.ellipse(sc(0.55 * 1024, 0.62 * 1024, 1.30 * 1024, 1.30 * 1024), fill=(90, 70, 220, 45))
    glow = glow.filter(ImageFilter.GaussianBlur(size * 0.10))
    return Image.alpha_composite(img.convert("RGBA"), glow)


bg = background(S)

# ---------- 主体：鲸鱼（大块面） ----------
glyph = Image.new("RGBA", (S, S), (0, 0, 0, 0))
d = ImageDraw.Draw(glyph)

WHITE = (245, 250, 255, 255)
CYAN = (90, 226, 240, 255)
DEEP = (10, 22, 44, 255)

# 身体：椭圆 + 左侧收窄
body = Image.new("RGBA", (S, S), (0, 0, 0, 0))
bd = ImageDraw.Draw(body)
bd.ellipse(sc(210, 400, 800, 690), fill=WHITE)          # 主躯干
bd.ellipse(sc(120, 470, 330, 660), fill=WHITE)          # 头部
# 尾鳍（两片粗三角）
bd.polygon([sc(700, 545)[0:2], sc(880, 430)[0:2], sc(838, 585)[0:2]], fill=WHITE)
bd.polygon([sc(700, 585)[0:2], sc(880, 700)[0:2], sc(838, 560)[0:2]], fill=WHITE)
# 背鳍
bd.polygon([sc(470, 410)[0:2], sc(560, 320)[0:2], sc(610, 420)[0:2]], fill=WHITE)
glyph = Image.alpha_composite(glyph, body)

d = ImageDraw.Draw(glyph)
# 眼睛
d.ellipse(sc(200, 520, 246, 566), fill=DEEP)
# 腹部高光（浅蓝，增加体积）
d.ellipse(sc(300, 590, 690, 668), fill=(190, 225, 255, 255))

# 路由弧线 + 三个点（暗示转发）
arc = Image.new("RGBA", (S, S), (0, 0, 0, 0))
ad = ImageDraw.Draw(arc)
ad.arc(sc(180, 640, 900, 1000), start=200, end=340, fill=CYAN, width=int(16 * F))
for cx_, cy_ in [(300, 900), (540, 946), (790, 890)]:
    r = 16 * F
    ad.ellipse([cx_ * F - r, cy_ * F - r, cx_ * F + r, cy_ * F + r], fill=CYAN)
glyph = Image.alpha_composite(glyph, arc)

# 主体放大到约 48% 画面高度，避免缩小后显小
g2 = glyph.resize((int(S * 1.08), int(S * 1.08)), Image.LANCZOS)
canvas = Image.new("RGBA", (S, S), (0, 0, 0, 0))
canvas.paste(g2, ((S - g2.width) // 2, (S - g2.height) // 2), g2)
glyph = canvas

# 轻微投影，让主体从背景里浮起
shadow = glyph.split()[3].filter(ImageFilter.GaussianBlur(18 * F))
shadow_layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
shadow_layer.putalpha(shadow.point(lambda a: int(a * 0.45)))
bg = Image.alpha_composite(bg, shadow_layer)
bg = Image.alpha_composite(bg, glyph)

# ---------- 输出 ----------
icon = bg.convert("RGB").resize((1024, 1024), Image.LANCZOS)
icon.save("/var/minis/workspace/TelegramRouter/Resources/IconSources/AppIcon-v2.png", "PNG", optimize=True)

logo = bg.resize((512, 512), Image.LANCZOS)
logo.save("/var/minis/workspace/TelegramRouter/Resources/IconSources/Logo-v2.png", "PNG", optimize=True)

print("done", icon.size, logo.size)
