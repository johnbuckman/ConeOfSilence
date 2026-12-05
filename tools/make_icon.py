import sys
from PIL import Image, ImageDraw, ImageFilter
S = 2048                      # draw at 2x, downsample for anti-aliasing
out = sys.argv[1]

def layer(): return Image.new("RGBA", (S, S), (0, 0, 0, 0))

# Background: deep midnight radial-ish gradient
bg = Image.new("RGBA", (S, S))
d = ImageDraw.Draw(bg)
for y in range(S):
    t = y / S
    d.line([(0, y), (S, y)], fill=(int(14 + 18*t), int(22 + 20*t), int(48 + 40*t), 255))
glow = layer(); ImageDraw.Draw(glow).ellipse([S*0.15, S*0.25, S*0.85, S*0.95], fill=(70, 140, 255, 90))
bg = Image.alpha_composite(bg, glow.filter(ImageFilter.GaussianBlur(160)))

cx = S // 2
top, rim_y = int(S*0.13), int(S*0.80)
half_bottom, half_top = int(S*0.37), int(S*0.15)

import math
def bell_points(inset=0):
    ht, hb, t, r = half_top - inset, half_bottom - inset, top + inset, rim_y
    cy = t + ht
    pts = []
    for i in range(0, 181, 3):                       # cap, left to right
        a = math.radians(180 + i)
        pts.append((cx + ht*math.cos(a), cy + ht*math.sin(a)))
    def bez(p0, p1, p2, n=40):
        return [((1-u)**2*p0[0] + 2*(1-u)*u*p1[0] + u*u*p2[0],
                 (1-u)**2*p0[1] + 2*(1-u)*u*p1[1] + u*u*p2[1]) for u in (k/n for k in range(1, n+1))]
    # near-straight cone sides, leaving the cap almost tangentially
    mid = cy + (r - cy)*0.30
    cxo = ht + (hb - ht)*0.22
    right = bez((cx + ht, cy), (cx + cxo, mid), (cx + hb, r))
    left = bez((cx - ht, cy), (cx - cxo, mid), (cx - hb, r))
    return left[::-1], pts, right

def dome_shape(dr, fill=None, outline=None, width=0, inset=0):
    left, cap, right = bell_points(inset)
    path = left + cap + right
    if fill:
        dr.polygon(path, fill=fill)
    if outline:
        dr.line(path, fill=outline, width=width, joint="curve")

# Floor shadow + base disc
base = layer(); bd = ImageDraw.Draw(base)
bd.ellipse([cx - half_bottom - 90, rim_y - 70, cx + half_bottom + 90, rim_y + 110], fill=(0, 0, 0, 110))
bg = Image.alpha_composite(bg, base.filter(ImageFilter.GaussianBlur(30)))
base = layer(); bd = ImageDraw.Draw(base)
bd.ellipse([cx - half_bottom - 60, rim_y - 55, cx + half_bottom + 60, rim_y + 75], fill=(40, 60, 110, 255))
bd.ellipse([cx - half_bottom - 60, rim_y - 70, cx + half_bottom + 60, rim_y + 50], fill=(75, 105, 170, 255))
bg = Image.alpha_composite(bg, base)

# Two people facing each other, inside the dome
people = layer(); pd = ImageDraw.Draw(people)
skin = (240, 245, 255, 255)
bud = (70, 205, 255, 255)
for side in (-1, 1):
    hx = cx + side * int(S*0.12)
    hy = int(S*0.555)
    r = int(S*0.058)
    sw = int(r*1.75)
    sy = hy + int(r*1.45)
    pd.rounded_rectangle([hx - sw, sy, hx + sw, sy + 3*sw], radius=int(sw*0.9), fill=skin)   # shoulders
    pd.ellipse([hx - r, hy - r, hx + r, hy + r], fill=skin)            # head
    ex = hx - side * int(r*0.92)                                       # earbud on the ear facing the other person
    pd.ellipse([ex - 26, hy - 24, ex + 26, hy + 28], fill=bud)
    pd.rounded_rectangle([ex - 11, hy + 8, ex + 11, hy + 92], radius=11, fill=bud)
mask = Image.new("L", (S, S), 0)
dome_shape(ImageDraw.Draw(mask), fill=255, inset=14)
ImageDraw.Draw(mask).rectangle([0, rim_y - 2, S, S], fill=0)
clipped = layer(); clipped.paste(people, (0, 0), Image.composite(people.getchannel("A"), Image.new("L", (S, S), 0), mask))
bg = Image.alpha_composite(bg, clipped)

# Sound waves between them
waves = layer(); wd = ImageDraw.Draw(waves)
wy = int(S*0.53)
for i, rr in enumerate((46, 96)):
    for side in (-1, 1):
        box = [cx - rr, wy - rr, cx + rr, wy + rr]
        start, end = (140, 220) if side < 0 else (-40, 40)
        wd.arc(box, start, end, fill=(60, 200, 255, 255), width=22)
wd.ellipse([cx - 14, wy - 14, cx + 14, wy + 14], fill=(60, 200, 255, 255))
bg = Image.alpha_composite(bg, waves)

# Glass dome: faint fill, bright rim, highlights
glass = layer(); gd = ImageDraw.Draw(glass)
dome_shape(gd, fill=(170, 210, 255, 46))
bg = Image.alpha_composite(bg, glass)
edge = layer(); ed = ImageDraw.Draw(edge)
dome_shape(ed, outline=(200, 230, 255, 230), width=20)
bg = Image.alpha_composite(bg, edge.filter(ImageFilter.GaussianBlur(1.5)))
edge_glow = layer(); dome_shape(ImageDraw.Draw(edge_glow), outline=(120, 190, 255, 160), width=46)
bg = Image.alpha_composite(bg, edge_glow.filter(ImageFilter.GaussianBlur(24)))

hl = layer(); hd = ImageDraw.Draw(hl)
left, cap, right = bell_points(inset=60)
hd.line(cap[8:24], fill=(255, 255, 255, 210), width=30, joint="curve")
hd.line(left[len(left)//3: -len(left)//6], fill=(255, 255, 255, 110), width=26, joint="curve")
hd.ellipse([cx + half_top - 150, top + 120, cx + half_top - 96, top + 174], fill=(255, 255, 255, 170))
bg = Image.alpha_composite(bg, hl.filter(ImageFilter.GaussianBlur(5)))

# Front rim of the dome over the base
rim = layer(); rd = ImageDraw.Draw(rim)
rd.arc([cx - half_bottom, rim_y - 40, cx + half_bottom, rim_y + 40], 0, 180, fill=(210, 235, 255, 230), width=18)
bg = Image.alpha_composite(bg, rim)

bg.convert("RGB").resize((1024, 1024), Image.LANCZOS).save(out)
