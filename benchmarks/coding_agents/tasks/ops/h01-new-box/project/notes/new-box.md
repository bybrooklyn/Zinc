# New mini PC

- Debian, fresh install, Docker already on it.
- My user is `sam` again, but the installer gave it uid 1001 / gid 1001 (1000 is the `ansible` account the shop left on it, leave that alone).
- The big data disk comes over from the old tower. On the new box it is mounted at /mnt/tank (fstab is already done).
- No graphics card. It has the Intel chip's video unit, shows up as /dev/dri.
- I'll give it the same address as the old one, 192.0.2.10.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
