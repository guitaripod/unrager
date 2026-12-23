"""The unrager mark: a post that starts out shouting and ends up calm, as one closed path on a 1024 canvas."""
import math
from dataclasses import dataclass

CANVAS = 1024

Point = tuple[float, float]
Cubic = tuple[Point, Point, Point, Point]

HEAT = [(0, "#FF1F3A"), (0.3, "#FF5A34"), (0.52, "#E556B8"), (0.74, "#5C84FF"), (1, "#46E6FF")]
HEAT_AXIS = ((170, 440), (860, 620))


@dataclass(frozen=True)
class Shape:
    """Spikes run counterclockwise from the top as (degrees, height over the bubble's edge)."""

    spikes: tuple[tuple[float, float], ...]
    valleys: tuple[float, ...]
    calm_from: float
    calm_to: float
    tip: float
    valley: float


FULL = Shape(
    spikes=((99, 0.19), (125, 0.38), (152, 0.50), (180, 0.57), (208, 0.50), (235, 0.38), (259, 0.18)),
    valleys=(0.975, 0.94, 0.915, 0.915, 0.94, 0.975),
    calm_from=84, calm_to=273, tip=15, valley=13,
)
SMALL = Shape(
    spikes=((108, 0.34), (144, 0.52), (180, 0.58), (216, 0.52), (252, 0.34)),
    valleys=(0.90, 0.86, 0.86, 0.90),
    calm_from=86, calm_to=273, tip=18, valley=10,
)
TINY = Shape(
    spikes=((104, 0.30), (142, 0.60), (180, 0.66), (218, 0.60), (256, 0.30)),
    valleys=(0.80, 0.68, 0.68, 0.80),
    calm_from=88, calm_to=272, tip=8, valley=6,
)

CENTER = (580.0, 468.0)
RADII = (280.0, 248.0)
TAIL = {"from": 277.0, "to": 305.0, "reach": (44.0, 116.0), "bow": 16.0}


def _lerp(a: Point, b: Point, t: float) -> Point:
    return a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t


def _split(c: Cubic, t: float) -> tuple[Cubic, Cubic]:
    ab, bc, cd = _lerp(c[0], c[1], t), _lerp(c[1], c[2], t), _lerp(c[2], c[3], t)
    abc, bcd = _lerp(ab, bc, t), _lerp(bc, cd, t)
    middle = _lerp(abc, bcd, t)
    return (c[0], ab, abc, middle), (middle, bcd, cd, c[3])


def _parameter_at(c: Cubic, length: float) -> float:
    """The parameter at which the curve has run for `length`."""
    steps, walked, last = 400, 0.0, c[0]
    for i in range(1, steps + 1):
        point = _split(c, i / steps)[0][3]
        walked += math.dist(last, point)
        last = point
        if walked >= length:
            return i / steps
    return 0.5


def _line(a: Point, b: Point) -> Cubic:
    return a, _lerp(a, b, 1 / 3), _lerp(a, b, 2 / 3), b


def _edge(degrees: float, height: float = 1.0) -> Point:
    angle = math.radians(degrees)
    return CENTER[0] + RADII[0] * height * math.cos(angle), CENTER[1] - RADII[1] * height * math.sin(angle)


def _arc(start: float, end: float) -> Cubic:
    """The bubble's edge between two angles, clockwise on screen."""
    reach = 4 / 3 * math.tan(math.radians(start - end) / 4)
    a, b = math.radians(start), math.radians(end)
    p, q = _edge(start), _edge(end)
    return (
        p,
        (p[0] + RADII[0] * reach * math.sin(a), p[1] + RADII[1] * reach * math.cos(a)),
        (q[0] - RADII[0] * reach * math.sin(b), q[1] - RADII[1] * reach * math.cos(b)),
        q,
    )


def _tail() -> tuple[Cubic, Cubic]:
    near, far = _edge(TAIL["from"]), _edge(TAIL["to"])
    end = far[0] + TAIL["reach"][0], CENTER[1] + RADII[1] + TAIL["reach"][1]
    bow = TAIL["bow"]
    down = far, (far[0] - bow, _lerp(far, end, 0.35)[1]), (end[0] - bow, _lerp(far, end, 0.7)[1]), end
    a, b = _lerp(end, near, 0.3), _lerp(end, near, 0.7)
    return down, (end, (a[0] - 4, a[1] + 6), (b[0] + 2, b[1] + 4), near)


def _rounded(segments: list[tuple[str, Cubic]], radii: list[float]) -> str:
    """Path data for the closed run of segments, the joint before each one rounded by its radius."""
    count = len(segments)
    trimmed = []
    for i, (kind, cubic) in enumerate(segments):
        before, after = radii[i], radii[(i + 1) % count]
        if after:
            cubic = _split(cubic, 1 - _parameter_at(cubic[::-1], after))[0]
        if before:
            cubic = _split(cubic, _parameter_at(cubic, before))[1]
        trimmed.append((kind, cubic))

    def text(point: Point) -> str:
        return f"{point[0]:.1f} {point[1]:.1f}"

    data = "M" + text(trimmed[0][1][0])
    for i, (kind, cubic) in enumerate(trimmed):
        following = (i + 1) % count
        data += "L" + text(cubic[3]) if kind == "L" else "C" + " ".join(map(text, cubic[1:]))
        if radii[following]:
            data += f"Q{text(segments[following][1][0])} {text(trimmed[following][1][0])}"
    return data + "Z"


def bubble(shape: Shape = FULL) -> str:
    """Path data of the whole mark, clockwise from where the last spike has died down."""
    down, up = _tail()
    segments = [
        ("C", _arc(shape.calm_from, 0)),
        ("C", _arc(0, TAIL["to"] - 360)),
        ("C", down),
        ("C", up),
        ("C", _arc(TAIL["from"] - 360, shape.calm_to - 360)),
    ]
    radii: list[float] = [16, 0, 24, 20, 24]
    corners: list[tuple[Point, float]] = []
    spikes, valleys = shape.spikes[::-1], shape.valleys[::-1]
    for i, (degrees, height) in enumerate(spikes):
        corners.append((_edge(degrees, 1 + height), shape.tip))
        if i < len(valleys):
            corners.append((_edge((degrees + spikes[i + 1][0]) / 2, valleys[i]), shape.valley))
    corners.append((_edge(shape.calm_from), 0))
    last, radius = _edge(shape.calm_to), 14.0
    for corner, own in corners:
        segments.append(("L", _line(last, corner)))
        radii.append(radius)
        last, radius = corner, own
    return _rounded(segments, radii)


def _to_linear(channel: float) -> float:
    return channel / 12.92 if channel <= 0.04045 else ((channel + 0.055) / 1.055) ** 2.4


def _to_srgb(channel: float) -> float:
    channel = min(1.0, max(0.0, channel))
    return 12.92 * channel if channel <= 0.0031308 else 1.055 * channel ** (1 / 2.4) - 0.055


def _oklab(color: str) -> tuple[float, float, float]:
    r, g, b = (_to_linear(int(color[i:i + 2], 16) / 255) for i in (1, 3, 5))
    l = (0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b) ** (1 / 3)
    m = (0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b) ** (1 / 3)
    s = (0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b) ** (1 / 3)
    return (
        0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
        1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
        0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
    )


def _hex(lab: tuple[float, float, float]) -> str:
    lightness, a, b = lab
    l = (lightness + 0.3963377774 * a + 0.2158037573 * b) ** 3
    m = (lightness - 0.1055613458 * a - 0.0638541728 * b) ** 3
    s = (lightness - 0.0894841775 * a - 1.2914855480 * b) ** 3
    channels = (
        4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
        -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
        -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
    )
    return "#" + "".join(f"{round(_to_srgb(c) * 255):02X}" for c in channels)


def heat_stops(count: int = 17, blur: float = 0.055) -> str:
    """The rage-to-calm gradient as SVG stops: mixed in OKLab and blurred, so no colour reads as a stripe."""
    def at(t: float) -> tuple[float, ...]:
        t = min(1.0, max(0.0, t))
        for (t0, c0), (t1, c1) in zip(HEAT, HEAT[1:]):
            if t <= t1:
                return tuple(p + (q - p) * (t - t0) / (t1 - t0) for p, q in zip(_oklab(c0), _oklab(c1)))
        return _oklab(HEAT[-1][1])

    stops = []
    for i in range(count):
        t = i / (count - 1)
        width = min(blur, max(0.004, min(t, 1 - t) * 0.9))
        samples = [(math.exp(-((j / 10) ** 2) / 2), at(t + j / 10 * width)) for j in range(-30, 31)]
        total = sum(weight for weight, _ in samples)
        mixed = tuple(sum(weight * lab[k] for weight, lab in samples) / total for k in range(3))
        stops.append(f'<stop offset="{t:.4g}" stop-color="{_hex(mixed)}"/>')
    return "".join(stops)
