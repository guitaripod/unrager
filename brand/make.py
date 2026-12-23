#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy", "pillow"]
# ///
"""Draw every unrager icon from brand/geometry.py. Needs uv and rsvg-convert."""
import io
import json
import shutil
import subprocess
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass, replace
from pathlib import Path

import numpy as np
from PIL import Image

import geometry
from geometry import CANVAS, FULL, HEAT_AXIS, SMALL, TINY, Shape

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "brand" / "out"
ICON_BUNDLE = ROOT / "ios" / "Unrager" / "Resources" / "AppIcon.icon"

NIGHT = [(0.0, "#1B2142"), (0.5, "#0E1328"), (1.0, "#060811")]
DEEP_NIGHT = [(0.0, "#0E1124"), (0.5, "#070914"), (1.0, "#020307")]
EMBER, SKY = "#FF4A2E", "#2FA8FF"
SHADOW = "#1B0B50"


@dataclass(frozen=True)
class Look:
    """How one size of the icon is drawn: small ones get fewer spikes, a bigger mark and heavier lines."""

    shape: Shape = FULL
    scale: float = 1.0
    lines: tuple[tuple[float, float, float], ...] = ((462, 420, 242), (462, 528, 150))
    weight: float = 50
    margin: float = 0.0
    corner: float | None = 28 / 128


FLAT = Look(corner=None)
TILE = Look()
MEDIUM = Look(scale=1.08, lines=((456, 412, 250), (456, 532, 154)), weight=60)
TOOLBAR_2X = Look(shape=SMALL, scale=1.17, lines=((470, 404, 230), (470, 548, 130)), weight=84)
TOOLBAR = Look(shape=TINY, scale=1.22, lines=())


def rgb(color: str) -> np.ndarray:
    return np.array([int(color[i:i + 2], 16) for i in (1, 3, 5)], dtype=np.float64) / 255


def rasterize(body: str, side: int) -> np.ndarray:
    """The SVG body as premultiplied RGBA floats, drawn larger than asked and averaged down."""
    svg = document(body)
    big = side * max(2, 768 // side)
    png = subprocess.run(["rsvg-convert", "-w", str(big), "-h", str(big)], input=svg.encode(), capture_output=True, check=True).stdout
    pixels = np.asarray(Image.open(io.BytesIO(png)).convert("RGBA"), dtype=np.float64) / 255
    pixels = np.dstack([pixels[..., :3] * pixels[..., 3:], pixels[..., 3]])
    factor = big // side
    return pixels.reshape(side, factor, side, factor, 4).mean(axis=(1, 3))


def document(body: str, defs: str = "") -> str:
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {CANVAS} {CANVAS}">'
        f"{f'<defs>{defs}</defs>' if defs else ''}{body}</svg>\n"
    )


def over(top: np.ndarray, bottom: np.ndarray) -> np.ndarray:
    return top + bottom * (1 - top[..., 3:])


def blur(layer: np.ndarray, radius: float) -> np.ndarray:
    """A Gaussian blur in floats, so wide glows keep more than 256 steps."""
    side = layer.shape[0]
    pad = int(radius * 3) + 1
    padded = np.pad(layer, ((pad, pad), (pad, pad), (0, 0)))
    frequencies = np.fft.fftfreq(side + 2 * pad)
    falloff = np.exp(-2 * (np.pi * radius * frequencies) ** 2)
    spread = np.fft.ifft2(np.fft.fft2(padded, axes=(0, 1)) * falloff[:, None, None] * falloff[None, :, None], axes=(0, 1)).real
    return np.clip(spread[pad:-pad, pad:-pad], 0, 1)


def radial(side: int, center: tuple[float, float], radius: float) -> np.ndarray:
    axis = (np.arange(side) + 0.5) * CANVAS / side
    return np.clip(np.hypot(axis[None, :] - center[0], axis[:, None] - center[1]) / radius, 0, 1)


def ground(side: int, night: list[tuple[float, str]], ambient: float) -> np.ndarray:
    """The dark sky behind the mark, warmed on the left and cooled on the right."""
    distance = radial(side, (0.48 * CANVAS, 0.38 * CANVAS), 0.82 * CANVAS)
    stops = [t for t, _ in night]
    color = np.dstack([np.interp(distance, stops, [rgb(c)[k] for _, c in night]) for k in range(3)])
    for tint, center, radius, strength in ((EMBER, (170, 470), 480, 0.26), (SKY, (850, 600), 520, 0.28)):
        amount = (1 - radial(side, center, radius))[..., None] * strength * ambient
        color = color * (1 - amount) + rgb(tint) * amount
    return np.dstack([color, np.ones((side, side))])


def placed(body: str, look: Look) -> str:
    """The body scaled about the middle of the mark."""
    if look.scale == 1:
        return body
    middle = CANVAS / 2
    return f'<g transform="translate({middle} {middle}) scale({look.scale}) translate({-middle} {-middle + 6})">{body}</g>'


def gradient(identifier: str, start: tuple[float, float], end: tuple[float, float], stops: str) -> str:
    return (
        f'<linearGradient id="{identifier}" gradientUnits="userSpaceOnUse" x1="{start[0]}" y1="{start[1]}" '
        f'x2="{end[0]}" y2="{end[1]}">{stops}</linearGradient>'
    )


def fade(color: str, *stops: tuple[float, float]) -> str:
    return "".join(f'<stop offset="{t}" stop-color="{color}" stop-opacity="{o}"/>' for t, o in stops)


HEAT_DEF = gradient("heat", *HEAT_AXIS, geometry.heat_stops())
LIGHT_DEF = gradient("light", (470, 190), (520, 500), fade("#FFFFFF", (0, 0.24), (1, 0)))
SHADE_DEF = gradient("shade", (510, 570), (560, 850), fade("#160A48", (0, 0), (1, 0.22)))
RIM_DEF = gradient("rim", (500, 170), (540, 560), fade("#FFFFFF", (0, 0.64), (1, 0)))


def mark_body(look: Look) -> str:
    path = geometry.bubble(look.shape)
    return placed(
        f"<defs>{HEAT_DEF}{LIGHT_DEF}{SHADE_DEF}</defs>"
        + "".join(f'<path d="{path}" fill="url(#{paint})"/>' for paint in ("heat", "light", "shade")),
        look,
    )


def rim_body(look: Look) -> str:
    path = geometry.bubble(look.shape)
    return placed(f'<defs>{RIM_DEF}</defs><path d="{path}" fill="none" stroke="url(#rim)" stroke-width="16"/>', look)


def lines_body(look: Look, color: str = "#FFFFFF", second: float = 0.86) -> str:
    strokes = "".join(
        f'<path d="M{x} {y}h{length}"{"" if i == 0 or second == 1 else f" stroke-opacity={chr(34)}{second}{chr(34)}"}/>'
        for i, (x, y, length) in enumerate(look.lines)
    )
    return placed(f'<g fill="none" stroke="{color}" stroke-width="{look.weight}" stroke-linecap="round">{strokes}</g>', look)


def glow(mark: np.ndarray) -> np.ndarray:
    unit = mark.shape[0] / CANVAS
    return over(blur(mark, 17 * unit) * 0.5, blur(mark, 60 * unit) * 0.72)


def lines_shadow(look: Look, side: int) -> np.ndarray:
    cast = blur(rasterize(lines_body(look, SHADOW, 1), side), 16 * side / CANVAS)
    return np.roll(cast, round(12 * side / CANVAS), axis=0) * 0.32


def rimmed(mark: np.ndarray, look: Look) -> np.ndarray:
    """The mark with light caught along the inside of its upper edge."""
    side = mark.shape[0]
    return over(blur(rasterize(rim_body(look), side), 5 * side / CANVAS) * mark[..., 3:], mark)


def picture(look: Look, side: int) -> np.ndarray:
    """The whole icon, flattened."""
    mark = rasterize(mark_body(look), side)
    image = over(rimmed(mark, look), over(glow(mark), ground(side, NIGHT, 1)))
    if look.lines:
        image = over(rasterize(lines_body(look), side), over(lines_shadow(look, side) * mark[..., 3:], image))
    return tile(image, look)


def tile(image: np.ndarray, look: Look) -> np.ndarray:
    if look.corner is None:
        return image
    side = image.shape[0]
    inset = look.margin * CANVAS
    width = CANVAS - 2 * inset
    shape = f'<rect x="{inset}" y="{inset}" width="{width}" height="{width}" rx="{look.corner * width}"/>'
    return image * rasterize(shape, side)[..., 3:]


def save(image: np.ndarray, path: Path, dither: bool = True) -> None:
    """Writes a PNG with one level of dither, which keeps the dark gradients free of bands."""
    alpha = image[..., 3]
    color = np.divide(image[..., :3], alpha[..., None], out=np.zeros_like(image[..., :3]), where=alpha[..., None] > 0)
    noise = np.random.default_rng(7).triangular(-1, 0, 1, color.shape[:2])[..., None] if dither and image.shape[0] >= 256 else 0
    levels = np.clip(np.round(color * 255 + noise), 0, 255)
    opaque = bool((alpha > 0.999).all())
    pixels = levels if opaque else np.dstack([levels, np.round(np.clip(alpha, 0, 1) * 255)])
    path.parent.mkdir(parents=True, exist_ok=True)
    Image.fromarray(pixels.astype(np.uint8), "RGB" if opaque else "RGBA").save(path, optimize=True)
    print(f"{path.relative_to(ROOT)} {image.shape[0]} px")


def vector(look: Look) -> str:
    """The icon as an SVG without filters, for pages and the favicon."""
    def disc(identifier: str, center: tuple[float, float], radius: float, stops: str) -> str:
        return f'<radialGradient id="{identifier}" gradientUnits="userSpaceOnUse" cx="{center[0]:g}" cy="{center[1]:g}" r="{radius:g}">{stops}</radialGradient>'

    night = "".join(f'<stop offset="{t:g}" stop-color="{c}"/>' for t, c in NIGHT)
    defs = (
        disc("night", (0.48 * CANVAS, 0.38 * CANVAS), 0.82 * CANVAS, night)
        + disc("ember", (250, 470), 480, fade(EMBER, (0, 0.62), (1, 0)))
        + disc("sky", (790, 540), 470, fade(SKY, (0, 0.62), (1, 0)))
        + HEAT_DEF + LIGHT_DEF + SHADE_DEF
    )
    path = geometry.bubble(look.shape)
    corner = f' rx="{(look.corner or 0) * CANVAS:g}"'
    back = "".join(f'<rect width="{CANVAS}" height="{CANVAS}"{corner} fill="url(#{paint})"/>' for paint in ("night", "ember", "sky"))
    front = "".join(f'<path d="{path}" fill="url(#{paint})"/>' for paint in ("heat", "light", "shade"))
    return document(back + placed(front, look) + lines_body(look), defs)


def layer(name: str, glass: bool, shown: tuple[str, ...]) -> dict:
    """One Icon Composer layer, visible only in the named appearances."""
    entry: dict = {"name": name, "image-name": f"{name}.png", "glass": glass}
    if shown != ("base", "dark", "tinted"):
        entry["hidden-specializations"] = [{"value": "base" not in shown}] + [
            {"appearance": look, "value": look not in shown} for look in ("dark", "tinted")
        ]
    return entry


def group(name: str, layers: list[dict], shadow: float, translucency: float) -> dict:
    return {
        "name": name,
        "layers": layers,
        "shadow": {"kind": "neutral" if shadow else "none", "opacity": shadow},
        "translucency": {"enabled": translucency > 0, "value": translucency},
    }


def icon_bundle() -> None:
    """The layered iOS icon; Dream Eater's brand README in the Midgar repo documents the format."""
    if ICON_BUNDLE.exists():
        shutil.rmtree(ICON_BUNDLE)
    look, side = FLAT, CANVAS
    mark = rasterize(mark_body(look), side)
    haze = glow(mark)
    path = geometry.bubble(look.shape)
    pale = gradient("pale", (500, 190), (560, 850), '<stop offset="0" stop-color="#FFFFFF"/><stop offset="1" stop-color="#B9B9B9"/>')
    assets = ICON_BUNDLE / "Assets"
    save(over(haze, ground(side, NIGHT, 1)), assets / "background.png")
    save(over(haze * 0.8, ground(side, DEEP_NIGHT, 0.55)), assets / "background-dark.png")
    save(over(lines_shadow(look, side) * mark[..., 3:], rimmed(mark, look)), assets / "bubble.png")
    save(rasterize(f'<defs>{pale}</defs><path d="{path}" fill="url(#pale)"/>', side), assets / "bubble-mono.png")
    save(rasterize(lines_body(look, second=0.9), side), assets / "lines.png", dither=False)
    save(rasterize(lines_body(look, "#26262B", 0.9), side), assets / "lines-mono.png", dither=False)
    manifest = {
        "fill": {"solid": "srgb:0.05490,0.07451,0.15686,1.00000"},
        "groups": [
            group("Lines", [layer("lines", False, ("base", "dark")), layer("lines-mono", False, ("tinted",))], 0, 0),
            group("Bubble", [layer("bubble", False, ("base", "dark"))], 0, 0),
            group("Bubble mono", [layer("bubble-mono", True, ("tinted",))], 0.5, 0.15),
            group("Background", [layer("background", False, ("base",)), layer("background-dark", False, ("dark",))], 0, 0),
        ],
        "supported-platforms": {"squares": "shared"},
    }
    (ICON_BUNDLE / "icon.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"{ICON_BUNDLE.relative_to(ROOT)}/icon.json")


def write(text: str, path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    print(path.relative_to(ROOT))


def draw(job: tuple[Look, int, Path]) -> None:
    look, side, path = job
    save(picture(look, side), path)


def main() -> None:
    extension = ROOT / "browser" / "extension" / "icons"
    site = ROOT / "site" / "public"
    write(vector(MEDIUM), site / "icon.svg")
    with ProcessPoolExecutor() as pool:
        bundle = pool.submit(icon_bundle)
        list(pool.map(draw, [
            (FLAT, CANVAS, OUT / "icon-1024.png"),
            (TILE, 512, ROOT / "assets" / "logo.png"),
            (replace(TILE, margin=4 / 128), 128, extension / "128.png"),
            (MEDIUM, 48, extension / "48.png"),
            (TOOLBAR_2X, 32, extension / "32.png"),
            (TOOLBAR, 16, extension / "16.png"),
            (FLAT, 180, site / "apple-touch-icon.png"),
        ]))
        bundle.result()


if __name__ == "__main__":
    main()
