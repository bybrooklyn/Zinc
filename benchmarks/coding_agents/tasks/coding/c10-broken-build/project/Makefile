CC = cc
CFLAGS = -std=c11 -Wall -Wextra -Werror -O1
OBJS = main.o list.o stats.o

stats: $(OBJS)
	$(CC) $(CFLAGS) $(LDLIBS) -o $@ $(OBJS)

main.o: main.c list.h stats.h
list.o: list.c list.h
stats.o: stats.c stats.h list.h

clean:
	rm -f stats main.o list.o stats.o

.PHONY: clean
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
