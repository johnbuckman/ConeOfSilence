"""Cone of Silence app icon: a pointed cone of light over two earbuds.

Usage: python3 tools/make_icon.py <output.png>   (needs Pillow)
"""
import sys
from PIL import Image, ImageDraw, ImageFilter

S = 2048                      # drawn at 2x, downsampled for anti-aliasing
out = sys.argv[1]
cx = S // 2

def layer():
    return Image.new("RGBA", (S, S), (0, 0, 0, 0))

def comp(base, top, blur=0):
    return Image.alpha_composite(base, top.filter(ImageFilter.GaussianBlur(blur)) if blur else top)

# Background: teal to deep blue diagonal gradient
bg = Image.new("RGBA", (S, S))
px = bg.load()
for y in range(0, S, 2):
    for x in range(0, S, 2):
        t = (x * 0.35 + y) / (S * 1.35)
        c = (int(18 + 10 * t), int(150 - 95 * t), int(170 - 40 * t), 255)
        px[x, y] = c; px[x + 1, y] = c; px[x, y + 1] = c; px[x + 1, y + 1] = c

apex = (cx, int(S * 0.12))
base_y = int(S * 0.78)
half = int(S * 0.34)
ell_h = int(S * 0.075)

# Cone of light: a triangle that brightens toward the base
cone = layer()
mask = Image.new("L", (S, S), 0)
md = ImageDraw.Draw(mask)
md.polygon([apex, (cx - half, base_y), (cx + half, base_y)], fill=255)
md.ellipse([cx - half, base_y - ell_h, cx + half, base_y + ell_h], fill=255)
grad = Image.new("L", (S, S), 0)
gd = ImageDraw.Draw(grad)
for y in range(S):
    t = max(0.0, min(1.0, (y - apex[1]) / (base_y - apex[1])))
    gd.line([(0, y), (S, y)], fill=int(40 + 110 * t))
alpha = Image.composite(grad, Image.new("L", (S, S), 0), mask)
cone.paste((255, 250, 225, 255), (0, 0), alpha)
bg = comp(bg, cone)

# Soft glow around the cone
glow = layer()
ImageDraw.Draw(glow).polygon([apex, (cx - half, base_y), (cx + half, base_y)], fill=(255, 240, 200, 70))
bg = comp(bg, glow, 60)

# Pool of light on the floor
pool = layer()
ImageDraw.Draw(pool).ellipse([cx - half, base_y - ell_h, cx + half, base_y + ell_h], fill=(255, 245, 215, 150))
bg = comp(bg, pool, 6)

# Crisp edges of the cone
edge = layer()
ed = ImageDraw.Draw(edge)
ed.line([apex, (cx - half, base_y)], fill=(255, 255, 255, 200), width=12)
ed.line([apex, (cx + half, base_y)], fill=(255, 255, 255, 200), width=12)
ed.arc([cx - half, base_y - ell_h, cx + half, base_y + ell_h], 0, 180, fill=(255, 255, 255, 220), width=12)
ed.ellipse([apex[0] - 26, apex[1] - 26, apex[0] + 26, apex[1] + 26], fill=(255, 255, 255, 255))
bg = comp(bg, edge, 1)

# Two earbuds facing each other, tilted like AirPods, standing in the light
white, shade, tip = (255, 255, 255, 255), (205, 215, 225, 255), (175, 190, 205, 255)
bud_y = int(S * 0.545)
r = int(S * 0.058)
stem_w = int(S * 0.032)
stem_len = int(S * 0.19)

def bud_sprite(side):
    """One earbud pointing its tip toward the centre (side=-1 left bud, +1 right bud)."""
    W = 4 * r + stem_len
    sp = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    d = ImageDraw.Draw(sp)
    hx, hy = W // 2, W // 2
    d.rounded_rectangle([hx - stem_w // 2, hy, hx + stem_w // 2, hy + stem_len], radius=stem_w // 2, fill=white)
    d.ellipse([hx - stem_w // 2 + 5, hy + stem_len - stem_w + 5, hx + stem_w // 2 - 5, hy + stem_len - 5], fill=shade)
    d.ellipse([hx - r, hy - r, hx + r, hy + r], fill=white)
    tx = hx - side * int(r * 0.80)
    tr = int(r * 0.34)
    d.ellipse([tx - tr, hy - int(tr * 1.15), tx + tr, hy + int(tr * 1.15)], fill=tip)
    # rotate so the stem angles outward and down
    return sp.rotate(side * 18, resample=Image.BICUBIC, center=(hx, hy)), (hx, hy)

buds = layer()
for side in (-1, 1):
    sp, (hx, hy) = bud_sprite(side)
    bx = cx + side * int(S * 0.125)
    buds.paste(sp, (bx - hx, bud_y - hy), sp)
shadow = layer()
for side in (-1, 1):
    sx = cx + side * int(S * 0.185)
    ImageDraw.Draw(shadow).ellipse([sx - 70, base_y - 22, sx + 70, base_y + 22], fill=(0, 40, 60, 100))
bg = comp(bg, shadow, 10)
bg = comp(bg, buds)

# Sound waves between them
waves = layer()
wd = ImageDraw.Draw(waves)
wave = (20, 120, 150, 255)
for rr in (44, 92):
    box = [cx - rr, bud_y - rr, cx + rr, bud_y + rr]
    wd.arc(box, 140, 220, fill=wave, width=22)
    wd.arc(box, -40, 40, fill=wave, width=22)
wd.ellipse([cx - 15, bud_y - 15, cx + 15, bud_y + 15], fill=wave)
bg = comp(bg, waves)

bg.convert("RGB").resize((1024, 1024), Image.LANCZOS).save(out)
