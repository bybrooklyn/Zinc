#!/bin/bash
# backup.sh SOURCE TARGET: copies the folder SOURCE to TARGET/backup-YYYYmmdd-HHMMSS and keeps the newest
# KEEP backups there (default 7). NOW=YYYYmmdd-HHMMSS sets the date, for tests.
src=$1
target=${2:?no target folder}
keep=${KEEP:-7}
now=${NOW:-$(date +%Y%m%d-%H%M%S)}

mkdir -p $target/backup-$now
for f in $(ls $src); do
    cp -r $src/$f $target/backup-$now/
done

count=$(ls $target | wc -l)
for old in $(ls -t $target | tail -n +$((keep + 2))); do
    [ $count -gt $keep ] && rm -r "${target:?}/${old:?}"
done
echo "backup-$now"
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
