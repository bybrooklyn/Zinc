import fernhttp
import quillparse
import tarsafe
import emberlog

client = fernhttp.Client()


def take(job):
    tarsafe.extract(job.archive, job.folder)
    return quillparse.parse(job.ticket)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
