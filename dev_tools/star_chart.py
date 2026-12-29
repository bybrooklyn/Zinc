#!/usr/bin/env python3
"""The star chart in the README: star_chart.py OUTDIR < times (one ISO time a line, any order).

Writes OUTDIR/light.svg and dark.svg. .github/workflows/stars.yml runs it once a day."""
import datetime as dt
import sys

W, H, LEFT, RIGHT, TOP, BOTTOM, ROUND = 800, 280, 44, 20, 58, 34, 5
FONT = "-apple-system,BlinkMacSystemFont,'Segoe UI','Noto Sans',Helvetica,Arial,sans-serif"
MODES = {  # text, quiet text, grid, page, the line from its start to now
    "light": ("#1f2328", "#59636e", "#d1d9e0", "#ffffff", ("#818b98", "#b07d00", "#c2510c")),
    "dark": ("#f0f6fc", "#9198a1", "#3d444d", "#0d1117", ("#767e89", "#d9a520", "#e8702a")),
}


def nice(least, steps):
    return next(s for s in steps if s >= least)


def rounded(points, r):
    """A path along the points, its corners rounded by r, or by half the shorter side."""
    d = "M%.1f %.1f" % points[0]
    for (ax, ay), (bx, by), (cx, cy) in zip(points, points[1:], points[2:]):
        p, q = abs(bx - ax) + abs(by - ay), abs(cx - bx) + abs(cy - by)  # (the sides run along the axes)
        k = min(r, p / 2, q / 2)
        if k < 0.05:
            d += "L%.1f %.1f" % (bx, by)
            continue
        d += "L%.1f %.1f" % (bx - (bx - ax) / p * k, by - (by - ay) / p * k)
        d += "Q%.1f %.1f %.1f %.1f" % (bx, by, bx + (cx - bx) / q * k, by + (cy - by) / q * k)
    return d + "L%.1f %.1f" % points[-1]


def draw(stars, now, mode):
    ink, quiet, grid, page, heat = MODES[mode]
    n = len(stars)
    day0 = stars[0].replace(hour=0, minute=0, second=0, microsecond=0)
    span = max((now - day0).total_seconds(), 86400)
    step = nice(n / 4, [m * 10**e for e in range(1, 7) for m in (1, 2, 5)])
    top = (n + step - 1) // step * step
    x = lambda t: LEFT + (W - LEFT - RIGHT) * (t - day0).total_seconds() / span
    y = lambda v: H - BOTTOM - (H - TOP - BOTTOM) * v / top
    points = [(x(day0), y(0))]
    for i, t in enumerate(stars):
        if x(t) - points[-1][0] < 1 and len(points) > 2:  # (stars within a pixel are one step)
            points[-1] = (points[-1][0], y(i + 1))
            continue
        points += [(x(t), y(i)), (x(t), y(i + 1))]
    end = (x(now), y(n))
    points.append(end)
    title = "%s star%s" % (format(n, ","), "" if n == 1 else "s")
    s = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}" role="img" font-family="{FONT}" font-size="13">',
        f"<title>{title} on GitHub since {day0.day} {day0:%B %Y}</title>",
        f'<text x="12" y="30" fill="{ink}" font-size="22" font-weight="600">{title}</text>',
    ]
    for v in range(0, top + 1, step):
        s.append(f'<path d="M{LEFT} {y(v):.1f}H{W - RIGHT}" stroke="{grid}"/>')
        s.append(f'<text x="{LEFT - 8}" y="{y(v) + 4:.1f}" fill="{quiet}" text-anchor="end">{v if v < 10000 else f"{v // 1000}k"}</text>')
    days = int(span // 86400) + 1
    every = nice(days / 6, [1, 2, 4, 7, 14, 30, 61, 122, 183, 365, 730, 1461, 3650])
    for k in range(0, days, every):
        t = day0 + dt.timedelta(days=k)
        if x(t) > W - 60:
            break
        s.append(f'<text x="{x(t):.1f}" y="{H - 10}" fill="{quiet}">{f"{t:%b %Y}" if every > 60 else f"{t.day} {t:%b}"}</text>')
    s.append(f'<defs><linearGradient id="heat" gradientUnits="userSpaceOnUse" x1="{LEFT}" y1="0" x2="{W - RIGHT}" y2="0">'
             + "".join(f'<stop offset="{o}" stop-color="{c}"/>' for o, c in zip((0, 0.55, 1), heat)) + "</linearGradient></defs>")
    s.append(f'<path d="{rounded(points, ROUND)}" fill="none" stroke="url(#heat)" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"/>')
    s.append(f'<circle cx="{end[0]:.1f}" cy="{end[1]:.1f}" r="5" fill="{heat[2]}" stroke="{page}" stroke-width="2"/>')
    return "\n".join(s) + "\n</svg>\n"


if __name__ == "__main__":
    stars = sorted(dt.datetime.fromisoformat(l.strip().replace("Z", "+00:00")) for l in sys.stdin if l.strip())
    if not stars:
        sys.exit("no stars came in")
    now = max(stars[-1], dt.datetime.now(dt.timezone.utc))
    for mode in MODES:
        with open(f"{sys.argv[1]}/{mode}.svg", "w") as f:
            f.write(draw(stars, now, mode))
