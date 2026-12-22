# Arch User Repository (AUR)

`awen-desktop-bin/` is the AUR package for the Awen desktop app. It installs the
prebuilt Linux tarball from a GitHub release; it does not build from source.

A copy installed this way does not update itself (only the AppImage does), so
each desktop release needs a package update.

## Updating for a new release

The release workflow does this. Its last job, `publish-aur`, runs for every
`vX.Y.Z` tag (not for pre-release tags with a `-`). It sets `pkgver` and the
checksum from the release's `SHA256SUMS.txt`, builds the package in an Arch
container, and pushes `PKGBUILD` and `.SRCINFO` to the AUR.

The job does not commit back to this repository, so the `pkgver` and checksum
in `awen-desktop-bin/PKGBUILD` here can be older than the AUR's. Treat this copy
as the template: change it when the package's contents or dependencies change.

The AUR key is the `AUR_SSH_PRIVATE_KEY` secret in the `aur` GitHub environment,
which only `v*` tags can use. Its public half is registered on the maintainer's
AUR account. To retire it, delete that public key from the AUR account.

### By hand

If the job fails, or to change `pkgrel` between releases:

```sh
cd packaging/aur/awen-desktop-bin
# 1. Set pkgver=X.Y.Z and pkgrel=1 in PKGBUILD.
# 2. Update the checksum from the release's SHA256SUMS.txt:
updpkgsums
# 3. Build and check it, then regenerate .SRCINFO:
makepkg -f --cleanbuild
makepkg --printsrcinfo > .SRCINFO
```

Copy `PKGBUILD` and `.SRCINFO` into the AUR clone
(`ssh://aur@aur.archlinux.org/awen-desktop-bin.git`) and push. The AUR repo
holds only those two files; do not commit build output (`src/`, `pkg/`, the
tarball or `*.pkg.tar.zst`).
