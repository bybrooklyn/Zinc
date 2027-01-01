CC ?= cc
CFLAGS = -std=c11 -Wall -Wextra -g

roster: main.c roster.c roster.h
	$(CC) $(CFLAGS) -o roster main.c roster.c

test: roster
	./roster members.txt

clean:
	rm -f roster
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
