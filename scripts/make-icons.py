import sys, os, json
from PIL import Image, ImageDraw, ImageFilter, ImageChops
src, out = sys.argv[1], sys.argv[2]
im = Image.open(src).convert("RGB")
W, H = im.size
L = im.convert("L")
px = L.load()

def bbox(pred, x0, x1, y0, y1):
    xs, ys = [], []
    for y in range(y0, y1):
        for x in range(x0, x1):
            if pred(px[x, y]): xs.append(x); ys.append(y)
    return min(xs), min(ys), max(xs), max(ys)

# The dark app-icon square on the left half.
sq = bbox(lambda v: v < 60, 0, 1050, 0, H)
# The menu-bar glyph on the right half.
gl = bbox(lambda v: v < 150, 1050, W, 0, H)
print("square", sq, "glyph", gl)

# ---- App icon -------------------------------------------------------------
x0, y0, x1, y1 = sq
# Inset a few pixels to drop the square's soft edge, then take a centred square.
inset = 6
x0, y0, x1, y1 = x0 + inset, y0 + inset, x1 - inset, y1 - inset
side = min(x1 - x0, y1 - y0)
cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
art = im.crop((round(cx - side / 2), round(cy - side / 2), round(cx + side / 2), round(cy + side / 2)))
bg = sorted(art.crop((4, 4, 40, 40)).getdata())[len(list(art.crop((4, 4, 40, 40)).getdata())) // 2]
print("background", bg)

S = 1024
body = 824          # macOS icon grid: 824×824 shape centred on a 1024 canvas
radius = 185
art = art.resize((body, body), Image.Resampling.LANCZOS)

mask = Image.new("L", (body * 4, body * 4), 0)
ImageDraw.Draw(mask).rounded_rectangle((0, 0, body * 4 - 1, body * 4 - 1), radius=radius * 4, fill=255)
mask = mask.resize((body, body), Image.Resampling.LANCZOS)

icon = Image.new("RGBA", (S, S), (0, 0, 0, 0))
# Soft shadow under the shape, as macOS icons have.
shadow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
sh_mask = Image.new("L", (S, S), 0)
sh_mask.paste(mask, (100, 112))
shadow.putalpha(sh_mask.point(lambda a: int(a * 0.35)))
shadow = shadow.filter(ImageFilter.GaussianBlur(14))
icon = Image.alpha_composite(icon, shadow)
layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
layer.paste(art.convert("RGBA"), (100, 100), mask)
icon = Image.alpha_composite(icon, layer)

iconset = os.path.join(out, "AppIcon.appiconset")
os.makedirs(iconset, exist_ok=True)
images = []
for pt in (16, 32, 128, 256, 512):
    for scale in (1, 2):
        size = pt * scale
        name = f"icon_{pt}x{pt}{'@2x' if scale == 2 else ''}.png"
        icon.resize((size, size), Image.Resampling.LANCZOS).save(os.path.join(iconset, name))
        images.append({"idiom": "mac", "size": f"{pt}x{pt}", "scale": f"{scale}x", "filename": name})
json.dump({"images": images, "info": {"author": "xcode", "version": 1}}, open(os.path.join(iconset, "Contents.json"), "w"), indent=2)
icon.save(os.path.join(out, "AppIcon-1024.png"))

# ---- Menu-bar template icon ----------------------------------------------
gx0, gy0, gx1, gy1 = gl
pad = 4
glyph = L.crop((gx0 - pad, gy0 - pad, gx1 + pad + 1, gy1 + pad + 1))
# Template image: black, with the glyph's darkness as its alpha.
ink = min(glyph.getdata())
alpha = glyph.point(lambda v: max(0, min(255, round((250 - v) * 255 / max(250 - ink, 1)))))
template = Image.new("RGBA", glyph.size, (0, 0, 0, 255))
template.putalpha(alpha)

menubar = os.path.join(out, "MenuBarIcon.imageset")
os.makedirs(menubar, exist_ok=True)
height_pt = 16
gw, gh = template.size
entries = []
for scale in (1, 2, 3):
    h = height_pt * scale
    w = round(gw * h / gh)
    name = f"menubar{'' if scale == 1 else f'@{scale}x'}.png"
    template.resize((w, h), Image.Resampling.LANCZOS).save(os.path.join(menubar, name))
    entries.append({"idiom": "universal", "scale": f"{scale}x", "filename": name})
json.dump({"images": entries, "info": {"author": "xcode", "version": 1}, "properties": {"template-rendering-intent": "template"}},
          open(os.path.join(menubar, "Contents.json"), "w"), indent=2)
print("menubar size", template.size)
