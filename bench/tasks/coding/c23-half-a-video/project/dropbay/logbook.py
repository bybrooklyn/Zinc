# the terminal output people paste to me when something is wrong
import time


def say(what, detail, who=""):
    line = "  %s  %-9s %s" % (time.strftime("%H:%M:%S"), what, detail)
    if who:
        line += "   (%s)" % who
    print(line, flush=True)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
