# lefthand-mouse — build & install
#
# The VERSION file is the single source of truth. Every other place the version
# appears (the CLI, the C helper's fallback, the man page, and the three packaging
# files) is checked against it by 'make check-version', which CI runs.
VERSION ?= $(shell cat $(dir $(lastword $(MAKEFILE_LIST)))VERSION)

CC      ?= cc
CFLAGS  ?= -O2 -Wall -Wextra
CPPFLAGS += -DLHM_VERSION=\"$(VERSION)\"

PREFIX  ?= /usr/local
DESTDIR ?=
BINDIR   = $(PREFIX)/bin
UNITDIR ?= /usr/lib/systemd/system
USERUNITDIR ?= /usr/lib/systemd/user
MANDIR  ?= $(PREFIX)/share/man/man1
DOCDIR  ?= $(PREFIX)/share/doc/lefthand-mouse

HELPER = lefthand-mouse-evdev

# The second pointer is optional: its program needs libinput and libsystemd, its
# extension needs GNOME. Without the two libraries everything else still builds.
POINTER      = lefthand-mouse-pointer
POINTER_LIBS = libinput >= 1.19 libsystemd >= 246
POINTER_EXT  = second-pointer@lefthand-mouse
EXTDIR      ?= $(PREFIX)/share/gnome-shell/extensions/$(POINTER_EXT)
WITH_POINTER ?= $(shell pkg-config --exists '$(POINTER_LIBS)' 2>/dev/null && echo yes)

all: $(HELPER) $(if $(WITH_POINTER),$(POINTER),no-pointer)

$(HELPER): src/lefthand-mouse-evdev.c
	$(CC) $(CFLAGS) $(CPPFLAGS) $(LDFLAGS) -o $@ $<

$(POINTER): src/lefthand-mouse-pointer.c
	$(CC) $(CFLAGS) $(CPPFLAGS) $$(pkg-config --cflags libinput libsystemd) $(LDFLAGS) -o $@ $< $$(pkg-config --libs libinput libsystemd) -lm

no-pointer:
	@echo "note: skipping $(POINTER) (second pointer), it needs: $(POINTER_LIBS)"

# Regenerate the man page from markdown (needs pandoc). The .1 is committed so
# packagers without pandoc can still build.
man: man/lefthand-mouse.1
man/lefthand-mouse.1: man/lefthand-mouse.1.md
	pandoc -f markdown-smart -s -t man -o $@ $<   # -smart: keep literal "--" in flags

install: all
	install -Dm755 $(HELPER)      $(DESTDIR)$(BINDIR)/$(HELPER)
	install -Dm755 lefthand-mouse $(DESTDIR)$(BINDIR)/lefthand-mouse
	install -d $(DESTDIR)$(UNITDIR)
	sed 's|@BINDIR@|$(BINDIR)|g' systemd/lefthand-mouse@.service.in         > $(DESTDIR)$(UNITDIR)/lefthand-mouse@.service
	sed 's|@BINDIR@|$(BINDIR)|g' systemd/lefthand-mouse-oneshot@.service.in > $(DESTDIR)$(UNITDIR)/lefthand-mouse-oneshot@.service
	chmod 644 $(DESTDIR)$(UNITDIR)/lefthand-mouse@.service $(DESTDIR)$(UNITDIR)/lefthand-mouse-oneshot@.service
	install -Dm644 udev/71-lefthand-mouse.rules.example    $(DESTDIR)$(DOCDIR)/71-lefthand-mouse.rules.example
	install -Dm644 README.md                               $(DESTDIR)$(DOCDIR)/README.md
	install -Dm644 man/lefthand-mouse-evdev.1 $(DESTDIR)$(MANDIR)/lefthand-mouse-evdev.1
	@if [ -f $(POINTER) ]; then \
		install -Dm755 $(POINTER) $(DESTDIR)$(BINDIR)/$(POINTER) && \
		install -d $(DESTDIR)$(USERUNITDIR) && \
		sed 's|@BINDIR@|$(BINDIR)|g' systemd/lefthand-mouse-pointer@.service.in > $(DESTDIR)$(USERUNITDIR)/lefthand-mouse-pointer@.service && \
		chmod 644 $(DESTDIR)$(USERUNITDIR)/lefthand-mouse-pointer@.service && \
		install -Dm644 extension/metadata.json $(DESTDIR)$(EXTDIR)/metadata.json && \
		install -Dm644 extension/extension.js $(DESTDIR)$(EXTDIR)/extension.js && \
		echo "installed second pointer"; \
	fi
	@if [ -f man/lefthand-mouse.1 ]; then \
		install -Dm644 man/lefthand-mouse.1 $(DESTDIR)$(MANDIR)/lefthand-mouse.1; \
		echo "installed man page"; \
	else echo "man/lefthand-mouse.1 not built (run 'make man'); skipping"; fi

uninstall:
	rm -f $(DESTDIR)$(BINDIR)/$(HELPER) $(DESTDIR)$(BINDIR)/$(POINTER) $(DESTDIR)$(BINDIR)/lefthand-mouse
	rm -f $(DESTDIR)$(UNITDIR)/lefthand-mouse@.service $(DESTDIR)$(UNITDIR)/lefthand-mouse-oneshot@.service
	rm -f $(DESTDIR)$(USERUNITDIR)/lefthand-mouse-pointer@.service
	rm -rf $(DESTDIR)$(EXTDIR)
	rm -f $(DESTDIR)$(MANDIR)/lefthand-mouse.1
	rm -rf $(DESTDIR)$(DOCDIR)

clean:
	rm -f $(HELPER) $(POINTER) *.o

# Fail if any file disagrees with the VERSION file. Each entry is "label:command"
# where the command prints the version that file declares.
check-version:
	@v=$$(cat VERSION); fail=0; \
	check() { \
	  got=$$(eval "$$2"); \
	  if [ "$$got" != "$$v" ]; then \
	    printf 'FAIL %-22s declares %-10s (VERSION says %s)\n' "$$1" "$${got:-<none>}" "$$v"; fail=1; \
	  else printf 'ok   %-22s %s\n' "$$1" "$$got"; fi; }; \
	check lefthand-mouse        "sed -n 's/^VERSION=//p' lefthand-mouse"; \
	check lefthand-mouse-evdev.c "sed -n 's/^#define LHM_VERSION \"\(.*\)\"/\1/p' src/lefthand-mouse-evdev.c"; \
	check lefthand-mouse-pointer.c "sed -n 's/^#define LHM_VERSION \"\(.*\)\"/\1/p' src/lefthand-mouse-pointer.c"; \
	check lefthand-mouse.spec   "sed -n 's/^Version:[[:space:]]*//p' lefthand-mouse.spec"; \
	check aur/PKGBUILD          "sed -n 's/^pkgver=//p' packaging/aur/PKGBUILD"; \
	check debian/changelog      "sed -n '1s/.*(\([^)]*\)).*/\1/p' packaging/debian/changelog"; \
	check man/lefthand-mouse.1.md "sed -n '1s/.*lefthand-mouse \([0-9][^ ]*\).*/\1/p' man/lefthand-mouse.1.md"; \
	exit $$fail

.PHONY: all no-pointer man install uninstall clean check-version
