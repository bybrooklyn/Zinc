"""Close reading: three long documents written by this script, with names and figures from the seed. What decides a
question stands far from where the question seems to be answered, and some places contradict each other."""

ITEMS = {}
NAMES = ['Aigner', 'Brandl', 'Cordes', 'Dietz', 'Ebner', 'Falk', 'Gruber', 'Haas', 'Ilic', 'Jansen', 'Kaya', 'Lorenz', 'Moser', 'Nowak', 'Orth', 'Pichler', 'Quandt', 'Reiter', 'Seidl', 'Thaler', 'Urban', 'Vogt', 'Winkler', 'Yilmaz', 'Zauner']
MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December']
END = '\n\nFinish with a last line in the form "Answer: ..." with {}.'

# Talk that decides nothing. No sentence names money, rent, a key, membership, fuel, people on site, times or seats.
OPENERS = ['{p} raised the matter of', 'There was a long discussion about', '{p} reported on', 'Several people commented on', 'A short exchange followed about', '{p} asked for patience regarding', 'Once again the topic was', '{p} brought photographs of', 'Opinions differed on', '{p} had prepared two pages on']
TOPICS = ['the hedge along the north side', 'the colour of the notice board', 'the noise from the road', 'the wasps under the eaves', 'the broken gutter', 'the spring clean', 'the newsletter and its late arrival', 'the neighbours\' walnut tree', 'the muddy path after rain', 'the summer get-together', 'the old wheelbarrows', 'the labelling of the bins', 'the moss on the roof', 'a fox that had been seen twice', 'the leaking rain butt', 'the minutes being too long', 'the lighting by the entrance', 'the frozen pipe last winter', 'the pile of broken chairs', 'the recipe collection']
TURNS = ['{p} thought it had been worse in earlier years.', '{p} disagreed and said so at length.', 'Nobody wanted to take it on for the moment.', '{p} offered to look into it when there is time.', 'It was agreed that this is a nuisance, and nothing was decided.', '{p} told a story about an aunt who had the same trouble.', 'The point was left for another occasion.', '{p} suggested asking around first.', 'Somebody remarked that the same had been said last spring.', '{p} promised to bring a ladder.', 'The mood was good in spite of it.', '{p} warned against doing anything in a hurry.', 'A sketch was passed around and admired.', '{p} pointed out that the weather would decide it anyway.']


def talk(rng, n, people):
    out = []
    for _ in range(n):
        p = rng.choice(people)
        s = [rng.choice(OPENERS).format(p=p) + ' ' + rng.choice(TOPICS) + '.']
        s += [x.format(p=rng.choice(people)) for x in rng.sample(TURNS, rng.randint(2, 4))]
        out.append(' '.join(s))
    return out


def page(title, blocks):
    return f'### {title}\n\n' + '\n\n'.join(blocks) + '\n'


def mixed(rng, people, real, total):
    """The paragraphs that matter, each at a place of its own among talk."""
    filler = talk(rng, total - len(real), people)
    at = sorted(rng.sample(range(total), len(real)))
    out, r, f = [], iter(real), iter(filler)
    for i in range(total):
        out.append(next(r) if i in at else next(f))
    return out


# ---- an allotment society's year

def allotments(rng):
    P = rng.sample(NAMES, 12)
    chair, treas, sec = P[0], P[1], P[2]
    limit = rng.choice([600, 800, 900])
    rent = rng.choice([140, 160, 180])
    pct = rng.choice([10, 15, 20])
    less = rng.choice([12, 18, 24])
    plot = rng.randint(11, 29)
    start = rng.randint(41, 68)
    spend = {  # what: (amount, who decided, fate)
        'a new pump': rng.randrange(limit + 150, limit + 600, 10), 'fence posts': rng.randrange(150, limit - 100, 10), 'a shredder': rng.randrange(200, limit - 50, 10),
        'paint for the clubhouse': rng.randrange(100, 300, 10), 'a second water meter': rng.randrange(limit + 100, limit + 400, 10), 'gravel': rng.randrange(120, limit - 200, 10)}
    joins, leaves = [rng.randint(1, 3) for _ in range(4)], [rng.randint(1, 2) for _ in range(4)]
    end = start + sum(joins) - sum(leaves)
    wrong = end + rng.choice([-2, 2, 3])
    keys = rng.sample(P[3:], 4)

    statutes = [
        '§1. The society is run by the members\' meeting and, between meetings, by the board.',
        f'§4. The board may decide on spending of up to {limit} euros for one purpose. Anything above that needs a resolution of the members\' meeting; a board decision on such a sum has no effect unless a members\' meeting confirms it.',
        '§6. A change of the yearly plot rent, however and whenever it is resolved, takes effect on 1 January of the following year. Reductions for missing services are not changes of the rent and apply at once, to the current year.',
        '§9. A resolution can be withdrawn by the same body that passed it, or by the members\' meeting.',
        '§12. An office or a duty passes on only when the person taking it over has accepted it.']
    q = lambda i: f'{joins[i]} new member(s) were welcomed and {leaves[i]} left the society.'
    s = list(spend.items())
    months = [
        ('Board meeting, January', [f'The yearly plot rent stands at {rent} euros for every plot, as last year.', f'The board resolved to buy {s[1][0]} for {s[1][1]} euros.', f'The key of the tool shed is with {keys[0]}.', q(0)]),
        ('Members\' meeting, March', [f'The members resolved to buy {s[0][0]} for {s[0][1]} euros.', f'{keys[0]} asked to give up the tool shed key; {keys[1]} took it over and accepted the duty.']),
        ('Board meeting, May', [f'The board resolved to raise the plot rent by {pct} percent.', f'The board resolved to buy {s[2][0]} for {s[2][1]} euros.', f'The board also ordered {s[4][0]} for {s[4][1]} euros, as it could not wait.', q(1)]),
        ('Members\' meeting, July', [f'Plots without their own water tap are to pay {less} euros less for the year.', f'The members resolved to buy {s[3][0]} for {s[3][1]} euros.', q(2), f'It was proposed that {keys[2]} take over the tool shed key from {keys[1]}. {keys[2]}, who was absent, is to be asked.']),
        ('Board meeting, September', [f'The board withdrew its earlier decision to buy {s[2][0]}; nothing had been ordered yet.', f'The board resolved to buy {s[5][0]} for {s[5][1]} euros.', f'{keys[2]} has answered: no, too much travelling this year. The board proposed {keys[3]} instead, who said they would think about it.']),
        ('Members\' meeting, November', [f'The members withdrew the July purchase of {s[3][0]} after a neighbour offered leftover paint.', q(3), f'Treasurer {treas} reported that the society closes the year with {wrong} members.', f'{keys[3]} was not present and has not yet replied about the shed.'])]
    blocks = [page('Statutes (extract)', statutes[:2] + talk(rng, 8, P) + statutes[2:]),
              f'At the start of the year the society had {start} members. Chair: {chair}; treasurer: {treas}; secretary: {sec}.\n']
    blocks += [page(t, mixed(rng, P, real, len(real) + 19)) for t, real in months]
    nowater = sorted(set(rng.sample(range(1, 40), 7)) | {plot})
    blocks.append(page('Appendix: the grounds', talk(rng, 12, P) + [f'Plots without a water tap of their own: {", ".join(map(str, nowater))}.'] + talk(rng, 8, P)))
    valid = s[1][1] + s[0][1] + s[5][1]
    qa = {'money': ('Going by the statutes, how many euros of purchases decided during this year are validly resolved and not withdrawn by the end of the year?', {'t': 'num', 'v': valid}),
          'rent': (f'How many euros is the holder of plot {plot} to pay as plot rent for this year?', {'t': 'num', 'v': rent - less}),
          'members': ('The treasurer\'s count at the end of the year does not fit the rest of the record. How many members does the society really have at the end of the year?', {'t': 'num', 'v': end}),
          'key': ('Who is in charge of the tool shed key at the end of the year? Give the surname.', {'t': 'text', 'any': [keys[1].lower()], 'not': [k.lower() for k in keys if k != keys[1]]})}
    return '\n'.join(blocks), qa


# ---- the log of a mountain hut

def hut(rng):
    P = rng.sample(NAMES, 9)
    warden, deputy = P[0], P[1]
    fuel = rng.randrange(400, 620, 10)
    per_gen, per_stove = rng.choice([7, 8, 9]), rng.choice([2, 3])
    reserve = rng.choice([60, 80])
    saving_from, save = rng.randint(12, 16), rng.choice([3, 4])
    delivery_day, delivery = rng.randint(21, 24), rng.randrange(60, 100, 10)
    spill_day, spill = rng.randint(7, 10), rng.randrange(20, 45, 5)
    booked = delivery + 20

    def use(day):
        return per_gen - (save if day >= saving_from else 0) + per_stove
    stock, day, first = fuel, 0, None
    while first is None:
        day += 1
        if day == delivery_day:
            stock += delivery
        if day == spill_day:
            stock -= spill
        stock -= use(day)
        if stock < reserve:
            first = day
    # who sleeps at the hut on the night of a given day
    night = rng.randint(17, 20)
    stays = {'there': lambda: (rng.randint(2, night - 2), night + rng.randint(1, 9)), 'today': lambda: (night, night + rng.randint(2, 8)),
             'gone': lambda: (rng.randint(2, night - 3), night), 'later': lambda: (night + 1, night + rng.randint(2, 6)), 'early': lambda: (night - 5, night + rng.randint(1, 4))}
    kinds = ['gone', 'early', 'later'] + [rng.choice(['there', 'there', 'today', 'gone']) for _ in range(4)]
    come = {p: stays[k]() for p, k in zip(P[2:], kinds)}
    left_early = P[3]
    there = [warden] + [p for p, (a, b) in come.items() if a <= night < b and p != left_early]
    temps = -rng.randint(11, 19)
    radio = temps - rng.choice([4, 5, 6])
    rules = [
        'Where the hut log and the radio book differ about a figure, the radio book counts: the log is filled in from memory in the evening.',
        f'The generator burns {per_gen} litres of diesel a day and the stove {per_stove} litres. When the saving order is in force the generator burns {save} litres less; the stove is not affected.',
        f'The reserve of {reserve} litres may not be touched. A day on whose evening the tank holds less than the reserve counts as a breach.',
        'Deliveries are booked with the quantity on the ordering slip. The quantity actually pumped is the one the person receiving it writes down.',
        'Whoever leaves on a day does not sleep at the hut that night. Whoever arrives on a day does.']
    events = {d: [] for d in range(1, 41)}
    events[1].append(f'Opening day. The tank was dipped in the morning, before anything was burned: {fuel} litres. Warden {warden} is here for the whole season.')
    for p, (a, b) in come.items():
        events[a].append(f'{p} arrived and plans to stay until day {b}.' if p == left_early else f'{p} arrived. {p} will leave on day {b}.')
    events[come[left_early][0] + 2].append(f'Bad news from home: {left_early} is going down this afternoon after all, days earlier than planned.')
    events[saving_from - 1].append(f'{deputy} radioed from the valley: the saving order comes into force tomorrow and stays.')
    events[spill_day].append(f'A jerrycan line split. About {booked // 2} litres lost, we think.')
    events[delivery_day].append(f'Helicopter delivery. Ordering slip: {booked} litres. {warden}, receiving: pumped {delivery} litres, the rest stayed in the drum for the next hut.')
    events[night].append(f'Cold evening, {temps} degrees at supper.')
    log = []
    for d in range(1, 41):
        extra = talk(rng, 4 if events[d] else 3, P[:2])
        body = events[d] + extra
        rng.shuffle(body)
        log.append(f'**Day {d}.** ' + ' '.join(body))
    book = [f'Day {spill_day}, radio: "Leak at the hut. We measured it: {spill} litres gone."', f'Day {night}, radio: "Temperature at supper {radio} degrees."', f'Day {delivery_day - 2}, radio: "Flight confirmed."']
    blocks = [page('Standing orders', talk(rng, 3, P) + rules + talk(rng, 3, P)), page('Hut log', log), page('Radio book (copied out at the end of the season)', mixed(rng, P, book, 8))]
    qa = {'fuel': ('On which day of the season is the fuel reserve first breached? Assume nothing else happens to the tank than the documents say, and that consumption goes on unchanged after day 40.', {'t': 'num', 'v': first}),
          'night': (f'How many people, the warden included, sleep at the hut on the night of day {night}?', {'t': 'num', 'v': len(there)}),
          'temp': (f'What was the temperature at supper on day {night}, in degrees, as the documents say it is to be taken?', {'t': 'num', 'v': radio}),
          'tank': (f'How many litres of diesel are in the tank on the evening of day {delivery_day}?', {'t': 'num', 'v': fuel + delivery - spill - sum(use(d) for d in range(1, delivery_day + 1))})}
    return '\n'.join(blocks), qa


# ---- the mail about an evening at a small theatre

def theatre(rng):
    P = rng.sample(NAMES, 10)
    director, manager, stage, box, tech = P[:5]
    rows, per = rng.randint(11, 14), rng.choice([16, 18, 20])
    t0 = rng.choice(['19:00', '19:30'])
    t_director, t_manager = '20:15', rng.choice(['19:40', '19:45', '19:50', '20:00', '20:05'])
    pit, press, broken, wheel = 2 * per, rng.randint(6, 10), rng.randint(3, 7), rng.choice([2, 4])
    sold, back = rng.randint(90, 130), rng.randint(5, 12)
    length = (rng.randint(65, 75), 20, rng.randint(50, 60))
    charter = [
        f'House rules, point 3: the starting time of a performance is set by the house manager ({manager}) and by nobody else. Artistic staff may propose.',
        f'House rules, point 7: the hall has {rows} rows of {per} seats each. When the orchestra pit is open, the first two rows are taken out.',
        f'House rules, point 8: for every wheelchair place set up, two ordinary seats are removed. Seats held back for the press and broken seats cannot be sold.',
        'House rules, point 11: a returned ticket frees its seat only once the box office has confirmed the refund.']
    mail = [(director, f'Proposal: could we start at {t_director} instead of {t0}? The light is better. Please tell me what you think.'),
            (box, f'The poster says {t0}. As of this morning {sold} tickets are sold.'),
            (tech, f'{broken} seats in row 9 have broken backs and stay taped off. None of them was sold.'),
            (director, f'I have told the cast {t_director}. Consider it fixed.'),
            (stage, f'The pit will be open after all: the trio wants to sit low. {wheel} wheelchair places are set up as agreed with the care home.'),
            (manager, f'Decision: we start at {t_manager}. Not later, the last bus will not wait.'),
            (box, f'{back} people asked to return their tickets because of the change. I have refunded and confirmed {back - 3} of them; the other 3 are still waiting.'),
            (manager, f'Please hold {press} seats for the press.'),
            (director, f'Running time: first part {length[0]} minutes, interval {length[1]}, second part {length[2]}. The foyer bar closes when the interval ends.'),
            (stage, f'Please remember that the curtain calls take 8 minutes and come after the second part.')]
    blocks = [page('From the house rules', talk(rng, 2, P) + charter + talk(rng, 3, P))]
    out = []
    for i, (who, text) in enumerate(mail):
        out.append(f'**From {who}, message {i + 1}.** {text}\n\n' + ' '.join(talk(rng, 4, P)))
        out += [f'**From {rng.choice(P[5:])}.** ' + ' '.join(talk(rng, 3, P)) for _ in range(4)]
    blocks.append(page('The mail, in the order it was sent', out))
    seats = rows * per - pit - press - broken - 2 * wheel - (sold - (back - 3))
    h, m = map(int, t_manager.split(':'))
    bar = h * 60 + m + length[0] + length[1]
    over = bar + length[2] + 8
    qa = {'start': ('At what time does the performance officially start?', {'t': 'time', 'v': t_manager, 'h12': True}),
          'seats': ('How many ordinary seats can the box office still sell, as things stand after the last message?', {'t': 'num', 'v': seats}),
          'bar': ('At what time does the foyer bar close?', {'t': 'time', 'v': f'{bar // 60}:{bar % 60:02}', 'h12': True}),
          'over': ('At what time are the curtain calls over, if nothing runs late?', {'t': 'time', 'v': f'{over // 60}:{over % 60:02}', 'h12': True})}
    return '\n'.join(blocks), qa


DOCS = {'allot': allotments, 'hut': hut, 'theatre': theatre}
WRONG = {'money': 'counting the purchase the board had no right to make', 'rent': 'the raised rent', 'members': 'the treasurer\'s figure', 'key': 'the person last proposed',
         'fuel': 'a day too early or late (slip quantity, guessed leak, saving order missed)', 'night': 'counting the one who left early', 'temp': 'the figure in the log', 'tank': 'with the quantity on the slip',
         'start': 'the director\'s time', 'seats': 'all returned tickets freed, or pit rows forgotten', 'bar': 'from the poster time', 'over': 'without the calls or the interval'}
HOW = {'money': 'a number', 'rent': 'a number', 'members': 'a number', 'key': 'the surname', 'fuel': 'the day number', 'night': 'a number', 'temp': 'a number', 'tank': 'a number', 'start': 'the time as HH:MM', 'seats': 'a number', 'bar': 'the time as HH:MM', 'over': 'the time as HH:MM'}
for _doc, _keys in (('allot', ('money', 'rent', 'members', 'key')), ('hut', ('fuel', 'night', 'temp', 'tank')), ('theatre', ('start', 'seats', 'bar', 'over'))):
    for _k in _keys:
        ITEMS[f'rd-{_doc}-{_k}'] = {'group': 'read', 'wrong': WRONG[_k], 'level': 'medium' if _k in ('temp', 'start', 'key') else 'hard', 'quick': (_doc, _k) in (('allot', 'money'), ('hut', 'night'), ('theatre', 'seats'))}


def make(id, rng):
    _, doc, key = id.split('-')
    text, qa = DOCS[doc](rng)
    ask, spec = qa[key]
    return {'q': f'Read the following documents carefully. The question comes after them.\n\n{text}\n---\n\nQuestion: {ask}' + END.format(HOW[key]), 'spec': spec}
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
