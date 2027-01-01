"""Drawing of the queue screen."""

HELP = "q quit  c cancel  ↑↓ move"

def row(job, selected, width):
    mark = ">" if selected else " "
    name_w = min(40, width - 37)
    return f"{mark} {job.number:>4}  {job.name[:name_w]:<{name_w}}  {job.owner:<10}  {job.pages:>4}p  {job.state}"


def lines(jobs, selected, top, width, height):
    waiting = sum(1 for j in jobs if j.state == "queued")
    out = [f"Print queue: {len(jobs)} jobs, {waiting} waiting", "-" * width]
    body = height - 3
    for i in range(top, min(top + body, len(jobs))):
        out.append(row(jobs[i], i == selected, width))
    while len(out) < height - 1:
        out.append("")
    out.append(HELP)
    return out


def paint(out, rows):
    out.write("\x1b[H")
    for r in rows:
        out.write(r + "\n")
    out.flush()
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
