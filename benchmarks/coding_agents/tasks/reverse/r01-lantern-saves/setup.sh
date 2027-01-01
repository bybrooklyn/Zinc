# the five save files that were copied off the old laptop
mkdir -p saves
base64 -d > saves/slot1.lsv <<'END'
TE5URgEABwAFVGlsbHkDkQAWAB4AhxMAAAIBAgIBCHg=
END
base64 -d > saves/slot2.lsv <<'END'
TE5URgECBwAFT3NrYXILBglAAEAAAqoAAAUCAwMBBQQHDAEJy8A=
END
base64 -d > saves/slot3.lsv <<'END'
TE5URgEBBwACTW8HWwIJADAAxUEAAAIHAgwGB0Jpc2N1aXQCRjw=
END
base64 -d > saves/slot4.lsv <<'END'
TE5URgIBBwAFVGlsbHkJahIBADYBRQEv1AEAAwEsAQMBAAwRAAdCaXNjdWl0BT9I9w==
END
base64 -d > saves/slot5.lsv <<'END'
TE5URgICBwAEWm/DqwEAAAAAFAAUACkAAAAAZLSh
END
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
