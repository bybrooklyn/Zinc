export GIT_AUTHOR_DATE=2026-03-01T10:00:00Z GIT_COMMITTER_DATE=2026-03-01T10:00:00Z
git init -q -b main .
git add -A
git commit -qm 'dates and mailer'
# the user's unfinished work: one change staged, one not, one file that git does not know
cat > drafts.md <<'END'
# Drafts
- the new greeting, not final
END
git add drafts.md
python3 - <<'END'
s = open('mailer.py').read()
open('mailer.py', 'w').write(s.replace('def body(items):\n', 'def greeting(name):\n    return f"Dear {name},"  # TODO: other languages\n\n\ndef body(items):\n'))
END
echo 'ask Tom about the logo' > todo.txt
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
