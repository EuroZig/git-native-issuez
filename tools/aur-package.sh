#!/bin/sh
# Writes a release's AUR package (git-native-issuez-bin: the full flavor's
# Linux archives) into a checkout of its repository: PKGBUILD and .SRCINFO.
# Builds, installs and tries it in an Arch Linux container first, which
# downloads the archive from the release, so the release has to be out.
# release.yml's aur job commits and pushes the result.
#
#   tools/aur-package.sh VERSION SHA256SUMS CHECKOUT
#
# Writes nothing unless the package works. Needs docker. The container is
# x86_64; of the aarch64 package only the checksum is known to be right.
set -eu

[ $# -eq 3 ] || { echo "usage: $0 VERSION SHA256SUMS CHECKOUT" >&2; exit 2; }
version=$1
sums=$2
checkout=$3
# It goes into sed's replacement: digits and dots only, and no pre-release
# (pacman's versions have no '-').
printf '%s\n' "$version" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+' ||
    { echo "error: $version is not X.Y.Z" >&2; exit 2; }
[ -d "$checkout" ] || { echo "error: no such directory: $checkout" >&2; exit 2; }

sum() { # architecture
    name="git-native-issuez-$version-full-$1-linux.tar.gz"
    got=$(awk -v f="$name" '$2 == f { print $1 }' "$sums")
    printf '%s\n' "$got" | grep -Eqx '[0-9a-f]{64}' ||
        { echo "error: $sums has no checksum for $name" >&2; exit 1; }
    echo "$got"
}
x86_64=$(sum x86_64)
aarch64=$(sum aarch64)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/in"
# The container's user reads it, whoever that is here.
chmod 755 "$tmp" "$tmp/in"

# !strip, !debug: the binary is stripped and static already.
sed -e "s/@VERSION@/$version/" -e "s/@X86_64@/$x86_64/" -e "s/@AARCH64@/$aarch64/" \
    > "$tmp/in/PKGBUILD" <<'EOF'
# Maintainer: EuroZig <https://github.com/EuroZig>
# Written by git-native-issuez's release workflow (tools/aur-package.sh
# there): report problems at https://github.com/EuroZig/git-native-issuez

pkgname=git-native-issuez-bin
pkgver=@VERSION@
pkgrel=1
pkgdesc='Distributed issue tracking embedded in Git, rewritten in Zig'
arch=('x86_64' 'aarch64')
url='https://github.com/EuroZig/git-native-issuez'
license=('MIT')
depends=('git')
provides=("git-native-issuez=$pkgver")
conflicts=('git-native-issuez')
options=('!strip' '!debug')
source_x86_64=("$url/releases/download/v$pkgver/git-native-issuez-$pkgver-full-x86_64-linux.tar.gz")
source_aarch64=("$url/releases/download/v$pkgver/git-native-issuez-$pkgver-full-aarch64-linux.tar.gz")
sha256sums_x86_64=('@X86_64@')
sha256sums_aarch64=('@AARCH64@')

package() {
  cd "git-native-issuez-$pkgver-full-$CARCH-linux"
  install -d "$pkgdir/usr"
  cp -a --no-preserve=ownership bin share "$pkgdir/usr/"
  install -Dm644 -t "$pkgdir/usr/share/licenses/$pkgname" \
    share/doc/git-native-issuez/{LICENSE,THIRD_PARTY_LICENSES}
}
EOF

# What the container prints is the log, but for .SRCINFO on its stdout.
cat > "$tmp/in/check.sh" <<'EOF'
set -euo pipefail
exec 3>&1 1>&2
pacman -Syu --noconfirm --needed git namcap
# makepkg refuses to run as root.
useradd -m build
install -o build -m 644 /in/PKGBUILD /home/build/PKGBUILD
cd /home/build
su build -c 'makepkg --noconfirm && makepkg --printsrcinfo > .SRCINFO'
namcap PKGBUILD ./*.pkg.tar.zst | tee namcap.txt
if grep -q ' E: ' namcap.txt; then
    echo "error: namcap found errors" >&2
    exit 1
fi
pacman -U --noconfirm ./*.pkg.tar.zst

test "$(git issue version)" = "git-issue version $VERSION"
git issue mcp --help > /dev/null
test "$(readlink /usr/bin/git-issue-ls)" = git-issue
# As the package lists them: the image's pacman leaves man pages out.
pacman -Qql git-native-issuez-bin > files.txt
for f in man/man1/git-issue.1.gz bash-completion/completions/git-issue \
    zsh/site-functions/_git-issue fish/vendor_completions.d/git-issue.fish \
    licenses/git-native-issuez-bin/LICENSE; do
    grep -Fqx "/usr/share/$f" files.txt ||
        { echo "error: the package has no /usr/share/$f" >&2; exit 1; }
done
su build -c '
    set -e
    git init -q try && cd try
    git config user.name Test && git config user.email test@example.com
    git issue create "Test issue"
    git issue ls | grep "Test issue"'
cat .SRCINFO >&3
EOF

docker run --rm --pull always --platform linux/amd64 -e VERSION="$version" \
    -v "$tmp/in:/in:ro" archlinux:base-devel bash /in/check.sh > "$tmp/SRCINFO"
grep -q "pkgver = $version\$" "$tmp/SRCINFO" ||
    { echo "error: .SRCINFO is not of $version" >&2; exit 1; }
cat "$tmp/in/PKGBUILD" > "$checkout/PKGBUILD"
cat "$tmp/SRCINFO" > "$checkout/.SRCINFO"
