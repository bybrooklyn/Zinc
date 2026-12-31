PREFIX ?= /usr/local
SHARE = $(PREFIX)/share/barline

all: barline

barline: barline.in
	sed 's|@SHARE@|$(SHARE)|' barline.in > barline
	chmod 755 barline

install: all
	install -d $(DESTDIR)$(PREFIX)/bin $(DESTDIR)$(SHARE)
	install -m 755 barline $(DESTDIR)$(PREFIX)/bin/barline
	install -m 644 marks.txt $(DESTDIR)$(SHARE)/marks.txt

clean:
	rm -f barline

.PHONY: all install clean
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
