# the example of SPEC.md, both ways
want='1 number 300
1 number 300
2 signed -5'
got=$(printf '\124\114\061\010\254\002\014\001\021\011\264\152' | ./tl dump)
[ "$got" = "$want" ] || { echo "dump: got '$got'"; exit 1; }
hex=$(printf '%s\n' "$want" | ./tl pack | od -An -tx1 | tr -d ' \n')
[ "$hex" = 544c3108ac020c011109b46a ] || { echo "pack: got $hex"; exit 1; }
echo ok
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
