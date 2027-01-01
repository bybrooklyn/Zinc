# dropbay

Lets a friend put files into one folder of yours, over your own link.

    python3 -m dropbay ~/Incoming --write
    python3 -m dropbay ~/Incoming            # they can only look and download

It prints a link with a key in it. `--port N` picks the port (default: a free one).

## Upload protocol

The page in the browser and the little uploader Sam uses (`sam_upload.py`, do not break it, he will not update) both
send a file in pieces:

    PUT /api/upload?path=NAME&offset=N&size=TOTAL[&final=1][&overwrite=1]
    header X-Dropbay: 1

- `offset` is where this piece starts, `size` the length of the whole file.
- Answer 200 `{"size": bytes_on_disk}`.
- 409 `{"error": "offset", "size": N}` when the server has a different amount than `offset` says; the uploader then
  goes on from N.
- 409 `{"error": "exists"}` when the file is there and `overwrite` was not given.
- `final=1` marks the last piece. Only a 200 on that one means "the file is there".

Unfinished uploads wait as `NAME.part` and are not listed.

TODO: resume after restart of the server (works by accident at the moment?)
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
