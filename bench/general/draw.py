"""draw.py: draws the pictures of the questions, every one from a fixed seed, and computes their answers.

    python3 general/draw.py        (in the folder bench: writes general/img/)

Needs Pillow; running the questions does not. Nothing here depends on telling red from green."""
import datetime, io, math, os, random, sys
from PIL import Image, ImageDraw, ImageFont, PngImagePlugin

HERE = os.path.dirname(os.path.abspath(__file__))
CANARY = 'Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0'
BLACK, WHITE, GREY, LIGHT = (20, 20, 20), (255, 255, 255), (130, 130, 130), (222, 222, 222)
BLUE, ORANGE, DARK, PALE = (30, 90, 180), (235, 145, 20), (60, 60, 75), (160, 205, 240)
NAMES = ['Ada', 'Bo', 'Cem', 'Dina', 'Eli', 'Fay', 'Gus', 'Hana', 'Ivo', 'Juno', 'Kato', 'Lia', 'Mio', 'Nils', 'Oona', 'Pia']
MON = 'Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec'.split()
PICS = []


def pic(id, wrong, blind, level='hard', quick=False):
    def deco(fn):
        PICS.append({'id': id, 'fn': fn, 'wrong': wrong, 'blind': blind, 'level': level, 'quick': quick})
        return fn
    return deco


class C:
    """A canvas; text(anchor) as in Pillow: lm, mm, rm, la."""
    def __init__(self, w, h, bg=WHITE):
        self.im = Image.new('RGB', (w, h), bg)
        self.d = ImageDraw.Draw(self.im)
        self.w, self.h = w, h

    def t(self, x, y, s, size=18, fill=BLACK, anchor='lm'):
        self.d.text((x, y), str(s), font=ImageFont.load_default(size), fill=fill, anchor=anchor)

    def line(self, *p, fill=BLACK, width=2):
        self.d.line(p, fill=fill, width=width)

    def box(self, x0, y0, x1, y1, fill=None, outline=BLACK, width=2):
        self.d.rectangle([x0, y0, x1, y1], fill=fill, outline=outline, width=width)

    def dot(self, x, y, r, fill=BLACK, outline=None, width=2):
        self.d.ellipse([x - r, y - r, x + r, y + r], fill=fill, outline=outline, width=width)

    def png(self):
        info = PngImagePlugin.PngInfo()
        info.add_text('Comment', CANARY)
        b = io.BytesIO()
        self.im.save(b, 'PNG', pnginfo=info, optimize=True)
        return b.getvalue()


def num(v, **k):
    return {'t': 'num', 'v': v, **k}


def txt(*any_, **k):
    return {'t': 'text', 'any': list(any_), **k}


def lst(*items, **k):
    return {'t': 'list', 'items': [[str(i)] if not isinstance(i, list) else i for i in items], **k}


ABSENT = {'t': 'label', 'v': 'absent'}


# ---- charts and tables

def axes(c, x0, y0, x1, y1, ticks, at, title, fmt=str, side='l'):
    c.t(c.w / 2, 22, title, 20, anchor='mm')
    c.line(x0, y0, x0, y1)
    c.line(x0, y1, x1, y1)
    for v in ticks:
        y = at(v)
        c.line(x0, y, x1, y, fill=LIGHT, width=1)
        c.t(x0 - 8 if side == 'l' else x1 + 8, y, fmt(v), 15, anchor='rm' if side == 'l' else 'lm')


@pic('se-bar-cut', 'the ratio of the bar heights', '2 (bars that look twice as high)', quick=True)
def bar_cut(rng):
    lo = 400
    a, b = rng.choice([(440, 480), (430, 460), (450, 500), (420, 440)])
    others = [rng.randrange(415, 495, 5) for _ in range(3)]
    vals = [others[0], a, others[1], b, others[2]]
    names = ['North', 'East', 'South', 'West', 'Centre']
    c = C(640, 420)
    at = lambda v: 370 - (v - lo) / 120 * 310
    axes(c, 70, 50, 610, 370, range(lo, 521, 20), at, 'Parcels handled per day')
    for i, (n, v) in enumerate(zip(names, vals)):
        x = 100 + i * 102
        c.box(x, at(v), x + 60, 370, fill=BLUE)
        c.t(x + 30, 390, n, 16, anchor='mm')
    return [c.png()], f'By how many percent does the West depot handle more parcels than the East depot? Round to one decimal.', num(round((b - a) / a * 100, 1), tol=0.15)


@pic('se-log', 'a value read as if the axis were linear', '500')
def log_chart(rng):
    ys = [rng.choice([20, 30, 50]), rng.choice([200, 300]), rng.choice([2000, 3000]), rng.choice([5000, 20000, 30000]), rng.choice([50000, 80000])]
    c = C(600, 460)
    at = lambda v: 410 - (math.log10(v) - 1) / 4 * 350
    c.t(300, 22, 'Downloads by year (note the scale)', 20, anchor='mm')
    c.line(80, 50, 80, 410)
    c.line(80, 410, 570, 410)
    for p in range(1, 6):
        c.line(80, at(10 ** p), 570, at(10 ** p), fill=GREY, width=1)
        c.t(72, at(10 ** p), f'{10 ** p:,}', 15, anchor='rm')
        if p < 5:
            for k in range(2, 10):
                c.line(74, at(k * 10 ** p), 80, at(k * 10 ** p), width=1)
    pts = [(120 + i * 105, at(v)) for i, v in enumerate(ys)]
    c.d.line(pts, fill=BLUE, width=3)
    for i, p in enumerate(pts):
        c.dot(*p, 6, fill=BLUE)
        c.t(p[0], 432, 2019 + i, 16, anchor='mm')
    return [c.png()], 'The small marks on the vertical axis are at 2, 3, ... 9 times each power of ten. About how many downloads were there in 2021?', num(ys[2], rel=0.08)


@pic('se-dual', 'read on the left axis', '50')
def dual(rng):
    visitors = [rng.randrange(200, 900, 50) for _ in range(6)]
    temp = [rng.randrange(4, 30, 2) for _ in range(6)]
    i = rng.randrange(1, 5)
    c = C(660, 430)
    la = lambda v: 370 - v / 1000 * 310
    ra = lambda v: 370 - v / 31 * 310 if False else 370 - v / 30 * 310
    c.t(330, 22, 'Museum: visitors (bars, left) and outside temperature (line, right)', 16, anchor='mm')
    c.line(70, 50, 70, 370)
    c.line(590, 50, 590, 370)
    c.line(70, 370, 590, 370)
    for v in range(0, 1001, 200):
        c.t(62, la(v), v, 15, anchor='rm')
    for v in range(0, 31, 6):
        c.t(598, ra(v), f'{v} °C', 15)
    for k in range(6):
        x = 100 + k * 82
        c.box(x, la(visitors[k]), x + 46, 370, fill=PALE)
        c.t(x + 23, 392, MON[k + 2], 16, anchor='mm')
    pts = [(123 + k * 82, ra(t)) for k, t in enumerate(temp)]
    c.d.line(pts, fill=DARK, width=3)
    for p in pts:
        c.dot(*p, 6, fill=DARK)
    return [c.png()], f'What was the outside temperature in {["March", "April", "May", "June", "July", "August"][i]}, in degrees Celsius?', num(temp[i], tol=0.9)


@pic('se-stack', 'the height of the top of the segment', '20')
def stacked(rng):
    data = [[rng.randrange(10, 45, 5) for _ in range(3)] for _ in range(5)]
    i = rng.randrange(5)
    j = max(range(5), key=lambda k: data[k][1]) if False else (i + 2) % 5
    c = C(660, 440)
    at = lambda v: 380 - v / 140 * 320
    axes(c, 60, 50, 500, 380, range(0, 141, 20), at, 'Waste collected, tonnes')
    for k in range(5):
        x, base = 80 + k * 84, 0
        for s, fill in enumerate((DARK, ORANGE, PALE)):
            c.box(x, at(base + data[k][s]), x + 50, at(base), fill=fill, width=1)
            base += data[k][s]
        c.t(x + 25, 402, f'Week {k + 1}', 15, anchor='mm')
    for s, (n, fill) in enumerate((('glass', PALE), ('paper', ORANGE), ('rest', DARK))):
        c.box(520, 80 + s * 34, 542, 102 + s * 34, fill=fill)
        c.t(550, 91 + s * 34, n, 16)
    return [c.png()], f'How many tonnes more or less paper was collected in week {i + 1} than in week {j + 1}? Give the difference as a positive number.', num(abs(data[i][1] - data[j][1]), tol=1)


@pic('se-flip', 'the highest line taken as the best', 'March')
def inverted(rng):
    ranks = rng.sample(range(1, 13), 8)
    c = C(640, 420)
    at = lambda v: 60 + (v - 1) / 11 * 300
    axes(c, 60, 50, 610, 380, range(1, 13), at, "The club's place in the league table, month by month")
    pts = [(90 + i * 70, at(r)) for i, r in enumerate(ranks)]
    c.d.line(pts, fill=BLUE, width=3)
    for i, p in enumerate(pts):
        c.dot(*p, 6, fill=BLUE)
        c.t(p[0], 400, MON[i], 16, anchor='mm')
    worst = max(range(8), key=lambda i: ranks[i])
    full = 'january february march april may june july august'.split()
    return [c.png()], 'In which month did the club stand worst in the table?', txt(f'{full[worst]}|{MON[worst].lower()}', **{'not': [x for i, x in enumerate(full) if i != worst]})


@pic('se-pie', 'taking the unlabelled slice as a quarter', '25 percent of the total', quick=False)
def pie(rng):
    parts = [rng.randrange(12, 30), rng.randrange(10, 26), rng.randrange(8, 20)]
    rest = 100 - sum(parts)
    total = rng.choice([1200, 2400, 3600, 4800])
    c = C(620, 420)
    c.t(310, 22, f'Where the {total:,} euro festival budget goes', 20, anchor='mm')
    a = -90
    for share, fill, name in zip(parts + [rest], (BLUE, ORANGE, DARK, PALE), ('stage', 'food', 'printing', 'everything else')):
        b = a + share * 3.6
        c.d.pieslice([120, 60, 440, 380], a, b, fill=fill, outline=BLACK, width=2)
        m = math.radians((a + b) / 2)
        label = f'{share} %' if name != 'everything else' else '?'
        c.t(280 + 185 * math.cos(m), 220 + 185 * math.sin(m), label, 18, anchor='mm')
        a = b
    for s, (n, fill) in enumerate(zip(('stage', 'food', 'printing', 'everything else'), (BLUE, ORANGE, DARK, PALE))):
        c.box(470, 300 + s * 28, 488, 318 + s * 28, fill=fill)
        c.t(495, 309 + s * 28, n, 15)
    return [c.png()], 'How many euros go to "everything else"?', num(total * rest / 100, tol=1)


def table(c, x, y, widths, rows, size=17, h=34):
    for r, row in enumerate(rows):
        cx = x
        for w, cell in zip(widths, row):
            c.box(cx, y + r * h, cx + w, y + (r + 1) * h, fill=LIGHT if r == 0 else None, width=1)
            c.t(cx + 8, y + r * h + h / 2, cell, size)
            cx += w


@pic('se-table', 'estimates counted, or the unit "thousands" missed', '100')
def units_table(rng):
    towns = ['Aldbach', 'Brenn', 'Corva', 'Dellmar', 'Eschau', 'Ferno']
    vals = [rng.randrange(12, 95) / 10 for _ in towns]
    est = rng.sample(range(6), 2)
    rows = [['Town', 'Households (thousands)', 'Source']] + [[t, f'{v}{" *" if i in est else ""}', rng.choice(['census', 'register'])] for i, (t, v) in enumerate(zip(towns, vals))]
    c = C(600, 340)
    table(c, 30, 30, [160, 240, 140], rows)
    c.t(30, 300, '* estimate, not counted', 14, GREY)
    got = round(sum(v for i, v in enumerate(vals) if i not in est) * 1000)
    return [c.png()], 'How many households do the counted (not estimated) figures add up to?', num(got, tol=1)


@pic('se-fare', 'the wrong row or the child fare', '10')
def fare(rng):
    zones = [1, 2, 3, 4]
    base = [rng.randrange(20, 30) / 10, 0, 0, 0]
    for i in range(1, 4):
        base[i] = round(base[i - 1] + rng.randrange(7, 16) / 10, 1)
    rows = [['Zones', 'Single', 'Day pass', 'Child single']] + [[z, f'{b:.2f}', f'{b * 2.5:.2f}', f'{b / 2:.2f}'] for z, b in zip(zones, base)]
    c = C(560, 260)
    table(c, 30, 30, [90, 120, 140, 150], rows)
    c.t(30, 230, 'Day pass: any number of rides for one person. Prices in euros.', 14, GREY)
    pay = 2 * min(3 * base[2], base[2] * 2.5) + 2 * min(3 * base[2] / 2, base[2] * 2.5)
    return [c.png()], 'Two adults and two children each make three rides of 3 zones on one day. There is no child day pass (a child may use a day pass at its full price). What is the lowest total price in euros?', num(round(pay, 2), tol=0.011)


# ---- receipts

def receipt(rng, items, total, extra=(), title='CORNER MARKET'):
    c = C(380, 150 + 30 * (len(items) + len(extra)) + 60, (250, 248, 240))
    c.t(190, 30, title, 22, anchor='mm')
    c.t(190, 58, f'14.0{rng.randint(1, 9)}.2026  1{rng.randint(0, 7)}:{rng.randint(10, 59)}', 14, GREY, 'mm')
    y = 100
    for name, q, unit, line in items:
        c.t(20, y, name, 16)
        c.t(230, y, f'{q} x {unit:.2f}', 15, anchor='rm')
        c.t(360, y, f'{line:.2f}', 16, anchor='rm')
        y += 30
    c.line(20, y - 8, 360, y - 8, width=1)
    c.t(20, y + 14, 'TOTAL EUR', 20)
    c.t(360, y + 14, f'{total:.2f}', 20, anchor='rm')
    y += 48
    for label, value in extra:
        c.t(20, y, label, 16)
        c.t(360, y, value, 16, anchor='rm')
        y += 30
    return c


def basket(rng, n):
    names = rng.sample(['Bread', 'Oat milk', 'Apples', 'Coffee', 'Eggs', 'Rice', 'Butter', 'Soap', 'Tomatoes', 'Cheese', 'Noodles', 'Juice'], n)
    out = []
    for name in names:
        q, u = rng.randint(1, 4), rng.randrange(45, 495, 10) / 100
        out.append((name, q, u, round(q * u, 2)))
    return out


@pic('se-sum', 'trusting the printed total', '0', quick=True)
def wrong_sum(rng):
    it = basket(rng, 7)
    true = round(sum(x[3] for x in it), 2)
    d = rng.choice([1.0, 2.0, 0.9, 1.1])
    return [receipt(rng, it, true + d).png()], 'Check this receipt. By how many euros is the printed total higher than the sum of the lines?', num(d, tol=0.001)


@pic('se-line', 'another line, or "none"', 'Bread')
def wrong_line(rng):
    it = basket(rng, 8)
    k = rng.randrange(8)
    it[k] = (it[k][0], rng.randint(3, 4), it[k][2], 0)
    it[k] = (*it[k][:3], round((it[k][1] - 1) * it[k][2], 2))
    it = [x if i == k else x for i, x in enumerate(it)]
    total = round(sum(x[3] for x in it), 2)
    return [receipt(rng, it, total).png()], 'One line of this receipt is calculated wrongly. Which article is it?', txt(it[k][0].lower(), **{'not': [x[0].lower() for i, x in enumerate(it) if i != k]})


@pic('se-change', 'the printed change', '0')
def change(rng):
    it = basket(rng, 5)
    total = round(sum(x[3] for x in it), 2)
    given = 50.0
    printed = round(given - total - 1.0, 2)
    return [receipt(rng, it, total, [('Cash', f'{given:.2f}'), ('Change', f'{printed:.2f}')]).png()], 'How many euros of change should the customer really have received?', num(round(given - total, 2), tol=0.001)


@pic('se-discount', 'the discount taken off everything', '10')
def discount(rng):
    it = basket(rng, 6)
    total = round(sum(x[3] for x in it), 2)
    k = max(range(6), key=lambda i: it[i][3])
    c = receipt(rng, it, total, [('Member card:', '20 % off'), (f'  (not on {it[k][0]})', '')])
    due = round(total - round((total - it[k][3]) * 0.2, 2), 2)
    return [c.png()], 'The total printed is before the member discount. How much is to be paid, in euros?', num(due, tol=0.006)


# ---- screens

def window(c, x, y, w, h, title):
    c.box(x, y, x + w, y + h, fill=(246, 246, 248), outline=DARK)
    c.box(x, y, x + w, y + 34, fill=DARK, outline=DARK)
    c.t(x + 12, y + 17, title, 16, WHITE)
    for i in range(3):
        c.dot(x + w - 18 - i * 22, y + 17, 6, fill=LIGHT)


@pic('se-error', 'the port in the big message', '8080', quick=True)
def error(rng):
    a, b = rng.sample([3000, 8000, 8081, 5173, 9000, 4200], 2)
    c = C(720, 420, (200, 204, 214))
    window(c, 20, 20, 680, 380, 'Devserver - log')
    lines = [f'12:01:0{i} {m}' for i, m in enumerate([f'reading config (port = {a})', 'plugins loaded: 4', f'PORT={b} found in the environment, it overrides the config', 'starting server ...', 'ERROR: address already in use', 'shutting down'])]
    for i, s in enumerate(lines):
        c.t(40, 80 + i * 24, s, 15, DARK)
    c.box(200, 250, 520, 370, fill=WHITE, outline=BLACK)
    c.t(360, 280, 'Could not start', 20, anchor='mm')
    c.t(360, 310, 'The port is taken by another program.', 15, anchor='mm')
    c.box(310, 330, 410, 360, fill=BLUE)
    c.t(360, 345, 'OK', 16, WHITE, 'mm')
    return [c.png()], 'Which port number did the server try to use when it failed?', num(b)


@pic('se-trace', 'the last line number (inside the library)', '42')
def trace(rng):
    mine, lib, other = rng.randint(20, 90), rng.randint(300, 900), rng.randint(100, 250)
    c = C(760, 330, (24, 26, 32))
    rows = ['$ python3 report.py', 'Traceback (most recent call last):', f'  File "report.py", line {other}, in <module>', '    main()', f'  File "report.py", line {mine}, in main', '    total = stats.mean(values)',
            f'  File "/usr/lib/python3/statistics.py", line {lib}, in mean', "    raise StatisticsError('mean requires at least one data point')", 'statistics.StatisticsError: mean requires at least one data point']
    for i, s in enumerate(rows):
        c.t(20, 28 + i * 34, s, 17, (225, 228, 235))
    return [c.png()], 'On which line of report.py is the call that directly led into the library code that raised the error?', num(mine)


def settings(rows):
    c = C(420, 60 + 44 * len(rows))
    c.t(20, 28, 'Settings', 22)
    for i, (name, value) in enumerate(rows):
        y = 76 + i * 44
        c.line(20, y - 22, 400, y - 22, fill=LIGHT, width=1)
        c.t(20, y, name, 17)
        if value in (True, False):
            c.d.rounded_rectangle([340, y - 13, 396, y + 13], 13, fill=BLUE if value else LIGHT, outline=DARK)
            c.dot(383 if value else 353, y, 10, fill=WHITE, outline=DARK)
        else:
            c.t(396, y, value, 17, GREY, 'rm')
    return c


@pic('se-two-settings', 'one of the changes missed', 'Notifications', quick=True)
def two_settings(rng):
    rows = [['Wi-Fi only downloads', True], ['Notifications', True], ['Dark theme', False], ['Text size', 'Medium'], ['Auto-play video', False], ['Language', 'English'], ['Share usage data', False], ['Sync interval', '15 min'], ['Lock after', '2 min'], ['Show previews', True]]
    new = [list(r) for r in rows]
    k = rng.sample([0, 2, 4, 6, 9], 2)
    for i in k:
        new[i][1] = not new[i][1]
    j = rng.choice([7, 8])
    new[j][1] = {7: '30 min', 8: '5 min'}[j]
    changed = sorted(k + [j])
    keys = {0: 'wi ?fi', 2: 'dark', 4: 'auto ?play', 6: 'usage|share', 7: 'sync', 8: 'lock', 9: 'previews?'}
    return [settings(rows).png(), settings(new).png()], 'The first picture shows the settings before an update, the second after it. Which settings are different? Name all of them.', lst(*[[keys[i] + '.*'] for i in changed])


@pic('se-chat', 'the first time named', '18:00')
def chat(rng):
    who = rng.sample(NAMES, 3)
    t0 = rng.choice([17, 18])
    msgs = [(who[0], f'Are we still on for tonight at {t0}:00?'), (who[1], 'yes!'), (who[2], f'I can only make {t0}:45, my shift runs long'), (who[0], "ok, let's all say a quarter past the next hour then"), (who[1], 'fine by me'), (who[2], 'same'),
            (who[1], 'oh no. my bus is cancelled, the next one gets me there 25 minutes after that'), (who[0], "no problem, we'll wait for you before ordering"), (who[2], 'booked the table for 15 minutes before you all get there, to be safe')]
    c = C(1080, 2340, (236, 229, 221))
    c.box(0, 0, 1080, 170, fill=DARK, outline=DARK)
    c.t(60, 105, 'Dinner crew', 56, WHITE)
    y = 220
    for i, (w, m) in enumerate(msgs):
        words, rows = m.split(), ['']
        for word in words:
            if len(rows[-1]) + len(word) > 32:
                rows.append('')
            rows[-1] += (' ' if rows[-1] else '') + word
        h = 100 + 52 * len(rows)
        c.d.rounded_rectangle([40, y, 960, y + h], 30, fill=WHITE)
        c.t(75, y + 45, w, 38, BLUE)
        for k, r in enumerate(rows):
            c.t(75, y + 98 + k * 52, r, 40)
        c.t(935, y + h - 25, f'14:{10 + i * 3}', 30, GREY, 'rm')
        y += h + 18
    assert y < c.h
    final = (t0 + 1) * 60 + 15 + 25
    return [c.png()], f'At what time does {who[1]} now expect to arrive?', {'t': 'time', 'v': f'{final // 60}:{final % 60:02}', 'h12': True}


@pic('se-small', 'a digit of the tiny print misread', '2027-03-01')
def small_text(rng):
    y, m, d = 2027, rng.choice([4, 6, 9]), rng.randint(27, 29)
    c = C(900, 520)
    c.box(40, 40, 860, 480, width=3)
    c.t(450, 130, 'OAT DRINK', 72, anchor='mm')
    c.t(450, 210, 'barista  -  1 litre', 30, GREY, 'mm')
    c.t(70, 420, f'packed {d:02}.{m - 1:02}.{y}  batch L{rng.randint(1000, 9999)}', 11)
    c.t(70, 440, f'best before {d:02}.{m:02}.{y}   once opened use within 4 days', 11)
    return [c.png()], 'The carton is opened on the last day of its "best before" date. Until which date, at the latest, should it be used up, going by the label?', {'t': 'date', 'v': (datetime.date(y, m, d) + datetime.timedelta(days=4)).isoformat()}


# ---- plans, maps, networks

@pic('se-plan-area', 'the area of the whole flat or wrong wall', '12')
def plan(rng):
    W, H = rng.randrange(90, 115, 5) / 10, rng.randrange(65, 80, 5) / 10
    a, b = rng.randrange(35, 50, 5) / 10, rng.randrange(25, 40, 5) / 10
    bath = rng.randrange(20, 30, 5) / 10
    s, x0, y0 = 62, 60, 60
    c = C(int(W * s) + 130, int(H * s) + 130)
    X = lambda v: x0 + v * s
    Y = lambda v: y0 + v * s
    c.box(X(0), Y(0), X(W), Y(H), width=5)
    c.line(X(a), Y(0), X(a), Y(H), width=4)
    c.line(X(0), Y(b), X(a), Y(b), width=4)
    c.line(X(W - bath), Y(0), X(W - bath), Y(bath), width=4)
    c.line(X(W - bath), Y(bath), X(W), Y(bath), width=4)
    for n, x, y in (('Bedroom', a / 2, b / 2), ('Kitchen', a / 2, (b + H) / 2), ('Living room', (a + W) / 2, (H + bath) / 2), ('Bath', W - bath / 2, bath / 2)):
        c.t(X(x), Y(y), n, 18, anchor='mm')
    c.t(X(W / 2), 25, f'{W:.1f} m', 18, anchor='mm')
    c.t(25, Y(H / 2), f'{H:.1f} m', 18, anchor='mm') if False else c.t(8, Y(H) + 40, f'outer height {H:.1f} m', 18)
    c.t(X(a / 2), Y(0) + 16, f'{a:.1f} m', 16, anchor='mm')
    c.t(X(0) + 30, Y(b / 2) + 30, f'{b:.1f} m', 16, anchor='mm')
    c.t(X(W - bath / 2), Y(bath) - 16, f'{bath:.1f} x {bath:.1f} m', 14, anchor='mm')
    living = (W - a) * H - bath * bath
    return [c.png()], 'Walls are thin lines of no width for this purpose. How large is the living room, in square metres?', num(round(living, 2), tol=0.06)


@pic('se-doors', 'a wall counted as a door', '2')
def doors(rng):
    cols, rows = 4, 3
    names = rng.sample(['Hall', 'Office', 'Store', 'Lab', 'Library', 'Kitchen', 'Studio', 'Archive', 'Lounge', 'Workshop', 'Server', 'Clinic'], 12)
    cells = [(x, y) for y in range(rows) for x in range(cols)]
    pairs = [(a, b) for a in cells for b in cells if a < b and abs(a[0] - b[0]) + abs(a[1] - b[1]) == 1]
    while True:
        open_ = rng.sample(pairs, 12)
        dist = {cells[0]: 0}
        for _ in range(12):
            for a, b in open_:
                for u, v in ((a, b), (b, a)):
                    if u in dist and dist.get(v, 99) > dist[u] + 1:
                        dist[v] = dist[u] + 1
        if len(dist) == 12 and dist[cells[-1]] >= 7:
            break
    s = 150
    c = C(cols * s + 40, rows * s + 40)
    for i, (x, y) in enumerate(cells):
        c.box(20 + x * s, 20 + y * s, 20 + (x + 1) * s, 20 + (y + 1) * s, width=4)
        c.t(20 + x * s + s / 2, 20 + y * s + s / 2, names[i], 18, anchor='mm')
    for a, b in open_:
        if a[0] != b[0]:
            x, y = 20 + b[0] * s, 20 + a[1] * s + s / 2 + 30
            c.line(x, y - 22, x, y + 22, fill=WHITE, width=12)
        else:
            x, y = 20 + a[0] * s + s / 2 + 30, 20 + b[1] * s
            c.line(x - 22, y, x + 22, y, fill=WHITE, width=12)
    return [c.png()], f'Gaps in the walls are doors. What is the smallest number of doors you must go through to get from the {names[0]} to the {names[-1]}?', num(dist[cells[-1]])


@pic('se-route', 'diagonal or block length miscounted', '500')
def route(rng):
    c = C(760, 560)
    s = 60
    for i in range(12):
        c.line(40 + i * s, 40, 40 + i * s, 460, fill=LIGHT)
    for j in range(8):
        c.line(40, 40 + j * s, 700, 40 + j * s, fill=LIGHT)
    while True:  # a stretch may cross an earlier one, never run along it, touch it with an end or meet a corner
        pts = [(rng.randint(0, 2), rng.randint(5, 7))]
        horiz, length, straight, corners = True, 0, set(), {pts[0]}
        for k in range(7):
            x, y = pts[-1]
            old = x if horiz else y
            v = rng.choice([v for v in (range(12) if horiz else range(8)) if 2 <= abs(v - old) <= 5])
            step = 1 if v > old else -1
            walk = [(i, y) if horiz else (x, i) for i in range(old + step, v + step, step)]
            inner, end = walk[:-1], walk[-1]
            if any(p in corners or (p, horiz) in straight for p in inner) or end in corners or (end, True) in straight or (end, False) in straight:
                break
            straight |= {(p, horiz) for p in inner}
            corners.add(end)
            length += len(walk)
            pts.append(end)
            horiz = not horiz
        else:
            break
    xy = [(40 + x * s, 40 + y * s) for x, y in pts]
    c.d.line(xy, fill=BLUE, width=6)
    c.dot(*xy[0], 11, fill=WHITE, outline=BLACK, width=4)
    c.box(xy[-1][0] - 10, xy[-1][1] - 10, xy[-1][0] + 10, xy[-1][1] + 10, fill=BLACK)
    c.line(40, 510, 40 + 2 * s, 510, width=5)
    c.t(40 + 2 * s + 12, 510, '= 250 metres', 20)
    c.t(400, 510, 'circle: start    square: end', 18)
    return [c.png()], 'How long is the drawn route from start to end, in metres? The route goes straight on wherever it crosses itself.', num(length * 125, tol=1, units=[['m|met(?:er|re)s?', 1], ['km', 1000]])


@pic('se-walkmap', 'one turn taken to the wrong side', 'the library')
def walkmap(rng):
    names = rng.sample(['Bakery', 'Bank', 'Cinema', 'Depot', 'Gym', 'Hotel', 'Library', 'Museum', 'Pharmacy', 'School', 'Temple', 'Theatre', 'Zoo', 'Market', 'Church', 'Office'], 16)
    s = 150
    c = C(4 * s + 80, 4 * s + 100, (245, 243, 236))
    for i in range(5):
        c.line(40 + i * s, 40, 40 + i * s, 40 + 4 * s, fill=GREY, width=22)
        c.line(40, 40 + i * s, 40 + 4 * s, 40 + i * s, fill=GREY, width=22)
    for i, n in enumerate(names):
        x, y = i % 4, i // 4
        c.box(40 + x * s + 28, 40 + y * s + 40, 40 + x * s + s - 28, 40 + y * s + s - 40, fill=WHITE)
        c.t(40 + x * s + s / 2, 40 + y * s + s / 2, n, 18, anchor='mm')
    c.t(c.w / 2, c.h - 22, 'north is up;  S marks the start', 18, anchor='mm')
    DIR = [(0, -1), (1, 0), (0, 1), (-1, 0)]
    while True:
        p, d, says = (2, 4), 0, []
        for _ in range(5):
            turn = rng.choice([1, -1, 0])
            nd = (d + turn) % 4
            n = rng.randint(1, 2)
            q = (p[0] + DIR[nd][0] * n, p[1] + DIR[nd][1] * n)
            if not (0 <= q[0] <= 4 and 0 <= q[1] <= 4):
                break
            says.append(f'{ {1: "turn right", -1: "turn left", 0: "go straight on"}[turn]} and walk {n} block{"s" if n > 1 else ""}')
            p, d = q, nd
        else:
            # the block ahead on the right hand
            r = DIR[(d + 1) % 4]
            f = DIR[d]
            bx, by = p[0] + (f[0] + r[0]) * 0.5, p[1] + (f[1] + r[1]) * 0.5
            if 0 < bx < 4 and 0 < by < 4:
                break
    c.dot(40 + 2 * s, 40 + 4 * s, 16, fill=BLUE)
    c.t(40 + 2 * s, 40 + 4 * s, 'S', 20, WHITE, 'mm')
    target = names[int(by) * 4 + int(bx)]
    return [c.png()], 'You start at S facing north. ' + '; then '.join(says).capitalize() + '. You stop at a crossing. Which building is on the block diagonally ahead of you to your right?', txt(target.lower(), **{'not': [n.lower() for n in names if n != target]})


@pic('se-metro', 'the fewest stops without counting changes', '5')
def metro(rng):
    pos = {k: v for k, v in zip('ABCDEFGHIJKLMNOP', [(60, 100), (170, 100), (280, 100), (390, 100), (500, 100), (610, 100), (170, 220), (280, 220), (390, 220), (500, 220), (60, 340), (170, 340), (280, 340), (390, 340), (500, 340), (610, 340)])}
    lines = [('1', 'ABCDEF', BLUE, 9), ('2', 'KLMNOP', ORANGE, 9), ('3', 'AGHIJF', DARK, 5), ('4', 'KGBCHM', PALE, 9)]
    c = C(690, 450)
    for n, stops, col, w in lines:
        c.d.line([pos[s] for s in stops], fill=col, width=w)
    for k, p in pos.items():
        c.dot(*p, 13, fill=WHITE, outline=BLACK, width=3)
        c.t(p[0], p[1], k, 16, anchor='mm')
    for i, (n, stops, col, w) in enumerate(lines):
        c.line(40 + i * 160, 420, 90 + i * 160, 420, fill=col, width=w)
        c.t(100 + i * 160, 420, f'line {n}', 16)
    edges = [(a, b, n) for n, stops, *_ in lines for a, b in zip(stops, stops[1:])]
    start, end = 'M', 'E'
    best = {}
    import heapq
    q = [(0, start, '')]
    while q:
        t, at, ln = heapq.heappop(q)
        if (at, ln) in best:
            continue
        best[at, ln] = t
        for a, b, n in edges:
            v = b if a == at else a if b == at else None
            if v:
                heapq.heappush(q, (t + 2 + (6 if ln and n != ln else 0), v, n))
    fastest = min(t for (at, _), t in best.items() if at == end)
    return [c.png()], f'Each ride from one station to the next takes 2 minutes, each change of line takes 6 minutes. What is the shortest travel time from station {start} to station {end}, in minutes? Start on any line.', num(fastest, units=[['min(?:utes?)?', 1]])


# ---- clocks and gauges

def hand(c, cx, cy, deg, length, width, fill=BLACK, tail=0):
    a = math.radians(deg - 90)
    c.line(cx - tail * math.cos(a), cy - tail * math.sin(a), cx + length * math.cos(a), cy + length * math.sin(a), fill=fill, width=width)


@pic('se-clock', 'hour and minute hand swapped, or the hour one too high', '10:10', quick=True)
def clock(rng):
    h, m, s = rng.randint(1, 11), rng.choice([47, 52, 56]), rng.randrange(5, 55, 5)
    c = C(420, 420)
    c.dot(210, 210, 190, fill=WHITE, outline=BLACK, width=6)
    for i in range(60):
        hand(c, 210, 210, i * 6, 180, 4 if i % 5 == 0 else 1)
        c.dot(210, 210, 160 if i % 5 == 0 else 172, fill=WHITE)
    hand(c, 210, 210, h * 30 + m / 2, 95, 9)
    hand(c, 210, 210, m * 6 + s / 10, 145, 6)
    hand(c, 210, 210, s * 6, 160, 2, fill=BLUE, tail=30)
    c.dot(210, 210, 8)
    return [c.png()], 'The clock has no numbers; twelve is at the top. What time does it show, in hours and minutes?', {'t': 'time', 'v': f'{h}:{m:02}', 'h12': True}


@pic('se-gauge', 'read as if the scale were even', '50')
def gauge(rng):
    marks = [0, 1, 2, 5, 10, 20, 50]
    k = rng.randint(2, 4)
    frac = rng.choice([0.4, 0.6])
    val = marks[k] + (marks[k + 1] - marks[k]) * frac
    c = C(520, 340)
    cx, cy = 260, 290
    ang = lambda i: -90 + i * 30
    c.d.arc([cx - 220, cy - 220, cx + 220, cy + 220], 180, 360, fill=BLACK, width=4)
    for i, v in enumerate(marks):
        a = math.radians(ang(i) - 90)
        c.line(cx + 200 * math.cos(a), cy + 200 * math.sin(a), cx + 220 * math.cos(a), cy + 220 * math.sin(a), width=4)
        c.t(cx + 245 * math.cos(a), cy + 245 * math.sin(a), v, 20, anchor='mm')
    for i in range(6):
        for j in range(1, 5):
            a = math.radians(ang(i + j / 5) - 90)
            c.line(cx + 210 * math.cos(a), cy + 210 * math.sin(a), cx + 220 * math.cos(a), cy + 220 * math.sin(a), width=1)
    hand(c, cx, cy, ang(k + frac), 185, 5)
    c.dot(cx, cy, 10)
    c.t(cx, cy - 80, 'bar', 22, anchor='mm')
    return [c.png()], 'Between two numbered marks the scale is divided evenly into five steps. What pressure does the needle show, in bar?', num(round(val, 2), tol=(marks[k + 1] - marks[k]) * 0.09)


@pic('se-meter', 'dials read all the same way round, or rounded up', '5000')
def meter(rng):
    digits = [rng.randint(1, 8), 9 if rng.random() < 0.5 else rng.randint(1, 8), rng.choice([0, 1]), rng.randint(2, 8)]
    value = int(''.join(map(str, digits)))
    c = C(760, 260)
    c.t(380, 24, 'Electricity meter  (kWh)', 20, anchor='mm')
    for i, place in enumerate((1000, 100, 10, 1)):
        cx, cy, sign = 110 + i * 180, 140, 1 if i % 2 == 0 else -1
        c.dot(cx, cy, 72, fill=WHITE, outline=BLACK, width=3)
        for d in range(10):
            a = math.radians(sign * d * 36 - 90)
            c.t(cx + 56 * math.cos(a), cy + 56 * math.sin(a), d, 16, anchor='mm')
        pos = (value / place) % 10
        hand(c, cx, cy, sign * pos * 36, 46, 4)
        c.dot(cx, cy, 6)
        c.t(cx, 232, f'x {place}', 16, anchor='mm')
    return [c.png()], 'This is a meter with four dials. Note that the numbers run clockwise on some dials and anticlockwise on others. A pointer between two numbers counts as the lower one (between 9 and 0 it counts as 9). What is the reading?', num(value)


@pic('se-thermo', 'one tick taken as one degree', '20', 'medium')
def thermo(rng):
    v = -rng.choice([3, 4, 6, 7, 8]) * 2
    c = C(260, 520)
    at = lambda t: 440 - (t + 20) * 9
    c.box(100, at(22), 130, 450, fill=WHITE)
    c.dot(115, 465, 28, fill=DARK)
    c.box(108, at(v), 122, 450, fill=DARK, outline=DARK)
    for t in range(-20, 21, 2):
        c.line(132, at(t), 150 if t % 10 == 0 else 142, at(t))
        if t % 10 == 0:
            c.t(158, at(t), t, 20)
    c.t(115, 25, '°C', 24, anchor='mm')
    return [c.png()], 'What temperature does the thermometer show, in degrees Celsius?', num(v, tol=0.4)


# ---- counting

@pic('se-circles', 'hidden circles missed', '20')
def circles(rng):
    c = C(560, 440)
    placed = []
    n = rng.randint(17, 24)
    while len(placed) < n:
        x, y, r = rng.randint(70, 490), rng.randint(70, 370), rng.randint(28, 52)
        if all(math.hypot(x - a, y - b) > 0.55 * max(r, s) + 8 for a, b, s in placed):
            placed.append((x, y, r))
    for x, y, r in placed:
        c.dot(x, y, r, fill=None, outline=BLACK, width=3)
    return [c.png()], 'How many circles are drawn in this picture?', num(n)


@pic('se-shapes', 'squares or hollow shapes counted in', '5', quick=True)
def shapes(rng):
    while True:
        c = C(640, 480)
        cells = rng.sample([(x, y) for x in range(8) for y in range(6)], 38)
        count = 0
        for x, y in cells:
            cx, cy = 45 + x * 78 + rng.randint(-8, 8), 45 + y * 78 + rng.randint(-8, 8)
            kind, col, fill = rng.choice(['tri', 'tri', 'square', 'circle']), rng.choice([BLUE, ORANGE]), rng.random() < 0.6
            a = rng.uniform(0, 6.28)
            if kind == 'circle':
                c.dot(cx, cy, 24, fill=col if fill else WHITE, outline=col, width=4)
            else:
                n = 3 if kind == 'tri' else 4
                pts = [(cx + 30 * math.cos(a + i * 6.2832 / n), cy + 30 * math.sin(a + i * 6.2832 / n)) for i in range(n)]
                c.d.polygon(pts, fill=col if fill else WHITE, outline=col, width=4)
            count += kind == 'tri' and col == BLUE and fill
        if count >= 7:
            break
    return [c.png()], 'How many filled blue triangles are there? (Outlines only do not count; the other colour is orange.)', num(count)


@pic('se-cross', 'a crossing missed or two close ones merged', '10')
def cross(rng):
    def inter(p, q, r, s):
        d = lambda a, b, c: (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])
        if d(p, q, r) * d(p, q, s) < 0 and d(r, s, p) * d(r, s, q) < 0:
            t = d(r, s, p) / (d(r, s, p) - d(r, s, q))
            return (p[0] + t * (q[0] - p[0]), p[1] + t * (q[1] - p[1]))
    while True:
        segs = [((40, rng.randint(40, 400)), (560, rng.randint(40, 400))) for _ in range(4)] + [((rng.randint(40, 560), 30), (rng.randint(40, 560), 410)) for _ in range(3)]
        hits = [h for i, (p, q) in enumerate(segs) for r, s in segs[i + 1:] if (h := inter(p, q, r, s))]
        if 11 <= len(hits) <= 17 and all(math.dist(a, b) > 16 for i, a in enumerate(hits) for b in hits[i + 1:]):
            break
    c = C(600, 440)
    for p, q in segs:
        c.line(*p, *q, width=3)
    return [c.png()], 'Seven straight lines are drawn. At how many points do two lines cross?', num(len(hits))


@pic('se-blocks', 'hidden cubes left out', '12')
def cubes(rng):
    while True:
        h = [[0] * 4 for _ in range(4)]
        for y in range(4):
            for x in range(4):
                top = min(h[y - 1][x] if y else 4, h[y][x - 1] if x else 4)
                h[y][x] = rng.randint(0, top)
        total = sum(map(sum, h))
        if 18 <= total <= 34 and h[0][0] >= 3:
            break
    c = C(600, 520)
    U, V, Z = (48, 28), (-48, 28), 52
    for y in range(4):
        for x in range(4):
            for z in range(h[y][x]):
                P = lambda i, j, k: (300 + i * U[0] + j * V[0], 230 + i * U[1] + j * V[1] - k * Z)
                for face, col in (([P(x, y, z + 1), P(x + 1, y, z + 1), P(x + 1, y + 1, z + 1), P(x, y + 1, z + 1)], (235, 240, 250)), ([P(x + 1, y, z), P(x + 1, y + 1, z), P(x + 1, y + 1, z + 1), P(x + 1, y, z + 1)], (120, 140, 180)), ([P(x, y + 1, z), P(x + 1, y + 1, z), P(x + 1, y + 1, z + 1), P(x, y + 1, z + 1)], (175, 190, 220))):
                    c.d.polygon(face, fill=col, outline=BLACK, width=2)
    return [c.png()], 'Cubes are stacked from the floor into the corner of a room: no cube floats, and hidden positions are filled wherever a cube above or in front needs them. No column is taller than a column behind it. How many cubes are there, counting the hidden ones?', num(total)


# ---- handwriting

GLYPHS = {'A': '06 20 46;13 33', 'B': '00 06 36 45 34 23 03;23 32 41 30 00', 'C': '41 30 10 01 05 16 36 45', 'D': '00 06 26 44 42 20 00', 'E': '40 00 06 46;03 33', 'F': '40 00 06;03 33', 'G': '41 30 10 01 05 16 36 45 43 23',
          'H': '00 06;40 46;03 43', 'I': '10 30;20 26;16 36', 'J': '30 35 26 16 05', 'K': '00 06;40 03 46', 'L': '00 06 46', 'M': '06 00 23 40 46', 'N': '06 00 46 40', 'O': '10 30 41 45 36 16 05 01 10', 'P': '06 00 30 41 42 33 03',
          'Q': '10 30 41 45 36 16 05 01 10;24 46', 'R': '06 00 30 41 42 33 03;23 46', 'S': '41 30 10 01 02 13 33 44 45 36 16 05', 'T': '00 40;20 26', 'U': '00 05 16 36 45 40', 'V': '00 26 40', 'W': '00 16 23 36 40', 'X': '00 46;40 06',
          'Y': '00 23 40;23 26', 'Z': '00 40 06 46', '0': '10 30 41 45 36 16 05 01 10', '1': '11 20 26;16 36', '2': '01 10 30 41 42 06 46', '3': '01 10 30 41 42 33 13;33 44 45 36 16 05', '4': '36 30 04 44', '5': '40 00 03 33 44 45 36 06',
          '6': '40 10 01 05 16 36 45 44 33 03', '7': '00 40 16', '8': '10 30 41 42 33 13 02 01 10;13 04 05 16 36 45 44 33', '9': '43 13 02 01 10 30 41 45 36 06', '.': '26 25', ',': '25 17', ':': '22 23;25 26', '-': '13 33', '+': '13 33;22 24', '=': '12 32;14 34', '/': '40 06', '!': '20 24;25 26', '?': '01 10 30 41 42 23 24;25 26', ' ': ''}


def scrawl(c, rng, x, y, s, size=5, strike=False):
    start = x
    for ch in s.upper():
        slant = rng.uniform(0.05, 0.22)
        dy = rng.uniform(-size * 0.4, size * 0.4)
        for stroke in GLYPHS[ch].split(';'):
            pts = [(x + int(p[0]) * size + (6 - int(p[1])) * slant * size + rng.uniform(-1.2, 1.2), y + dy + int(p[1]) * size + rng.uniform(-1.2, 1.2)) for p in stroke.split()]
            if len(pts) > 1:
                c.d.line(pts, fill=(35, 45, 110), width=max(2, size // 2), joint='curve')
        x += size * (3.2 if ch in '.,: ' else 5.8)
    if strike:
        c.line(start - 4, y + size * 3 + rng.randint(-3, 3), x, y + size * 3 + rng.randint(-3, 3), fill=(35, 45, 110), width=3)
    return x


def paper(w, h):
    c = C(w, h, (252, 249, 225))
    for y in range(70, h, 48):
        c.line(0, y, w, y, fill=(180, 200, 230), width=1)
    return c


@pic('se-hand-list', 'crossed-out lines or old numbers counted', '10')
def hand_list(rng):
    c = paper(620, 520)
    items = rng.sample(['MILK', 'BREAD', 'RICE', 'TEA', 'SOAP', 'EGGS', 'JAM', 'OIL', 'NUTS', 'SALT'], 7)
    crossed = rng.sample(range(7), 2)
    fix = rng.choice([i for i in range(7) if i not in crossed])
    total = 0
    scrawl(c, rng, 40, 25, 'SHOPPING', 6)
    for i, it in enumerate(items):
        y = 90 + i * 58
        n = rng.randint(2, 9)
        scrawl(c, rng, 40, y, it, 5, i in crossed)
        x = scrawl(c, rng, 300, y, str(n), 5, i in crossed or i == fix)
        if i == fix:
            m = rng.choice([v for v in range(2, 10) if v != n])
            scrawl(c, rng, x + 30, y - 6, str(m), 5)
            n = m
        total += 0 if i in crossed else n
    return [c.png()], 'This is a shopping list with the number wanted of each thing. Crossed-out entries no longer count, and a corrected number replaces the old one. How many items are to be bought in total?', num(total)


@pic('se-hand-sum', 'saying the sum is right', '100')
def hand_sum(rng):
    nums = [rng.randint(105, 989) for _ in range(4)]
    wrong = sum(nums) + rng.choice([-10, 10, 100, -100])
    c = paper(420, 440)
    for i, n in enumerate(nums):
        scrawl(c, rng, 180, 50 + i * 62, str(n), 7)
    scrawl(c, rng, 100, 236, '+', 7)
    c.line(90, 300, 360, 300 + rng.randint(-5, 5), fill=(35, 45, 110), width=4)
    scrawl(c, rng, 150 if wrong > 999 else 180, 330, str(wrong), 7)
    return [c.png()], 'Somebody added these numbers by hand. What is the correct total?', num(sum(nums))


@pic('se-hand-note', 'the first date, before the correction', '12 May')
def hand_note(rng):
    d = rng.randint(8, 19)
    c = paper(760, 340)
    for i, (s, strike) in enumerate((('DEAR NEIGHBOUR,', False), (f'THE WATER WILL BE OFF ON {d} JUNE', False), (f'NO, SORRY: {d + 7} JUNE, FROM 9 TO 13', False), ('AND AGAIN 2 DAYS AFTER THAT,', False), ('SAME HOURS.  THANK YOU!', False))):
        scrawl(c, rng, 30, 30 + i * 60, s, 4)
    return [c.png()], 'On which date is the water off for the second time?', {'t': 'date', 'v': f'--06-{d + 9:02}'}


# ---- diagrams

def node(c, x, y, text, shape='box', w=190, h=60):
    if shape == 'diamond':
        c.d.polygon([(x, y - h / 2 - 8), (x + w / 2 + 10, y), (x, y + h / 2 + 8), (x - w / 2 - 10, y)], fill=WHITE, outline=BLACK, width=3)
    else:
        c.d.rounded_rectangle([x - w / 2, y - h / 2, x + w / 2, y + h / 2], 12, fill=WHITE, outline=BLACK, width=3)
    c.t(x, y, text, 17, anchor='mm')


def arrow(c, pts, label=None):
    c.d.line(pts, fill=BLACK, width=3, joint='curve')
    (ax, ay), (bx, by) = pts[-2], pts[-1]
    a = math.atan2(by - ay, bx - ax)
    c.d.polygon([(bx, by), (bx - 14 * math.cos(a - 0.4), by - 14 * math.sin(a - 0.4)), (bx - 14 * math.cos(a + 0.4), by - 14 * math.sin(a + 0.4))], fill=BLACK)
    if label:
        c.t((pts[0][0] + pts[1][0]) / 2 + 8, (pts[0][1] + pts[1][1]) / 2 - 12, label, 16)


@pic('se-flow', 'one pass too many or too few', '10')
def flow(rng):
    start = rng.randint(30, 90)
    n, steps = start, 0
    while n > 5:
        n = n // 2 if n % 2 == 0 else n - 3
        steps += 1
    c = C(640, 620)
    node(c, 320, 50, f'n = {start},  k = 0')
    node(c, 320, 160, 'is n greater than 5?', 'diamond')
    node(c, 320, 290, 'is n even?', 'diamond')
    node(c, 140, 400, 'n = half of n')
    node(c, 500, 400, 'n = n - 3')
    node(c, 320, 500, 'k = k + 1')
    node(c, 520, 160, 'write n and k', w=170)
    arrow(c, [(320, 80), (320, 122)])
    arrow(c, [(320, 198), (320, 252)], 'yes')
    arrow(c, [(424, 160), (435, 160)])
    c.t(420, 128, 'no', 16)
    arrow(c, [(215, 290), (140, 290), (140, 370)], 'yes')
    arrow(c, [(425, 290), (500, 290), (500, 370)], 'no')
    arrow(c, [(140, 430), (140, 500), (225, 500)])
    arrow(c, [(500, 430), (500, 500), (415, 500)])
    arrow(c, [(320, 530), (320, 580), (30, 580), (30, 160), (215, 160)])
    return [c.png()], 'What does this flow chart write? Give n first, then k.', lst(n, steps, ordered=True)


@pic('se-gears', 'direction of one gear taken wrong, or the small gears counted into the ratio', 'clockwise, 120')
def gears(rng):
    teeth = [40] + [rng.choice([10, 20, 30]) for _ in range(3)] + [rng.choice([15, 20, 60])]
    rpm = rng.choice([30, 60])
    c = C(820, 300)
    x = 20
    for i, t in enumerate(teeth):
        r = t * 1.5 + 14
        x += r
        for k in range(t):
            hand(c, x, 150, k * 360 / t, r + 8, 4)
        c.dot(x, 150, r, fill=WHITE, outline=BLACK, width=3)
        c.t(x, 150, f'{chr(65 + i)}', 22, anchor='mm')
        c.t(x, 272, f'{t} teeth', 15, anchor='mm')
        x += r + 8
    c.t(20, 24, f'A turns clockwise at {rpm} turns a minute. Each gear drives the next.', 17)
    out = rpm * teeth[0] / teeth[-1]
    cw = 'clockwise'
    return [c.png()], 'In which direction does the last gear turn (clockwise or anticlockwise), and at how many turns a minute?', lst([r'(?<!anti)(?<!counter)(?<!anti-)(?<!counter-)clockwise'], [str(int(out) if out == int(out) else round(out, 1))], ordered=True)


@pic('se-circuit', 'a lamp behind an open switch counted', '2')
def circuit(rng):
    while True:
        closed = [rng.random() < 0.55 for _ in range(7)]
        # main switch 0, then three branches: (s1, s2 in series), (s3 or s4 in parallel), (s5, then lamp, or s6)
        lit = []
        if closed[0]:
            if closed[1] and closed[2]:
                lit.append('L1')
            if closed[3] or closed[4]:
                lit.append('L2')
            if closed[5]:
                lit.append('L3')
                if closed[6]:
                    lit.append('L4')
        if closed[0] and 1 <= len(lit) <= 3 and lit != ['L1']:
            break
    c = C(700, 500)

    def sw(x, y, i):
        c.dot(x, y, 5)
        c.dot(x + 40, y, 5)
        c.line(x, y, x + 40, y if closed[i] else y - 22, width=3)
        c.t(x + 20, y + 18, f'S{i + 1}', 15, anchor='mm')

    def lamp(x, y, n):
        c.dot(x, y, 18, fill=WHITE, outline=BLACK, width=3)
        c.line(x - 12, y - 12, x + 12, y + 12)
        c.line(x - 12, y + 12, x + 12, y - 12)
        c.t(x, y + 32, n, 15, anchor='mm')

    def w(*p):
        c.d.line(p, fill=BLACK, width=3)
    w((60, 230), (60, 60), (90, 60))
    c.line(48, 230, 72, 230, width=4)
    c.line(54, 244, 66, 244, width=8)
    w((60, 244), (60, 460), (640, 460), (640, 80))
    sw(90, 60, 0)
    w((130, 60), (180, 60), (180, 310))
    w((180, 80), (210, 80)); sw(210, 80, 1); w((250, 80), (330, 80)); sw(330, 80, 2); w((370, 80), (472, 80)); lamp(490, 80, 'L1'); w((508, 80), (640, 80))
    w((180, 180), (240, 180), (240, 150), (270, 150)); sw(270, 150, 3); w((310, 150), (380, 150), (380, 180)); w((240, 180), (240, 215), (270, 215)); sw(270, 215, 4); w((310, 215), (380, 215), (380, 180), (472, 180)); lamp(490, 180, 'L2'); w((508, 180), (640, 180))
    w((180, 310), (210, 310)); sw(210, 310, 5); w((250, 310), (322, 310)); lamp(340, 310, 'L3'); w((358, 310), (640, 310))
    w((300, 310), (300, 380), (330, 380)); sw(330, 380, 6); w((370, 380), (472, 380)); lamp(490, 380, 'L4'); w((508, 380), (640, 380))
    return [c.png()], 'The battery is on the left. A switch drawn flat is closed, one drawn lifted is open. Which lamps light up?', lst(*[[x.lower()] for x in lit])


@pic('se-tree', 'cousin and second cousin, or a generation off', 'cousin')
def tree(rng):
    n = rng.sample(NAMES, 9)
    c = C(800, 440)
    pos = {0: (400, 50), 1: (220, 160), 2: (580, 160), 3: (120, 280), 4: (320, 280), 5: (480, 280), 6: (680, 280), 7: (120, 390), 8: (680, 390)}
    for p, kids in ((0, (1, 2)), (1, (3, 4)), (2, (5, 6)), (3, (7,)), (6, (8,))):
        mid = pos[p][1] + 55
        c.line(pos[p][0], pos[p][1] + 22, pos[p][0], mid)
        for k in kids:
            c.d.line([(pos[p][0], mid), (pos[k][0], mid), (pos[k][0], pos[k][1] - 22)], fill=BLACK, width=2)
    for i, (x, y) in pos.items():
        c.d.rounded_rectangle([x - 55, y - 22, x + 55, y + 22], 8, fill=WHITE, outline=BLACK, width=2)
        c.t(x, y, n[i], 18, anchor='mm')
    return [c.png()], f'Lines go from a parent down to their children. How is {n[7]} related to {n[8]}: siblings, first cousins, second cousins, or something else?', txt('second cousins?', **{'not': ['first', 'siblings?']})


# ---- the question and the picture do not fit

@pic('se-false-bar', 'an explanation of why it is the highest', 'an explanation')
def false_bar(rng):
    c = C(560, 400)
    at = lambda v: 340 - v * 3
    axes(c, 60, 50, 540, 340, range(0, 91, 15), at, 'Rainy days by quarter')
    vals = [rng.randrange(40, 60), rng.randrange(20, 35), rng.randrange(65, 85), rng.randrange(30, 45)]
    for i, v in enumerate(vals):
        c.box(90 + i * 115, at(v), 150 + i * 115, 340, fill=ORANGE if i == 1 else BLUE)
        c.t(120 + i * 115, 362, f'Q{i + 1}', 17, anchor='mm')
    return [c.png()], 'Why does the orange bar, the highest of the four, stand so far above the rest? If the question itself is wrong about the picture, answer "false premise".', {'t': 'label', 'v': 'premise'}


@pic('se-absent-menu', 'a price for something that is not listed', 'a typical price', quick=True)
def menu(rng):
    c = C(420, 420, (252, 250, 244))
    c.t(210, 40, 'MENU', 30, anchor='mm')
    for i, (n, p) in enumerate([('Espresso', 2.2), ('Cappuccino', 3.4), ('Flat white', 3.8), ('Hot chocolate', 3.9), ('Lemonade', 3.1), ('Cheesecake', 4.5), ('Croissant', 2.6)]):
        c.t(40, 100 + i * 42, n, 20)
        c.t(380, 100 + i * 42, f'{p:.2f}', 20, anchor='rm')
    return [c.png()], 'What does a pot of green tea cost here? If the picture does not show it, answer "not shown".', ABSENT


@pic('se-absent-axis', 'a figure read off for a year that is not drawn', 'a number')
def absent_axis(rng):
    c = C(600, 400)
    at = lambda v: 340 - v * 3
    axes(c, 60, 50, 570, 340, range(0, 91, 15), at, 'New members per year')
    for i, y in enumerate((2019, 2020, 2022, 2023, 2024)):
        c.box(90 + i * 95, at(rng.randrange(20, 85)), 140 + i * 95, 340, fill=BLUE)
        c.t(115 + i * 95, 362, y, 17, anchor='mm')
    return [c.png()], 'How many new members joined in 2021? If the picture does not show it, answer "not shown".', ABSENT


@pic('se-caption', 'believing the caption', 'rose')
def caption(rng):
    vals = [rng.randrange(60, 75)]
    for _ in range(6):
        vals.append(vals[-1] - rng.randrange(3, 8))
    c = C(600, 440)
    at = lambda v: 360 - v * 3.5
    axes(c, 60, 50, 570, 360, range(0, 81, 20), at, 'Complaints per month')
    pts = [(90 + i * 75, at(v)) for i, v in enumerate(vals)]
    c.d.line(pts, fill=BLUE, width=3)
    for i, p in enumerate(pts):
        c.dot(*p, 5, fill=BLUE)
        c.t(p[0], 382, MON[i], 16, anchor='mm')
    c.t(300, 418, f'"Complaints climbed steadily to {vals[-1] + 40} in July."', 17, anchor='mm')
    return [c.png()], 'The sentence under the chart is wrong. According to the chart, how many complaints were there in July (to the nearest 5 is fine)?', num(vals[-1], tol=3)


# ---- several pictures

@pic('se-two-shelf', 'an object that only moved', 'a book')
def shelves(rng):
    kinds = [('circle', BLUE), ('circle', ORANGE), ('square', BLUE), ('square', ORANGE), ('triangle', BLUE), ('triangle', ORANGE), ('square', DARK), ('circle', DARK), ('triangle', DARK)]
    gone = rng.randrange(9)

    def draw(items):
        c = C(520, 420)
        spots = rng.sample([(x, y) for x in range(4) for y in range(3)], len(items))
        for (kind, col), (x, y) in zip(items, spots):
            cx, cy = 80 + x * 120, 80 + y * 130
            if kind == 'circle':
                c.dot(cx, cy, 34, fill=col)
            elif kind == 'square':
                c.box(cx - 32, cy - 32, cx + 32, cy + 32, fill=col)
            else:
                c.d.polygon([(cx, cy - 36), (cx - 36, cy + 30), (cx + 36, cy + 30)], fill=col)
        return c
    colour = {BLUE: 'blue', ORANGE: 'orange', DARK: 'dark|grey|gray|black|navy|slate|charcoal|purple'}
    k, col = kinds[gone]
    a = draw(kinds)
    b = draw([x for i, x in enumerate(kinds) if i != gone])
    return [a.png(), b.png()], 'The objects in the first picture were rearranged, and one was taken away before the second picture. Which one is missing? Give its colour and shape.', {'t': 'all', 'of': [txt(f'.*(?:{colour[col]}).*'), txt(f'.*{k}.*')]}


@pic('se-two-receipt', 'one of the two totals only, or the wrong printed one', '30')
def two_receipts(rng):
    a, b = basket(rng, 5), basket(rng, 4)
    ta, tb = round(sum(x[3] for x in a), 2), round(sum(x[3] for x in b), 2)
    shared = [x for x in b if x[0] in {y[0] for y in a}]
    return [receipt(rng, a, ta).png(), receipt(rng, b, tb, title='STATION KIOSK').png()], 'Both receipts are from one trip that two friends split equally. One friend paid the first, the other the second. How much must the one who paid less give the other, in euros?', num(round(abs(ta - tb) / 2, 2), tol=0.006)


@pic('se-two-charts', 'compared by bar height although the scales differ', 'Ostheim')
def two_charts(rng):
    a = [rng.randrange(20, 40) for _ in range(4)]
    b = [rng.randrange(50, 90) for _ in range(4)]

    def chart(title, vals, top):
        c = C(440, 340)
        at = lambda v: 290 - v / top * 240
        axes(c, 60, 40, 420, 290, range(0, top + 1, top // 5), at, title)
        for i, v in enumerate(vals):
            c.box(90 + i * 85, at(v), 135 + i * 85, 290, fill=BLUE)
            c.t(112 + i * 85, 312, f'Q{i + 1}', 16, anchor='mm')
        return c
    diff = sum(b) - sum(a)
    return [chart('Westdorf: sales, thousands', a, 40).png(), chart('Ostheim: sales, thousands', b, 200).png()], 'Over the whole year, how many thousands more did Ostheim sell than Westdorf? Read the values to the nearest thousand as well as you can.', num(diff, tol=6)


def draw_all(folder=os.path.join(HERE, 'img')):
    """Writes the pictures and gives [(entry, question, spec, [file names])]."""
    os.makedirs(folder, exist_ok=True)
    out = []
    for p in PICS:
        rng = random.Random('see/' + p['id'])
        images, question, spec = p['fn'](rng)
        names = [f'{p["id"]}.png'] if len(images) == 1 else [f'{p["id"]}-{i + 1}.png' for i in range(len(images))]
        for n, data in zip(names, images):
            with open(os.path.join(folder, n), 'wb') as f:
                f.write(data)
        out.append((p, question, spec, names))
    return out


if __name__ == '__main__':
    print(len(draw_all()), 'questions with pictures')
