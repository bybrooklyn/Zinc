"""profiles: the settings of everything on the desk, as text files you can keep in git.

    python3 -m profiles show FILE
    python3 -m profiles check FILE...
    python3 -m profiles diff OLD NEW
    python3 -m profiles set FILE key=value...      (writes the file back)
    python3 -m profiles new KIND NAME

Started as the controller script, then the keyboard came, then the rest. It works; it is one file.
"""
import re
import sys

FORMAT = 3
KINDS = ('pad', 'keys', 'mouse', 'pedal', 'dial')


class ProfileError(Exception):
    def __init__(self, problems):
        super().__init__("; ".join(problems))
        self.problems = list(problems)


# ----------------------------------------------------------------- reading text

def _lines(text):
    """(line number, key, value) for everything that is not a comment."""
    out, bad = [], []
    for no, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith('#'):
            continue
        if '=' not in line:
            bad.append("line %d: no '=' in %r" % (no, line))
            continue
        k, v = line.split('=', 1)
        out.append((no, k.strip().lower().replace('-', '_'), v.strip().split(' #')[0].strip()))
    return out, bad


# ----------------------------------------------------------------- controller


def _bool_pad(v):
    v = v.lower()
    if v in ('yes', 'true', 'on', '1'):
        return True
    if v in ('no', 'false', 'off', '0'):
        return False
    return None


def _color_pad(v):
    m = re.fullmatch(r'#?([0-9a-fA-F]{6})', v)
    if m:
        return '#' + m.group(1).lower()
    m = re.fullmatch(r'#?([0-9a-fA-F]{3})', v)
    if m:
        return '#' + ''.join(c * 2 for c in m.group(1).lower())
    return None


def _snap_pad(n, lo, hi, step):
    """Into range, onto the step."""
    n = max(lo, min(hi, n))
    return int(round(n / float(step))) * step


def default_pad(name):
    p = {"kind": "pad", "name": name}
    p["deadzone_left"] = 20
    p["deadzone_right"] = 20
    p["trigger_start"] = 0
    p["trigger_end"] = 55
    p["vibration"] = 50
    p["gyro"] = 'off'
    p["swap_sticks"] = False
    p["invert_y"] = False
    p["led"] = '#ffffff'
    p["turbo_hz"] = 17
    p["remap"] = {}
    p["curve"] = [0, 33, 66, 100]
    return p


def parse_pad(rows, problems, warnings):
    p = default_pad("")
    seen = {}
    for no, key, value in rows:
        if key in seen and key not in ("remap", "buttons", "apps"):
            warnings.append("line %d: %s given twice, the last one counts" % (no, key))
        seen[key] = no
        if key == "name":
            p["name"] = value[:24]
            if len(value) > 24:
                warnings.append("line %d: name cut to 24 characters" % no)
        elif key == "deadzone_left":
            v = value[:-1].strip() if value.endswith("%") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: deadzone_left wants a whole number, not %r" % (no, value))
                continue
            if not 0 <= n <= 40:
                problems.append("line %d: deadzone_left must be 0 to 40" % no)
                continue
            p["deadzone_left"] = n
        elif key == "deadzone_right":
            v = value[:-1].strip() if value.endswith("%") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: deadzone_right wants a whole number, not %r" % (no, value))
                continue
            if not 0 <= n <= 40:
                problems.append("line %d: deadzone_right must be 0 to 40" % no)
                continue
            p["deadzone_right"] = n
        elif key == "trigger_start":
            v = value[:-1].strip() if value.endswith("%") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: trigger_start wants a whole number, not %r" % (no, value))
                continue
            if not 0 <= n <= 90:
                problems.append("line %d: trigger_start must be 0 to 90" % no)
                continue
            p["trigger_start"] = n
        elif key == "trigger_end":
            v = value[:-1].strip() if value.endswith("%") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: trigger_end wants a whole number, not %r" % (no, value))
                continue
            if not 10 <= n <= 100:
                problems.append("line %d: trigger_end must be 10 to 100" % no)
                continue
            p["trigger_end"] = n
        elif key == "vibration":
            try:
                n = int(value.rstrip("%"))
            except ValueError:
                problems.append("line %d: vibration wants a whole number, not %r" % (no, value))
                continue
            got = _snap_pad(n, 0, 100, 5)
            if got != n:
                warnings.append("line %d: vibration %d became %d" % (no, n, got))
            p["vibration"] = got
        elif key == "gyro":
            if value.lower() not in ('off', 'aim', 'steer'):
                problems.append("line %d: gyro is one of off, aim, steer, not %r" % (no, value))
            else:
                p["gyro"] = value.lower()
        elif key == "swap_sticks":
            b = _bool_pad(value)
            if b is None:
                problems.append("line %d: swap_sticks is yes or no, not %r" % (no, value))
            else:
                p["swap_sticks"] = b
        elif key == "invert_y":
            b = _bool_pad(value)
            if b is None:
                problems.append("line %d: invert_y is yes or no, not %r" % (no, value))
            else:
                p["invert_y"] = b
        elif key == "led":
            c = _color_pad(value)
            if c is None:
                problems.append("line %d: %r is not a colour" % (no, value))
            else:
                p["led"] = c
        elif key == "turbo_hz":
            v = value[:-2].strip() if value.endswith("Hz") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: turbo_hz wants a whole number, not %r" % (no, value))
                continue
            if not 5 <= n <= 30:
                problems.append("line %d: turbo_hz must be 5 to 30" % no)
                continue
            p["turbo_hz"] = n
        elif key == "remap":
            for pair in value.split(","):
                if not pair.strip():
                    continue
                if ":" not in pair:
                    problems.append("line %d: remap wants from:to, not %r" % (no, pair.strip()))
                    continue
                src, dst = [x.strip().lower() for x in pair.split(":", 1)]
                if src not in ('a', 'b', 'x', 'y', 'l1', 'r1', 'l2', 'r2', 'start', 'select'):
                    problems.append("line %d: there is no %r to remap" % (no, src))
                elif dst not in ('a', 'b', 'x', 'y', 'l1', 'r1', 'l2', 'r2', 'start', 'select', 'off'):
                    problems.append("line %d: %r cannot become %r" % (no, src, dst))
                elif src == dst:
                    p["remap"].pop(src, None)
                else:
                    p["remap"][src] = dst
        elif key == "curve":
            try:
                got = [int(x) for x in value.replace(";", ",").split(",") if x.strip()]
            except ValueError:
                problems.append("line %d: curve wants numbers, not %r" % (no, value))
                continue
            if len(got) != 4:
                problems.append("line %d: curve wants 4 numbers, got %d" % (no, len(got)))
            elif any(x < 0 or x > 100 for x in got):
                problems.append("line %d: curve values are 0 to 100" % no)
            elif got != sorted(got):
                problems.append("line %d: curve has to rise" % no)
            else:
                p["curve"] = got
        else:
            warnings.append("line %d: a controller has no %s" % (no, key))
    if p["trigger_start"] >= p["trigger_end"]:
        problems.append("trigger_start has to be below trigger_end")
    if p["swap_sticks"] and p["deadzone_left"] != p["deadzone_right"]:
        warnings.append("sticks are swapped; the dead zones stay with the hand, not the stick")
    return p


def dump_pad(p):
    out = ["# Controller profile", "format = %d" % FORMAT, "kind = pad", "name = %s" % p["name"]]
    out.append("deadzone_left = %d%%" % p["deadzone_left"])
    out.append("deadzone_right = %d%%" % p["deadzone_right"])
    out.append("trigger_start = %d%%" % p["trigger_start"])
    out.append("trigger_end = %d%%" % p["trigger_end"])
    out.append("vibration = %d" % p["vibration"])
    out.append("gyro = %s" % p["gyro"])
    out.append("swap_sticks = %s" % ("yes" if p["swap_sticks"] else "no"))
    out.append("invert_y = %s" % ("yes" if p["invert_y"] else "no"))
    out.append("led = %s" % p["led"])
    out.append("turbo_hz = %dHz" % p["turbo_hz"])
    if p["remap"]:
        pairs = []
        for src in sorted(p["remap"]):
            pairs.append("%s:%s" % (src, p["remap"][src]))
        out.append("remap = " + ", ".join(pairs))
    out.append("curve = " + ",".join(str(x) for x in p["curve"]))
    return "\n".join(out) + "\n"


def describe_pad(p):
    base = default_pad(p["name"])
    head = "Controller '%s'" % p["name"]
    out = [head, "=" * len(head)]
    changed = 0
    mark = " " if p["deadzone_left"] == base["deadzone_left"] else "*"
    changed += mark == "*"
    out.append("%s deadzone left      %d %%" % (mark, p["deadzone_left"]))
    mark = " " if p["deadzone_right"] == base["deadzone_right"] else "*"
    changed += mark == "*"
    out.append("%s deadzone right     %d %%" % (mark, p["deadzone_right"]))
    mark = " " if p["trigger_start"] == base["trigger_start"] else "*"
    changed += mark == "*"
    out.append("%s trigger start      %d %%" % (mark, p["trigger_start"]))
    mark = " " if p["trigger_end"] == base["trigger_end"] else "*"
    changed += mark == "*"
    out.append("%s trigger end        %d %%" % (mark, p["trigger_end"]))
    mark = " " if p["vibration"] == base["vibration"] else "*"
    changed += mark == "*"
    bar = "#" * ((p["vibration"] - 0) * 10 // 100)
    out.append("%s vibration          %5d  [%-10s]" % (mark, p["vibration"], bar))
    mark = " " if p["gyro"] == base["gyro"] else "*"
    changed += mark == "*"
    out.append("%s gyro               %s" % (mark, p["gyro"]))
    mark = " " if p["swap_sticks"] == base["swap_sticks"] else "*"
    changed += mark == "*"
    out.append("%s swap sticks        %s" % (mark, "on" if p["swap_sticks"] else "off"))
    mark = " " if p["invert_y"] == base["invert_y"] else "*"
    changed += mark == "*"
    out.append("%s invert y           %s" % (mark, "on" if p["invert_y"] else "off"))
    mark = " " if p["led"] == base["led"] else "*"
    changed += mark == "*"
    out.append("%s led                %s" % (mark, p["led"]))
    mark = " " if p["turbo_hz"] == base["turbo_hz"] else "*"
    changed += mark == "*"
    out.append("%s turbo hz           %d Hz" % (mark, p["turbo_hz"]))
    mark = " " if p["remap"] == base["remap"] else "*"
    changed += mark == "*"
    if not p["remap"]:
        out.append("%s remap              as printed on it" % mark)
    else:
        out.append("%s remap             " % mark)
        for src, dst in sorted(p["remap"].items()):
            out.append("      %-8s -> %s" % (src, dst))
    mark = " " if p["curve"] == base["curve"] else "*"
    changed += mark == "*"
    out.append("%s curve              %s" % (mark, " ".join("%d" % x for x in p["curve"])))
    out.append("")
    out.append("%d changed from the defaults" % changed)
    return "\n".join(out)


# ----------------------------------------------------------------- keyboard


def _bool_keys(v):
    v = v.lower()
    if v in ('yes', 'true', 'on', '1'):
        return True
    if v in ('no', 'false', 'off', '0'):
        return False
    return None


_NAMED = {'red': '#ff0000', 'green': '#00ff00', 'blue': '#0000ff', 'white': '#ffffff', 'off': '#000000'}


def _color_keys(v):
    v = v.lower()
    if v in _NAMED:
        return _NAMED[v]
    m = re.fullmatch(r'#?([0-9a-f]{6})', v)
    return '#' + m.group(1) if m else None


def _snap_keys(n, lo, hi, step):
    """Into range, onto the step."""
    n = max(lo, min(hi, n))
    return (n // step) * step


def default_keys(name):
    p = {"kind": "keys", "name": name}
    p["debounce_ms"] = 15
    p["brightness"] = 50
    p["effect"] = 'solid'
    p["speed"] = 5
    p["colour"] = '#ffffff'
    p["lock_super"] = False
    p["lock_tab"] = False
    p["nkro"] = False
    p["sleep_min"] = 60
    p["volume_knob"] = 'volume'
    p["remap"] = {}
    p["layers"] = [0, 1, 3]
    return p


def parse_keys(rows, problems, warnings):
    p = default_keys("")
    seen = {}
    for no, key, value in rows:
        if key in seen and key not in ("remap", "buttons", "apps"):
            warnings.append("line %d: %s given twice, the last one counts" % (no, key))
        seen[key] = no
        if key == "name":
            p["name"] = value[:32]
            if len(value) > 32:
                warnings.append("line %d: name cut to 32 characters" % no)
        elif key == "debounce_ms":
            v = value[:-2].strip() if value.endswith("ms") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: debounce_ms wants a whole number, not %r" % (no, value))
                continue
            if not 1 <= n <= 30:
                problems.append("line %d: debounce_ms must be 1 to 30" % no)
                continue
            p["debounce_ms"] = n
        elif key == "brightness":
            try:
                n = int(value.rstrip("%"))
            except ValueError:
                problems.append("line %d: brightness wants a whole number, not %r" % (no, value))
                continue
            got = _snap_keys(n, 0, 100, 10)
            if got != n:
                warnings.append("line %d: brightness %d became %d" % (no, n, got))
            p["brightness"] = got
        elif key == "effect":
            if value.lower() not in ('solid', 'breathe', 'wave', 'ripple', 'off'):
                problems.append("line %d: effect is one of solid, breathe, wave, ripple, off, not %r" % (no, value))
            else:
                p["effect"] = value.lower()
        elif key == "speed":
            v = value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: speed wants a whole number, not %r" % (no, value))
                continue
            if not 1 <= n <= 9:
                problems.append("line %d: speed must be 1 to 9" % no)
                continue
            p["speed"] = n
        elif key == "colour":
            c = _color_keys(value)
            if c is None:
                problems.append("line %d: %r is not a colour" % (no, value))
            else:
                p["colour"] = c
        elif key == "lock_super":
            b = _bool_keys(value)
            if b is None:
                problems.append("line %d: lock_super is yes or no, not %r" % (no, value))
            else:
                p["lock_super"] = b
        elif key == "lock_tab":
            b = _bool_keys(value)
            if b is None:
                problems.append("line %d: lock_tab is yes or no, not %r" % (no, value))
            else:
                p["lock_tab"] = b
        elif key == "nkro":
            b = _bool_keys(value)
            if b is None:
                problems.append("line %d: nkro is yes or no, not %r" % (no, value))
            else:
                p["nkro"] = b
        elif key == "sleep_min":
            v = value[:-3].strip() if value.endswith("min") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: sleep_min wants a whole number, not %r" % (no, value))
                continue
            if not 0 <= n <= 120:
                problems.append("line %d: sleep_min must be 0 to 120" % no)
                continue
            p["sleep_min"] = n
        elif key == "volume_knob":
            if value.lower() not in ('volume', 'scroll', 'zoom'):
                problems.append("line %d: volume_knob is one of volume, scroll, zoom, not %r" % (no, value))
            else:
                p["volume_knob"] = value.lower()
        elif key == "remap":
            for pair in value.split(","):
                if not pair.strip():
                    continue
                if ":" not in pair:
                    problems.append("line %d: remap wants from:to, not %r" % (no, pair.strip()))
                    continue
                src, dst = [x.strip().lower() for x in pair.split(":", 1)]
                if src not in ('caps', 'lalt', 'ralt', 'lctrl', 'rctrl', 'esc', 'fn', 'menu'):
                    problems.append("line %d: there is no %r to remap" % (no, src))
                elif dst not in ('caps', 'lalt', 'ralt', 'lctrl', 'rctrl', 'esc', 'fn', 'menu', 'super', 'none'):
                    problems.append("line %d: %r cannot become %r" % (no, src, dst))
                else:
                    p["remap"][src] = dst
        elif key == "layers":
            try:
                got = [int(x) for x in value.replace(";", ",").split(",") if x.strip()]
            except ValueError:
                problems.append("line %d: layers wants numbers, not %r" % (no, value))
                continue
            if len(got) != 3:
                problems.append("line %d: layers wants 3 numbers, got %d" % (no, len(got)))
            elif any(x < 0 or x > 3 for x in got):
                problems.append("line %d: layers values are 0 to 3" % no)
            else:
                p["layers"] = got
        else:
            warnings.append("line %d: a keyboard has no %s" % (no, key))
    if "esc" in p["remap"] and "esc" not in p["remap"].values():
        warnings.append("no key is Escape any more")
    return p


def dump_keys(p):
    out = ["# Keyboard profile", "format = %d" % FORMAT, "kind = keys", "name = %s" % p["name"]]
    out.append("debounce_ms = %d" % p["debounce_ms"])
    out.append("brightness = %d" % p["brightness"])
    out.append("effect = %s" % p["effect"])
    out.append("speed = %d" % p["speed"])
    out.append("colour = %s" % p["colour"])
    out.append("lock_super = %s" % ("yes" if p["lock_super"] else "no"))
    out.append("lock_tab = %s" % ("yes" if p["lock_tab"] else "no"))
    out.append("nkro = %s" % ("yes" if p["nkro"] else "no"))
    out.append("sleep_min = %d" % p["sleep_min"])
    out.append("volume_knob = %s" % p["volume_knob"])
    if p["remap"]:
        pairs = []
        for src in sorted(p["remap"]):
            pairs.append("%s:%s" % (src, p["remap"][src]))
        out.append("remap = " + ", ".join(pairs))
    out.append("layers = " + ",".join(str(x) for x in p["layers"]))
    return "\n".join(out) + "\n"


def describe_keys(p):
    base = default_keys(p["name"])
    head = "Keyboard '%s'" % p["name"]
    out = [head, "=" * len(head)]
    changed = 0
    mark = " " if p["debounce_ms"] == base["debounce_ms"] else "*"
    changed += mark == "*"
    out.append("%s debounce ms        %d ms" % (mark, p["debounce_ms"]))
    mark = " " if p["brightness"] == base["brightness"] else "*"
    changed += mark == "*"
    bar = "#" * ((p["brightness"] - 0) * 10 // 100)
    out.append("%s brightness         %5d  [%-10s]" % (mark, p["brightness"], bar))
    mark = " " if p["effect"] == base["effect"] else "*"
    changed += mark == "*"
    out.append("%s effect             %s" % (mark, p["effect"]))
    mark = " " if p["speed"] == base["speed"] else "*"
    changed += mark == "*"
    out.append("%s speed              %d " % (mark, p["speed"]))
    mark = " " if p["colour"] == base["colour"] else "*"
    changed += mark == "*"
    out.append("%s colour             %s" % (mark, p["colour"]))
    mark = " " if p["lock_super"] == base["lock_super"] else "*"
    changed += mark == "*"
    out.append("%s lock super         %s" % (mark, "on" if p["lock_super"] else "off"))
    mark = " " if p["lock_tab"] == base["lock_tab"] else "*"
    changed += mark == "*"
    out.append("%s lock tab           %s" % (mark, "on" if p["lock_tab"] else "off"))
    mark = " " if p["nkro"] == base["nkro"] else "*"
    changed += mark == "*"
    out.append("%s nkro               %s" % (mark, "on" if p["nkro"] else "off"))
    mark = " " if p["sleep_min"] == base["sleep_min"] else "*"
    changed += mark == "*"
    out.append("%s sleep min          %d min" % (mark, p["sleep_min"]))
    mark = " " if p["volume_knob"] == base["volume_knob"] else "*"
    changed += mark == "*"
    out.append("%s volume knob        %s" % (mark, p["volume_knob"]))
    mark = " " if p["remap"] == base["remap"] else "*"
    changed += mark == "*"
    if not p["remap"]:
        out.append("%s remap              as printed on it" % mark)
    else:
        out.append("%s remap             " % mark)
        for src, dst in sorted(p["remap"].items()):
            out.append("      %-8s -> %s" % (src, dst))
    mark = " " if p["layers"] == base["layers"] else "*"
    changed += mark == "*"
    out.append("%s layers             %s" % (mark, " ".join("%d" % x for x in p["layers"])))
    out.append("")
    out.append("%d changed from the defaults" % changed)
    return "\n".join(out)


# ----------------------------------------------------------------- mouse


def _bool_mouse(v):
    v = v.lower()
    if v in ('yes', 'true', 'on', '1'):
        return True
    if v in ('no', 'false', 'off', '0'):
        return False
    return None


def _color_mouse(v):
    m = re.fullmatch(r'#?([0-9a-fA-F]{6})', v)
    if m:
        return '#' + m.group(1).lower()
    m = re.fullmatch(r'#?([0-9a-fA-F]{3})', v)
    if m:
        return '#' + ''.join(c * 2 for c in m.group(1).lower())
    return None


def _snap_mouse(n, lo, hi, step):
    """Into range, onto the step."""
    n = max(lo, min(hi, n))
    return ((n + step - 1) // step) * step


def default_mouse(name):
    p = {"kind": "mouse", "name": name}
    p["dpi"] = 13050
    p["polling_hz"] = '125'
    p["lift_off_mm"] = 2
    p["angle_snap"] = False
    p["motion_sync"] = False
    p["debounce_ms"] = 10
    p["led"] = '#ffffff'
    p["sleep_min"] = 30
    p["dpi_stages"] = [100, 6575, 13050, 19525, 26000]
    p["buttons"] = {}
    return p


def parse_mouse(rows, problems, warnings):
    p = default_mouse("")
    seen = {}
    for no, key, value in rows:
        if key in seen and key not in ("remap", "buttons", "apps"):
            warnings.append("line %d: %s given twice, the last one counts" % (no, key))
        seen[key] = no
        if key == "name":
            p["name"] = value[:24]
            if len(value) > 24:
                warnings.append("line %d: name cut to 24 characters" % no)
        elif key == "dpi":
            try:
                n = int(value.rstrip("%"))
            except ValueError:
                problems.append("line %d: dpi wants a whole number, not %r" % (no, value))
                continue
            got = _snap_mouse(n, 100, 26000, 50)
            if got != n:
                warnings.append("line %d: dpi %d became %d" % (no, n, got))
            p["dpi"] = got
        elif key == "polling_hz":
            if value.lower() not in ('125', '500', '1000', '4000'):
                problems.append("line %d: polling_hz is one of 125, 500, 1000, 4000, not %r" % (no, value))
            else:
                p["polling_hz"] = value.lower()
        elif key == "lift_off_mm":
            v = value[:-2].strip() if value.endswith("mm") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: lift_off_mm wants a whole number, not %r" % (no, value))
                continue
            if n < 1 or n > 3:
                warnings.append("line %d: lift_off_mm %d is out of range, using %d" % (no, n, max(1, min(3, n))))
            p["lift_off_mm"] = max(1, min(3, n))
        elif key == "angle_snap":
            b = _bool_mouse(value)
            if b is None:
                problems.append("line %d: angle_snap is yes or no, not %r" % (no, value))
            else:
                p["angle_snap"] = b
        elif key == "motion_sync":
            b = _bool_mouse(value)
            if b is None:
                problems.append("line %d: motion_sync is yes or no, not %r" % (no, value))
            else:
                p["motion_sync"] = b
        elif key == "debounce_ms":
            v = value[:-2].strip() if value.endswith("ms") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: debounce_ms wants a whole number, not %r" % (no, value))
                continue
            if n < 0 or n > 20:
                warnings.append("line %d: debounce_ms %d is out of range, using %d" % (no, n, max(0, min(20, n))))
            p["debounce_ms"] = max(0, min(20, n))
        elif key == "led":
            c = _color_mouse(value)
            if c is None:
                problems.append("line %d: %r is not a colour" % (no, value))
            else:
                p["led"] = c
        elif key == "sleep_min":
            v = value[:-3].strip() if value.endswith("min") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: sleep_min wants a whole number, not %r" % (no, value))
                continue
            if n < 1 or n > 60:
                warnings.append("line %d: sleep_min %d is out of range, using %d" % (no, n, max(1, min(60, n))))
            p["sleep_min"] = max(1, min(60, n))
        elif key == "dpi_stages":
            try:
                got = [int(x) for x in value.replace(";", ",").split(",") if x.strip()]
            except ValueError:
                problems.append("line %d: dpi_stages wants numbers, not %r" % (no, value))
                continue
            if len(got) != 5:
                problems.append("line %d: dpi_stages wants 5 numbers, got %d" % (no, len(got)))
            elif any(x < 100 or x > 26000 for x in got):
                problems.append("line %d: dpi_stages values are 100 to 26000" % no)
            elif got != sorted(got):
                problems.append("line %d: dpi_stages has to rise" % no)
            else:
                p["dpi_stages"] = got
        elif key == "buttons":
            for pair in value.split(","):
                if not pair.strip():
                    continue
                if ":" not in pair:
                    problems.append("line %d: buttons wants from:to, not %r" % (no, pair.strip()))
                    continue
                src, dst = [x.strip().lower() for x in pair.split(":", 1)]
                if src not in ('left', 'right', 'middle', 'back', 'forward', 'dpi'):
                    problems.append("line %d: there is no %r to remap" % (no, src))
                elif dst not in ('left', 'right', 'middle', 'back', 'forward', 'dpi', 'copy', 'paste', 'off'):
                    problems.append("line %d: %r cannot become %r" % (no, src, dst))
                elif src == dst:
                    p["buttons"].pop(src, None)
                else:
                    p["buttons"][src] = dst
        else:
            warnings.append("line %d: a mouse has no %s" % (no, key))
    if p["dpi"] not in p["dpi_stages"]:
        warnings.append("dpi %d is none of the stages" % p["dpi"])
    return p


def dump_mouse(p):
    out = ["# Mouse profile", "format = %d" % FORMAT, "kind = mouse", "name = %s" % p["name"]]
    out.append("dpi = %d" % p["dpi"])
    out.append("polling_hz = %s" % p["polling_hz"])
    out.append("lift_off_mm = %dmm" % p["lift_off_mm"])
    out.append("angle_snap = %s" % ("yes" if p["angle_snap"] else "no"))
    out.append("motion_sync = %s" % ("yes" if p["motion_sync"] else "no"))
    out.append("debounce_ms = %dms" % p["debounce_ms"])
    out.append("led = %s" % p["led"])
    out.append("sleep_min = %dmin" % p["sleep_min"])
    out.append("dpi_stages = " + ",".join(str(x) for x in p["dpi_stages"]))
    if p["buttons"]:
        pairs = []
        for src in [s for s in ('left', 'right', 'middle', 'back', 'forward', 'dpi') if s in p["buttons"]]:
            pairs.append("%s:%s" % (src, p["buttons"][src]))
        out.append("buttons = " + ", ".join(pairs))
    return "\n".join(out) + "\n"


def describe_mouse(p):
    base = default_mouse(p["name"])
    head = "Mouse '%s'" % p["name"]
    out = [head, "=" * len(head)]
    changed = 0
    mark = " " if p["dpi"] == base["dpi"] else "*"
    changed += mark == "*"
    bar = "#" * ((p["dpi"] - 100) * 10 // 25900)
    out.append("%s dpi                %5d  [%-10s]" % (mark, p["dpi"], bar))
    mark = " " if p["polling_hz"] == base["polling_hz"] else "*"
    changed += mark == "*"
    out.append("%s polling hz         %s" % (mark, p["polling_hz"]))
    mark = " " if p["lift_off_mm"] == base["lift_off_mm"] else "*"
    changed += mark == "*"
    out.append("%s lift off mm        %d mm" % (mark, p["lift_off_mm"]))
    mark = " " if p["angle_snap"] == base["angle_snap"] else "*"
    changed += mark == "*"
    out.append("%s angle snap         %s" % (mark, "on" if p["angle_snap"] else "off"))
    mark = " " if p["motion_sync"] == base["motion_sync"] else "*"
    changed += mark == "*"
    out.append("%s motion sync        %s" % (mark, "on" if p["motion_sync"] else "off"))
    mark = " " if p["debounce_ms"] == base["debounce_ms"] else "*"
    changed += mark == "*"
    out.append("%s debounce ms        %d ms" % (mark, p["debounce_ms"]))
    mark = " " if p["led"] == base["led"] else "*"
    changed += mark == "*"
    out.append("%s led                %s" % (mark, p["led"]))
    mark = " " if p["sleep_min"] == base["sleep_min"] else "*"
    changed += mark == "*"
    out.append("%s sleep min          %d min" % (mark, p["sleep_min"]))
    mark = " " if p["dpi_stages"] == base["dpi_stages"] else "*"
    changed += mark == "*"
    out.append("%s dpi stages         %s" % (mark, " ".join("%d" % x for x in p["dpi_stages"])))
    mark = " " if p["buttons"] == base["buttons"] else "*"
    changed += mark == "*"
    if not p["buttons"]:
        out.append("%s buttons            as printed on it" % mark)
    else:
        out.append("%s buttons           " % mark)
        for src, dst in sorted(p["buttons"].items()):
            out.append("      %-8s -> %s" % (src, dst))
    out.append("")
    out.append("%d changed from the defaults" % changed)
    return "\n".join(out)


# ----------------------------------------------------------------- pedal


def _bool_pedal(v):
    v = v.lower()
    if v in ('yes', 'true', 'on', '1'):
        return True
    if v in ('no', 'false', 'off', '0'):
        return False
    return None


def _color_pedal(v):
    m = re.fullmatch(r'#?([0-9a-fA-F]{6})', v)
    if m:
        return '#' + m.group(1).lower()
    m = re.fullmatch(r'#?([0-9a-fA-F]{3})', v)
    if m:
        return '#' + ''.join(c * 2 for c in m.group(1).lower())
    return None


def _snap_pedal(n, lo, hi, step):
    """Into range, onto the step."""
    n = max(lo, min(hi, n))
    return (n // step) * step


def default_pedal(name):
    p = {"kind": "pedal", "name": name}
    p["travel_min"] = 0
    p["travel_max"] = 77
    p["curve"] = [0, 25, 50, 75, 100]
    p["invert"] = False
    p["smoothing"] = 24
    p["mode"] = 'axis'
    p["click_at"] = 50
    p["release_at"] = 45
    p["name_led"] = '#ffffff'
    p["buttons"] = {}
    return p


def parse_pedal(rows, problems, warnings):
    p = default_pedal("")
    seen = {}
    for no, key, value in rows:
        if key in seen and key not in ("remap", "buttons", "apps"):
            warnings.append("line %d: %s given twice, the last one counts" % (no, key))
        seen[key] = no
        if key == "name":
            p["name"] = value[:32]
            if len(value) > 32:
                warnings.append("line %d: name cut to 32 characters" % no)
        elif key == "travel_min":
            v = value[:-1].strip() if value.endswith("%") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: travel_min wants a whole number, not %r" % (no, value))
                continue
            if not 0 <= n <= 45:
                problems.append("line %d: travel_min must be 0 to 45" % no)
                continue
            p["travel_min"] = n
        elif key == "travel_max":
            v = value[:-1].strip() if value.endswith("%") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: travel_max wants a whole number, not %r" % (no, value))
                continue
            if not 55 <= n <= 100:
                problems.append("line %d: travel_max must be 55 to 100" % no)
                continue
            p["travel_max"] = n
        elif key == "curve":
            try:
                got = [int(x) for x in value.replace(";", ",").split(",") if x.strip()]
            except ValueError:
                problems.append("line %d: curve wants numbers, not %r" % (no, value))
                continue
            if len(got) != 5:
                problems.append("line %d: curve wants 5 numbers, got %d" % (no, len(got)))
            elif any(x < 0 or x > 100 for x in got):
                problems.append("line %d: curve values are 0 to 100" % no)
            elif got != sorted(got):
                problems.append("line %d: curve has to rise" % no)
            else:
                p["curve"] = got
        elif key == "invert":
            b = _bool_pedal(value)
            if b is None:
                problems.append("line %d: invert is yes or no, not %r" % (no, value))
            else:
                p["invert"] = b
        elif key == "smoothing":
            try:
                n = int(value.rstrip("%"))
            except ValueError:
                problems.append("line %d: smoothing wants a whole number, not %r" % (no, value))
                continue
            got = _snap_pedal(n, 0, 50, 2)
            if got != n:
                warnings.append("line %d: smoothing %d became %d" % (no, n, got))
            p["smoothing"] = got
        elif key == "mode":
            if value.lower() not in ('axis', 'button', 'keys'):
                problems.append("line %d: mode is one of axis, button, keys, not %r" % (no, value))
            else:
                p["mode"] = value.lower()
        elif key == "click_at":
            v = value[:-1].strip() if value.endswith("%") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: click_at wants a whole number, not %r" % (no, value))
                continue
            if not 5 <= n <= 95:
                problems.append("line %d: click_at must be 5 to 95" % no)
                continue
            p["click_at"] = n
        elif key == "release_at":
            v = value[:-1].strip() if value.endswith("%") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: release_at wants a whole number, not %r" % (no, value))
                continue
            if not 0 <= n <= 90:
                problems.append("line %d: release_at must be 0 to 90" % no)
                continue
            p["release_at"] = n
        elif key == "name_led":
            c = _color_pedal(value)
            if c is None:
                problems.append("line %d: %r is not a colour" % (no, value))
            else:
                p["name_led"] = c
        elif key == "buttons":
            for pair in value.split(","):
                if not pair.strip():
                    continue
                if ":" not in pair:
                    problems.append("line %d: buttons wants from:to, not %r" % (no, pair.strip()))
                    continue
                src, dst = [x.strip().lower() for x in pair.split(":", 1)]
                if src not in ('first', 'second', 'third'):
                    problems.append("line %d: there is no %r to remap" % (no, src))
                elif dst not in ('first', 'second', 'third', 'enter', 'space', 'off'):
                    problems.append("line %d: %r cannot become %r" % (no, src, dst))
                elif src == dst:
                    p["buttons"].pop(src, None)
                else:
                    p["buttons"][src] = dst
        else:
            warnings.append("line %d: a pedal has no %s" % (no, key))
    if p["release_at"] >= p["click_at"]:
        problems.append("release_at has to be below click_at")
    if p["mode"] != "axis" and p["curve"] != default_pedal("")["curve"]:
        warnings.append("the curve only matters for mode axis")
    return p


def dump_pedal(p):
    out = ["# Pedal profile", "format = %d" % FORMAT, "kind = pedal", "name = %s" % p["name"]]
    out.append("travel_min = %d%%" % p["travel_min"])
    out.append("travel_max = %d%%" % p["travel_max"])
    out.append("curve = " + ",".join(str(x) for x in p["curve"]))
    out.append("invert = %s" % ("yes" if p["invert"] else "no"))
    out.append("smoothing = %d" % p["smoothing"])
    out.append("mode = %s" % p["mode"])
    out.append("click_at = %d%%" % p["click_at"])
    out.append("release_at = %d%%" % p["release_at"])
    out.append("name_led = %s" % p["name_led"])
    if p["buttons"]:
        pairs = []
        for src in [s for s in ('first', 'second', 'third') if s in p["buttons"]]:
            pairs.append("%s:%s" % (src, p["buttons"][src]))
        out.append("buttons = " + ", ".join(pairs))
    return "\n".join(out) + "\n"


def describe_pedal(p):
    base = default_pedal(p["name"])
    head = "Pedal '%s'" % p["name"]
    out = [head, "=" * len(head)]
    changed = 0
    mark = " " if p["travel_min"] == base["travel_min"] else "*"
    changed += mark == "*"
    out.append("%s travel min         %d %%" % (mark, p["travel_min"]))
    mark = " " if p["travel_max"] == base["travel_max"] else "*"
    changed += mark == "*"
    out.append("%s travel max         %d %%" % (mark, p["travel_max"]))
    mark = " " if p["curve"] == base["curve"] else "*"
    changed += mark == "*"
    out.append("%s curve              %s" % (mark, " ".join("%d" % x for x in p["curve"])))
    mark = " " if p["invert"] == base["invert"] else "*"
    changed += mark == "*"
    out.append("%s invert             %s" % (mark, "on" if p["invert"] else "off"))
    mark = " " if p["smoothing"] == base["smoothing"] else "*"
    changed += mark == "*"
    bar = "#" * ((p["smoothing"] - 0) * 10 // 50)
    out.append("%s smoothing          %5d  [%-10s]" % (mark, p["smoothing"], bar))
    mark = " " if p["mode"] == base["mode"] else "*"
    changed += mark == "*"
    out.append("%s mode               %s" % (mark, p["mode"]))
    mark = " " if p["click_at"] == base["click_at"] else "*"
    changed += mark == "*"
    out.append("%s click at           %d %%" % (mark, p["click_at"]))
    mark = " " if p["release_at"] == base["release_at"] else "*"
    changed += mark == "*"
    out.append("%s release at         %d %%" % (mark, p["release_at"]))
    mark = " " if p["name_led"] == base["name_led"] else "*"
    changed += mark == "*"
    out.append("%s name led           %s" % (mark, p["name_led"]))
    mark = " " if p["buttons"] == base["buttons"] else "*"
    changed += mark == "*"
    if not p["buttons"]:
        out.append("%s buttons            as printed on it" % mark)
    else:
        out.append("%s buttons           " % mark)
        for src, dst in sorted(p["buttons"].items()):
            out.append("      %-8s -> %s" % (src, dst))
    out.append("")
    out.append("%d changed from the defaults" % changed)
    return "\n".join(out)


# ----------------------------------------------------------------- dial


def _bool_dial(v):
    v = v.lower()
    if v in ('yes', 'true', 'on', '1'):
        return True
    if v in ('no', 'false', 'off', '0'):
        return False
    return None


_NAMED = {'red': '#ff0000', 'green': '#00ff00', 'blue': '#0000ff', 'white': '#ffffff', 'off': '#000000'}


def _color_dial(v):
    v = v.lower()
    if v in _NAMED:
        return _NAMED[v]
    m = re.fullmatch(r'#?([0-9a-f]{6})', v)
    return '#' + m.group(1) if m else None


def _snap_dial(n, lo, hi, step):
    """Into range, onto the step."""
    n = max(lo, min(hi, n))
    return int(round(n / float(step))) * step


def default_dial(name):
    p = {"kind": "dial", "name": name}
    p["detents"] = 48
    p["press"] = 'mute'
    p["turn"] = 'volume'
    p["haptics"] = False
    p["strength"] = 5
    p["ring"] = '#ffffff'
    p["idle_dim"] = False
    p["dim_after_s"] = 302
    p["accel"] = 200
    p["apps"] = {}
    return p


def parse_dial(rows, problems, warnings):
    p = default_dial("")
    seen = {}
    for no, key, value in rows:
        if key in seen and key not in ("remap", "buttons", "apps"):
            warnings.append("line %d: %s given twice, the last one counts" % (no, key))
        seen[key] = no
        if key == "name":
            p["name"] = value[:32]
            if len(value) > 32:
                warnings.append("line %d: name cut to 32 characters" % no)
        elif key == "detents":
            try:
                n = int(value.rstrip("%"))
            except ValueError:
                problems.append("line %d: detents wants a whole number, not %r" % (no, value))
                continue
            got = _snap_dial(n, 4, 96, 4)
            if got != n:
                warnings.append("line %d: detents %d became %d" % (no, n, got))
            p["detents"] = got
        elif key == "press":
            if value.lower() not in ('mute', 'enter', 'mode', 'none'):
                problems.append("line %d: press is one of mute, enter, mode, none, not %r" % (no, value))
            else:
                p["press"] = value.lower()
        elif key == "turn":
            if value.lower() not in ('volume', 'scroll', 'brush', 'timeline'):
                problems.append("line %d: turn is one of volume, scroll, brush, timeline, not %r" % (no, value))
            else:
                p["turn"] = value.lower()
        elif key == "haptics":
            b = _bool_dial(value)
            if b is None:
                problems.append("line %d: haptics is yes or no, not %r" % (no, value))
            else:
                p["haptics"] = b
        elif key == "strength":
            v = value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: strength wants a whole number, not %r" % (no, value))
                continue
            if n < 0 or n > 10:
                warnings.append("line %d: strength %d is out of range, using %d" % (no, n, max(0, min(10, n))))
            p["strength"] = max(0, min(10, n))
        elif key == "ring":
            c = _color_dial(value)
            if c is None:
                problems.append("line %d: %r is not a colour" % (no, value))
            else:
                p["ring"] = c
        elif key == "idle_dim":
            b = _bool_dial(value)
            if b is None:
                problems.append("line %d: idle_dim is yes or no, not %r" % (no, value))
            else:
                p["idle_dim"] = b
        elif key == "dim_after_s":
            v = value[:-1].strip() if value.endswith("s") else value
            try:
                n = int(v)
            except ValueError:
                problems.append("line %d: dim_after_s wants a whole number, not %r" % (no, value))
                continue
            if n < 5 or n > 600:
                warnings.append("line %d: dim_after_s %d is out of range, using %d" % (no, n, max(5, min(600, n))))
            p["dim_after_s"] = max(5, min(600, n))
        elif key == "accel":
            try:
                n = int(value.rstrip("%"))
            except ValueError:
                problems.append("line %d: accel wants a whole number, not %r" % (no, value))
                continue
            got = _snap_dial(n, 10, 400, 10)
            if got != n:
                warnings.append("line %d: accel %d became %d" % (no, n, got))
            p["accel"] = got
        elif key == "apps":
            for pair in value.split(","):
                if not pair.strip():
                    continue
                if ":" not in pair:
                    problems.append("line %d: apps wants from:to, not %r" % (no, pair.strip()))
                    continue
                src, dst = [x.strip().lower() for x in pair.split(":", 1)]
                if src not in ('editor', 'browser', 'player', 'chat'):
                    problems.append("line %d: there is no %r to remap" % (no, src))
                elif dst not in ('volume', 'scroll', 'brush', 'timeline', 'none'):
                    problems.append("line %d: %r cannot become %r" % (no, src, dst))
                else:
                    p["apps"][src] = dst
        else:
            warnings.append("line %d: a dial has no %s" % (no, key))
    if p["haptics"] and p["strength"] == 0:
        warnings.append("haptics on with strength 0")
    return p


def dump_dial(p):
    out = ["# Dial profile", "format = %d" % FORMAT, "kind = dial", "name = %s" % p["name"]]
    out.append("detents = %d" % p["detents"])
    out.append("press = %s" % p["press"])
    out.append("turn = %s" % p["turn"])
    if p["haptics"]:
        out.append("haptics = on")
    else:
        out.append("haptics = off")
    out.append("strength = %d" % p["strength"])
    out.append("ring = %s" % p["ring"])
    if p["idle_dim"]:
        out.append("idle_dim = on")
    else:
        out.append("idle_dim = off")
    out.append("dim_after_s = %ds" % p["dim_after_s"])
    out.append("accel = %d" % p["accel"])
    if p["apps"]:
        pairs = []
        for src in [s for s in ('editor', 'browser', 'player', 'chat') if s in p["apps"]]:
            pairs.append("%s:%s" % (src, p["apps"][src]))
        out.append("apps = " + ", ".join(pairs))
    return "\n".join(out) + "\n"


def describe_dial(p):
    base = default_dial(p["name"])
    head = "Dial '%s'" % p["name"]
    out = [head, "=" * len(head)]
    changed = 0
    mark = " " if p["detents"] == base["detents"] else "*"
    changed += mark == "*"
    bar = "#" * ((p["detents"] - 4) * 10 // 92)
    out.append("%s detents            %5d  [%-10s]" % (mark, p["detents"], bar))
    mark = " " if p["press"] == base["press"] else "*"
    changed += mark == "*"
    out.append("%s press              %s" % (mark, p["press"]))
    mark = " " if p["turn"] == base["turn"] else "*"
    changed += mark == "*"
    out.append("%s turn               %s" % (mark, p["turn"]))
    mark = " " if p["haptics"] == base["haptics"] else "*"
    changed += mark == "*"
    out.append("%s haptics            %s" % (mark, "on" if p["haptics"] else "off"))
    mark = " " if p["strength"] == base["strength"] else "*"
    changed += mark == "*"
    out.append("%s strength           %d " % (mark, p["strength"]))
    mark = " " if p["ring"] == base["ring"] else "*"
    changed += mark == "*"
    out.append("%s ring               %s" % (mark, p["ring"]))
    mark = " " if p["idle_dim"] == base["idle_dim"] else "*"
    changed += mark == "*"
    out.append("%s idle dim           %s" % (mark, "on" if p["idle_dim"] else "off"))
    mark = " " if p["dim_after_s"] == base["dim_after_s"] else "*"
    changed += mark == "*"
    out.append("%s dim after s        %d s" % (mark, p["dim_after_s"]))
    mark = " " if p["accel"] == base["accel"] else "*"
    changed += mark == "*"
    bar = "#" * ((p["accel"] - 10) * 10 // 390)
    out.append("%s accel              %5d  [%-10s]" % (mark, p["accel"], bar))
    mark = " " if p["apps"] == base["apps"] else "*"
    changed += mark == "*"
    if not p["apps"]:
        out.append("%s apps               as printed on it" % mark)
    else:
        out.append("%s apps              " % mark)
        for src, dst in sorted(p["apps"].items()):
            out.append("      %-8s -> %s" % (src, dst))
    out.append("")
    out.append("%d changed from the defaults" % changed)
    return "\n".join(out)


# ----------------------------------------------------------------- advice
# "show" grew opinions. Each kind has its own, they are about how things feel, not about what is allowed.


def _say_pct(v):
    return "%d%%" % max(0, min(100, int(v)))


def _say_ms(v):
    return "%d ms" % v


def advise_pad(p):
    tips = []
    for side in ("left", "right"):
        dz = p["deadzone_" + side]
        if dz < 3:
            tips.append("%s stick: a dead zone of %s will drift on a worn stick" % (side, _say_pct(dz)))
        elif dz > 25:
            tips.append("%s stick: %s is a lot, small aiming moves get lost" % (side, _say_pct(dz)))
    if p["trigger_end"] - p["trigger_start"] < 20:
        tips.append("triggers: only %s of travel left" % _say_pct(p["trigger_end"] - p["trigger_start"]))
    if p["turbo_hz"] > 20 and p["remap"]:
        tips.append("turbo above 20 Hz is ignored by some games")
    if p["vibration"] == 0 and p["gyro"] == "aim":
        tips.append("gyro aim without vibration gives no sense of the edge")
    return tips


def advise_keys(p):
    tips = []
    if p["debounce_ms"] < 3:
        tips.append("debounce %s may double letters" % _say_ms(p["debounce_ms"]))
    if p["debounce_ms"] > 15:
        tips.append("debounce %s is felt when typing fast" % _say_ms(p["debounce_ms"]))
    if p["effect"] == "off" and p["brightness"] > 0:
        tips.append("the lights are off; brightness %s does nothing" % _say_pct(p["brightness"]))
    if p["sleep_min"] == 0:
        tips.append("never sleeps, so the battery is flat by the weekend")
    lost = [k for k in ("lctrl", "lalt") if k in p["remap"] and k not in p["remap"].values()]
    if lost:
        tips.append("nothing types %s any more" % ", ".join(lost))
    return tips


def advise_mouse(p):
    tips = []
    if p["polling_hz"] == "4000" and p["sleep_min"] > 15:
        tips.append("4000 Hz and a long sleep timer eat the battery")
    if p["debounce_ms"] < 2:
        tips.append("debounce %s may double-click" % _say_ms(p["debounce_ms"]))
    stages = p["dpi_stages"]
    for a, b in zip(stages, stages[1:]):
        if b - a < 200:
            tips.append("dpi stages %d and %d feel the same" % (a, b))
    if "left" in p["buttons"] and "left" not in p["buttons"].values():
        tips.append("no button clicks any more")
    return tips


def advise_pedal(p):
    tips = []
    span = p["travel_max"] - p["travel_min"]
    if span < 30:
        tips.append("only %s of the travel is used" % _say_pct(span))
    if p["mode"] == "button" and p["click_at"] - p["release_at"] < 8:
        tips.append("click and release are so close that it will chatter")
    if p["smoothing"] > 30 and p["mode"] == "axis":
        tips.append("smoothing %d lags behind the foot" % p["smoothing"])
    return tips


def advise_dial(p):
    tips = []
    if p["detents"] > 48 and p["haptics"]:
        tips.append("%d clicks a turn feel like a buzz" % p["detents"])
    if p["accel"] > 250:
        tips.append("acceleration %s makes the volume jump" % ("%d%%" % p["accel"]))
    if p["idle_dim"] and p["dim_after_s"] < 20:
        tips.append("dims after %d s, while you are still looking at it" % p["dim_after_s"])
    return tips


def advise(p):
    kind = p["kind"]
    if kind == "pad":
        return advise_pad(p)
    elif kind == "keys":
        return advise_keys(p)
    elif kind == "mouse":
        return advise_mouse(p)
    elif kind == "pedal":
        return advise_pedal(p)
    elif kind == "dial":
        return advise_dial(p)
    return []


# ----------------------------------------------------------------- one for all

def load(text):
    """-> (profile, warnings). Raises ProfileError with everything that is wrong, not only the first."""
    rows, problems = _lines(text)
    warnings = []
    kind = None
    fmt = FORMAT
    rest = []
    for no, key, value in rows:
        if key == 'kind':
            kind = value.lower()
        elif key == 'format':
            try:
                fmt = int(value)
            except ValueError:
                problems.append("line %d: format is a number" % no)
        else:
            rest.append((no, key, value))
    if fmt > FORMAT:
        raise ProfileError(["this file is from a newer version (format %d)" % fmt])
    if fmt < 3:
        # format 1 and 2 called some things differently
        renamed = []
        for no, key, value in rest:
            if key == 'rumble':
                key = 'vibration'
            elif key == 'color' and kind == 'keys':
                key = 'colour'
            elif key == 'sleep':
                key = 'sleep_min'
            elif key == 'map':
                key = 'remap' if kind in ('pad', 'keys') else 'buttons'
            if fmt == 1 and key in ('deadzone_left', 'deadzone_right') and value.replace('.', '', 1).isdigit() and '.' in value:
                value = str(int(float(value) * 100))
            renamed.append((no, key, value))
        rest = renamed
        warnings.append("old file (format %d), saving it will update it" % fmt)
    if kind == 'pad':
        p = parse_pad(rest, problems, warnings)
    elif kind == 'keys':
        p = parse_keys(rest, problems, warnings)
    elif kind == 'mouse':
        p = parse_mouse(rest, problems, warnings)
    elif kind == 'pedal':
        p = parse_pedal(rest, problems, warnings)
    elif kind == 'dial':
        p = parse_dial(rest, problems, warnings)
    elif kind is None:
        raise ProfileError(problems + ["no kind = line"])
    else:
        raise ProfileError(problems + ["unknown kind %r (%s)" % (kind, ", ".join(KINDS))])
    if not p["name"]:
        problems.append("no name")
    if problems:
        raise ProfileError(problems)
    return p, warnings


def new(kind, name):
    if kind == 'pad':
        return default_pad(name)
    if kind == 'keys':
        return default_keys(name)
    if kind == 'mouse':
        return default_mouse(name)
    if kind == 'pedal':
        return default_pedal(name)
    if kind == 'dial':
        return default_dial(name)
    raise ProfileError(["unknown kind %r (%s)" % (kind, ", ".join(KINDS))])


def dump(p):
    return {'pad': dump_pad, 'keys': dump_keys, 'mouse': dump_mouse, 'pedal': dump_pedal, 'dial': dump_dial}[p['kind']](p)


def describe(p):
    k = p['kind']
    if k == 'pad':
        return describe_pad(p)
    elif k == 'keys':
        return describe_keys(p)
    elif k == 'mouse':
        return describe_mouse(p)
    elif k == 'pedal':
        return describe_pedal(p)
    else:
        return describe_dial(p)


def diff(a, b):
    """Lines for people: what b has that a has not."""
    if a['kind'] != b['kind']:
        return ["different things: %s and %s" % (a['kind'], b['kind'])]
    out = []
    for key in a:
        if key == 'kind' or a[key] == b.get(key):
            continue
        x, y = a[key], b.get(key)
        if isinstance(x, dict):
            for src in sorted(set(x) | set(y)):
                if x.get(src) != y.get(src):
                    out.append("%s %s: %s -> %s" % (key, src, x.get(src, src), y.get(src, src)))
        elif isinstance(x, list):
            steps = ["#%d %d->%d" % (i + 1, m, n) for i, (m, n) in enumerate(zip(x, y)) if m != n]
            out.append("%s: %s" % (key, ", ".join(steps)))
        elif isinstance(x, bool):
            out.append("%s: %s -> %s" % (key, "on" if x else "off", "on" if y else "off"))
        else:
            out.append("%s: %s -> %s" % (key, x, y))
    return out


def change(p, assignments):
    """change(p, ["dpi=800"]) -> (new profile, warnings); p itself stays."""
    text = dump(p)
    for a in assignments:
        if '=' not in a:
            raise ProfileError(["%r is not key=value" % a])
        key = a.split('=', 1)[0].strip().lower().replace('-', '_')
        if key in ('kind', 'format'):
            raise ProfileError(["%s cannot be changed" % key])
        if key not in p:
            raise ProfileError(["a %s has no %s" % (p['kind'], key)])
        text += a + "\n"
    new_p, warnings = load(text)
    return new_p, [w for w in warnings if 'given twice' not in w]


# ----------------------------------------------------------------- command line

def _read(path):
    with open(path, encoding='utf-8') as f:
        return f.read()


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if not argv or argv[0] in ('-h', '--help'):
        print(__doc__.strip())
        return 0 if argv else 2
    cmd, args = argv[0], argv[1:]
    try:
        if cmd == 'show':
            if len(args) != 1:
                print("show wants one file", file=sys.stderr)
                return 2
            p, warnings = load(_read(args[0]))
            for w in warnings:
                print("warning: " + w, file=sys.stderr)
            print(describe(p))
            for tip in advise(p):
                print("tip: " + tip)
        elif cmd == 'check':
            bad = 0
            for path in args:
                try:
                    p, warnings = load(_read(path))
                except ProfileError as e:
                    bad += 1
                    for line in e.problems:
                        print("%s: %s" % (path, line))
                    continue
                except OSError as e:
                    bad += 1
                    print("%s: %s" % (path, e.strerror))
                    continue
                for w in warnings:
                    print("%s: warning: %s" % (path, w))
                print("%s: ok (%s)" % (path, p['kind']))
            return 1 if bad else 0
        elif cmd == 'diff':
            if len(args) != 2:
                print("diff wants two files", file=sys.stderr)
                return 2
            a, _ = load(_read(args[0]))
            b, _ = load(_read(args[1]))
            lines = diff(a, b)
            print("\n".join(lines) if lines else "the same")
            return 1 if lines else 0
        elif cmd == 'set':
            if len(args) < 2:
                print("set wants a file and key=value", file=sys.stderr)
                return 2
            p, _ = load(_read(args[0]))
            q, warnings = change(p, args[1:])
            for w in warnings:
                print("warning: " + w, file=sys.stderr)
            with open(args[0], 'w', encoding='utf-8') as f:
                f.write(dump(q))
            for line in diff(p, q):
                print(line)
        elif cmd == 'new':
            if len(args) != 2:
                print("new wants a kind and a name", file=sys.stderr)
                return 2
            sys.stdout.write(dump(new(args[0], args[1])))
        else:
            print("unknown command " + cmd, file=sys.stderr)
            return 2
    except ProfileError as e:
        for line in e.problems:
            print("error: " + line, file=sys.stderr)
        return 1
    except OSError as e:
        print("error: %s: %s" % (e.filename, e.strerror), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
