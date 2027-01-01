Write me lsdev.py, a small lsblk: it lists the block devices and their partitions by reading sysfs itself (no running lsblk or anything else). `--sys DIR` and `--mounts FILE` point it somewhere else than /sys and /proc/self/mounts, so it can be tried on a made-up tree. Plain output is a readable tree with name, size, type and mount points; `--json` prints a list of disks, each
{"name": "sda", "type": "disk", "size_bytes": 0, "removable": false, "ro": false, "mountpoints": [], "children": [partitions, same keys, type "part"]}
Python's standard library only.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
