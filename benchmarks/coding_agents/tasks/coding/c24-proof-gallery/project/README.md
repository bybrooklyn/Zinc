# proofshare

I put a shoot's proofs in a folder, run this, and send the client the link. They look, they mark favourites,
they take everything home as one tar.

    node src/cli.js ~/shoots/harbour --port 8100
    node src/cli.js ~/shoots/harbour --public-url https://proofs.example.net   (behind the proxy at the studio)

Without `--public-url` the client is in the studio, on the same wifi, plain http.

Uploading from my second camera: `PUT /api/upload?name=X` with the file as the body and the header `X-Proof: 1`
(only with `--write`). While it arrives it is called `X.part`.

Favourites are kept in `.favourites.json` next to the pictures.

- watermarking: started in src/mark.js, not used yet
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
