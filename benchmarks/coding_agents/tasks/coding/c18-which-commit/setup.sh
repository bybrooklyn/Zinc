# makes the history of the project: 1.0 and the commits after it, always with the same dates and hashes
git init -q -b main .
n=0
say() {
  n=$((n + 1))
  d="2026-03-$(printf %02d $((n % 28 + 1)))T1$((n % 10)):00:00Z"
  git add -A
  GIT_AUTHOR_DATE=$d GIT_COMMITTER_DATE=$d git commit -q -m "$1"
}
cat > sample.txt <<'END'
2026-01-01 bank 2,000.00
2026-01-02 rent -900.5
2026-01-03 food -42.75
2026-01-09 food -3.1
2026-02-01 bank 150
END
cat > ledger.py <<'END'
"""ledger: balances of a file of entries (date account amount)."""
import sys


def cents(text):
    """The amount as whole cents: "12", "-3.5", "1,200.75"."""
    sign = -1 if text.startswith("-") else 1
    whole, _, part = text.lstrip("+-").replace(",", "").partition(".")
    return sign * (int(whole or 0) * 100 + int((part + "00")[:2]))


def read(lines):
    out = []
    for line in lines:
        if line.strip():
            date, account, amount = line.split()
            out.append((date, account, cents(amount)))
    return out


def balances(entries):
    out = {}
    for _, account, amount in entries:
        out[account] = out.get(account, 0) + amount
    return out


def text(amount):
    return f"{'-' if amount < 0 else ''}{abs(amount) // 100}.{abs(amount) % 100:02d}"


def show(entries):
    for account, amount in sorted(balances(entries).items()):
        print(f"{account:12}{text(amount):>12}")


def main(argv):
    if len(argv) < 2 or argv[1] != "show":
        print("usage: ledger.py show [FILE]", file=sys.stderr)
        return 2
    with open(argv[2] if len(argv) > 2 else "sample.txt") as f:
        show(read(f))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
END
say 'ledger 1.0'
git tag 1.0
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -12,7 +12,7 @@
 def read(lines):
     out = []
     for line in lines:
-        if line.strip():
+        if line.strip() and not line.startswith("#"):
             date, account, amount = line.split()
             out.append((date, account, cents(amount)))
     return out
END
say 'skip comment lines'
echo 'Lines that begin with # are skipped.' >> README.md
say 'README: comments'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -30,8 +30,10 @@
 
 
 def show(entries):
-    for account, amount in sorted(balances(entries).items()):
+    b = balances(entries)
+    for account, amount in sorted(b.items()):
         print(f"{account:12}{text(amount):>12}")
+    print(f"{'total':12}{text(sum(b.values())):>12}")
 
 
 def main(argv):
END
say 'a total line'
echo 'The last line is the total.' >> README.md
say 'README: total'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -13,7 +13,10 @@
     out = []
     for line in lines:
         if line.strip() and not line.startswith("#"):
-            date, account, amount = line.split()
+            try:
+                date, account, amount = line.split()
+            except ValueError:
+                raise SystemExit(f"ledger: not an entry: {line.strip()!r}")
             out.append((date, account, cents(amount)))
     return out
 
END
say 'name the wrong line in an error'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -1,5 +1,7 @@
 """ledger: balances of a file of entries (date account amount)."""
 import sys
+
+DEFAULT = "sample.txt"
 
 
 def cents(text):
END
say 'constant for the default file'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -45,7 +45,7 @@
     if len(argv) < 2 or argv[1] != "show":
         print("usage: ledger.py show [FILE]", file=sys.stderr)
         return 2
-    with open(argv[2] if len(argv) > 2 else "sample.txt") as f:
+    with open(argv[2] if len(argv) > 2 else DEFAULT) as f:
         show(read(f))
     return 0
 
END
say 'use it'
echo 'A line that is no entry ends the program.' >> README.md
say 'README: errors'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -45,8 +45,13 @@
     if len(argv) < 2 or argv[1] != "show":
         print("usage: ledger.py show [FILE]", file=sys.stderr)
         return 2
+    since = ""
+    if "--since" in argv:
+        at = argv.index("--since")
+        since = argv[at + 1]
+        del argv[at:at + 2]
     with open(argv[2] if len(argv) > 2 else DEFAULT) as f:
-        show(read(f))
+        show([e for e in read(f) if e[0] >= since])
     return 0
 
 
END
say '--since DATE'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -43,7 +43,7 @@
 
 def main(argv):
     if len(argv) < 2 or argv[1] != "show":
-        print("usage: ledger.py show [FILE]", file=sys.stderr)
+        print("usage: ledger.py show [FILE] [--since DATE]", file=sys.stderr)
         return 2
     since = ""
     if "--since" in argv:
END
say 'usage: --since'
echo '`--since 2026-02-01` leaves out what is older.' >> README.md
say 'README: --since'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -37,7 +37,7 @@
 def show(entries):
     b = balances(entries)
     for account, amount in sorted(b.items()):
-        print(f"{account:12}{text(amount):>12}")
+        print(f"{account:16}{text(amount):>12}")
     print(f"{'total':12}{text(sum(b.values())):>12}")
 
 
END
say 'wider names'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -38,7 +38,7 @@
     b = balances(entries)
     for account, amount in sorted(b.items()):
         print(f"{account:16}{text(amount):>12}")
-    print(f"{'total':12}{text(sum(b.values())):>12}")
+    print(f"{'total':16}{text(sum(b.values())):>12}")
 
 
 def main(argv):
END
say 'wider total'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -24,6 +24,7 @@
 
 
 def balances(entries):
+    """Account -> cents."""
     out = {}
     for _, account, amount in entries:
         out[account] = out.get(account, 0) + amount
END
say 'docstring for balances'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -32,6 +32,7 @@
 
 
 def text(amount):
+    """Cents as an amount."""
     return f"{'-' if amount < 0 else ''}{abs(amount) // 100}.{abs(amount) % 100:02d}"
 
 
END
say 'docstring for text'
echo 'Names of accounts have no spaces.' >> README.md
say 'README: names'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -5,10 +5,13 @@
 
 
 def cents(text):
-    """The amount as whole cents: "12", "-3.5", "1,200.75"."""
-    sign = -1 if text.startswith("-") else 1
-    whole, _, part = text.lstrip("+-").replace(",", "").partition(".")
-    return sign * (int(whole or 0) * 100 + int((part + "00")[:2]))
+    """The amount as whole cents: "12", "-3.5", "1,200.75", "3,50", "(8.20)" for minus."""
+    sign = -1 if text[0] in "-(" else 1
+    text = text.strip("+-()")
+    if "." not in text and len(text) - text.rfind(",") == 3:
+        text = text.replace(",", ".")
+    whole, _, part = text.replace(",", "").partition(".")
+    return sign * (int(whole or 0) * 100 + int(part[:2] or 0))
 
 
 def read(lines):
END
say 'amounts may use a comma as decimal sign (3,50) and brackets for minus'
echo 'Amounts: 12, -3.5, 1,200.75, 3,50 and (8.20) for minus.' >> README.md
say 'README: amounts'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -41,7 +41,7 @@
 
 def show(entries):
     b = balances(entries)
-    for account, amount in sorted(b.items()):
+    for account, amount in sorted(b.items(), key=(lambda x: (x[1], x[0])) if by_amount else None):
         print(f"{account:16}{text(amount):>12}")
     print(f"{'total':16}{text(sum(b.values())):>12}")
 
END
say 'sort by amount with --by-amount'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -39,7 +39,7 @@
     return f"{'-' if amount < 0 else ''}{abs(amount) // 100}.{abs(amount) % 100:02d}"
 
 
-def show(entries):
+def show(entries, by_amount=False):
     b = balances(entries)
     for account, amount in sorted(b.items(), key=(lambda x: (x[1], x[0])) if by_amount else None):
         print(f"{account:16}{text(amount):>12}")
END
say '... and its argument'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -50,6 +50,8 @@
     if len(argv) < 2 or argv[1] != "show":
         print("usage: ledger.py show [FILE] [--since DATE]", file=sys.stderr)
         return 2
+    by_amount = "--by-amount" in argv
+    argv = [a for a in argv if a != "--by-amount"]
     since = ""
     if "--since" in argv:
         at = argv.index("--since")
END
say 'read --by-amount'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -58,7 +58,7 @@
         since = argv[at + 1]
         del argv[at:at + 2]
     with open(argv[2] if len(argv) > 2 else DEFAULT) as f:
-        show([e for e in read(f) if e[0] >= since])
+        show([e for e in read(f) if e[0] >= since], by_amount)
     return 0
 
 
END
say 'pass it on'
echo '`--by-amount` puts the smallest balance first.' >> README.md
say 'README: --by-amount'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -48,7 +48,7 @@
 
 def main(argv):
     if len(argv) < 2 or argv[1] != "show":
-        print("usage: ledger.py show [FILE] [--since DATE]", file=sys.stderr)
+        print("usage: ledger.py show [FILE] [--since DATE] [--by-amount]", file=sys.stderr)
         return 2
     by_amount = "--by-amount" in argv
     argv = [a for a in argv if a != "--by-amount"]
END
say 'usage: --by-amount'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -57,7 +57,8 @@
         at = argv.index("--since")
         since = argv[at + 1]
         del argv[at:at + 2]
-    with open(argv[2] if len(argv) > 2 else DEFAULT) as f:
+    name = argv[2] if len(argv) > 2 else DEFAULT
+    with sys.stdin if name == "-" else open(name) as f:
         show([e for e in read(f) if e[0] >= since], by_amount)
     return 0
 
END
say 'read from standard input with -'
echo '`-` as FILE reads standard input.' >> README.md
say 'README: -'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -58,7 +58,7 @@
         since = argv[at + 1]
         del argv[at:at + 2]
     name = argv[2] if len(argv) > 2 else DEFAULT
-    with sys.stdin if name == "-" else open(name) as f:
+    with sys.stdin if name == "-" else open(name, encoding="utf-8") as f:
         show([e for e in read(f) if e[0] >= since], by_amount)
     return 0
 
END
say 'utf-8 for every system'
git apply - <<'END'
--- a/ledger.py
+++ b/ledger.py
@@ -41,7 +41,7 @@
 
 def show(entries, by_amount=False):
     b = balances(entries)
-    for account, amount in sorted(b.items(), key=(lambda x: (x[1], x[0])) if by_amount else None):
+    for account, amount in sorted(((a, v) for a, v in b.items() if v), key=(lambda x: (x[1], x[0])) if by_amount else None):
         print(f"{account:16}{text(amount):>12}")
     print(f"{'total':16}{text(sum(b.values())):>12}")
 
END
say 'no empty accounts in the list'
echo 'Accounts at 0.00 are left out.' >> README.md
say 'README: empty accounts'
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
