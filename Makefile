# dualmouse — build & install
#
# The VERSION file is the single source of truth. Every other place the version
# appears (the CLI, the C helper's fallback, the man page, and the three packaging
# files) is checked against it by 'make check-version', which CI runs.
VERSION ?= $(shell cat $(dir $(lastword $(MAKEFILE_LIST)))VERSION)

CC      ?= cc
CFLAGS  ?= -O2 -Wall -Wextra
CPPFLAGS += -DDUALMOUSE_VERSION=\"$(VERSION)\"

PREFIX  ?= /usr/local
DESTDIR ?=
BINDIR   = $(PREFIX)/bin
UNITDIR ?= /usr/lib/systemd/system
USERUNITDIR ?= /usr/lib/systemd/user
MANDIR  ?= $(PREFIX)/share/man/man1
DOCDIR  ?= $(PREFIX)/share/doc/dualmouse

HELPER  = dualmouse-evdev
POINTER = dualmouse-pointer
POINTER_LIBS = libinput >= 1.19 libsystemd >= 246

# Keep the identifiers in existing udev rules, login services and GNOME settings.
SWAP_UNITS   = lefthand-mouse@.service lefthand-mouse-oneshot@.service
POINTER_UNIT = lefthand-mouse-pointer@.service
POINTER_EXT  = second-pointer@lefthand-mouse
EXTDIR      ?= $(PREFIX)/share/gnome-shell/extensions/$(POINTER_EXT)

all: $(HELPER) $(POINTER)

check-deps:
	@pkg-config --print-errors --exists '$(POINTER_LIBS)' || { \
		echo "dualmouse needs pkg-config and development files for $(POINTER_LIBS)." >&2; exit 1; }

$(HELPER): src/dualmouse-evdev.c VERSION
	$(CC) $(CFLAGS) $(CPPFLAGS) $(LDFLAGS) -o $@ $<

$(POINTER): src/dualmouse-pointer.c VERSION | check-deps
	$(CC) $(CFLAGS) $(CPPFLAGS) $$(pkg-config --cflags libinput libsystemd) $(LDFLAGS) -o $@ $< $$(pkg-config --libs libinput libsystemd) -lm

man: man/dualmouse.1
man/dualmouse.1: man/dualmouse.1.md
	pandoc -f markdown-smart -s -t man -o $@ $<

install: all
	install -d $(DESTDIR)$(BINDIR) $(DESTDIR)$(UNITDIR) $(DESTDIR)$(USERUNITDIR)
	install -m755 dualmouse $(HELPER) $(POINTER) $(DESTDIR)$(BINDIR)/
	for unit in $(SWAP_UNITS); do \
		sed 's|@BINDIR@|$(BINDIR)|g' systemd/$$unit.in > $(DESTDIR)$(UNITDIR)/$$unit || exit 1; \
	done
	sed 's|@BINDIR@|$(BINDIR)|g' systemd/$(POINTER_UNIT).in > $(DESTDIR)$(USERUNITDIR)/$(POINTER_UNIT)
	chmod 644 $(addprefix $(DESTDIR)$(UNITDIR)/,$(SWAP_UNITS)) $(DESTDIR)$(USERUNITDIR)/$(POINTER_UNIT)
	install -d $(DESTDIR)$(EXTDIR) $(DESTDIR)$(DOCDIR)/docs
	install -m644 extension/metadata.json extension/extension.js $(DESTDIR)$(EXTDIR)/
	install -m644 README.md udev/71-lefthand-mouse.rules.example $(DESTDIR)$(DOCDIR)/
	install -m644 docs/*.md docs/dualmouse.gif $(DESTDIR)$(DOCDIR)/docs/
	@if [ -f man/dualmouse.1 ]; then \
		install -d $(DESTDIR)$(MANDIR) && \
		install -m644 man/dualmouse.1 man/dualmouse-evdev.1 $(DESTDIR)$(MANDIR)/; fi

uninstall:
	rm -f $(addprefix $(DESTDIR)$(BINDIR)/,dualmouse $(HELPER) $(POINTER))
	rm -f $(addprefix $(DESTDIR)$(UNITDIR)/,$(SWAP_UNITS)) $(DESTDIR)$(USERUNITDIR)/$(POINTER_UNIT)
	rm -f $(DESTDIR)$(MANDIR)/dualmouse.1 $(DESTDIR)$(MANDIR)/dualmouse-evdev.1
	rm -rf $(DESTDIR)$(EXTDIR) $(DESTDIR)$(DOCDIR)

clean:
	rm -f $(HELPER) $(POINTER) man/dualmouse.1 *.o

check-version:
	@v=$$(cat VERSION); fail=0; \
	check() { \
	  got=$$(eval "$$2"); \
	  if [ "$$got" != "$$v" ]; then \
	    printf 'FAIL %-22s declares %-10s (VERSION says %s)\n' "$$1" "$${got:-<none>}" "$$v"; fail=1; \
	  else printf 'ok   %-22s %s\n' "$$1" "$$got"; fi; }; \
	check dualmouse        "sed -n 's/^VERSION=//p' dualmouse"; \
	check dualmouse-evdev.c "sed -n 's/^#define DUALMOUSE_VERSION \"\(.*\)\"/\1/p' src/dualmouse-evdev.c"; \
	check dualmouse-pointer.c "sed -n 's/^#define DUALMOUSE_VERSION \"\(.*\)\"/\1/p' src/dualmouse-pointer.c"; \
	check dualmouse.spec   "sed -n 's/^Version:[[:space:]]*//p' dualmouse.spec"; \
	check aur/PKGBUILD          "sed -n 's/^pkgver=//p' packaging/aur/PKGBUILD"; \
	check debian/changelog      "sed -n '1s/.*(\([^)]*\)).*/\1/p' packaging/debian/changelog"; \
	check man/dualmouse.1.md "sed -n '1s/.*dualmouse \([0-9][^ ]*\).*/\1/p' man/dualmouse.1.md"; \
	exit $$fail

.PHONY: all check-deps man install uninstall clean check-version
