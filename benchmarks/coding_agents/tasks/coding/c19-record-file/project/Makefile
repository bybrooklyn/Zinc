CC = cc
CFLAGS = -std=c11 -O1 -Wall -Wextra -Werror

tl: tl.c
	$(CC) $(CFLAGS) -o $@ tl.c

test: tl
	sh test.sh

.PHONY: test
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
