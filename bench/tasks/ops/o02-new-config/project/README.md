# roomdesk

Meeting-room bookings for the office. Python, no packages.

    PORT=8400 ROOMDESK_DATA=/tmp/rd python3 -m roomdesk.server
    python3 -m unittest discover -s tests -t .

## On the server

- nginx in front (`deploy/nginx.conf`), systemd unit `deploy/roomdesk.service`.
- The code is checked out to `/srv/roomdesk/current`. Data (the database, uploaded floor plans) lives in
  `/var/lib/roomdesk`.
- The service runs as the user `roomdesk`. Nothing here needs root.
- Floor plans can be up to 25 MB.
- The live board is a websocket on `/live`; it pings every 55 seconds.
- The app slows down visitors who hammer it, counted per visitor. It takes the visitor's address from the
  `X-Real-IP` header that the proxy sets.
- `/admin` and everything under it: only from the office (10.20.0.0/16) and the VPN (10.99.0.0/24).
- `/metrics`: only from the machine itself.
- `/book` is the old address of `/bookings`; printed signs still carry it.
- `/healthz` answers `ok` when the app is up.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
