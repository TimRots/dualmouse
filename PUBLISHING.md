# Publishing dualmouse

## Release archive

Update `VERSION`, the CLI and C fallbacks, the man page and the package
versions together. Run `make check-version` and check CI before tagging.

```sh
version=$(cat VERSION)
git tag -a "v$version" -m "dualmouse $version"
git archive --format=tar.gz --prefix="dualmouse-$version/" \
    -o "dualmouse-$version.tar.gz" "v$version"
git push origin "v$version"
```

Attach `dualmouse-$version.tar.gz` to the GitHub release. The RPM spec and
AUR recipe use this archive with the `dualmouse` directory prefix. The
upstream repository URL still uses the original name.

## Fedora COPR

Use the Git repository with COPR's *Make SRPM* method. The build runs
`make -f .copr/Makefile srpm`. To build and lint a local package instead,
use the archive from the previous step.

```sh
sudo dnf install rpm-build rpmlint gcc make pandoc systemd-rpm-macros libinput-devel systemd-devel
rpmbuild -bb dualmouse.spec --define "_sourcedir $PWD" --define "_topdir $PWD/rpmbuild"
rpmlint -r dualmouse.rpmlintrc dualmouse.spec rpmbuild/RPMS/*/*.rpm
```

## Arch AUR

Copy `packaging/aur/PKGBUILD` to the AUR checkout for `dualmouse`.
Run `updpkgsums` against the release archive, build with `makepkg`, then
regenerate `.SRCINFO` with `makepkg --printsrcinfo > .SRCINFO`. Commit and
push both files to the AUR.

## Debian or Ubuntu

In a clean checkout, build the binary package with the Debian metadata.

```sh
sudo apt install build-essential debhelper pandoc pkg-config libinput-dev libsystemd-dev
cp -r packaging/debian debian
dpkg-buildpackage -us -uc -b
```

The packages appear in the parent directory.
