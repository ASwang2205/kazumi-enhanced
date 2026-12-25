"""Original sprout DJ mascot. No third-party imagery. Python 3 + Pillow."""
from pathlib import Path
from PIL import Image, ImageDraw
import math, re

BASE = Path(__file__).resolve().parents[1]
RES = BASE / "android/app/src/main/res"
LOGOS = BASE / "assets/images/logo"
S = 4
INK = "#334740"
LEAF = "#b4e774"
DEEP = "#68c295"
SHADOW = "#50af8e"
MILK = "#fff5e9"
APRICOT = "#ff9960"
LIME = "#d7f694"


def draw():
    layer = Image.new("RGBA", (512*S, 512*S))
    d = ImageDraw.Draw(layer)
    def xy(x, y):
        return round(x*S), round(y*S)
    def ellipse(box, fill, ink=None, width=4):
        x, y, r, t = box
        d.ellipse((*xy(x, y), *xy(r, t)), fill=fill, outline=ink, width=width*S)
    def path(data, fill=None, ink=INK, width=5):
        it = iter(re.findall(r"[MLCQZ]|-?[0-9.]+", data))
        def pair():
            return (float(next(it)), float(next(it)))
        pts = []
        for op in it:
            if op in "ML":
                pts.append(pair())
            elif op == "Z":
                pts.append(pts[0])
            else:
                n = {"Q": 2, "C": 3}[op]
                cp = [pts[-1]]+[pair() for _ in range(n)]
                for k in range(1, 37):
                    t = k/36
                    pts.append(tuple(sum(math.comb(n, i)*(1-t)**(n-i)*t**i*p[j] for i,p in enumerate(cp)) for j in (0,1)))
        pts = [xy(*p) for p in pts]
        if fill:
            d.polygon(pts, fill)
        if ink:
            d.line(pts, ink, width=width*S, joint="curve")
            for x, y in (pts[0],pts[-1]):
                r = width*S/2
                d.ellipse((x-r,y-r,x+r,y+r), ink)
    # Two little sprout leaves and a soft bob silhouette.
    path("M239 100 C218 62 212 31 167 35 Q177 94 239 100Z", LEAF)
    path("M238 102 Q246 29 325 27 Q322 83 238 102Z", LIME)
    path("M244 91 Q265 63 296 49", None,"#87c572",4)
    path("M72 301 C28 69 246 34 364 104 C444 144 434 236 449 323 Q451 364 471 374 Q454 397 419 390 Q425 407 440 414 Q404 437 361 410 Q326 453 253 445 Q155 451 114 402 Q67 432 31 404 Q56 393 58 366 Q35 378 21 360 Q48 353 72 301Z", DEEP, INK,7)
    path("M83 324 Q89 370 68 388 Q103 387 120 362 Q134 408 204 413 L338 429 Q387 421 391 366 Q426 395 446 379 Q411 354 415 302Z", SHADOW,None)
    # Headphones, shell and collar.
    path("M73 274 C61 16 425 -8 425 266",None,INK,29)
    path("M73 274 C61 16 425 -8 425 266",None,"#637870",16)
    path("M83 200 C124 54 326 22 402 175",None,"#96a79a",5)
    ellipse((32,233,126,354),"#405451",INK,6)
    ellipse((38,251,99,339),APRICOT,INK,5)
    ellipse((367,231,465,354),"#405451",INK,6)
    ellipse((406,247,459,338),APRICOT,INK,5)
    path("M107 504 C122 433 151 398 211 393 L294 395 C359 396 396 440 405 504Z", "#f1f6de", INK,7)
    path("M185 405 L244 481 L313 403 Q243 427 185 405Z", "#1d8578", INK,5)
    path("M157 412 Q173 399 193 398 L245 476 L183 454 L186 439 L164 438Z", "#fffefa")
    path("M336 411 Q319 400 298 399 L246 477 L310 454 L307 438 L332 434Z", "#fffefa")
    # Face and side lock shadows.
    path("M86 255 Q87 132 242 125 Q405 118 408 275 C410 357 352 407 250 412 C130 410 79 359 86 255Z", MILK, INK,6)
    path("M94 285 Q103 189 184 176 Q288 111 397 220 L396 307 Q367 254 345 205 L321 245 Q274 233 246 193 Q237 225 195 251 L206 211 Q140 256 94 285Z", "#f9dbc2",None)
    ellipse((106,311,177,340),"#ffcebf")
    ellipse((319,311,383,340),"#ffcebf")
    # Amber eyes and reflections.
    for x in (177,313):
        ellipse((x-28,253,x+26,323),"#70583e",INK,4)
        ellipse((x-23,267,x+21,321),"#f7bf55")
        ellipse((x-19,289,x+18,319),"#ffe77b")
        ellipse((x-17,263,x-2,277),"white")
        ellipse((x+7,296,x+14,303),"#fffbd6")
        path(f"M{x-36} 263 Q{x-11} 246 {x+31} 260",None,INK,10)
    path("M223 337 Q240 357 256 334",None,"#804f43",5)
    for x in [119,132,145,332,345,358]:
        path(f"M{x} 330 L{x+5} 320",None,"#efa592",3)
    # Sweep of mint hair, and a separate curved fringe.
    hair="M103 373 C92 353 67 324 76 235 C81 134 154 80 246 82 C366 72 418 160 419 235 Q419 340 378 380 Q389 298 359 238 Q343 209 322 186 Q318 228 337 244 Q282 230 249 165 Q247 208 204 235 Q214 211 203 184 Q175 240 121 263 Q97 303 103 373Z"
    path(hair,LEAF,INK,6)
    path("M89 280 C103 138 187 96 267 92 Q330 91 379 147 Q333 124 302 135 Q211 110 148 189 Q119 218 89 280Z",LIME,None)
    path("M109 239 Q150 212 204 171 Q171 232 118 259 Q94 298 103 371 Q81 315 109 239Z", "#8bd17b",None)
    path("M344 153 Q415 199 399 327 Q382 235 344 204Z", "#92d986",None)
    path(hair,None,INK,6)
    path("M134 167 Q166 123 212 122",None,"#f4f9c1",14)
    ellipse((231,112,251,126),"#f4f9c1")
    path("M86 217 L131 197 M84 234 L125 216",None,INK,11)
    path("M86 217 L131 197 M84 234 L125 216",None,"#fff5c2",5)
    # Player badge, with explicit enhanced plus.
    ellipse((337,347,480,490),"#fffef9",INK,6)
    ellipse((348,358,469,479),"#ff9258")
    path("M388 389 Q388 380 396 385 L444 413 Q451 418 444 423 L396 452 Q388 457 388 448Z", "#fffff3",None)
    ellipse((430,331,494,395),"#1e9e87",INK,5)
    path("M448 363 L476 363",None,"white",7)
    path("M462 349 L462 377",None,"white",7)
    return layer.resize((1024,1024),Image.Resampling.LANCZOS)


def save(image,path,size):
    path.parent.mkdir(parents=True,exist_ok=True)
    image.resize((size,size),Image.Resampling.LANCZOS).save(path,optimize=True)


if __name__ == "__main__":
    art=draw()
    icon=Image.new("RGBA",art.size)
    ImageDraw.Draw(icon).rounded_rectangle((0,0,1023,1023),220,fill="#fbfff5")
    icon.alpha_composite(art.resize((960,960),Image.Resampling.LANCZOS),(32,30))
    adaptive=Image.new("RGBA",art.size)
    adaptive.alpha_composite(art.resize((655,655),Image.Resampling.LANCZOS),(182,164))
    save(icon,BASE/"build/brand/preview.png",512)
    for density,px in [("mdpi",48),("hdpi",72),("xhdpi",96),("xxhdpi",144),("xxxhdpi",192)]:
        save(icon, RES/f"mipmap-{density}/ic_launcher.png", px)
        save(adaptive, RES/f"drawable-{density}/ic_launcher_foreground.png", px*9//4)
    for name in ("logo_android","logo_ios","logo_rounded","logo_linux"):
        save(adaptive if name=="logo_android" else icon, LOGOS/f"{name}.png",512)
    for dest in (LOGOS/"logo_lanczos.ico",LOGOS/"logo_windows.ico",BASE/"windows/runner/resources/app_icon.ico"):
        icon.save(dest,sizes=[(n,n) for n in (16,24,32,48,64,128,256)])
    # Generic avatar and loading placeholders; no third-party mascot.
    avatar=Image.new("RGB",(360,360),"#edf5ea")
    brush=ImageDraw.Draw(avatar)
    brush.ellipse((122,65,238,181),"#97b7a9")
    brush.rounded_rectangle((67,203,293,396),104,fill="#97b7a9")
    avatar.resize((180,180),Image.Resampling.LANCZOS).save(LOGOS.parent/"noface.jpeg",quality=95)
    loading=Image.new("RGBA",(400,400))
    brush=ImageDraw.Draw(loading)
    brush.rounded_rectangle((80,115,320,285),50,fill="#91ada2")
    brush.polygon([(176,154),(176,246),(248,200)],"#f9fff3")
    save(loading,LOGOS.parent/"loading.png",200)
