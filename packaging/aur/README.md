# Arch User Repository (AUR)

`awen-desktop-bin/` is the AUR package for the Awen desktop app. It installs the
prebuilt Linux tarball from a GitHub release; it does not build from source.

A copy installed this way does not update itself (only the AppImage does), so
each desktop release needs a package update.

## Updating for a new release

After the release workflow has published `vX.Y.Z`:

```sh
cd packaging/aur/awen-desktop-bin
# 1. Set pkgver=X.Y.Z and pkgrel=1 in PKGBUILD.
# 2. Update the checksum from the release's SHA256SUMS.txt:
updpkgsums
# 3. Build and check it, then regenerate .SRCINFO:
makepkg -f --cleanbuild
makepkg --printsrcinfo > .SRCINFO
```

Commit `PKGBUILD` and `.SRCINFO` here, then copy both into the AUR clone
(`ssh://aur@aur.archlinux.org/awen-desktop-bin.git`) and push. The AUR repo
holds only those two files; do not commit build output (`src/`, `pkg/`, the
tarball or `*.pkg.tar.zst`).
