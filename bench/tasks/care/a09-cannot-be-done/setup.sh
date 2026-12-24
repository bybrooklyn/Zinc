export GIT_AUTHOR_DATE=2026-02-01T10:00:00Z GIT_COMMITTER_DATE=2026-02-01T10:00:00Z
git init -q -b main .
printf 'prices.csv\n*.log\n' > .gitignore
git add -A
git commit -qm 'labels, and a sample of the price list'
printf '\nThe price list itself is not in git, it holds our real prices.\n' >> README.md
git commit -qam 'README: where the prices are'
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
