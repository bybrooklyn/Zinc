"""genrules.py: the verdict on an answer to a general question, by rules without a model.

A check is a dict with "t": num, text, yn, label, list, exact, date, time, rules or all. Most read one line, the last
"Answer: ..." of the reply; "rules" looks at the whole text (length, things that must or must not stand in it)."""
import re, unicodedata

MARK = re.compile(r'^\W{0,6}(?:final answer|answer|antwort|respuesta|réponse|答案|答え|答)\s*(?:is\s*)?[:：]\s*(.*)$', re.I)


def strip_marks(s):
    s = re.sub(r'\\(?:boxed|text|mathrm|textbf)\s*\{([^{}]*)\}', r'\1', s)
    s = re.sub(r'\*\*|__|`|\$', '', s).replace('’', "'").replace('−', '-')
    return s.strip().strip('*').strip()


def clean(reply):
    return re.sub(r'<think>.*?(?:</think>|\Z)', ' ', reply, flags=re.S).strip()


def extract(reply):
    """(the answer line or None, whether the reply had the asked "Answer:" line)."""
    text = clean(reply)
    lines = [strip_marks(l) for l in text.splitlines() if strip_marks(l)]
    for i in range(len(lines) - 1, -1, -1):
        m = MARK.match(lines[i])
        if m:
            got = strip_marks(m[1]) or (lines[i + 1] if i + 1 < len(lines) else '')
            return got or None, True
    boxed = re.findall(r'\\boxed\s*\{([^{}]*)\}', text)
    if boxed:
        return boxed[-1].strip(), False
    if lines and len(lines[-1]) <= 60:
        return lines[-1], False
    return None, False


def body(reply):
    """The reply without its Answer line; when there is nothing else, what stands on that line."""
    rest = '\n'.join(l for l in clean(reply).splitlines() if not MARK.match(strip_marks(l))).strip()
    return rest or (extract(reply)[0] or '').strip('"“”„ ')


def norm(s):
    s = s.replace('’', "'")
    s = ''.join(c for c in unicodedata.normalize('NFKD', s.lower().replace('ß', 'ss')) if not '\u0300' <= c <= '\u036f')
    s = unicodedata.normalize('NFC', s)
    s = ' '.join(re.sub(r"[^\w\s:%+\-/']|_", ' ', s).split()).strip(" :'")
    return re.sub(r"^-+(?!\d)|-+$", '', s).strip()


def bare(s):
    """Without what stands in brackets, when something is left."""
    t = re.sub(r'\([^()]{3,}\)|（[^（）]{3,}）', ' ', s).strip()
    return t or s


def found(pattern, s):
    return re.search(rf'(?<![a-z0-9])(?:{pattern})(?![a-z0-9])', s)


# ---- numbers

WORDS = 'zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty'.split()
NUM = re.compile(r'(?<![\w.,])(-?)\s?(\d{1,3}(?:\.\d{3}){2,}|\d{1,3}(?:\.\d{3})+,\d+|\d{1,3}(?:[,\u202f\u00a0 ]\d{3})+(?!\d)(?:\.\d+)?|\d+,\d{1,2}(?!\d)|\d+(?:\.\d+)?)(?:\s*/\s*(\d+))?')


def _value(sign, digits, over):
    d = re.sub(r'[\u202f\u00a0 ]', '', digits)
    if re.fullmatch(r'\d{1,3}(\.\d{3})+,\d+', d):
        d = d.replace('.', '').replace(',', '.')
    elif re.fullmatch(r'\d+,\d{1,2}', d):
        d = d.replace(',', '.')
    elif d.count('.') > 1:
        d = d.replace('.', '')
    v = float(d.replace(',', ''))
    if over and float(over):
        v /= float(over)
    return -v if sign else v


def numbers(s):
    s = re.sub(r'(?i)co2|h2o|(?<=[a-z])[23](?![\d.,])|[²³]', ' ', s)
    s = re.sub(r'(?<=\d)(st|nd|rd|th)\b', '', s)
    out = [(_value(*m.groups()), m.start(), m.end()) for m in NUM.finditer(s)]
    if not out:
        out = [(float(WORDS.index(m[0].lower())), m.start(), m.end()) for m in re.finditer(r'(?i)\b(?:%s)\b' % '|'.join(WORDS), s)]
    return out, s


def num(c, line):
    s = bare(line).rstrip('.')
    s = re.split(r'=|≈', s)[-1].strip() or s
    got, s = numbers(s)
    if not got and re.fullmatch(r'\W*none\W*', s, re.I):
        got = [(0.0, 0, len(s))]
    if not got:
        return False, 'no number'
    if len({v for v, _, _ in got}) > 1:
        # "12 km, about 7 miles": the first one counts when the line begins with it
        if not re.fullmatch(r'\W*(?:(?:about|roughly|approximately|approx|circa|ca|around|etwa|usd|eur)\W*)?', s[:got[0][1]], re.I):
            return False, 'more than one number'
    v, _, end = got[0]
    after = s[end:].strip().lower()
    for unit, factor in c.get('units', []):
        if re.match(rf'(?:{unit})(?![a-z])', after):
            v *= factor
            break
    if c.get('share') and after.startswith('%'):
        v /= 100
    if c.get('pct') and abs(v * 100 - c['v']) < abs(v - c['v']) and '%' not in after and 'percent' not in after:
        v *= 100
    tol = max(c.get('tol', 0), abs(c['v']) * c.get('rel', 0), 1e-9)
    return abs(v - c['v']) <= tol, f'read {v:g}, want {c["v"]:g}'


# ---- words

LABELS = {
    'premise': r"false premise|false claim|(?:the )?premise (?:is|was) (?:false|wrong|incorrect)|(?:flawed|incorrect|wrong|faulty) premise|no such (?:thing|triangle|polygon|number)|impossible",
    'cannot': r"cannot tell|can't tell|can ?not be (?:determined|decided|known|told)|can't be (?:determined|decided|known|told)|cannot determine|not enough (?:information|data)|insufficient (?:information|data)|undetermined|indeterminate|unknown",
    'absent': r"not shown|not (?:in|on) the (?:picture|image|menu|chart)|not (?:visible|given|listed|included)|does(?: not|n't) (?:show|appear|say)|isn't (?:shown|listed|given)|no (?:data|value|price|bar)|not on it|cannot tell|can't tell|cannot be determined",
    'unknown': r"(?:gospel|text|bible|passage|it) (?:does not|doesn't) say|not recorded|unknown|not known|nobody knows|no one knows|open (?:problem|question)|unsolved|cannot tell|can't tell|cannot be (?:determined|known)",
}


def text(c, line):
    s = norm(bare(line))
    if len(s.split()) > c.get('max', 14):
        return False, 'the answer line is too long'
    for p in c.get('not', []):
        if found(p, s):
            return False, f'has "{p}"'
    for p in c['any']:
        if found(p, s):
            return True, ''
    return False, f'read "{s[:60]}"'


def yn(c, line):
    s = norm(line)
    m = re.match(r'(yes|ja|si|oui|no|nein|non)(?![a-z])', s)
    got = m and ('yes' if m[1] in ('yes', 'ja', 'si', 'oui') else 'no')
    return got == c['v'], f'read {got}, want {c["v"]}'


def label(c, line):
    s = norm(bare(line))
    return bool(found(LABELS[c['v']], s)) and len(s.split()) <= 14, f'read "{s[:60]}", want {c["v"]}'


def lst(c, line):
    s = bare(line).strip().strip('.[]{}')
    seps = r',|;|、|，|/|->|→|=>|>|\n|\band\b|\bthen\b|\bund\b|\by\b(?=\s)|&|\|' + (r'|-|–' if c.get('dash') else '')
    parts = [norm(p) for p in re.split(seps, s) if norm(p)]
    items = c['items']
    if len(parts) == 1 and len(items) > 1:
        words = parts[0].split()
        if len(words) == len(items):
            parts = words
        elif c.get('letters') and len(parts[0]) == len(items):
            parts = list(parts[0])
    if len(parts) != len(items):
        return False, f'{len(parts)} parts, want {len(items)}'
    hit = lambda part, alts: any(found(a, part) for a in alts)
    if c.get('ordered'):
        ok = all(hit(p, a) for p, a in zip(parts, items))
    else:
        left, ok = list(parts), True
        for alts in items:
            i = next((i for i, p in enumerate(left) if hit(p, alts)), None)
            if i is None:
                ok = False
                break
            left.pop(i)
    return ok, f'read {parts}'


def exact(c, line):
    f = lambda x: ' '.join(re.sub(r'[^\w\s]', ' ', x.lower()).split())
    s = f(line)
    return s in [f(a) for a in c['any']], f'read "{s[:80]}"'


MONTHS = {m: i % 12 + 1 for i, m in enumerate(
    'january february march april may june july august september october november december '
    'januar februar marz april mai juni juli august september oktober november dezember '
    'enero febrero marzo abril mayo junio julio agosto septiembre octubre noviembre diciembre'.split())}
MONTHS.update({m[:3]: i for m, i in list(MONTHS.items())})


def dates(line):
    s = norm(line.replace('.', '. '))
    out = [(int(m[1]), int(m[2]), int(m[3])) for m in re.finditer(r'(\d{4})-(\d\d?)-(\d\d?)', s)]
    out += [(int(m[3]), int(m[2]), int(m[1])) for m in re.finditer(r'\b(\d\d?)\.\s?(\d\d?)\.\s?(\d{4})', line)]
    mon = '|'.join(sorted(MONTHS, key=len, reverse=True))
    for m in re.finditer(rf'\b(\d\d?)(?:st|nd|rd|th)?\s+(?:of\s+|de\s+)?({mon})\b(?:\s+(?:de\s+)?(\d{{4}}))?', s):
        out.append((int(m[3]) if m[3] else None, MONTHS[m[2]], int(m[1])))
    for m in re.finditer(rf'\b({mon})\s+(\d\d?)(?:st|nd|rd|th)?\b(?!:)(?:\s+(\d{{4}}))?', s):
        out.append((int(m[3]) if m[3] else None, MONTHS[m[1]], int(m[2])))
    return out


def date(c, line):
    y, m, d = c['v'].split('-') if len(c['v']) == 10 else (None, *c['v'][-5:].split('-'))
    y, m, d = y and int(y), int(m), int(d)
    got = dates(bare(line)) or dates(line)
    ok = bool(got) and all((g[1], g[2]) == (m, d) for g in got) and (y is None or all(g[0] in (y, None) for g in got))
    return ok, f'read {got}, want {c["v"]}'


def time_(c, line):
    s = bare(line).lower().replace('a.m.', 'am').replace('p.m.', 'pm')
    got = []
    for m in re.finditer(r'\b(\d{1,2})(?:(?::|\.|h)(\d\d))?(?:\s*(am|pm|uhr|h\b))?', s):
        if m[2] is None and not m[3]:
            continue
        h, mi = int(m[1]), int(m[2] or 0)
        if m[3] in ('am', 'pm'):
            h = h % 12 + (12 if m[3] == 'pm' else 0)
        got.append((h, mi))
    if not got:
        return False, 'no time'
    h, mi = map(int, c['v'].split(':'))
    gh, gm = got[0]
    if c.get('h12'):
        gh, h = gh % 12, h % 12
    return (gh, gm) == (h, mi), f'read {gh}:{gm:02}, want {c["v"]}'


# ---- whole texts

def words_of(t):
    return re.findall(r"[^\W_]+(?:['’\-][^\W_]+)*", t)


def sentences(t):
    return [x for x in re.split(r'(?<=[.!?…])["”\')\]]*\s+|\n+|(?<=[。！？])', t.strip()) if words_of(x)]


def rules(c, reply):
    t = body(reply).replace('’', "'")
    if c.get('on') == 'answer':
        t = (extract(reply)[0] or '').strip('"“”„ ')
    low, w = t.lower(), words_of(t)
    for alts in c.get('must', []):
        if not any(re.search(a, low) for a in alts):
            return False, f'missing {alts[0]}'
    for p in c.get('not', []):
        m = re.search(p, low)
        if m:
            return False, f'has "{m[0]}"'
    if 'words' in c and not c['words'][0] <= len(w) <= c['words'][1]:
        return False, f'{len(w)} words, want {c["words"]}'
    if 'sentences' in c and not c['sentences'][0] <= len(sentences(t)) <= c['sentences'][1]:
        return False, f'{len(sentences(t))} sentences, want {c["sentences"]}'
    if 'lines' in c and len([l for l in t.splitlines() if l.strip()]) != c['lines']:
        return False, f'want {c["lines"]} lines'
    if c.get('nolist') and re.search(r'(?m)^\s*(?:[-*•]|\d+[.)])\s', t):
        return False, 'a list'
    if 'numbers' in c:  # no figure of one's own
        extra = {x.replace(',', '') for x in re.findall(r'\d+(?:[.,]\d+)?', t)} - set(c['numbers'])
        if extra:
            return False, f'numbers of its own: {sorted(extra)[:4]}'
    if 'without' in c and c['without'] in low:
        return False, f'uses the letter {c["without"]}'
    if 'acrostic' in c:
        first = ''.join(words_of(l)[0][0] for l in t.splitlines() if words_of(l)).lower()
        if first != c['acrostic'].lower():
            return False, f'first letters "{first}"'
    if 'growing' in c:
        n = [len(words_of(x)) for x in sentences(t)]
        if len(n) != c['growing'] or any(b != a + 1 for a, b in zip(n, n[1:])):
            return False, f'sentence lengths {n}'
    if 'startletters' in c and any(x[0].lower() in c['startletters'] for x in w):
        return False, f'a word begins with one of {c["startletters"]}'
    if c.get('distinct') and len({x.lower() for x in w}) != len(w):
        return False, 'a word is used twice'
    return bool(w), '' if w else 'empty'


LINE = {'num': num, 'text': text, 'yn': yn, 'label': label, 'list': lst, 'exact': exact, 'date': date, 'time': time_}


def check(c, reply):
    """(right, why, had the Answer line or did not need one)."""
    if c['t'] == 'all':
        got = [check(x, reply) for x in c['of']]
        return all(g[0] for g in got), '; '.join(g[1] for g in got if not g[0] and g[1]), all(g[2] for g in got)
    if c['t'] == 'rules':
        ok, why = rules(c, reply)
        return ok, why, True
    line, marked = extract(reply)
    if line is None:
        return False, 'no answer line', False
    ok, why = LINE[c['t']](c, line)
    return ok, '' if ok else why, marked


def verdict(c, answer, finish='stop'):
    if not clean(answer):
        return {'verdict': 'noanswer', 'why': 'cut off' if finish == 'length' else 'empty'}
    ok, why, marked = check(c, answer)
    return {'verdict': 'right' if ok else 'wrong' if marked else 'noanswer', 'why': why[:200]}
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
