CFLAGS = -std=c11 -Wall -Wextra -g -Isrc

test: build/test_app
	./build/test_app

build/test_app: src/app.c src/ring.c test/hal_fake.c test/test_app.c src/*.h test/*.h
	mkdir -p build
	$(CC) $(CFLAGS) -o $@ src/app.c src/ring.c test/hal_fake.c test/test_app.c

clean:
	rm -rf build

.PHONY: test clean
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
