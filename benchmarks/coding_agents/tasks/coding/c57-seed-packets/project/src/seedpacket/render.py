import string

# the label layouts are text files, so that the gardeners can change them
TEMPLATES = "src/seedpacket/templates"


def label(plant, sow, style="plain"):
    with open(f"{TEMPLATES}/{style}.txt", encoding="utf-8") as f:
        return string.Template(f.read()).substitute(plant=plant.title(), sow=sow)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
