CFLAGS = -O2 -mavx2 -Wall

test: test.c fast.c scalar.c fast.h
	$(CC) $(CFLAGS) -o test test.c fast.c scalar.c
	./test
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
