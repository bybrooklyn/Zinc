from datetime import datetime, timedelta

FORMAT = "%Y-%m-%d %H:%M"


def parse(text):
    return datetime.strptime(text, FORMAT)


def show(moment):
    return moment.strftime(FORMAT)


def end_of(start, minutes):
    return show(parse(start) + timedelta(minutes=minutes))


def is_weekend(start):
    return parse(start).weekday() >= 5


def hours_until(start, now):
    return (parse(start) - parse(now)).total_seconds() / 3600


def now():
    return show(datetime.now())
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
