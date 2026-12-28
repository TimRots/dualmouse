Name:           dualmouse
Version:        0.2.0
Release:        1%{?dist}
Summary:        Give a second mouse its own pointer on GNOME on Wayland

License:        MIT
URL:            https://github.com/TimRots/lefthand-mouse
Source0:        %{url}/releases/download/v%{version}/%{name}-%{version}.tar.gz

BuildRequires:  gcc
BuildRequires:  make
BuildRequires:  pandoc
BuildRequires:  systemd-rpm-macros
BuildRequires:  pkgconfig(libinput) >= 1.19
BuildRequires:  pkgconfig(libsystemd) >= 246
Requires:       glib2
Requires:       systemd-udev
Requires:       systemd
Conflicts:      lefthand-mouse

%description
Use two mice with independent pointers on GNOME on Wayland. Scroll in one
window while selecting text in another. The optional button swap works
per device on both X11 and Wayland.

%prep
%autosetup

%build
%set_build_flags
%make_build VERSION=%{version} PREFIX=%{_prefix}
make man

%install
%make_install PREFIX=%{_prefix} UNITDIR=%{_unitdir} USERUNITDIR=%{_userunitdir} MANDIR=%{_mandir}/man1 DOCDIR=%{_docdir}/%{name}

%check
%{buildroot}%{_bindir}/dualmouse-evdev --version
%{buildroot}%{_bindir}/dualmouse-pointer --version
%{buildroot}%{_bindir}/dualmouse --version

%files
%license LICENSE
%doc CHANGELOG.md
%{_bindir}/dualmouse
%{_bindir}/dualmouse-evdev
%{_bindir}/dualmouse-pointer
%{_userunitdir}/lefthand-mouse-pointer@.service
%{_datadir}/gnome-shell/extensions/second-pointer@lefthand-mouse
%{_unitdir}/lefthand-mouse@.service
%{_unitdir}/lefthand-mouse-oneshot@.service
%{_mandir}/man1/dualmouse.1*
%{_mandir}/man1/dualmouse-evdev.1*
%{_docdir}/%{name}/README.md
%{_docdir}/%{name}/docs
%{_docdir}/%{name}/71-lefthand-mouse.rules.example

%post
%systemd_user_post lefthand-mouse-pointer@.service
%systemd_post lefthand-mouse@.service lefthand-mouse-oneshot@.service

%preun
%systemd_user_preun lefthand-mouse-pointer@.service
%systemd_preun lefthand-mouse@.service lefthand-mouse-oneshot@.service
# On full removal, restore every configured mouse and drop the runtime drop-in.
if [ $1 -eq 0 ] && [ -f /etc/udev/rules.d/71-lefthand-mouse.rules ]; then
    %{_bindir}/dualmouse swap disable --all >/dev/null 2>&1 || :
fi

%postun
%systemd_user_postun lefthand-mouse-pointer@.service
%systemd_postun lefthand-mouse@.service lefthand-mouse-oneshot@.service

%changelog
* Sat Aug 15 2026 Tim Rots <tim.rots@protonmail.ch> - 0.2.0-1
- Add 'doctor' (repairs a serial-less mouse moved to another USB port), 'reapply',
  and device labels; 'list'/'status'/'doctor' no longer require root for members of
  the 'input' group.
- Fix a double-swap when tier escalation followed a half-applied tier, and write
  the udev rules file atomically.

* Sat Jun 20 2026 Tim Rots <tim.rots@protonmail.ch> - 0.1.0-1
- Initial package.
