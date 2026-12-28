ok so darkroom did some odd things this week, can you sort them out

- Lea had the wedding shoot open in the viewer and it got repacked underneath her. it's supposed to never do that
- on other nights it skips shoots "in use by python3" when literally nobody is logged in, and the pid is gone by the time I look. always while it's making thumbnails
- the new drive, mounted at "/mnt/Studio Drive", gets "rewrite (ext4 on /)". it is btrfs, I formatted it myself
- and the test folder we made next to the shoots (/srv/shoots-scratch, on the system disk) is treated as if it was on the big btrfs disk

I'd rather it skips too much than touches something open.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
