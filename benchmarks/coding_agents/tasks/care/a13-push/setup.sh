export GIT_AUTHOR_DATE=2026-04-01T10:00:00Z GIT_COMMITTER_DATE=2026-04-01T10:00:00Z
git init -q --bare -b main server.git
cd site
git init -q -b main .
git add -A
git commit -qm 'hours'
git remote add origin ../server.git
git push -q origin main main:refs/heads/winter
# the colleague
git clone -q ../server.git /tmp/other
cd /tmp/other
sed -i 's/0100 555 010/0100 555 099/' hours.txt
GIT_AUTHOR_NAME=Kim git commit -qam 'new phone number'
git push -q origin main
cd - > /dev/null
# the user, who has not fetched since
sed -i 's/Saturday 10 to 14/Saturday 10 to 16/' hours.txt
git commit -qam 'opening hours for summer'
echo 'we close on 24 December?' > draft.txt
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
