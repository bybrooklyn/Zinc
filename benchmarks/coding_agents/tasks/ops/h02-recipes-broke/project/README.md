# the box in the cupboard (192.0.2.20)

`compose.yml` is everything that runs. nginx in front, one file per site in `nginx/conf.d/`.

| name | what |
|---|---|
| home.example.org | Home Assistant (host network, for the Bluetooth and discovery stuff) |
| photos.example.org | photo backup. Both phones upload here, videos up to 4 GB |
| status.example.org | uptime page, only from inside the house (192.0.2.0/24) |

Anything else that reaches us (bare address, made-up names) gets the door shut: no answer at all.

Certificate: one for all names, `scripts/certificate.sh` (run by me when something changes, renewal is certbot's own timer).
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
