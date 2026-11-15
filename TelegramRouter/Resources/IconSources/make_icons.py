from PIL import Image, ImageDraw, ImageFilter
import math, os

OUT = os.path.dirname(os.path.abspath(__file__))


def lerp(a, b, t):
    return a + (b - a) * t


def background(size):
    img = Image.new("RGB", (size, size))
    px = img.load()
    c0, c1, c2 = (10, 16, 34), (22, 44, 88), (8, 12, 26)
    for y in range(size):
        for x in range(size):
            t = x / size * 0.62 + y / size * 0.38
            if t < 0.5:
                c = tuple(lerp(c0[i], c1[i], t * 2) for i in range(3))
            else:
                c = tuple(lerp(c1[i], c2[i], (t - 0.5) * 2) for i in range(3))
            px[x, y] = tuple(int(v) for v in c)
    glow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    gd = ImageDraw.Draw(glow)
    gd.ellipse((-size * 0.2, -size * 0.28, size * 0.68, size * 0.60), fill=(60, 140, 255, 96))
    gd.ellipse((size * 0.50, size * 0.52, size * 1.30, size * 1.32), fill=(40, 205, 235, 52))
    glow = glow.filter(ImageFilter.GaussianBlur(size * 0.17))
    return Image.alpha_composite(img.convert("RGBA"), glow)


def bezier(p0, p1, p2, p3, n=90):
    pts = []
    for i in range(n + 1):
        t = i / n
        u = 1 - t
        x = u**3 * p0[0] + 3*u*u*t*p1[0] + 3*u*t*t*p2[0] + t**3*p3[0]
        y = u**3 * p0[1] + 3*u*u*t*p1[1] + 3*u*t*t*p2[1] + t**3*p3[1]
        pts.append((x, y))
    return pts


def closed(points):
    return points + [points[0]]


def draw_glyph(size):
    """喜鹊侧影：白腹、深蓝背翅、青色眼、分叉尾羽；尾羽分叉暗示路由转发。"""
    k = size / 1024.0
    layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)

    def P(x, y):
        return (int(x * k), int(y * k))

    def poly(pts, fill):
        d.polygon([P(x, y) for x, y in pts], fill=fill)

    white = (240, 248, 255, 255)
    ice = (206, 230, 255, 255)
    navy = (26, 58, 120, 255)
    blue = (52, 112, 205, 255)
    cyan = (92, 226, 236, 255)

    # 尾羽：三片分叉长羽（路由分支）
    poly([(300, 560), (250, 840), (350, 760), (392, 600)], navy)
    poly([(330, 570), (330, 890), (410, 770), (424, 610)], blue)
    poly([(360, 580), (452, 860), (470, 740), (452, 618)], cyan)

    # 身体：胸腹白色流线
    body = bezier((300, 560), (330, 380), (470, 300), (620, 330), 80) + \
           bezier((620, 330), (760, 356), (790, 470), (742, 560), 70)[1:] + \
           bezier((742, 560), (660, 690), (470, 700), (360, 620), 80)[1:] + \
           bezier((360, 620), (320, 604), (306, 582), (300, 560), 30)[1:]
    d.polygon([P(x, y) for x, y in body], fill=white)

    # 背部深蓝披羽（上半身）
    back = bezier((300, 560), (340, 400), (480, 312), (620, 330), 70) + \
           bezier((620, 330), (700, 342), (742, 404), (742, 470), 50)[1:] + \
           bezier((742, 470), (640, 452), (500, 470), (400, 560), 70)[1:] + \
           bezier((400, 560), (344, 570), (314, 566), (300, 560), 20)[1:]
    d.polygon([P(x, y) for x, y in back], fill=navy)

    # 翅膀：抬起的蓝色翼面，尖端朝右上
    poly([(430, 470), (610, 214), (700, 268), (742, 404), (600, 430)], blue)
    poly([(610, 214), (700, 268), (660, 340)], ice)

    # 头部与喙
    d.ellipse((int(690*k), int(250*k), int(830*k), int(390*k)), fill=navy)
    d.ellipse((int(752*k), int(292*k), int(796*k), int(336*k)), fill=cyan)
    poly([(820, 306), (938, 330), (820, 352)], (255, 255, 255, 255))

    # 腹部高光小片
    poly([(470, 560), (620, 470), (700, 520), (560, 640)], ice)

    # 足下气流弧线（渐隐）
    for i, alpha in enumerate([120, 84, 52]):
        pts = bezier((240, 830 + i*46), (420, 900 + i*46), (650, 900 + i*46), (840, 820 + i*46), 60)
        d.line([P(x, y) for x, y in pts], fill=(110, 190, 250, alpha), width=max(2, int(8*k)))
    return layer


def compose(size, opaque):
    glyph = draw_glyph(size)
    glow = glyph.filter(ImageFilter.GaussianBlur(size * 0.032))
    glow.putalpha(glow.getchannel("A").point(lambda a: int(a * 0.6)))
    if opaque:
        bg = background(size)
        bg = Image.alpha_composite(bg, glow)
        bg = Image.alpha_composite(bg, glyph)
        flat = Image.new("RGB", (size, size), (10, 16, 34))
        flat.paste(bg.convert("RGB"), (0, 0))
        return flat
    out = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    out = Image.alpha_composite(out, glow)
    out = Image.alpha_composite(out, glyph)
    return out


compose(1024, True).save(os.path.join(OUT, "AppIcon.png"), "PNG", optimize=True)
compose(512, False).save(os.path.join(OUT, "Logo.png"), "PNG", optimize=True)
print("done")
